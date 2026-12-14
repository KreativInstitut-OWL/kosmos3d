import re
import tempfile
import threading
import unittest
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from xml.dom import minidom

import transfer as t

CLIP = bytes(range(256)) * 12000  # 3 MB
CRE = 1797000000


class FakeGoPro(BaseHTTPRequestHandler):
    drops = 0
    ssid = 'GP1'

    def log_message(self, *_):
        pass

    def do_GET(self):
        if self.path == '/gopro/media/list':
            body = t.json.dumps({'media': [{'d': '100GOPRO', 'fs': [
                {'n': 'GX010001.MP4', 'cre': str(CRE), 's': str(len(CLIP))}]}]}).encode()
        elif self.path == '/gopro/camera/info':
            body = t.json.dumps({'ap_ssid': FakeGoPro.ssid}).encode()
        elif self.path.startswith('/videos/DCIM/100GOPRO/GX010001.MP4'):
            m = re.match(r'bytes=(\d+)-', self.headers.get('Range', ''))
            start = int(m[1]) if m else 0
            data = CLIP[start:]
            self.send_response(206 if m else 200)
            self.send_header('Content-Length', str(len(data)))
            self.end_headers()
            if FakeGoPro.drops:  # connection breaks in the middle
                FakeGoPro.drops -= 1
                self.wfile.write(data[:1_200_000])
                self.close_connection = True
                return
            self.wfile.write(data)
            return
        else:
            body = b'{}'
        self.send_response(200)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class TransferTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.server = ThreadingHTTPServer(('127.0.0.1', 0), FakeGoPro)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.api = t.CameraHttp('127.0.0.1', self.server.server_port)
        FakeGoPro.drops = 0
        t.time.sleep, self.sleep = (lambda s: None), t.time.sleep

    def tearDown(self):
        t.time.sleep = self.sleep
        self.server.shutdown()
        self.server.server_close()
        self.tmp.cleanup()

    def run_copy(self, cancelled=lambda: False):
        todo, present = t.plan(self.api.media(), self.tmp.name, 'Campus Süd', 'GoPro 5432')
        return t.copy_files(self.api, todo, lambda *a: None, cancelled), present

    def test_download_resumes_after_drop_and_is_not_repeated(self):
        FakeGoPro.drops = 2
        result, _ = self.run_copy()
        self.assertEqual((result.copied, result.failed), (1, []))
        files = [p for p in Path(self.tmp.name).rglob('*') if p.is_file()]
        self.assertEqual(len(files), 1)
        self.assertEqual(files[0].read_bytes(), CLIP)
        self.assertRegex(files[0].name, r'^Campus-S-d_GoPro-5432_2026-12-\d\d_GX010001\.MP4$')
        result, present = self.run_copy()
        self.assertEqual((result.copied, present), (0, 1))

    def test_permanent_failure_is_reported(self):
        missing = t.MediaFile('100GOPRO', 'GX010002.MP4', 5, datetime(2026, 12, 14))
        todo, _ = t.plan([missing], self.tmp.name, 'P', 'GoPro 1')
        result = t.copy_files(self.api, todo, lambda *a: None, lambda: False)
        self.assertEqual((result.copied, len(result.failed)), (0, 1))
        self.assertFalse(list(Path(self.tmp.name).rglob('*.MP4')))

    def test_cancel_keeps_partial_only(self):
        with self.assertRaises(t.Cancelled):
            self.run_copy(lambda: True)
        self.assertFalse(list(Path(self.tmp.name).rglob('*.MP4')))

    def test_same_name_different_file_is_not_overwritten(self):
        f = self.api.media()[0]
        path = t.target_path(self.tmp.name, 'P', 'GoPro 1', f)
        path.parent.mkdir(parents=True)
        path.write_bytes(b'other')
        todo, present = t.plan([f], self.tmp.name, 'P', 'GoPro 1')
        self.assertEqual(present, 0)
        self.assertTrue(todo[0][1].name.endswith('GX010001_2.MP4'))

    def test_wrong_camera_is_detected(self):
        self.assertTrue(t.reached_camera('GP1', self.api))
        self.assertFalse(t.reached_camera('GP2', self.api))

    def test_groups_raw_and_bad_names(self):
        files = t.parse_media({'media': [{'d': '100GOPRO', 'fs': [
            {'n': 'G0010005.JPG', 'g': '1', 'b': '5', 'l': '8', 'm': ['6'],
             's': '3', 'cre': '1', 't': 'b'},
            {'n': 'GOPR0009.JPG', 's': '10', 'cre': '2', 'raw': '1'}]}]})
        self.assertEqual([f.name for f in files], [
            'G0010005.JPG', 'G0010007.JPG', 'G0010008.JPG', 'GOPR0009.GPR', 'GOPR0009.JPG'])
        with self.assertRaises(t.TransferError):
            t.parse_media({'media': [{'d': '..', 'fs': [{'n': 'x.MP4'}]}]})

    def test_day_filter(self):
        f = [t.MediaFile('d', n, 1, datetime(2026, 12, day, 23)) for n, day in
             (('a', 12), ('b', 13), ('c', 14))]
        now = datetime(2026, 12, 14, 9)
        self.assertEqual([x.name for x in t.newer_than(f, 1, now)], ['c'])
        self.assertEqual([x.name for x in t.newer_than(f, 2, now)], ['b', 'c'])
        self.assertEqual(len(t.newer_than(f, None, now)), 3)

    def test_wifi_profile_escapes(self):
        doc = minidom.parseString(t.wifi_profile('GP & <1>', 'a<b&c'))
        self.assertEqual(doc.getElementsByTagName('keyMaterial')[0].firstChild.data, 'a<b&c')


if __name__ == '__main__':
    unittest.main()
