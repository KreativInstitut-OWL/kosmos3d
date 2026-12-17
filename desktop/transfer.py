"""Wireless GoPro -> PC transfer.

For each camera: Bluetooth reads its Wi-Fi name and password and switches its
access point on, the PC's Wi-Fi joins it, files are downloaded over HTTP, then
the next camera. Internet stays on the network cable. Camera files are only
read, never deleted.
"""
import asyncio
import ctypes
import http.client
import json
import os
import re
import shutil
import socket
import threading
import time
from ctypes import wintypes
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from pathlib import Path
from urllib.parse import quote
from xml.sax.saxutils import escape

CAMERA_IP, CAMERA_PORT = '10.5.5.9', 8080
SAFE_NAME = re.compile(r'^[A-Za-z0-9_.-]+$')


class TransferError(Exception):
    pass


class Cancelled(Exception):
    pass


# ---------------------------------------------------------------- media list

@dataclass
class MediaFile:
    directory: str
    name: str
    size: int            # 0 = unknown (members of photo groups)
    created: datetime    # camera wall clock


def parse_media(listing):
    """Files in /gopro/media/list, photo groups and RAW partners expanded."""
    out = {}
    for folder in listing.get('media', []):
        directory = str(folder.get('d', ''))
        for entry in folder.get('fs', []):
            name = str(entry.get('n', ''))
            for part in (directory, name):
                if not SAFE_NAME.match(part) or part in ('.', '..'):
                    raise TransferError(f'Invalid file name from camera: {part!r}')
            # GoPro reports its local wall clock as if it were UTC.
            created = datetime.fromtimestamp(
                int(entry.get('cre', 0)), timezone.utc).replace(tzinfo=None)
            names = [(name, int(entry.get('s', 0)))]
            if 'g' in entry:
                m = re.match(r'^(.*?)(\d{4})(\.[A-Za-z0-9]+)$', name)
                first, last = int(entry['b']), int(entry['l'])
                if not m or not 0 <= first <= last <= 9999:
                    raise TransferError(f'Unknown photo group: {name}')
                missing = {int(i) for i in entry.get('m', [])}
                names = [(f'{m[1]}{i:04d}{m[3]}', 0)
                         for i in range(first, last + 1) if i not in missing]
            for n, size in names:
                out[directory, n] = MediaFile(directory, n, size, created)
                if str(entry.get('raw')) == '1' and n.lower().endswith('.jpg'):
                    raw = n[:-4] + '.GPR'
                    out[directory, raw] = MediaFile(directory, raw, 0, created)
    return sorted(out.values(), key=lambda f: (f.created, f.name))


def newer_than(files, days, now=None):
    """days=1: today, 2: since yesterday, None: everything."""
    if days is None:
        return files
    now = now or datetime.now()
    start = datetime(now.year, now.month, now.day) - timedelta(days=days - 1)
    return [f for f in files if f.created >= start]


def safe(text):
    return re.sub(r'-{2,}', '-', re.sub(r'[^A-Za-z0-9_-]+', '-', text.strip())).strip('-')


def target_path(root, project, camera, f):
    """<root>/<project>/<camera>/<project>_<camera>_<date>_<original>, the
    same names the phone app gives its exports."""
    project, camera = safe(project) or 'KOSMOS3D', safe(camera)
    return (Path(root) / project / camera /
            f'{project}_{camera}_{f.created:%Y-%m-%d}_{f.name}')


# ------------------------------------------------------------- camera (HTTP)

class CameraHttp:
    def __init__(self, ip=CAMERA_IP, port=CAMERA_PORT):
        self.ip, self.port = ip, port

    def open(self, path, headers=None, timeout=15):
        # http.client ignores system proxies, which cannot reach a camera.
        c = http.client.HTTPConnection(self.ip, self.port, timeout=timeout)
        try:
            c.request('GET', path, headers=headers or {})
            return c, c.getresponse()
        except BaseException:
            c.close()
            raise

    def json(self, path, timeout=10):
        c, r = self.open(path, timeout=timeout)
        try:
            body = r.read()
            if r.status != 200:
                raise TransferError(f'Camera answered HTTP {r.status}')
            return json.loads(body or b'{}')
        finally:
            c.close()

    def quiet(self, path):
        try:
            self.json(path, timeout=3)
        except Exception:
            pass

    def media(self):
        return parse_media(self.json('/gopro/media/list', timeout=30))

    def download(self, f, target, progress, cancelled):
        """Resumable download; the final name appears only when complete."""
        target = Path(target)
        target.parent.mkdir(parents=True, exist_ok=True)
        part = target.with_name(target.name + '.part')
        have = part.stat().st_size if part.exists() else 0
        if f.size and have > f.size:
            part.unlink()
            have = 0
        if not (f.size and have == f.size):
            headers = {'Range': f'bytes={have}-'} if have else {}
            c, r = self.open(
                f'/videos/DCIM/{quote(f.directory)}/{quote(f.name)}', headers, 30)
            try:
                if r.status == 416:
                    # The partial does not fit this file: start over.
                    part.unlink()
                    raise OSError('restart download')
                if r.status not in (200, 206):
                    raise TransferError(f'{f.name}: HTTP {r.status}')
                if r.status == 200:
                    have = 0
                length = r.getheader('Content-Length')
                total = have + int(length) if length else f.size
                with open(part, 'ab' if have else 'wb') as out:
                    while chunk := r.read(1024 * 1024):
                        if cancelled():
                            raise Cancelled()
                        out.write(chunk)
                        have += len(chunk)
                        progress(len(chunk))
            finally:
                c.close()
            if have == 0 or (total and have < total):
                raise OSError(f'connection lost at {have} of {total} bytes')
            if f.size and have != f.size:
                part.unlink()
                raise OSError(f'wrong size: {have} instead of {f.size} bytes')
        part.replace(target)
        stamp = f.created.timestamp() if f.created.year > 1971 else time.time()
        os.utime(target, (stamp, stamp))


# ------------------------------------------------------------ Windows Wi-Fi

class _GUID(ctypes.Structure):
    _fields_ = [('a', wintypes.DWORD), ('b', wintypes.WORD),
                ('c', wintypes.WORD), ('d', ctypes.c_ubyte * 8)]


class _Interface(ctypes.Structure):
    _fields_ = [('guid', _GUID), ('description', wintypes.WCHAR * 256),
                ('state', ctypes.c_uint)]


class _InterfaceList(ctypes.Structure):
    _fields_ = [('count', wintypes.DWORD), ('index', wintypes.DWORD),
                ('items', _Interface * 64)]


class _ConnectParams(ctypes.Structure):
    _fields_ = [('mode', ctypes.c_uint), ('profile', wintypes.LPCWSTR),
                ('ssid', ctypes.c_void_p), ('bssids', ctypes.c_void_p),
                ('bss_type', ctypes.c_uint), ('flags', wintypes.DWORD)]


def wifi_profile(ssid, password):
    s = escape(ssid)
    return f'''<?xml version="1.0"?>
<WLANProfile xmlns="http://www.microsoft.com/networking/WLAN/profile/v1">
<name>{s}</name>
<SSIDConfig><SSID><hex>{ssid.encode().hex().upper()}</hex><name>{s}</name></SSID></SSIDConfig>
<connectionType>ESS</connectionType><connectionMode>manual</connectionMode>
<MSM><security>
<authEncryption><authentication>WPA2PSK</authentication><encryption>AES</encryption><useOneX>false</useOneX></authEncryption>
<sharedKey><keyType>passPhrase</keyType><protected>false</protected><keyMaterial>{escape(password)}</keyMaterial></sharedKey>
</security></MSM>
</WLANProfile>'''


class Wlan:
    """Joins camera networks through the Windows WLAN API. The temporary
    profile is per user and removed again afterwards."""

    def __init__(self):
        self.api = ctypes.WinDLL('wlanapi')
        h, g, w, v = (wintypes.HANDLE, ctypes.POINTER(_GUID),
                      wintypes.LPCWSTR, ctypes.c_void_p)
        d = wintypes.DWORD
        for name, args in {
            'WlanOpenHandle': [d, v, ctypes.POINTER(d), ctypes.POINTER(h)],
            'WlanCloseHandle': [h, v],
            'WlanEnumInterfaces': [h, v, ctypes.POINTER(ctypes.POINTER(_InterfaceList))],
            'WlanQueryInterface': [h, g, ctypes.c_uint, v, ctypes.POINTER(d),
                                   ctypes.POINTER(v), v],
            'WlanScan': [h, g, v, v, v],
            'WlanSetProfile': [h, g, d, w, w, wintypes.BOOL, v, ctypes.POINTER(d)],
            'WlanConnect': [h, g, ctypes.POINTER(_ConnectParams), v],
            'WlanDisconnect': [h, g, v],
            'WlanDeleteProfile': [h, g, w, v],
        }.items():
            fn = getattr(self.api, name)
            fn.argtypes, fn.restype = args, d
        self.api.WlanFreeMemory.argtypes = [v]
        self.api.WlanFreeMemory.restype = None
        self.handle = h()
        if self.api.WlanOpenHandle(2, None, ctypes.byref(d()), ctypes.byref(self.handle)):
            raise TransferError('Windows Wi-Fi service is not available')
        found = ctypes.POINTER(_InterfaceList)()
        if self.api.WlanEnumInterfaces(self.handle, None, ctypes.byref(found)):
            self.close()
            raise TransferError('Windows Wi-Fi service is not available')
        try:
            if not found.contents.count:
                self.close()
                raise TransferError('This PC has no Wi-Fi adapter')
            first = found.contents.items[0]
            self.guid = _GUID.from_buffer_copy(first.guid)
            self.description = first.description
        finally:
            self.api.WlanFreeMemory(found)

    def add(self, ssid, password):
        reason = wintypes.DWORD()
        code = self.api.WlanSetProfile(  # 2 = per-user profile
            self.handle, ctypes.byref(self.guid), 2, wifi_profile(ssid, password),
            None, True, None, ctypes.byref(reason))
        if code:
            raise TransferError(f'Windows refused the camera Wi-Fi (error {code}, {reason.value})')

    def scan(self):
        self.api.WlanScan(self.handle, ctypes.byref(self.guid), None, None, None)

    def connect(self, ssid):
        p = _ConnectParams(0, ssid, None, None, 1, 0)
        return self.api.WlanConnect(self.handle, ctypes.byref(self.guid), ctypes.byref(p), None)

    def current(self):
        """Profile the PC's Wi-Fi uses now, or None."""
        size, data = wintypes.DWORD(), ctypes.c_void_p()
        if self.api.WlanQueryInterface(  # 7 = current connection
                self.handle, ctypes.byref(self.guid), 7, None,
                ctypes.byref(size), ctypes.byref(data), None):
            return None
        try:
            # WLAN_CONNECTION_ATTRIBUTES: state, mode, then the profile name.
            return ctypes.wstring_at(data.value + 8) or None
        finally:
            self.api.WlanFreeMemory(data)

    def forget(self, ssid):
        self.api.WlanDeleteProfile(self.handle, ctypes.byref(self.guid), ssid, None)

    def disconnect(self):
        self.api.WlanDisconnect(self.handle, ctypes.byref(self.guid), None)

    def close(self):
        if self.handle:
            self.api.WlanCloseHandle(self.handle, None)
            self.handle = None


def reached_camera(ssid, http_api=None):
    """True when the PC really talks to THIS camera: every GoPro has the same
    address, so the previous one could still answer."""
    http_api = http_api or CameraHttp()
    try:
        with socket.create_connection((http_api.ip, http_api.port), 3) as s:
            if http_api.ip == CAMERA_IP and not s.getsockname()[0].startswith('10.5.5.'):
                return False  # some other host on the office network
        info = http_api.json('/gopro/camera/info', timeout=5)
        name = info.get('ap_ssid') or info.get('info', {}).get('ap_ssid')
        return not name or name == ssid
    except (OSError, http.client.HTTPException, ValueError, TransferError):
        return False


def join(wlan, ssid, password, cancelled, timeout=60):
    wlan.add(ssid, password)
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        # A fresh access point is unknown to Windows until a scan sees it.
        wlan.scan()
        time.sleep(3)
        wlan.connect(ssid)
        for _ in range(10):
            if cancelled():
                raise Cancelled()
            if reached_camera(ssid):
                return
            time.sleep(1)
    raise TransferError('The PC could not join the camera Wi-Fi. Move the camera closer to the PC.')


# ---------------------------------------------------------------- Bluetooth

def _uuid(short):
    return f'b5f9{short}-aa8d-11e3-9046-0002a5d5c51b'


PAIR_HELP = ('Pair it once with this PC: on the camera open Preferences > Wireless '
             'Connections > Connect Device (Pair Device), leave that screen open and '
             'try again. Close the phone app first.')


UNSTABLE = ('The Bluetooth connection keeps dropping. Move the camera closer to the PC, '
            'or switch it off and on.')
NO_ANSWER = ('The camera did not accept the connection. Switch it on and close the KOSMOS app '
             'on the phone. First time with this PC: open Preferences > Wireless Connections > '
             'Connect Device (Pair Device) on the camera and leave that screen open.')


async def _restart_bluetooth():
    """Switches the PC's Bluetooth off and on. Some adapters stop hearing any
    device after a failed connection. Not done while a Bluetooth mouse,
    keyboard or headset is connected, because it would drop out."""
    from winrt.windows.devices.bluetooth import (
        BluetoothConnectionStatus, BluetoothDevice, BluetoothLEDevice)
    from winrt.windows.devices.enumeration import DeviceInformation
    from winrt.windows.devices.radios import Radio, RadioKind, RadioState
    for kind in (BluetoothLEDevice, BluetoothDevice):
        selector = kind.get_device_selector_from_connection_status(
            BluetoothConnectionStatus.CONNECTED)
        if len(await DeviceInformation.find_all_async_aqs_filter(selector)):
            return False
    for radio in await Radio.get_radios_async():
        if radio.kind == RadioKind.BLUETOOTH and radio.state == RadioState.ON:
            try:
                await radio.set_state_async(RadioState.OFF)
                await asyncio.sleep(3)
            finally:
                await radio.set_state_async(RadioState.ON)
            await asyncio.sleep(4)
            return True
    return False


async def find_cameras(seconds=20):
    from bleak import BleakScanner
    found = await BleakScanner.discover(timeout=seconds, return_adv=True)
    if not found:  # silence from every device around: the adapter hangs
        try:
            if await _restart_bluetooth():
                found = await BleakScanner.discover(timeout=seconds, return_adv=True)
        except Exception:
            pass  # searching again by hand still works
    cams = {}
    for device, adv in found.values():
        name = adv.local_name or device.name or ''
        if name.startswith('GoPro'):
            cams[device.address] = (name, device)
    return sorted(cams.values(), key=lambda c: c[0])


class CameraBle:
    """Bluetooth link: credentials, access point on/off, keep-alive."""

    def __init__(self, device):
        from bleak import BleakClient
        self.device = device
        self.client = BleakClient(device, timeout=20)
        self.reply = asyncio.Queue()
        self.alive = None

    async def __aenter__(self):
        from bleak import BleakClient
        started, tries, reached = time.monotonic(), 0, False
        while True:
            # Cameras often drop the link in the moment it is made, several
            # times in a row, and then accept it. A sleeping one wakes on the
            # first try. So: again, until it holds.
            tries += 1
            try:
                await self.client.connect()
                reached = True
                await self._open()
                break
            except Exception as e:
                await self._drop()
                if time.monotonic() - started > (60 if reached else 45) or tries >= 15:
                    if not reached:
                        raise TransferError(NO_ANSWER) from e
                    raise TransferError(UNSTABLE if await self._paired() else PAIR_HELP) from e
                await asyncio.sleep(1)
                self.client = BleakClient(self.device, timeout=20)
        self.alive = asyncio.create_task(self._keep_alive())
        return self

    async def _open(self):
        """Reads the Wi-Fi name and password; pairs when the camera asks."""
        try:
            ssid = await self.client.read_gatt_char(_uuid('0002'))
        except Exception:
            if not self.client.is_connected:
                raise
            await self.client.pair()
            ssid = await self.client.read_gatt_char(_uuid('0002'))
        password = await self.client.read_gatt_char(_uuid('0003'))
        await self.client.start_notify(
            _uuid('0073'), lambda _, data: self.reply.put_nowait(bytes(data)))
        self.ssid = ssid.decode().rstrip('\0')
        self.password = password.decode().rstrip('\0')

    async def _paired(self):
        try:
            from winrt.windows.devices.bluetooth import BluetoothLEDevice
            d = await BluetoothLEDevice.from_bluetooth_address_async(
                int(self.device.address.replace(':', ''), 16))
            return bool(d and d.device_information.pairing.is_paired)
        except Exception:
            return False

    async def __aexit__(self, *_):
        if self.alive:
            self.alive.cancel()
        try:
            await self.access_point(False)
        except Exception:
            pass
        await self._drop()

    async def _drop(self):
        try:
            await self.client.disconnect()
        except Exception:
            pass

    async def _keep_alive(self):
        while True:
            await asyncio.sleep(20)
            try:
                await self.client.write_gatt_char(_uuid('0074'), b'\x03\x5b\x01\x42', response=True)
            except Exception:
                pass  # HERO13 pauses Bluetooth during long downloads

    async def access_point(self, on):
        while not self.reply.empty():
            self.reply.get_nowait()
        await self.client.write_gatt_char(
            _uuid('0072'), bytes([3, 0x17, 1, int(on)]), response=True)
        while True:
            data = await asyncio.wait_for(self.reply.get(), 8)
            if len(data) >= 3 and data[1] == 0x17:
                if data[2]:
                    raise TransferError('The camera refused to switch its Wi-Fi on')
                return


# ----------------------------------------------------------------- transfer

@dataclass
class Result:
    copied: int = 0
    skipped: int = 0
    failed: list = field(default_factory=list)


def plan(files, root, project, camera):
    """(to download, already here). A different file under the same name (card
    formatted, counter restarted) gets a suffix instead of overwriting."""
    todo, present = [], 0
    for f in files:
        path = target_path(root, project, camera, f)
        base, n = path, 2
        while path.exists():
            if not f.size or path.stat().st_size == f.size:
                present += 1
                break
            path = base.with_name(f'{base.stem}_{n}{base.suffix}')
            n += 1
        else:
            todo.append((f, path))
    return todo, present


def copy_files(api, todo, report, cancelled, rejoin=lambda: None):
    """Downloads with resume; [report](done bytes, total bytes, text). The
    camera gives no size for photo series: then files are counted instead."""
    result = Result()
    sized = all(f.size for f, _ in todo)
    total = sum(f.size for f, _ in todo) if sized else len(todo)
    started, base = time.monotonic(), 0
    received = [0]
    last = [0.0]
    stop = threading.Event()

    def alive():
        while not stop.wait(3):
            api.quiet('/gopro/camera/keep_alive')

    threading.Thread(target=alive, daemon=True).start()
    api.quiet('/gopro/media/turbo_transfer?p=1')
    try:
        for i, (f, path) in enumerate(todo, 1):
            def progress(n):
                received[0] += n
                now = time.monotonic()
                if now - last[0] > .3:
                    last[0] = now
                    speed = received[0] / max(now - started, .1) / 1e6
                    part = path.with_name(path.name + '.part')
                    have = part.stat().st_size if part.exists() else 0
                    report(base + have if sized else i - 1, total, f'{i}/{len(todo)}  {f.name}  {speed:.0f} MB/s')
            error = None
            for attempt in range(6):
                try:
                    if attempt:
                        time.sleep(2)
                        rejoin()
                    api.download(f, path, progress, cancelled)
                    error = None
                    break
                except Cancelled:
                    raise
                except (OSError, http.client.HTTPException, TransferError) as e:
                    error = e
                    if isinstance(e, OSError) and e.errno == 28:
                        raise TransferError('The disk is full') from e
            if error:
                result.failed.append(f'{f.name}: {error}')
            else:
                result.copied += 1
            base += f.size if sized else 1
            report(base, total, f'{i}/{len(todo)}')
    finally:
        stop.set()
        api.quiet('/gopro/media/turbo_transfer?p=0')
    return result


async def transfer_camera(wlan, name, device, root, project, days, report, cancelled):
    """Everything for one camera. Runs on the worker thread's event loop."""
    report(0, 0, 'Bluetooth…')
    async with CameraBle(device) as cam:
        await cam.access_point(True)
        if cancelled():
            raise Cancelled()
        report(0, 0, 'Wi-Fi…')

        def work():
            api = CameraHttp()
            join(wlan, cam.ssid, cam.password, cancelled)
            files = newer_than(api.media(), days)
            todo, present = plan(files, root, project, name)
            need = sum(f.size for f, _ in todo)
            Path(root).mkdir(parents=True, exist_ok=True)
            if need > shutil.disk_usage(root).free - 500_000_000:
                raise TransferError(f'Not enough disk space: {need / 1e9:.1f} GB needed')

            def rejoin():
                if not reached_camera(cam.ssid):
                    join(wlan, cam.ssid, cam.password, cancelled)
            result = copy_files(api, todo, report, cancelled, rejoin)
            result.skipped = present
            return result
        try:
            return await asyncio.to_thread(work)
        finally:
            wlan.disconnect()
            wlan.forget(cam.ssid)
