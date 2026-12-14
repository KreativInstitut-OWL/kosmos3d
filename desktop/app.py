"""KOSMOS 3D Transfer: copies GoPro files to this PC without cables."""
import asyncio
import ctypes
import json
import os
import queue
import sys
import threading
import tkinter as tk
from pathlib import Path
from tkinter import filedialog, ttk

import transfer

BG, CARD, INK, DIM, GREEN, RED = '#0A0C0B', '#171B19', '#F2F5F3', '#8F9A94', '#55FC27', '#FF6B5E'
SETTINGS = Path(os.environ.get('APPDATA', Path.home())) / 'KOSMOS3D' / 'transfer.json'
# Low 10 bits of a Windows language id are the language; 7 is German.
GERMAN = (ctypes.windll.kernel32.GetUserDefaultUILanguage() & 0x3FF == 7
          or ctypes.windll.kernel32.GetUserDefaultLangID() & 0x3FF == 7)
DE = {
    'Copy GoPro files to this PC, no cables': 'GoPro-Dateien ohne Kabel auf diesen PC kopieren',
    'Project': 'Projekt', 'Folder': 'Ordner', 'Choose…': 'Wählen…', 'Recorded': 'Aufgenommen',
    'Today': 'Heute', 'Since yesterday': 'Seit gestern', 'Last 7 days': 'Letzte 7 Tage',
    'Everything on the cards': 'Alles auf den Karten',
    'Find cameras': 'Kameras suchen', 'Copy to PC': 'Auf PC kopieren', 'Cancel': 'Abbrechen',
    'Open folder': 'Ordner öffnen', 'Searching…': 'Suche…', 'Ready': 'Bereit',
    'No camera found. Switch the cameras on and close the KOSMOS app on the phone. Still nothing: switch Bluetooth off and on in Windows.':
        'Keine Kamera gefunden. Kameras einschalten und die KOSMOS-App auf dem Handy schließen. Immer noch nichts: Bluetooth in Windows aus- und wieder einschalten.',
    'Switch the cameras on, close the KOSMOS app on the phone, then search.':
        'Kameras einschalten, KOSMOS-App auf dem Handy schließen, dann suchen.',
    'First time only: on each camera open Preferences > Wireless Connections > Connect Device.':
        'Nur beim ersten Mal: an jeder Kamera Einstellungen > Drahtlose Verbindungen > Gerät verbinden öffnen.',
    'Waiting': 'Wartet', 'Cancelled': 'Abgebrochen', 'Done': 'Fertig',
    'copied': 'kopiert', 'already here': 'schon vorhanden', 'failed': 'fehlgeschlagen',
    'Files stay on the cameras. Cameras are copied one after the other.':
        'Die Dateien bleiben auf den Kameras. Kopiert wird eine Kamera nach der anderen.',
    'Bluetooth is off or not available on this PC.':
        'Bluetooth ist an diesem PC aus oder nicht verfügbar.',
    transfer.PAIR_HELP:
        'Einmal mit diesem PC koppeln: an der Kamera Einstellungen > Drahtlose Verbindungen > '
        'Gerät verbinden öffnen, offen lassen und noch einmal versuchen. Vorher die App auf dem Handy schließen.',
    transfer.NO_ANSWER:
        'Die Kamera nimmt die Verbindung nicht an. Einschalten und die KOSMOS-App auf dem Handy schließen. '
        'Beim ersten Mal mit diesem PC: an der Kamera Einstellungen > Drahtlose Verbindungen > '
        'Gerät verbinden öffnen und offen lassen.',
    'The PC could not join the camera Wi-Fi. Move the camera closer to the PC.':
        'Der PC kommt nicht ins Kamera-WLAN. Kamera näher an den PC stellen.',
    'This PC has no Wi-Fi adapter': 'Dieser PC hat kein WLAN',
    'The disk is full': 'Die Festplatte ist voll',
}
PERIODS = [('Today', 1), ('Since yesterday', 2), ('Last 7 days', 7),
           ('Everything on the cards', None)]


def tr(text):
    return DE.get(text, text) if GERMAN else text


def asset(name):
    return Path(getattr(sys, '_MEIPASS', Path(__file__).parent)) / name


class Row:
    """One camera: checkbox, status, progress bar."""

    def __init__(self, parent, name, device):
        self.name, self.device = name, device
        self.use = tk.BooleanVar(value=True)
        card = tk.Frame(parent, bg=CARD, padx=14, pady=10)
        card.pack(fill='x', pady=4)
        top = tk.Frame(card, bg=CARD)
        top.pack(fill='x')
        self.check = tk.Checkbutton(
            top, text=name, variable=self.use, bg=CARD, fg=INK, selectcolor=BG,
            activebackground=CARD, activeforeground=INK, disabledforeground=INK,
            font=('Segoe UI Semibold', 11), bd=0, highlightthickness=0)
        self.check.pack(side='left')
        self.status = tk.Label(card, text=tr('Ready'), bg=CARD, fg=DIM, anchor='w',
                               justify='left', wraplength=560, font=('Segoe UI', 10))
        self.status.pack(fill='x', padx=(24, 0), pady=(2, 4))
        self.bar = ttk.Progressbar(card, style='K.Horizontal.TProgressbar', maximum=1000)
        self.bar.pack(fill='x', padx=(24, 0))

    def show(self, text, color=DIM, value=None):
        self.status.config(text=text, fg=color)
        if value is not None:
            self.bar['value'] = value * 1000


class App(tk.Tk):
    def __init__(self):
        super().__init__()
        self.title('KOSMOS 3D Transfer')
        self.configure(bg=BG)
        self.geometry('680x720')
        self.minsize(600, 560)
        self.events = queue.Queue()
        self.cancel = threading.Event()
        self.worker = None
        self.rows = []
        saved = {}
        try:
            saved = json.loads(SETTINGS.read_text(encoding='utf-8'))
        except (OSError, ValueError):
            pass
        self.project = tk.StringVar(value=saved.get('project', 'Scan'))
        self.folder = tk.StringVar(value=saved.get('folder', str(Path.home() / 'Videos' / 'KOSMOS3D')))
        self.period = tk.StringVar(value=tr(PERIODS[0][0]))
        self.build()
        self.protocol('WM_DELETE_WINDOW', self.close)
        self.after(100, self.poll)

    def build(self):
        style = ttk.Style(self)
        style.theme_use('clam')
        style.configure('K.Horizontal.TProgressbar', troughcolor=BG, background=GREEN,
                        bordercolor=BG, lightcolor=GREEN, darkcolor=GREEN, thickness=6)
        style.configure('Vertical.TScrollbar', background='#39423D', troughcolor=BG, bordercolor=BG,
                        arrowcolor=DIM, lightcolor=CARD, darkcolor=CARD)
        style.configure('TCombobox', fieldbackground=CARD, background=CARD, foreground=INK,
                        arrowcolor=INK, bordercolor='#39423D', padding=5)
        style.map('TCombobox', fieldbackground=[('readonly', CARD)], foreground=[('readonly', INK)],
                  selectbackground=[('readonly', CARD)], selectforeground=[('readonly', INK)])
        self.option_add('*TCombobox*Listbox.background', CARD)
        self.option_add('*TCombobox*Listbox.foreground', INK)
        body = tk.Frame(self, bg=BG, padx=24, pady=18)
        body.pack(fill='both', expand=True)

        head = tk.Frame(body, bg=BG)
        head.pack(fill='x', pady=(0, 14))
        try:
            self.logo = tk.PhotoImage(file=asset('logo.png'))
            self.iconphoto(True, self.logo)
            self.small = self.logo.subsample(max(1, self.logo.width() // 56))
            tk.Label(head, image=self.small, bg=BG).pack(side='left', padx=(0, 14))
        except tk.TclError:
            pass
        words = tk.Frame(head, bg=BG)
        words.pack(side='left')
        tk.Label(words, text='KOSMOS 3D Transfer', bg=BG, fg=INK, anchor='w',
                 font=('Segoe UI Semibold', 18)).pack(fill='x')
        tk.Label(words, text=tr('Copy GoPro files to this PC, no cables'), bg=BG, fg=DIM,
                 anchor='w', font=('Segoe UI', 10)).pack(fill='x')

        form = tk.Frame(body, bg=BG)
        form.pack(fill='x')
        form.columnconfigure(1, weight=1)
        self.inputs = []
        for i, (label, var) in enumerate([('Project', self.project), ('Folder', self.folder)]):
            self.label(form, label).grid(row=i, column=0, sticky='w', pady=4)
            e = tk.Entry(form, textvariable=var, bg=CARD, fg=INK, insertbackground=INK, bd=0,
                         disabledbackground=CARD, disabledforeground=DIM,
                         font=('Segoe UI', 11), highlightthickness=1,
                         highlightbackground='#39423D', highlightcolor=GREEN)
            e.grid(row=i, column=1, sticky='ew', ipady=6, pady=4)
            self.inputs.append(e)
        pick = self.button(form, 'Choose…', self.choose)
        pick.grid(row=1, column=2, padx=(8, 0))
        self.inputs.append(pick)
        self.label(form, 'Recorded').grid(row=2, column=0, sticky='w', pady=4)
        self.combo = ttk.Combobox(form, textvariable=self.period, state='readonly',
                                  values=[tr(p) for p, _ in PERIODS], font=('Segoe UI', 11))
        self.combo.grid(row=2, column=1, sticky='ew', pady=4)

        bar = tk.Frame(body, bg=BG)
        bar.pack(fill='x', pady=14)
        self.find = self.button(bar, 'Find cameras', self.search)
        self.find.pack(side='left')
        self.go = self.button(bar, 'Copy to PC', self.start, primary=True)
        self.go.pack(side='left', padx=8)
        self.stop = self.button(bar, 'Cancel', self.cancel.set)
        self.stop.pack(side='left')
        self.button(bar, 'Open folder', self.open_folder).pack(side='right')

        self.note = tk.Label(body, bg=BG, fg=DIM, anchor='w', justify='left', wraplength=620,
                             font=('Segoe UI', 10))
        self.note.pack(side='bottom', fill='x', pady=(10, 0))
        area = tk.Canvas(body, bg=BG, highlightthickness=0)
        scroll = ttk.Scrollbar(body, command=area.yview)
        self.list = tk.Frame(area, bg=BG)
        window = area.create_window(0, 0, window=self.list, anchor='nw')
        self.list.bind('<Configure>', lambda _: area.config(scrollregion=area.bbox('all')))
        area.bind('<Configure>', lambda e: area.itemconfig(window, width=e.width))
        area.config(yscrollcommand=scroll.set)
        scroll.pack(side='right', fill='y')
        area.pack(side='left', fill='both', expand=True)
        self.say(tr('Switch the cameras on, close the KOSMOS app on the phone, then search.') + '\n'
                 + tr('First time only: on each camera open Preferences > Wireless Connections > Connect Device.'))
        self.busy(False)

    def label(self, parent, text):
        return tk.Label(parent, text=tr(text), bg=BG, fg=DIM, font=('Segoe UI', 10), width=14, anchor='w')

    def button(self, parent, text, command, primary=False):
        return tk.Button(parent, text=tr(text), command=command, bd=0, padx=16, pady=8, cursor='hand2',
                         bg=GREEN if primary else '#242A27', fg=BG if primary else INK,
                         activebackground='#8BFF6B' if primary else '#39423D',
                         activeforeground=BG if primary else INK, disabledforeground='#5B655F',
                         font=('Segoe UI Semibold', 10))

    def say(self, text, color=DIM):
        self.note.config(text=text, fg=color)

    def busy(self, on):
        for w in (self.find, *self.inputs):
            w.config(state='disabled' if on else 'normal')
        self.combo.config(state='disabled' if on else 'readonly')
        can_go = not on and bool(self.rows)
        self.go.config(state='normal' if can_go else 'disabled', bg=GREEN if can_go else '#242A27')
        self.stop.config(state='normal' if on and self.rows else 'disabled')
        for r in self.rows:
            r.check.config(state='disabled' if on else 'normal')

    def choose(self):
        path = filedialog.askdirectory(initialdir=self.folder.get())
        if path:
            self.folder.set(str(Path(path)))

    def open_folder(self):
        path = Path(self.folder.get())
        path.mkdir(parents=True, exist_ok=True)
        os.startfile(path)

    # Worker threads only put callables into the queue; tkinter runs them.
    def poll(self):
        try:
            while True:
                self.events.get_nowait()()
        except queue.Empty:
            pass
        self.after(100, self.poll)

    def run(self, job):
        self.cancel.clear()
        self.busy(True)

        def body():
            try:
                asyncio.run(job())
            except Exception as e:
                text = tr(str(e)) or type(e).__name__
                self.events.put(lambda: self.say(text, RED))
            self.events.put(lambda: self.busy(False))
        self.worker = threading.Thread(target=body, daemon=True)
        self.worker.start()

    def search(self):
        self.say(tr('Searching…'))

        async def job():
            try:
                cams = await transfer.find_cameras()
            except Exception as e:
                raise transfer.TransferError('Bluetooth is off or not available on this PC.') from e
            self.events.put(lambda: self.found(cams))
        self.run(job)

    def found(self, cams):
        for w in self.list.winfo_children():
            w.destroy()
        self.rows = [Row(self.list, name, device) for name, device in cams]
        self.say(tr('Files stay on the cameras. Cameras are copied one after the other.') if cams else
                 tr('No camera found. Switch the cameras on and close the KOSMOS app on the phone. Still nothing: switch Bluetooth off and on in Windows.'),
                 DIM if cams else RED)

    def start(self):
        chosen = [r for r in self.rows if r.use.get()]
        if not chosen:
            return
        root, project = self.folder.get().strip(), self.project.get().strip()
        days = next(d for p, d in PERIODS if tr(p) == self.period.get())
        try:
            SETTINGS.parent.mkdir(parents=True, exist_ok=True)
            SETTINGS.write_text(json.dumps({'project': project, 'folder': root}), encoding='utf-8')
        except OSError:
            pass
        for r in chosen:
            r.show(tr('Waiting'), value=0)
        self.say(tr('Files stay on the cameras. Cameras are copied one after the other.'))

        async def job():
            wlan = transfer.Wlan()
            before = wlan.current()
            try:
                for r in chosen:
                    if self.cancel.is_set():
                        self.post(r, tr('Cancelled'))
                        continue
                    await self.one(wlan, r, root, project, days)
            finally:
                if before:
                    wlan.connect(before)
                wlan.close()
        self.run(job)

    def post(self, row, text, color=DIM, value=None):
        self.events.put(lambda: row.show(text, color, value))

    async def one(self, wlan, r, root, project, days):
        def report(done, total, text):
            size = f'{done / 1e9:.1f} / {total / 1e9:.1f} GB   ' if total else ''
            self.post(r, size + text, value=done / total if total else 0)
        try:
            result = await transfer.transfer_camera(
                wlan, r.name, r.device, root, project, days, report, self.cancel.is_set)
            text = f"{tr('Done')}: {result.copied} {tr('copied')}, {result.skipped} {tr('already here')}"
            if result.failed:
                text += f", {len(result.failed)} {tr('failed')}\n" + '\n'.join(result.failed[:3])
            self.post(r, text, RED if result.failed else GREEN, 1)
        except transfer.Cancelled:
            self.post(r, tr('Cancelled'))
        except Exception as e:
            self.post(r, tr(str(e)) or type(e).__name__, RED)

    def close(self):
        self.cancel.set()
        if self.worker and self.worker.is_alive():
            # Let the worker leave the camera Wi-Fi and remove its profile.
            self.worker.join(8)
        self.destroy()


if __name__ == '__main__':
    if sys.argv[1:2] == ['--check']:  # --check <file>: radios work in the built exe
        wlan = transfer.Wlan()
        names = [name for name, _ in asyncio.run(transfer.find_cameras())]
        Path(sys.argv[2]).write_text(f'{wlan.description}\n{names}\n', encoding='utf-8')
        sys.exit()
    try:
        ctypes.windll.shcore.SetProcessDpiAwareness(1)
    except (AttributeError, OSError):
        pass
    App().mainloop()
