import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import ios_phone


PHONE = {'hardwareProperties': {'reality': 'physical', 'deviceType': 'iPhone', 'udid': 'phone'}}


class Phone(unittest.TestCase):
    def test_only_one_real_phone(self):
        sim = {'properties': {'hardware': {'reality': 'simulated', 'deviceType': 'iPhone'}}}
        self.assertEqual(ios_phone.phone([sim, PHONE]), 'phone')
        for devices in [[], [sim], [PHONE, PHONE], [dict(PHONE, deviceProperties={'developerModeStatus': 'disabled'})]]:
            with self.assertRaises(SystemExit):
                ios_phone.phone(devices)

    def test_both_builds_and_cleanup_even_on_stale_results(self):
        for stale in (False, True):
            removed = []
            results = {'ready': 'from a task', 'panic': 'panic: device checks passed at src/activity.kova:61:5\n'}

            def run(cmd, **kwargs):
                if cmd[0] == 'xcodebuild':
                    self.assertIn('DEVELOPMENT_TEAM=ABCDE12345', cmd)
                elif cmd[2] == 'list':
                    cmd[-1].write_text(json.dumps({'result': {'devices': [PHONE]}}))
                elif cmd[3] == 'process':
                    self.assertNotIn('--console', cmd)
                    token = json.loads(cmd[-2])['PROBE_RUN']
                    results['state'] = 'Resumed ' + ('old' if stale else token)
                elif cmd[3] == 'copy':
                    cmd[-1].write_text(results[cmd[-1].name])
                elif cmd[3] == 'uninstall':
                    removed.append(cmd[-1].split('.')[-1])
                return subprocess.CompletedProcess(cmd, 0)

            def project(kova, work, mode):
                work.mkdir()
                return 'Debug' if mode == 'dev' else 'Release'

            with (tempfile.TemporaryDirectory() as tmp, patch('subprocess.run', run), patch('builtins.input'),
                  patch('builtins.print')):
                args = ('kova', Path(tmp), 'ABCDE12345', project)
                if stale:
                    with self.assertRaisesRegex(SystemExit, 'incomplete checks'):
                        ios_phone.run(*args)
                else:
                    ios_phone.run(*args)
                self.assertEqual(removed, ['dev'] if stale else ['dev', 'release'])
