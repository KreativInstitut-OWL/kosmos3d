import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import insta
from transfer import Cancelled, TransferError

NAME = 'VID_20261204_190507_00_004.insv'
# Stands in for insta_copy.exe; downloads of "bad" files fail.
FAKE = f'''
import sys
print("sdk noise")
if sys.argv[1] == "list":
    print("@camera\\tSER1\\tInsta360 X6"); sys.exit()
for f in ("{NAME}", "LRV_20261204_190507_01_004.lrv", "VID_20261204_200000_00_005.insv"):
    print("@file\\t/DCIM/Camera01/" + f)
print("@end", flush=True)
for line in sys.stdin:
    src, dst = line.rstrip("\\n").split("\\t")
    if "_005" in src:
        print("@fail", flush=True); continue
    open(dst, "wb").write(b"x" * 10)
    print("@progress\\t5\\t10\\n@progress\\t10\\t10\\n@ok", flush=True)
'''


class InstaTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.card = self.root / 'card'
        camera = self.card / 'DCIM' / 'Camera01'
        camera.mkdir(parents=True)
        (camera / NAME).write_bytes(b'x' * 50)
        (camera / NAME.replace('VID', 'LRV')).write_bytes(b'x')
        self.out = self.root / 'Süd' / 'Insta360'

    def copy(self, device, cancelled=lambda: False):
        return insta.copy(device, self.out, None, lambda *a: None, cancelled)

    def test_card_is_found_and_copied_once(self):
        (self.root / 'stick').mkdir()
        device, = insta.find_drives([str(self.card), str(self.root / 'stick')])
        r = self.copy(device)
        self.assertEqual((r.copied, r.skipped, r.failed), (1, 0, []))
        self.assertEqual([f.name for f in self.out.iterdir()], [NAME])
        self.assertEqual(self.copy(device).skipped, 1)
        self.assertTrue((self.card / 'DCIM/Camera01' / NAME).exists())

    def test_stopped_copy_leaves_no_complete_looking_file(self):
        device, = insta.find_drives([str(self.card)])
        with self.assertRaises(Cancelled):
            self.copy(device, lambda: True)
        self.assertFalse((self.out / NAME).exists())

    def sdk(self, script=FAKE):
        fake = self.root / 'fake.py'
        fake.write_text(script, encoding='utf-8')
        real = insta._run
        for name, value in (('helper', lambda: str(fake)),
                            ('_run', lambda *a, cwd=None: real(sys.executable, *a, cwd=cwd))):
            p = mock.patch.object(insta, name, value)
            p.start()
            self.addCleanup(p.stop)

    def test_sdk_copy_reports_failures(self):
        self.sdk()
        device, = insta.find_sdk()
        self.assertEqual((device.serial, device.name), ('SER1', 'Insta360 X6'))
        r = self.copy(device)
        self.assertEqual((r.copied, len(r.failed)), (1, 1))
        self.assertEqual((self.out / NAME).stat().st_size, 10)

    def test_sdk_that_dies_is_an_error(self):
        self.sdk('raise SystemExit(1)')
        with self.assertRaises(TransferError):
            self.copy(insta.Device('i', 'X6', serial='SER1'))


if __name__ == '__main__':
    unittest.main()
