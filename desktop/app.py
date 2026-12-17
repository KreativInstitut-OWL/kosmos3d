"""KOSMOS 3D for Windows: copies the GoPros without cables and turns a rig
capture into a splat. The window shows ui/index.html; everything it can do is a
method of [Api], and it polls Api.state() to draw itself."""
import asyncio
import ctypes
import json
import os
import shutil
import subprocess
import sys
import threading
from dataclasses import asdict
from pathlib import Path

import insta
import pipeline
import transfer

SETTINGS = Path(os.environ.get('APPDATA', Path.home())) / 'KOSMOS3D' / 'transfer.json'


def asset(name):
    return Path(getattr(sys, '_MEIPASS', Path(__file__).parent)) / name


def windows_is_german():
    k = ctypes.windll.kernel32  # low 10 bits of a language id; 7 is German
    return 7 in (k.GetUserDefaultUILanguage() & 0x3FF, k.GetUserDefaultLangID() & 0x3FF)


class Api:
    def __init__(self, settings_file=SETTINGS):
        self._file = Path(settings_file)
        self._settings = {'folder': str(Path.home() / 'Videos' / 'KOSMOS3D'), 'project': '',
                          'names': {}, 'language': '', 'theme': 'dark', 'days': 1,
                          'quality': 'best', 'train': True, 'prompt': pipeline.MASK_PROMPT,
                          'advanced': pipeline.advanced({})}
        try:
            self._settings.update(json.loads(self._file.read_text(encoding='utf-8')))
        except (OSError, ValueError):
            pass
        self._window = None
        self._cancel = threading.Event()
        self._worker = None
        self._cams = {}      # id -> Bluetooth device or insta.Device
        self._rows = {}      # id -> {text, value, kind}
        self._task = ''      # '', 'search', 'copy' or 'process'
        self._note = None    # {text, kind}
        self._run = None     # what the Process tab shows
        self._extra = {}     # project -> sources added by hand

    # ---------------------------------------------------------------- state

    def state(self):
        return {'task': self._task, 'note': self._note, 'run': self._run,
                'cams': [{'id': n, 'name': self._nick(n), **self._rows.get(n, {})}
                         for n in list(self._cams)],
                'cancelling': bool(self._task) and self._cancel.is_set()}

    def settings(self):
        return {**self._settings, 'german': windows_is_german(),
                'spirula': pipeline.find_spirula(), 'sam': pipeline.find_sam(),
                'default_advanced': pipeline.advanced({}),
                'default_prompt': pipeline.MASK_PROMPT,
                'presets': {k: list(v) for k, v in pipeline.QUALITY.items()}}

    def save(self, changes):
        self._settings.update({k: v for k, v in changes.items() if k in self._settings})
        self._settings['advanced'] = pipeline.advanced(self._settings['advanced'])
        try:
            self._file.parent.mkdir(parents=True, exist_ok=True)
            self._file.write_text(json.dumps(self._settings, ensure_ascii=False, indent=1),
                                  encoding='utf-8')
        except OSError:
            pass
        return self.settings()

    def rename(self, cam, name):
        names = dict(self._settings['names'])
        names.pop(cam, None)
        if transfer.safe(name):
            names[cam] = name.strip()
        return self.save({'names': names})

    def _nick(self, cam):
        return self._settings['names'].get(cam, getattr(self._cams.get(cam), 'name', None) or cam)

    # ------------------------------------------------------------- projects

    def _root(self):
        return Path(self._settings['folder'])

    def _project(self, name):
        name = transfer.safe(name)
        if not name:
            raise pipeline.PipelineError('Enter a project name')
        return self._root() / name

    def projects(self):
        out = []
        try:
            folders = [d for d in self._root().iterdir() if d.is_dir() and not d.name.startswith('.')]
        except OSError:
            return out
        for d in folders:
            row = {'name': d.name, 'time': d.stat().st_mtime, 'done': [], 'splat': ''}
            try:
                s = json.loads((d / pipeline.DATASET / 'kosmos_pipeline.json').read_text(encoding='utf-8'))
                row['done'] = [x for x in pipeline.STAGES if x in s['done']]
                splat = s['report'].get('splat', '')
                row['splat'] = splat if splat and Path(splat).exists() else ''
            except (OSError, ValueError, KeyError):
                pass
            out.append(row)
        return sorted(out, key=lambda r: -r['time'])

    def create_project(self, name):
        path = self._project(name)
        path.mkdir(parents=True, exist_ok=True)
        self.save({'project': path.name})
        return path.name

    def sources(self, project):
        """Recordings in the project folder plus the ones added by hand.
        [on]: preselected; copies of the same pictures are not."""
        found, seen, out = [], set(), []
        if transfer.safe(project) and self._project(project).is_dir():
            found = pipeline.scan(self._project(project))
        for s in found + self._extra.get(project, []):
            if any(o['path'] == s.path and o['media'] == s.media for o in out):
                continue
            p = Path(s.path)
            first = s.name if p.is_file() else next(
                (f.name for f in sorted(p.iterdir()) if f.suffix.lower() in pipeline.PHOTO | pipeline.VIDEO), '')
            same = (s.media, s.count, first)
            out.append({**asdict(s), 'on': same not in seen})
            seen.add(same)
        return out

    def add_folder(self, project):
        import webview
        picked = self._window.create_file_dialog(webview.FileDialog.FOLDER)
        return self._add(project, picked)

    def add_insta(self, project):
        import webview
        picked = self._window.create_file_dialog(
            webview.FileDialog.OPEN, allow_multiple=True, file_types=('Insta360 (*.insv)',))
        return self._add(project, picked)

    def _add(self, project, picked):
        extra = self._extra.setdefault(project, [])
        for p in map(Path, picked or []):
            extra += pipeline.scan(p) if p.is_dir() else [
                pipeline.Source('insta', str(p), p.name, 1, 'video')]
        return self.sources(project)

    def choose_root(self):
        import webview
        picked = self._window.create_file_dialog(
            webview.FileDialog.FOLDER, directory=self._settings['folder'])
        return self.save({'folder': str(Path(picked[0]))}) if picked else self.settings()

    def open_folder(self, project=''):
        path = self._project(project) if project else self._root()
        path.mkdir(parents=True, exist_ok=True)
        os.startfile(path)

    def show_splat(self, project):
        for row in self.projects():
            if row['name'] == project and row['splat']:
                subprocess.Popen(['explorer', '/select,', row['splat']])

    def open_spirula(self, project):
        exe, data = pipeline.find_spirula(), self._project(project) / pipeline.DATASET
        if exe and data.is_dir():
            subprocess.Popen([exe, str(data)], cwd=Path(exe).parent)

    # ----------------------------------------------------------------- work

    def cancel(self):
        self._cancel.set()

    def _start(self, task, job):
        if self._task:
            return
        self._task, self._note = task, None
        self._cancel.clear()
        if self._window:
            self._window.confirm_close = task != 'search'

        def body():
            try:
                job()
            except transfer.Cancelled:
                self._say('Stopped. Start again to continue where it was.', 'info')
            except (transfer.TransferError, pipeline.PipelineError) as e:
                self._say(str(e), 'error')
            except Exception as e:
                self._say(f'{type(e).__name__}: {e}', 'error')
            finally:
                if self._window:
                    self._window.confirm_close = False
                self._task = ''
        self._worker = threading.Thread(target=body, daemon=True)
        self._worker.start()

    def _say(self, text, kind):
        self._note = {'text': text, 'kind': kind}

    def search(self):
        def job():
            others = insta.find()
            try:
                cams = asyncio.run(transfer.find_cameras())
            except Exception as e:
                if not others:
                    raise transfer.TransferError('Bluetooth is off or not available on this PC.') from e
                cams = []
                self._say('Bluetooth is off or not available on this PC.', 'error')
            self._cams, self._rows = {**dict(cams), **{d.id: d for d in others}}, {}
            if not self._cams:
                raise transfer.TransferError(
                    'No camera found. Switch the cameras on and close the KOSMOS app on the phone.')
        self._start('search', job)

    def copy(self, project, cams):
        def job():
            self._copy(self._project(project), cams)
        self._start('copy', job)

    def _copy(self, project, cams, overall=lambda done, text: None):
        """One camera after the other. Raises when a camera is incomplete."""
        cams = [c for c in cams if c in self._cams]
        for c in cams:
            self._rows[c] = {'text': 'Waiting', 'value': 0, 'kind': 'wait'}
        failed = []
        wlan = transfer.Wlan() if any(
            not isinstance(self._cams[c], insta.Device) for c in cams) else None
        before = wlan.current() if wlan else None
        try:
            for i, c in enumerate(cams):
                def report(done, total, text, c=c, i=i):
                    part = done / total if total else 0
                    size = f'{done / 1e9:.1f} / {total / 1e9:.1f} GB   ' if total > 1e6 else ''
                    self._rows[c] = {'text': size + text, 'value': part, 'kind': 'busy'}
                    overall((i + part) / len(cams), f'{self._nick(c)}   {size}{text}')
                device, days = self._cams[c], self._settings['days'] or None
                try:
                    if isinstance(device, insta.Device):
                        r = insta.copy(device, project / 'Insta360', days, report, self._cancel.is_set)
                    else:
                        r = asyncio.run(transfer.transfer_camera(
                            wlan, self._nick(c), device, project.parent, project.name,
                            days, report, self._cancel.is_set))
                    self._rows[c] = {'text': '', 'copied': r.copied, 'present': r.skipped,
                                     'failed': r.failed[:3], 'value': 1,
                                     'kind': 'error' if r.failed else 'done'}
                    if r.failed:
                        failed.append(self._nick(c))
                except transfer.Cancelled:
                    self._rows[c] = {'text': 'Stopped', 'value': 0, 'kind': 'wait'}
                    raise
                except Exception as e:
                    self._rows[c] = {'text': str(e) or type(e).__name__, 'value': 0, 'kind': 'error'}
                    failed.append(self._nick(c))
        finally:
            if before:
                wlan.connect(before)
            if wlan:
                wlan.close()
        if failed:
            raise transfer.TransferError('Not everything was copied: ' + ', '.join(failed))

    def close_run(self):
        if self._task != 'process':
            self._run = self._note = None

    def process(self, project, off=(), cams=(), accept=False):
        """The one click: copy [cams], then the whole pipeline. [off]: paths
        of recordings that are switched off; new ones are used."""
        folder, s = self._project(project), self._settings
        stages = (['copy'] if cams else []) + [
            x for x in pipeline.STAGES if x != 'training' or s['train']]
        run = {'project': folder.name, 'stages': stages, 'stage': stages[0], 'value': 0,
               'text': '', 'report': None, 'status': 'running', 'cams': list(cams)}

        def report(stage, value, text):
            if stage != run['stage']:
                run.update(stage=stage, value=0, text='')
            if value is not None:
                run['value'] = max(value, run['value'])
            run['text'] = text

        def job():
            self._run = run
            job = None
            try:
                folder.mkdir(parents=True, exist_ok=True)
                if cams:
                    self._copy(folder, cams, lambda v, t: report('copy', v, t))
                picked = [pipeline.Source(**{k: v for k, v in x.items() if k != 'on'})
                          for x in self.sources(project) if x['path'] not in off]
                picked = [self._local(folder, x, report) for x in picked]
                job = pipeline.Pipeline(folder, picked, pipeline.Options(
                    quality=s['quality'], prompt=s['prompt'] or pipeline.MASK_PROMPT,
                    train=s['train'], **s['advanced']), report, self._cancel.is_set)
                run['report'] = job.run(accept)
                run['status'] = 'done'
                if not s['train']:
                    self.open_spirula(project)
            except pipeline.NeedsDecision:
                run.update(status='decide', report=job.state['report'])
            except BaseException:
                run['status'] = 'stopped'
                if job:
                    run['report'] = job.state['report'] or None
                raise
        self._start('process', job)

    def _local(self, folder, source, report):
        """An Insta360 file on a memory card is copied to the project first."""
        p = Path(source.path)
        removable = ctypes.windll.kernel32.GetDriveTypeW(p.anchor) == 2
        if source.kind != 'insta' or not removable:
            return source
        target = folder / 'Insta360' / p.name
        size = p.stat().st_size
        if not (target.exists() and target.stat().st_size == size):
            if size > shutil.disk_usage(folder).free - 500_000_000:
                raise transfer.TransferError('The disk is full')
            target.parent.mkdir(exist_ok=True)
            part, done = target.with_name(target.name + '.part'), 0
            with open(p, 'rb') as a, open(part, 'wb') as b:
                while chunk := a.read(8 << 20):
                    if self._cancel.is_set():
                        raise transfer.Cancelled()
                    b.write(chunk)
                    done += len(chunk)
                    report('frames', None, f'{p.name}   {done / 1e9:.1f} / {size / 1e9:.1f} GB')
            part.replace(target)
        source.path = str(target)
        return source

    def _finish(self):
        """Window closed: leave the camera Wi-Fi and end Spirula."""
        self._cancel.set()
        if self._worker:
            self._worker.join(12)


def main():
    import webview
    api = Api()
    api._window = webview.create_window(
        'KOSMOS 3D', str(asset('ui/index.html')), js_api=api, width=1280, height=860,
        min_size=(480, 640), background_color='#0A0C0B')
    german = api.settings()['language'] == 'de' or (
        not api.settings()['language'] and windows_is_german())
    webview.start(icon=str(asset('logo.ico')), localization={
        'global.quitConfirmation':
            'Es läuft noch etwas. Wirklich beenden? Später geht es an dieser Stelle weiter.' if german
            else 'Something is still running. Quit anyway? It continues from here next time.'})
    api._finish()


if __name__ == '__main__':
    if sys.argv[1:2] == ['--check']:  # --check <file>: radios work in the built exe
        wlan = transfer.Wlan()
        names = [name for name, _ in asyncio.run(transfer.find_cameras())]
        Path(sys.argv[2]).write_text(f'{wlan.description}\n{names}\n', encoding='utf-8')
        sys.exit()
    main()
