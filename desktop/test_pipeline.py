import struct
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import numpy as np

import pipeline
import sfm_check
from pipeline import NeedsDecision, Options, Pipeline, PipelineError, Source

INSTA = 'VID_20261204_190507_00_004.insv'


class Fake(Pipeline):
    """Writes the files Spirula would write."""
    stop_masks_after = None

    def __init__(self, *a, **k):
        super().__init__(*a, spirula='spirula', sam='sam', **k)
        self.calls = []

    def call(self, log, args, line=lambda t: None):
        args = [str(a) for a in args]
        self.calls.append(args)
        what = ' '.join(args[:2])
        if '--info' in args:
            return ['fps       30.000']
        if what == 'sam extract':
            out = Path(args[4])
            for d in ('cam0', 'cam1') if '--sync' in args else ('',):
                (out / d).mkdir(parents=True, exist_ok=True)
                for i in range(10):
                    (out / d / f'{i * 15:05d}.jpg').write_bytes(b'x')
        elif what == 'sam track':
            out = Path(args[args.index('--out') + 1])
            for i, p in enumerate(pipeline.pictures(args[args.index('--frames') + 1])):
                if i == self.stop_masks_after:
                    raise pipeline.Cancelled()
                (out / f'frame_{i:05d}.png').write_bytes(p.name.encode())
                line(f'frame {i}: {p.name} -- kept 90.0%')
        elif what == 'sam mask':
            out = Path(args[args.index('--out') + 1])
            for p in pipeline.pictures(args[2]):
                if not (out / f'{p.stem}.png').exists():
                    (out / f'{p.stem}.png').write_bytes(b'')
        elif what == 'sfm auto':
            (self.data / 'sparse/0').mkdir(parents=True)
            (self.data / 'sparse/0/images.bin').write_bytes(b'')
        elif args[0] == 'train':
            (self.data / 'outputs/run').mkdir(parents=True, exist_ok=True)
            (self.data / 'outputs/run/splat.ply').write_bytes(b'')
        return []

    def evaluate(self, model):
        return {'folders': {}, 'problems': self.problems, 'warnings': [], 'jumps': 0}, [], {}
    problems = []


class PipelineTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        (self.dir / INSTA).write_bytes(b'')
        (self.dir / 'Top').mkdir()
        for i in range(5):
            (self.dir / 'Top' / f'GPAA000{i}.JPG').write_bytes(b'x')
        patch = mock.patch.object(pipeline, 'gpu_busy', lambda: False)
        patch.start()
        self.addCleanup(patch.stop)
        self.addCleanup(self.tmp.cleanup)

    def make(self, **options):
        return Fake(self.dir, pipeline.scan(self.dir), Options(**options))

    def test_scan(self):
        self.assertEqual([(s.kind, s.count) for s in pipeline.scan(self.dir)],
                         [('insta', 1), ('gopro', 5)])

    def test_whole_run_and_nothing_twice(self):
        p = self.make()
        self.assertTrue(p.run()['splat'].endswith('splat.ply'))
        self.assertEqual(len(list((p.data / 'masks/gopro01').glob('*.png'))), 5)
        auto = next(c for c in p.calls if c[0] == 'sfm')
        self.assertEqual([auto[i + 1] for i, a in enumerate(auto) if a == '--sequence'],
                         ['cam0,cam1', 'gopro01'])
        again = self.make()
        again.run()
        self.assertEqual(again.calls, [])
        other = self.make(quality='quick')  # only the training changes
        other.run()
        self.assertEqual([c[0] for c in other.calls], ['train'])

    def test_stopped_masks_continue_with_the_right_names(self):
        p = self.make()
        p.stop_masks_after = 4
        with self.assertRaises(pipeline.Cancelled):
            p.run()
        have = len(list((p.data / 'masks/cam0').glob('*.png')))
        self.assertEqual(have, 3)  # the last one may be half written
        p = self.make()
        p.run()
        for cam in ('cam0', 'cam1', 'gopro01'):
            for m in (p.data / 'masks' / cam).glob('*.png'):
                self.assertEqual(Path(m.read_text()).stem, m.stem)

    def test_wrong_result_asks_first(self):
        p = self.make()
        p.problems = ['The walking path jumps in 6 places']
        with self.assertRaises(NeedsDecision):
            p.run()
        self.assertFalse(any(c[0] == 'train' for c in p.calls))
        p = self.make()
        p.run(accept=True)
        self.assertEqual([c[0] for c in p.calls], ['train'])

    def test_waits_for_the_graphics_card(self):
        said = []
        p = self.make()
        p.report = lambda s, f, t: said.append(t)
        with mock.patch.object(pipeline, 'gpu_busy', side_effect=[True, False]), \
                mock.patch.object(pipeline.time, 'sleep'):
            p.wait_for_gpu('masks')
        self.assertEqual(len(said), 1)

    def test_other_mask_terms_make_new_masks(self):
        self.make().run()
        p = self.make(prompt='dog')
        p.run()
        self.assertEqual(sum(c[:2] == ['sam', 'track'] for c in p.calls), 3)
        p = self.make(people=False)
        p.run()
        self.assertFalse(any(c[:2] == ['sam', 'track'] for c in p.calls))

    def test_parameters_reach_spirula_and_rerun_only_what_they_change(self):
        self.make().run()
        p = self.make(sfm='extreme', sh=1, resolution=1600, steps=5000)
        p.run()
        self.assertEqual([c[0] for c in p.calls], ['sfm', 'train'])
        self.assertIn('extreme', p.calls[0])
        train = ' '.join(p.calls[1])
        for part in ('--sh-degree 1', '--max-resolution 1600', '--num-iterations 5000'):
            self.assertIn(part, train)

    def test_advanced_values_are_limited(self):
        a = pipeline.advanced({'fps': '99', 'sh': 9, 'sfm': 'x; del', 'steps': 'abc', 'evil': 1})
        self.assertEqual((a['fps'], a['sh'], a['sfm'], a['steps']), (10, 3, 'high', 0))
        self.assertNotIn('evil', a)

    def test_needs_sources(self):
        with self.assertRaises(PipelineError):
            Fake(self.dir, []).run()


class CheckTest(unittest.TestCase):
    def test_finds_clock_offset_and_wrong_pictures(self):
        t = np.arange(0, 200, .5)
        path = np.stack([t * .8, 5 * np.sin(t / 9), t * 0], 1)
        pos, times = {}, {}
        for i in range(60):
            at, n = 20 + 2.5 * i, f'gopro01/{i}.JPG'
            times[n] = at + 58.4
            pos[n] = sfm_check.along(np.array([at]), t, path)[0] + [0, 0, .4]
            if i % 6 == 0:
                pos[n] = pos[n] + [0, 7, 0]
        r = sfm_check.compare(pos, times, 'gopro01', t, path)
        self.assertAlmostEqual(r['offset'], -58.4, delta=.3)
        self.assertEqual((int(r['good'].sum()), r['sure']), (50, True))

    def test_jumps(self):
        t = np.arange(0, 5, .5)
        x = np.stack([t, t * 0, t * 0], 1)
        self.assertEqual(sfm_check.jumps(t, x), [])
        x[5:] += 8
        self.assertEqual(len(sfm_check.jumps(t, x)), 1)

    def test_filter_drops_only_impossible_pairs(self):
        with tempfile.TemporaryDirectory() as d:
            names = [b'cam0/1', b'cam0/2', b'gopro01/a']
            b = b'HEADER00' + struct.pack('<I', 3)
            b += b''.join(struct.pack('<I', len(n)) + n + bytes(4) for n in names)
            b += struct.pack('<I', 3) + b''.join(
                struct.pack('<4I', i, j, 2, 1) + bytes(8) for i, j in ((0, 1), (0, 2), (1, 2))) + b'TAIL'
            a, c = Path(d) / 'a', Path(d) / 'c'
            a.write_bytes(b)
            where = {'cam0/1.jpg': np.zeros(3), 'cam0/2.jpg': np.array([8., 0, 0]),
                     'gopro01/a.JPG': np.array([12., 0, 0])}
            self.assertEqual(sfm_check.filter_matches(a, c, where), 1)
            self.assertEqual(len(c.read_bytes()), len(b) - 24)
            self.assertTrue(c.read_bytes().endswith(b'TAIL'))


if __name__ == '__main__':
    unittest.main()
