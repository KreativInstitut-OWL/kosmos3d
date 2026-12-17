import json
import tempfile
import time
import unittest
from pathlib import Path

import app
import pipeline


class ApiTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.api = app.Api(Path(self.tmp.name) / 'settings.json')
        self.api.save({'folder': self.tmp.name + '/projects', 'train': False})

    def tearDown(self):
        self.tmp.cleanup()

    def wait(self):
        for _ in range(100):
            if not self.api.state()['task']:
                return self.api.state()
            time.sleep(.05)
        self.fail('still running')

    def test_settings_survive_and_unknown_keys_are_ignored(self):
        self.api.save({'quality': 'quick', 'evil': 1})
        again = app.Api(Path(self.tmp.name) / 'settings.json').settings()
        self.assertEqual(again['quality'], 'quick')
        self.assertNotIn('evil', again)

    def test_project_names_stay_inside_the_folder(self):
        self.assertEqual(self.api.create_project('../../Campus Süd'), 'Campus-S-d')
        self.assertEqual([p['name'] for p in self.api.projects()], ['Campus-S-d'])
        with self.assertRaises(pipeline.PipelineError):
            self.api.create_project(' .. ')

    def test_copies_of_the_same_photos_are_not_preselected(self):
        self.api.create_project('P')
        for folder in ('Top', 'Top_edited'):
            d = Path(self.tmp.name) / 'projects/P' / folder
            d.mkdir()
            (d / 'GPAA0001.JPG').write_bytes(b'x')
        self.assertEqual([s['on'] for s in self.api.sources('P')], [True, False])

    def test_failed_run_is_shown_and_can_be_closed(self):
        self.api.create_project('Empty')
        self.api.process('Empty')
        state = self.wait()
        self.assertEqual((state['run']['status'], state['note']['kind']), ('stopped', 'error'))
        self.api.close_run()
        self.assertIsNone(self.api.state()['run'])

    def test_state_is_json(self):
        json.dumps([self.api.state(), self.api.settings(), self.api.projects()])


if __name__ == '__main__':
    unittest.main()
