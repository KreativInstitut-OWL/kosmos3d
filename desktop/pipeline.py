"""Rig capture -> trained splat, in one run.

frames -> masks -> cameras -> check -> training, all with the Spirula Studio
command line. The parameters are the ones that worked for earlier rig scans.
Every step is remembered in kosmos_pipeline.json, so a run that was stopped (or
a PC that restarted) continues where it was.
"""
import ctypes
import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
import threading
import time
from dataclasses import dataclass
from datetime import datetime, timedelta
from pathlib import Path

import numpy as np

import sfm_check as check
from transfer import Cancelled

MASK_PROMPT = ('photographer; hand; shoe; person; security guard; shadow of person; '
               'selfie stick; visitor; phone held up; worker; arm; elbow')
QUALITY = {  # training steps, maximum splats
    'best': (40000, 20_000_000),
    'good': (30000, 8_000_000),
    'quick': (7000, 2_000_000),
}
ADVANCED = {  # what people may change: default, lowest, highest
    'fps': (2.0, .2, 10.0),
    'steps': (0, 1000, 200_000),        # 0: from the quality preset
    'splats': (0, 100_000, 50_000_000),
    'sh': (3, 0, 3),                    # colour detail; viewers know 0 to 3
    'resolution': (0, 400, 12_000),     # longest image side; 0: original
    'sfm': ('high', 'low', 'medium', 'high', 'extreme'),
    'people': (True,),
}
STAGES = ('frames', 'masks', 'cameras', 'check', 'training')
DATASET = 'KOSMOS_dataset'
GPU_NEEDED = 6000  # MB
PHOTO, VIDEO = {'.jpg', '.jpeg'}, {'.mp4'}
CLIP = re.compile(r'G[HXP]\d{6}')  # GoPro video names, also inside longer ones
NO_WINDOW = getattr(subprocess, 'CREATE_NO_WINDOW', 0)


class PipelineError(Exception):
    pass


class NeedsDecision(PipelineError):
    """The result looks wrong; training would waste many hours."""


# ------------------------------------------------------------------ sources

@dataclass
class Source:
    kind: str            # 'insta' or 'gopro'
    path: str            # .insv file or folder
    name: str
    count: int = 0       # files
    media: str = ''      # 'photo' or 'video'


def scan(folder):
    """Insta360 recordings and GoPro folders below [folder]."""
    folder, found = Path(folder), []
    for here, dirs, files in os.walk(folder):
        here = Path(here)
        if 'sparse' in dirs and 'images' in dirs:
            dirs[:] = []  # an existing dataset, not a capture
            continue
        dirs[:] = sorted(d for d in dirs if not d.startswith('.') and d != DATASET)
        for f in sorted(files):
            if f.lower().endswith('.insv') and re.match(r'VID_\d{8}_\d{6}_00_\d+', f):
                found.append(Source('insta', str(here / f), f, 1, 'video'))
        groups = {'photo': [f for f in files if Path(f).suffix.lower() in PHOTO],
                  'video': [f for f in files if Path(f).suffix.lower() in VIDEO and CLIP.search(f)]}
        for media, group in groups.items():
            if group:
                found.append(Source('gopro', str(here), here.name, len(group), media))
    return found


def insta_start(path):
    m = re.search(r'VID_(\d{8}_\d{6})', Path(path).name)
    return datetime.strptime(m[1], '%Y%m%d_%H%M%S') if m else None


def photo_time(path):
    from PIL import Image
    try:
        with Image.open(path) as im:
            e = im.getexif().get_ifd(0x8769)
        t = datetime.strptime(e[36867], '%Y:%m:%d %H:%M:%S')
        sub = re.sub(r'\D', '', str(e.get(37521, '')))
        return t + timedelta(seconds=float(f'0.{sub}')) if sub else t
    except Exception:
        return None  # no time: the photo is used, just not compared


def mp4_time(path):
    """Recording start from the mvhd box; GoPro writes local time there."""
    end = os.path.getsize(path)
    with open(path, 'rb') as f:
        while f.tell() + 8 <= end:
            at = f.tell()
            size, kind = struct.unpack('>I4s', f.read(8))
            if size == 1:
                size = struct.unpack('>Q', f.read(8))[0]
            if kind == b'moov':
                continue  # look inside
            if kind == b'mvhd':
                long = f.read(4)[0] == 1
                secs = struct.unpack('>Q' if long else '>I', f.read(8 if long else 4))[0]
                return datetime(1904, 1, 1) + timedelta(seconds=secs) if secs else None
            if size < 8:
                return None
            f.seek(at + size)
    return None


# -------------------------------------------------------------------- tools

def find_spirula():
    places = (os.environ.get('SPIRULA'), 'D:/SpirulaStudio/spirula.exe',
              'C:/SpirulaStudio/spirula.exe', 'C:/Program Files/SpirulaStudio/spirula.exe',
              shutil.which('spirula'))
    return next((str(Path(p)) for p in places if p and Path(p).is_file()), '')


def find_sam():
    models = Path(os.environ.get('LOCALAPPDATA', '')) / 'spirula-studio' / 'models'
    for name in ('sam3-q4_0.ggml', 'sam3-f16.ggml'):
        if (models / name).is_file():
            return str(models / name)
    return ''


def keep_awake(on):
    try:  # ES_CONTINUOUS | ES_SYSTEM_REQUIRED
        ctypes.windll.kernel32.SetThreadExecutionState(0x80000000 | (1 if on else 0))
    except AttributeError:
        pass


def advanced(values):
    """Only known settings, inside their limits."""
    out = {}
    for name, (default, *limits) in ADVANCED.items():
        v = values.get(name, default)
        if isinstance(default, bool):
            out[name] = bool(v)
        elif isinstance(default, str):
            out[name] = v if v in limits else default
        else:
            try:
                v = type(default)(float(v))
            except (TypeError, ValueError, OverflowError):
                v = default
            out[name] = v if v == default else min(max(v, limits[0]), limits[1])
    return out


def gpu_busy():
    """Little memory left, or another program computing all the time."""
    for _ in range(3):
        try:
            out = subprocess.run(['nvidia-smi', '--query-gpu=memory.free,utilization.gpu',
                                  '--format=csv,noheader,nounits'], capture_output=True,
                                 text=True, timeout=20, creationflags=NO_WINDOW)
            free, load = (int(x) for x in out.stdout.splitlines()[0].split(','))
        except (OSError, ValueError, IndexError, subprocess.TimeoutExpired):
            return False  # no NVIDIA driver: cannot tell
        if free < GPU_NEEDED:
            return True
        if load < 60:
            return False
        time.sleep(1)
    return True


def link(source, target):
    """Hard link where possible: no second copy of the photos."""
    target = Path(target)
    if target.exists():
        return
    target.parent.mkdir(parents=True, exist_ok=True)
    try:
        os.link(source, target)
    except OSError:
        part = target.with_name(target.name + '.part')
        shutil.copy2(source, part)
        part.replace(target)


def pictures(folder):
    folder = Path(folder)
    return sorted(p for p in folder.iterdir() if p.suffix.lower() in PHOTO) if folder.is_dir() else []


def clear(*folders):
    for f in folders:
        shutil.rmtree(f, ignore_errors=True)


def duration(seconds):
    m = int(seconds // 60)
    return f'{m // 60} h {m % 60} min' if m >= 60 else f'{m} min' if m else '< 1 min'


@dataclass
class Options:
    quality: str = 'best'
    fps: float = 2.0          # pictures per second taken from videos
    prompt: str = MASK_PROMPT
    train: bool = True        # False: prepare everything, train in Spirula
    limit_s: float = 0        # only the first seconds of each video (tests)
    steps: int = 0            # overrides of the quality preset (tests)
    splats: int = 0
    sh: int = 3
    resolution: int = 0
    sfm: str = 'high'
    people: bool = True       # cut people out


class Pipeline:
    """[report](stage, fraction or None, text) is called from the worker."""

    def __init__(self, project, sources, options=None, report=lambda *a: None,
                 cancelled=lambda: False, spirula=None, sam=None):
        self.data = Path(project) / DATASET
        self.sources = sources
        self.o = options or Options()
        self.report, self.cancelled = report, cancelled
        self.spirula = find_spirula() if spirula is None else spirula
        self.sam = find_sam() if sam is None else sam
        self.state_file = self.data / 'kosmos_pipeline.json'
        self.state = {'done': {}, 'cameras': {}, 'times': {}, 'report': {}}
        if self.state_file.exists():
            self.state.update(json.loads(self.state_file.read_text(encoding='utf-8')))

    # -- bookkeeping

    def save(self):
        self.data.mkdir(parents=True, exist_ok=True)
        part = self.state_file.with_suffix('.part')
        part.write_text(json.dumps(self.state, indent=1, ensure_ascii=False), encoding='utf-8')
        part.replace(self.state_file)

    def key(self, stage):
        """Changes when the inputs of [stage] change; then it runs again."""
        what = [sorted((s.kind, s.path, s.count, s.media) for s in self.sources),
                self.o.fps, self.o.limit_s]
        if stage != 'frames':
            what.append(self.mask_key())
        if stage not in ('frames', 'masks'):
            what.append(self.o.sfm)
        if stage == 'training':
            what += [*self.training(), self.o.sh, self.o.resolution]
        return hashlib.sha1(json.dumps(what).encode()).hexdigest()[:12]

    def mask_key(self):
        return self.o.prompt if self.o.people else ''

    def run(self, accept=False):
        """All stages; [accept] trains although the check found problems."""
        if not self.spirula:
            raise PipelineError('Spirula Studio was not found')
        if not self.sam and self.o.people:
            raise PipelineError('The SAM 3 model is missing. Open Spirula once and download SAM 3 for masking.')
        if not self.sources:
            raise PipelineError('No Insta360 or GoPro recordings selected')
        keep_awake(True)
        try:
            (self.data / 'logs').mkdir(parents=True, exist_ok=True)
            for at, stage in enumerate(STAGES):
                if stage == 'training' and not self.o.train:
                    self.report(stage, None, 'Ready to train in Spirula')
                    break
                if self.state['done'].get(stage) != self.key(stage):
                    for later in STAGES[at:]:
                        self.state['done'].pop(later, None)
                    self.report(stage, 0, '')
                    if stage != 'check':
                        self.wait_for_gpu(stage)
                    getattr(self, '_' + stage)()
                    self.state['done'][stage] = self.key(stage)
                    self.save()
                self.report(stage, 1, '')
                if stage == 'check' and self.state['report'].get('problems') and not accept:
                    raise NeedsDecision('; '.join(self.state['report']['problems']))
            return self.state['report']
        finally:
            keep_awake(False)

    def wait_for_gpu(self, stage):
        """Two jobs on one graphics card can make a training of many hours
        run out of memory, so this one waits for the other."""
        while gpu_busy():
            self.report(stage, None, 'Waiting: another program is using the graphics card')
            for _ in range(30):
                if self.cancelled():
                    raise Cancelled()
                time.sleep(1)

    def call(self, log, args, line=lambda text: None):
        """Runs Spirula and feeds each output line to [line]. Returns the last
        lines; raises with the error line when it fails."""
        last = []
        with open(self.data / 'logs' / f'{log}.log', 'ab') as out:
            out.write(('\n> ' + ' '.join(map(str, args)) + '\n').encode())
            p = subprocess.Popen([self.spirula, *map(str, args)], stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                                 cwd=self.data, creationflags=NO_WINDOW)
            stop = threading.Event()

            def watch():
                while not stop.wait(.5):
                    if self.cancelled():
                        subprocess.run(['taskkill', '/PID', str(p.pid), '/T', '/F'],
                                       capture_output=True, creationflags=NO_WINDOW)
                        return
            threading.Thread(target=watch, daemon=True).start()
            try:
                rest = b''
                while chunk := p.stdout.read1(65536):
                    out.write(chunk)
                    *lines, rest = re.split(rb'[\r\n]+', rest + chunk)
                    for raw in lines:
                        text = raw.decode('utf-8', 'replace').strip()
                        if text:
                            last = (last + [text])[-30:]
                            line(text)
                code = p.wait()
            finally:
                stop.set()
                if p.poll() is None:
                    p.kill()
        if self.cancelled():
            raise Cancelled()
        if code:
            hint = next((t for t in reversed(last) if re.search('error|fail', t, re.I)),
                        last[-1] if last else f'code {code}')
            raise PipelineError(f'Spirula stopped ({log}): {hint}')
        return last

    # -- frames

    def video_fps(self, path):
        for text in self.call('frames', ['sam', 'video', '--info', path]):
            if m := re.match(r'fps\s+([\d.]+)', text):
                return float(m[1])
        raise PipelineError(f'{Path(path).name} cannot be read')

    def extract(self, video, out, fps, sync):
        """The sharpest frame of every half second."""
        skip = max(1, round(fps / self.o.fps))
        args = ['sam', 'extract', video, '-o', out, '-s', skip, '-k', min(3, skip)]
        if sync:
            args.append('--sync')
        if self.o.limit_s:
            args += ['--end', self.o.limit_s]
        self.call('frames', args)

    def _frames(self):
        """images/<camera>/ for every source, plus each picture's time."""
        # Inputs changed or the last try was stopped: rebuild. These are links
        # and extracted frames; the recordings themselves are never touched.
        clear(*(self.data / d for d in ('images', 'masks', 'features', '.resume',
                                        'sparse', 'sparse_backups', 'tmp_frames')))
        for f in ('matches.bin', 'matches_filtered.bin'):
            (self.data / f).unlink(missing_ok=True)
        cameras, times = {}, {}
        self.state.update(cameras=cameras, times=times, report={})
        insta = [s for s in self.sources if s.kind == 'insta']
        gopros = {}
        for s in self.sources:
            if s.kind == 'gopro':
                gopros.setdefault(s.path, []).append(s)
        starts = [t for s in insta if (t := insta_start(s.path))]
        self.zero = min(starts) if starts else None
        total, n = len(insta) + len(gopros), 0
        for i, s in enumerate(insta):
            self.report('frames', n / total, s.name)
            self._extract_insta(s, (f'cam{2 * i}', f'cam{2 * i + 1}'))
            n += 1
        for i, (folder, parts) in enumerate(gopros.items(), 1):
            name = f'gopro{i:02d}'
            self.report('frames', n / total, parts[0].name)
            cameras[name] = {'source': folder, 'label': parts[0].name, 'kind': 'gopro'}
            for s in parts:
                (self._link_photos if s.media == 'photo' else self._extract_gopro)(folder, name)
            n += 1
        for cam in [c for c in cameras if not pictures(self.data / 'images' / c)]:
            del cameras[cam]
        if not cameras:
            raise PipelineError('The selected recordings contain no pictures')

    def _extract_insta(self, s, names):
        tmp, fps = self.data / 'tmp_frames', self.video_fps(s.path)
        clear(tmp)
        self.extract(s.path, tmp, fps, True)
        if not all(pictures(tmp / t) for t in ('cam0', 'cam1')):
            raise PipelineError(f'{s.name} does not contain both lenses')
        begin = insta_start(s.path)
        start = (begin - self.zero).total_seconds() if begin else 0
        (self.data / 'images').mkdir(parents=True, exist_ok=True)
        for track, name in zip(('cam0', 'cam1'), names):
            os.replace(tmp / track, self.data / 'images' / name)
            # Frame names stay the source frame number: Spirula needs it to
            # find the gyro data that belongs to the picture.
            for p in pictures(self.data / 'images' / name):
                self.state['times'][f'{name}/{p.name}'] = start + int(p.stem) / fps
            self.state['cameras'][name] = {'source': s.path, 'label': s.name, 'kind': 'insta'}
        clear(tmp)

    def _link_photos(self, folder, name):
        for p in pictures(folder):
            if self.cancelled():
                raise Cancelled()
            t = photo_time(p)
            self.zero = self.zero or t
            at = (t - self.zero).total_seconds() if t else None
            if self.o.limit_s and at is not None and not -120 <= at <= self.o.limit_s + 120:
                continue
            link(p, self.data / 'images' / name / p.name)
            if at is not None:
                self.state['times'][f'{name}/{p.name}'] = at

    def _extract_gopro(self, folder, name):
        tmp, target = self.data / 'tmp_frames', self.data / 'images' / name
        target.mkdir(parents=True, exist_ok=True)
        for clip in sorted(p for p in Path(folder).iterdir()
                           if p.suffix.lower() in VIDEO and CLIP.search(p.name)):
            self.report('frames', None, clip.name)
            fps, start = self.video_fps(clip), mp4_time(clip)
            self.zero = self.zero or start
            clear(tmp)
            self.extract(clip, tmp, fps, False)
            for p in sorted(tmp.rglob('*.jpg')):
                new = f'{clip.stem}_{p.stem}.jpg'
                os.replace(p, target / new)
                if start:
                    self.state['times'][f'{name}/{new}'] = (
                        (start - self.zero).total_seconds() + int(p.stem) / fps)
        clear(tmp)

    # -- masks

    def _masks(self):
        images, masks = self.data / 'images', self.data / 'masks'
        cams = self.state['cameras']
        if self.state.get('masks') != self.mask_key():
            clear(masks)  # made for other terms
            self.state['masks'] = self.mask_key()
            self.save()
        total, have = sum(len(pictures(images / c)) for c in cams), [0]
        for cam in cams:
            mine = pictures(images / cam)
            (masks / cam).mkdir(parents=True, exist_ok=True)
            todo = [p for p in mine if not (masks / cam / f'{p.stem}.png').exists()]
            have[0] += len(mine) - len(todo)
            if todo and self.o.people:
                self._mask_folder(todo, masks / cam, have, total)
        for cam, c in cams.items():
            if c['kind'] == 'insta':
                # The black fisheye border, added to the same masks.
                self.report('masks', None, f'Lens border {cam}')
                self.call('masks', ['sam', 'mask', images / cam, '--out', masks / cam])
        for cam in cams:
            a, b = len(pictures(images / cam)), len(list((masks / cam).glob('*.png')))
            if a != b and (self.o.people or cams[cam]['kind'] == 'insta'):
                raise PipelineError(f'{cam}: {a} pictures but {b} masks')

    def _mask_folder(self, todo, target, have, total):
        """Only pictures without a mask, so a stopped run continues."""
        work, out = self.data / 'tmp_mask_in', self.data / 'tmp_mask_out'
        clear(work, out)
        work.mkdir(parents=True)
        out.mkdir(parents=True)
        for p in todo:
            link(p, work / p.name)
        started, count, pending = time.monotonic(), [0], []

        def take():
            i, stem = pending.pop(0)
            source = out / f'frame_{i:05d}.png'
            if source.exists():
                os.replace(source, target / f'{stem}.png')

        def line(text):
            m = re.match(r'frame (\d+): (.+?) --', text)
            if not m:
                return
            # Each mask is collected when the next one is reported: then its
            # file is closed for certain.
            pending.append((int(m[1]), Path(m[2]).stem))
            if len(pending) > 1:
                take()
            have[0] += 1
            count[0] += 1
            left = (total - have[0]) * (time.monotonic() - started) / count[0]
            self.report('masks', have[0] / total, f'{have[0]} / {total}   ETA {duration(left)}')
        self.call('masks', ['sam', 'track', '--model', self.sam, '--frames', work,
                            '--mask-mode', 'image', '--text', self.o.prompt, '--out', out], line)
        while pending:
            take()
        clear(work, out)

    # -- cameras

    def rigs(self):
        cams = [c for c, v in self.state['cameras'].items() if v['kind'] == 'insta']
        return [(cams[i], cams[i + 1]) for i in range(0, len(cams), 2)]

    def sequences(self):
        """Capture order, so rooms that look alike are not folded together."""
        groups = [','.join(r) for r in self.rigs()]
        groups += [c for c, v in self.state['cameras'].items() if v['kind'] == 'gopro']
        return [a for g in groups for a in ('--sequence', g)]

    def manifest(self):
        member = ('  - prefix: {}\n    rotation: [{}]\n    translation: [0, 0, 0]\n'
                  '    fixed: false\n')
        rigs = ''.join(
            f'- name: rig{i}\n  kind: dual-fisheye\n  members:\n'
            + member.format(a, '1, 0, 0, 0')
            + member.format(b, '0, 0, 1, 0') + '    refine: axial\n'
            for i, (a, b) in enumerate(self.rigs()))
        captures = ''.join(
            f'- prefix: {c}\n  telemetry: {json.dumps(Path(v["source"]).as_posix(), ensure_ascii=False)}\n'
            for c, v in self.state['cameras'].items() if v['kind'] == 'insta')
        return ('image_dir: images\nmask_dir: masks\nmask_flipped: false\n'
                'point_color:\n  gamut: Rec.709\n  linear: false\n'
                + (f'rigs:\n{rigs}captures:\n{captures}' if rigs else ''))

    def _cameras(self):
        manifest = self.data / 'manifest.yaml'
        manifest.write_text(self.manifest(), encoding='utf-8')
        clear(self.data / 'sparse', self.data / 'sparse_backups')
        self.call('cameras', [
            'sfm', 'auto', self.data / 'images', '-o', self.data, '--manifest', manifest,
            '--quality', self.o.sfm, '--camera-mode', 'folder',
            '--camera-model', 'thin-prism-fisheye', '--pairs', 'prefilter',
            *self.sequences()], self._sfm_line)
        if not (self.data / 'sparse/0/images.bin').exists():
            raise PipelineError('No camera positions could be calculated')

    def _sfm_line(self, text):
        m = re.match(r'\[(\w+)\]\s+(.*)', text)
        if not m:
            return
        # Rough shares, measured on 1913 pictures: matching 20 %, mapping 80 %.
        span = {'extract': (0, .05), 'match': (.05, .25), 'map': (.25, .95)}.get(m[1])
        n = re.search(r'(\d+)\s*/\s*(\d+)', m[2])
        part = None
        if span and n and int(n[2]):
            part = span[0] + (span[1] - span[0]) * min(1, int(n[1]) / int(n[2]))
        self.report('cameras', part, m[2][:110])

    # -- check

    def evaluate(self, model):
        """Numbers for the user, the pictures in the wrong place, and where
        every picture should be."""
        pos, times, cams = check.positions(model), self.state['times'], self.state['cameras']
        out = {'folders': {}, 'problems': [], 'warnings': [], 'jumps': 0}
        bad, tracks, expected = [], [], {}
        for a, _ in self.rigs():
            t, x = check.path_of(pos, times, a)
            if len(t):
                tracks.append((t, x))
        path = None
        if tracks and check.is_metric(model):  # metres: limits below apply
            out['jumps'] = sum(len(check.jumps(t, x)) for t, x in tracks)
            path = (np.concatenate([t for t, _ in tracks]), np.concatenate([x for _, x in tracks]))
        for cam, info in cams.items():
            total = len(pictures(self.data / 'images' / cam))
            used = sum(n.startswith(cam + '/') for n in pos)
            row = {'label': info['label'], 'total': total, 'registered': used, 'used': used}
            if info['kind'] == 'insta':
                expected.update({n: p for n, p in pos.items() if n.startswith(cam + '/')})
            elif path and (c := check.compare(pos, times, cam, *path)):
                if c['sure']:
                    wrong = [n for n, g, i in zip(c['names'], c['good'], c['inside']) if i and not g]
                    bad += wrong
                    row.update(used=used - len(wrong), clock_offset=round(c['offset'], 1))
                    at = {n: t + c['offset'] for n, t in times.items() if n.startswith(cam + '/')}
                    names = [n for n, t in at.items() if path[0][0] <= t <= path[0][-1]]
                    expected.update(zip(names, check.along([at[n] for n in names], *path)))
                else:
                    out['warnings'].append(
                        f'{info["label"]}: positions could not be compared with the Insta360 path')
            out['folders'][cam] = row
        for cam, row in out['folders'].items():
            share = row['used'] / max(1, row['total'])
            if cams[cam]['kind'] == 'insta' and share < .8:
                out['problems'].append(f'{cam}: only {share:.0%} of the Insta360 pictures have a position')
            elif share < .5:
                out['warnings'].append(f'{row["label"]}: {row["used"]} of {row["total"]} pictures are used')
        if out['jumps']:
            out['problems'].append(f'The walking path jumps in {out["jumps"]} places')
        rows = out['folders'].values()
        if sum(r['used'] for r in rows) < .3 * sum(r['total'] for r in rows):
            out['problems'].append('Less than a third of all pictures have a position')
        return out, bad, expected

    def _check(self):
        self.report('check', .1, 'Comparing the GoPros with the Insta360 path')
        sparse = self.data / 'sparse'
        result, bad, expected = self.evaluate(sparse / '0')

        def used(r):
            return sum(x['used'] for x in r['folders'].values())
        gopro = sum(r['registered'] for c, r in result['folders'].items() if c.startswith('gopro'))
        if len(bad) > .1 * gopro and not result['jumps'] and len(self.rigs()) == 1:
            second = self._second_pass(expected)
            if second:
                r2, b2, _ = self.evaluate(second)
                if not r2['jumps'] and used(r2) > used(result):
                    self._use(second.parent, 'first')
                    result, bad = r2, b2
        if bad:
            self.report('check', .9, f'Removing {len(bad)} pictures in the wrong place')
            clean = self.data / 'sparse_clean'
            clear(clean)
            check.remove_images(sparse / '0', clean / '0', bad)
            self._use(clean, 'before_cleaning')
        result['removed'] = len(bad)
        self.state['report'] = result

    def _second_pass(self, expected):
        """Maps again without pairs that cannot have seen the same place."""
        try:
            dropped = check.filter_matches(self.data / 'matches.bin',
                                           self.data / 'matches_filtered.bin', expected)
        except (OSError, ValueError, struct.error):
            return None
        if not dropped:
            return None
        self.report('check', .2, f'Second pass without {dropped} impossible image pairs')
        out, (a, b) = self.data / 'sparse_second', self.rigs()[0]
        clear(out)
        try:
            self.call('cameras', [
                'sfm', 'map', self.data / 'matches_filtered.bin', self.data / 'features',
                '--output', out, '--images', self.data / 'images',
                '--telemetry', self.state['cameras'][a]['source'],
                '--rig', f'dual-fisheye={a},{b}', '--camera-model', 'thin-prism-fisheye',
                *self.sequences()], lambda t: self.report('check', None, t[:110]))
        except PipelineError:
            return None  # the first result is still there
        return out / '0' if (out / '0/images.bin').exists() else None

    def _use(self, folder, backup):
        keep = self.data / 'sparse_backups' / backup
        clear(keep)
        keep.parent.mkdir(exist_ok=True)
        os.replace(self.data / 'sparse', keep)
        os.replace(folder, self.data / 'sparse')

    # -- training

    def training(self):
        steps, splats = QUALITY[self.o.quality]
        return self.o.steps or steps, self.o.splats or splats

    def _training(self):
        steps, splats = self.training()
        outputs = self.data / 'outputs'
        args = ['train', '3dgs', '--data', self.data, '--colmap-recon-dir', 'sparse/0',
                '--output-dir-prefix', outputs, '--num-iterations', steps,
                '--cap-max', splats, '--sh-degree', self.o.sh,
                '--max-resolution', self.o.resolution, '--disable-viewer', 1]
        # A run with other settings cannot be continued.
        if self.state.get('training') == self.key('training') and (resume := self.unfinished_run()):
            args += ['--resume', resume]
        self.state['training'] = self.key('training')
        self.save()
        began = time.time()

        def line(text):
            m = re.match(r'step\s+(\d+)/(\d+).*?splats (\d+).*?ETA ([^\]]+)\].*?psnr=([\d.]+)', text)
            if m:
                self.report('training', int(m[1]) / int(m[2]),
                            f'{m[1]} / {m[2]}   {int(m[3]) / 1e6:.1f} M splats   '
                            f'PSNR {m[5]}   ETA {m[4].split(".")[0]}')
        self.call('training', args, line)
        result = max((p for p in outputs.rglob('*.ply') if p.stat().st_mtime > began - 5),
                     key=lambda p: p.stat().st_mtime, default=None)
        if not result:
            raise PipelineError('Training ended without a splat file')
        self.state['report']['splat'] = str(result)

    def unfinished_run(self):
        """Checkpoint of a stopped run with the same camera positions."""
        since = (self.data / 'sparse/0/images.bin').stat().st_mtime
        tars = [p for p in (self.data / 'outputs').glob('*/*.tar') if p.stat().st_mtime > since]
        for tar in sorted(tars, key=lambda p: p.stat().st_mtime, reverse=True):
            try:
                run = json.loads((tar.parent / 'run.json').read_text(encoding='utf-8'))
            except (OSError, ValueError):
                continue
            if run.get('status') != 'completed':
                return tar
        return None
