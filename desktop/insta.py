"""Insta360 -> PC. Two ways, whatever is there:

* a drive with the camera's DCIM folder: card reader, or the camera on USB in
  its drive mode;
* the Insta360 CameraSDK through insta/bin/insta_copy.exe (optional, see
  build_insta.ps1): camera on USB, or this PC joined to the camera's Wi-Fi.

File names stay as they are: the pipeline reads the recording time from them.
Camera files are only read, never deleted.
"""
import ctypes
import os
import queue
import re
import shutil
import string
import subprocess
import sys
import threading
import time
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path

from transfer import Cancelled, Result, TransferError, newer_than

# LRV_ files are small previews; the originals are VID_ and IMG_.
WANTED = re.compile(r'(?:VID|IMG|PRO_VID)_(\d{8}_\d{6})\w*\.(?:insv|insp|dng|jpg|mp4)$', re.I)
CHUNK = 8 << 20


@dataclass
class Device:
    id: str
    name: str
    root: str = ''     # drive; empty: through the SDK
    serial: str = ''


@dataclass
class File:
    path: str
    name: str
    created: datetime
    size: int = 0      # unknown through the SDK


def _files(paths):
    out = []
    for path in paths:
        name = re.split(r'[\\/]', path)[-1]
        if m := WANTED.match(name):
            try:
                out.append(File(str(path), name, datetime.strptime(m[1], '%Y%m%d_%H%M%S')))
            except ValueError:
                pass
    return out


# ------------------------------------------------------------------- drives

def _drives():
    """Removable drives; a camera on USB can also report as a fixed disk."""
    bits = ctypes.windll.kernel32.GetLogicalDrives()
    system = os.environ.get('SystemDrive', 'C:')[0].upper()
    return [f'{c}:\\' for i, c in enumerate(string.ascii_uppercase) if bits >> i & 1 and c != system
            and ctypes.windll.kernel32.GetDriveTypeW(f'{c}:\\') in (2, 3)]


def drive_files(root):
    found = []
    try:
        for folder in (Path(root) / 'DCIM').iterdir():
            if folder.is_dir():
                found += _files(str(f) for f in folder.iterdir())
    except OSError:
        pass  # no card in the reader
    for f in found:
        f.size = os.path.getsize(f.path)
    return sorted(found, key=lambda f: f.created)


def find_drives(drives=None):
    return [Device(f'insta-{d}', f'Insta360 ({d[:2]})', root=d)
            for d in (_drives() if drives is None else drives)
            if any(f.name.lower().endswith(('.insv', '.insp')) for f in drive_files(d))]


# ---------------------------------------------------------------------- SDK

def helper():
    path = Path(getattr(sys, '_MEIPASS', Path(__file__).parent)) / 'insta' / 'bin' / 'insta_copy.exe'
    return str(path) if path.exists() else ''


def _run(*args, cwd=None):
    return subprocess.Popen(
        [*args], cwd=cwd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        encoding='utf-8', errors='replace', bufsize=1, creationflags=subprocess.CREATE_NO_WINDOW)


def find_sdk():
    if not helper():
        return []
    p = _run(helper(), 'list', cwd=Path(helper()).parent)
    try:
        text, _ = p.communicate(timeout=25)
    except subprocess.TimeoutExpired:
        p.kill()
        return []
    rows = [line[1:].split('\t') for line in text.splitlines() if line.startswith('@camera\t')]
    return [Device(f'insta-{serial}', name or 'Insta360', serial=serial) for _, serial, name in rows]


def find():
    return find_drives() + find_sdk()


# --------------------------------------------------------------------- copy

def _todo(files, folder, days):
    files = newer_than(files, days)
    todo = []
    for f in files:
        target = folder / f.name
        # Half copies are named .part, so an existing file is complete.
        if not target.exists() or (f.size and target.stat().st_size != f.size):
            todo.append(f)
    return todo, len(files) - len(todo)


def _space(folder, need):
    if need > shutil.disk_usage(folder).free - 500_000_000:
        raise TransferError(f'Not enough disk space: {need / 1e9:.1f} GB needed')


def copy(device, folder, days, report, cancelled):
    """Copies new recordings into [folder]. [report](done, total, text)."""
    folder = Path(folder)
    folder.mkdir(parents=True, exist_ok=True)
    return (_copy_drive if device.root else _copy_sdk)(device, folder, days, report, cancelled)


def _copy_drive(device, folder, days, report, cancelled):
    todo, present = _todo(drive_files(device.root), folder, days)
    total = sum(f.size for f in todo)
    _space(folder, total)
    result, done = Result(skipped=present), 0
    for i, f in enumerate(todo, 1):
        part, began = folder / (f.name + '.part'), done
        try:
            with open(f.path, 'rb') as a, open(part, 'wb') as b:
                while chunk := a.read(CHUNK):
                    if cancelled():
                        raise Cancelled()
                    b.write(chunk)
                    done += len(chunk)
                    report(done, total, f'{i}/{len(todo)}  {f.name}')
            if done - began != f.size:
                raise OSError('incomplete')
            part.replace(folder / f.name)
            result.copied += 1
        except OSError as e:
            if e.errno == 28:
                raise TransferError('The disk is full') from e
            result.failed.append(f'{f.name}: {e}')
            done = began + f.size
    return result


def _copy_sdk(device, folder, days, report, cancelled):
    report(0, 0, device.name)
    # The helper runs in the target folder and gets plain file names, so
    # special characters in the path never reach the SDK.
    p = _run(helper(), 'files', device.serial, cwd=folder)
    lines = queue.Queue()

    def read():
        for line in p.stdout:
            if line.startswith('@'):
                lines.put(line[1:].rstrip('\n').split('\t'))
        lines.put(['closed'])
    reader = threading.Thread(target=read, daemon=True)
    reader.start()

    def answer(limit):
        """Next message; the limit is the longest silence."""
        end = time.monotonic() + limit
        while time.monotonic() < end:
            if cancelled():
                raise Cancelled()
            try:
                message = lines.get(timeout=.3)
            except queue.Empty:
                continue
            if message[0] == 'error':
                raise TransferError(message[1])
            if message[0] == 'closed':
                break
            return message
        raise TransferError('The Insta360 does not answer')

    try:
        paths = []
        while (message := answer(40))[0] != 'end':
            paths.append(message[1])
        todo, present = _todo(_files(paths), folder, days)
        result = Result(skipped=present)
        for i, f in enumerate(todo, 1):
            part = folder / (f.name + '.part')
            part.unlink(missing_ok=True)
            p.stdin.write(f'{f.path}\t{part.name}\n')
            p.stdin.flush()
            size = 0
            while (message := answer(60))[0] == 'progress':
                done, total = map(int, message[1:])
                if not size:
                    size = total
                    _space(folder, total)
                share = done / total if total else 0
                report(i - 1 + share, len(todo), f'{i}/{len(todo)}  {f.name}  {done / 1e9:.1f} / {total / 1e9:.1f} GB')
            if message[0] == 'ok' and part.exists() and part.stat().st_size >= size:
                part.replace(folder / f.name)
                result.copied += 1
            else:
                result.failed.append(f'{f.name}: The copy stopped')
        return result
    finally:
        p.kill()
        p.wait()
        reader.join(2)
        p.stdout.close()
        try:
            p.stdin.close()
        except OSError:
            pass  # it died with a line unsent
