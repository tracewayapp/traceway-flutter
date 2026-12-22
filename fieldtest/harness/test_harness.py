"""Exercise the Linux and Android launch settings and process boundaries offline."""
import json
import os
import shlex
import signal
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import android
import common
import fmh


class BuildTests(unittest.TestCase):
    def test_build_preserves_unstaged_edits_in_the_repository(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            (root / 'example').mkdir()
            (root / 'fieldtest/app_sdk').mkdir(parents=True)
            config = root / 'analysis_options.yaml'
            example = root / 'example/analysis_options.yaml'
            for path in (config, example):
                path.write_text('# staged\n')
            script = root / 'build.py'
            script.write_text("from pathlib import Path\n"
                              "Path('../../example/analysis_options.yaml').write_text('# during build\\n')\n")
            # A caller such as a Git hook may have exported its own index or work tree.
            env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
            with patch.dict(os.environ, env, clear=True), patch.multiple(
                fmh, REPO=work, FIELDTEST=str(root / 'fieldtest'), HEAVY=sys.executable, FLUTTER=str(script)
            ):
                subprocess.run(['git', 'init', '-q'], cwd=root, check=True)
                subprocess.run(['git', 'add', '--', config, example], cwd=root, check=True)
                config.write_text('# before build\n')
                fmh.build(Mock(which='sdk'))
            self.assertEqual(config.read_text(), '# before build\n')
            self.assertEqual(example.read_text(), '# during build\n')


class LaunchTests(unittest.TestCase):
    def launch(self, capture, scenario='S5'):
        journey = common.load_journey(Path(fmh.FIELDTEST) / 'shared' / 'journey.json')
        _, spec = common.find_scenario(journey, scenario)
        run = Mock(id='local', variant=spec.get('variant', 'stream-img'), evidence=False,
                   restart_at=None, scenario=spec)
        run.args = Mock(capture=capture, display=':1', scenario=scenario, fps=None,
                        target='test', gateway='http://127.0.0.1:18190', results='/tmp/tests')
        run.relaunches.return_value = False
        env = fmh.Run.env(run)
        extras = shlex.split(' '.join(android.Run.extras(run)))
        return env, dict(zip(extras[1::3], extras[2::3]))

    def launch_tokens(self, capture):
        env, extras = self.launch(capture)
        return env['FM_TOKEN'], extras['fmToken']

    @patch.dict(os.environ, {'FM_REMOTE': '0'})
    def test_rule_journey_enables_remote_settings_in_both_apps(self):
        env, extras = self.launch(False, 'S7i')
        self.assertEqual((env.get('FM_REMOTE'), extras.get('fmRemote')), ('1', '1'))
        env, extras = self.launch(False, 'S5')
        self.assertEqual((env.get('FM_REMOTE', '0'), extras.get('fmRemote', '0')), ('0', '0'))

    def test_rule_journey_needs_live_settings_and_an_accepted_recording(self):
        journey = common.load_journey(Path(fmh.FIELDTEST) / 'shared' / 'journey.json')
        with self.assertRaisesRegex(SystemExit, 'live Traceway'):
            common.find_scenario(journey, 'S7i', capture=True)
        _, spec = common.find_scenario(journey, 'S7i')
        poll = {'path': '/api/otel/v1/opamp', 'status': 200}
        recording = {'path': '/api/recordings', 'status': 200}
        self.assertIn('OpAMP', common.remote_problem(spec, [dict(poll, status=404), recording]))
        self.assertIn('replay', common.remote_problem(spec, [poll, dict(recording, status=503)]))
        self.assertIsNone(common.remote_problem(spec, [poll, recording]))
        _, normal = common.find_scenario(journey, 'S5', capture=True)
        self.assertIsNone(common.remote_problem(normal, []))

    @patch.dict(os.environ, {'FM_TOKEN': 'local test project'})
    def test_live_launches_use_the_configured_project(self):
        self.assertEqual(self.launch_tokens(capture=False), ('local test project',) * 2)

    @patch.dict(os.environ, {'FM_TOKEN': 'local test project'})
    def test_capture_files_keep_using_the_dummy_token(self):
        self.assertEqual(self.launch_tokens(capture=True), ('flutter-dev-token',) * 2)

    def test_device_and_desktop_results_omit_authorization_without_changing_the_source(self):
        headers = {'Authorization': 'Bearer private-test-token', 'content-type': 'application/json'}
        source = [{'headers': headers, 'tokenHash': 'hash'}, {'mark': 'checkpoint'}]
        expected = [{'headers': {'content-type': 'application/json'}, 'tokenHash': 'hash'}, {'mark': 'checkpoint'}]
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'ledger.jsonl'
            self.assertEqual(common.report_ledger(path, source), expected)
            self.assertNotIn('private-test-token', path.read_text())
            self.assertEqual(common.read_jsonl(path), expected)
            self.assertEqual(source[0]['headers']['Authorization'], 'Bearer private-test-token')

    def test_interrupted_desktop_export_never_writes_credentials_to_results(self):
        run = fmh.Run.__new__(fmh.Run)
        with tempfile.TemporaryDirectory() as directory:
            private = Path(directory)
            results = private / 'results'
            results.mkdir()
            body = private / 'request.bin'
            body.write_bytes(b'payload')
            request = {'body': body.name, 'headers': {'Authorization': 'private-test-token'}}
            for suffix in ('', '.forward', '.fx'):
                common.write_jsonl(private / f'case{suffix}.jsonl', [request])
            run.dir, run.id, run.ledger_dir = str(results), 'case', str(private)
            run.tools = str(Path(fmh.FIELDTEST) / 'shared')
            run.evidence = True

            def interrupt(*args):
                subprocess.run(['node', *args], check=True, capture_output=True)
                raise KeyboardInterrupt

            run.node = interrupt
            with self.assertRaises(KeyboardInterrupt):
                run.export_ledger()
            for name in ('ledger.jsonl', 'ledger.forward.jsonl', 'fxlog.jsonl'):
                self.assertNotIn('private-test-token', (results / name).read_text())
            self.assertEqual(common.read_jsonl(results / 'fxlog.jsonl')[0]['body'], body.name)
            self.assertEqual((results / 'ledger-bodies/request.bin').read_bytes(), body.read_bytes())
            self.assertIn('private-test-token', (private / 'case.jsonl').read_text())

    @patch.dict(os.environ, {'FM_TOKEN': ''})
    def test_local_default_is_unchanged(self):
        self.assertEqual(self.launch_tokens(capture=False), ('flutter-dev-token',) * 2)

    def test_device_timeout_does_not_log_the_token(self):
        command = 'am start --es fmToken private-test-value'
        with patch.object(subprocess, 'run', side_effect=subprocess.TimeoutExpired(command, 1)):
            with self.assertRaises(subprocess.TimeoutExpired) as raised:
                android.Adb('test', adb='adb').shell(command)
        self.assertNotIn('private-test-value', str(raised.exception))


class CommandTests(unittest.TestCase):
    def command(self, runner, *args):
        with patch.object(sys, 'argv', [runner.__file__, *args]), patch('time.sleep'):
            return runner.main()

    def test_invalid_run_reaches_the_shell(self):
        for runner in (fmh, android):
            for valid in (False, True):
                with self.subTest(runner=runner.__name__, valid=valid), patch.object(runner, 'Run') as run:
                    run.return_value.execute.return_value = {'valid': valid, 'flags': []}
                    status = self.command(runner, 'run', '--results', 'out', '--scenario', 'S2', '--variant', 'core')
                    self.assertEqual(status, 0 if valid else 1)

    def test_linux_block_uses_retry_result_and_finishes_remaining_variants(self):
        for recovered in (False, True):
            with self.subTest(recovered=recovered), patch.object(fmh, 'Run') as run:
                run.return_value.execute.side_effect = [
                    {'valid': False, 'flags': ['invalid']}, {'valid': recovered, 'flags': ['retry']},
                    {'valid': True, 'flags': []},
                ]
                status = self.command(fmh, 'block', '--results', 'out', '--scenario', 'S2', '--variants', 'core,off')
                self.assertEqual(run.return_value.execute.call_count, 3)
                self.assertEqual(status, 0 if recovered else 1)

    def test_android_plan_keeps_a_failed_block_and_continues(self):
        with patch.object(android, 'Run') as run:
            run.return_value.execute.side_effect = [{'valid': valid} for valid in (False, True, True, True)]
            status = self.command(android, 'plan', '--results', 'out', '--scenarios', 'S2,S3',
                                  '--variants', 'core,off', '--repetitions', '1')
            self.assertEqual(run.return_value.execute.call_count, 4)
            self.assertEqual(status, 1)

    def test_linux_plan_keeps_a_failed_block_and_continues(self):
        with tempfile.TemporaryDirectory() as out, patch.object(fmh.subprocess, 'run') as command:
            (Path(out) / fmh.PLATFORM / 'runs').mkdir(parents=True)
            command.side_effect = [Mock(returncode=code) for code in (0, 1, 0)]
            status = self.command(fmh, 'plan', '--results', out, '--scenarios', 'S2', '--variants', 'core',
                                  '--repetitions', '2', '--startup', '0')
            self.assertEqual(command.call_count, 3)
            self.assertEqual(status, 1)

    def test_linux_startup_requires_both_markers(self):
        with tempfile.TemporaryDirectory() as out, patch.object(fmh.subprocess, 'Popen') as launch, \
                patch.object(common, 'Gateway'), patch.object(common, 'git_state', return_value={}), \
                patch.object(common, 'sha256_file', return_value='digest'), patch.object(fmh, 'now_ms', return_value=950):
            launch.return_value.stdout = [b'FM_READY 1000\n']
            launch.return_value.poll.return_value = 1
            status = self.command(fmh, 'startup', '--results', out, '--variants', 'core', '--keep-state')
            report, = Path(out).rglob('run.json')
            self.assertFalse(json.loads(report.read_text())['valid'])
            self.assertEqual(status, 1)


class ExpiryTests(unittest.TestCase):
    log = ('FM_START traceway run=case autopilot=false pid=12 100\n'
           'FM_READY 200\nFM_SESSION new-id\nFM_BACKGROUND 10100\n')

    def problem(self, log, **relaunch):
        with tempfile.TemporaryDirectory() as folder:
            if log is not None:
                Path(folder, 'app-relaunch.log').write_text(log)
            return common.expiry_problem(folder, relaunch, 'case', 'old-id')

    def test_expiry_check_is_optional(self):
        self.assertIsNone(common.expiry_problem('unused', None, 'case', None))

    def test_failed_or_premature_exit_invalidates_a_finished_journey(self):
        self.assertIn('exit 1', self.problem('Gtk-WARNING: cannot open display', exitCode=1))
        self.assertIsNotNone(self.problem(None, exitCode=0))
        self.assertIsNotNone(self.problem(self.log.split('FM_READY')[0], exitCode=0))
        self.assertIsNotNone(self.problem(self.log.split('FM_BACKGROUND')[0], exitCode=0))

    def test_expiry_requires_a_fresh_session_for_the_right_run(self):
        for before, after in [('FM_SESSION new-id', ''), ('new-id', 'old-id'),
                              ('run=case', 'run=case2'), ('autopilot=false', 'autopilot=true')]:
            with self.subTest(before=before):
                self.assertIsNotNone(self.problem(self.log.replace(before, after), exitCode=0))

    def test_desktop_and_logcat_relaunch_logs(self):
        self.assertIsNone(self.problem(self.log, exitCode=-signal.SIGTERM))
        lines = self.log.replace('FM_BACKGROUND 10100', 'FM_PROBE background 500 1 /probe').splitlines()
        prefix = '         1797467878.297  9947  9947 I FM      : '
        self.assertIsNone(self.problem('\n'.join(prefix + line for line in lines)))


class JourneyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        path = Path(__file__).resolve().parents[1] / 'shared' / 'journey.json'
        cls.scenarios = json.loads(path.read_text())['scenarios']

    def setUp(self):
        self.markers = common.Markers()
        self.markers.feed('FM_START sdk pid=45 995')
        self.markers.feed('FM_READY 1000')

    def completed(self, scenario, platform, omit=()):
        m = common.Markers()
        m.feed('FM_START sdk pid=45 995')
        m.feed('FM_READY 1000')
        m.feed('FM_JOURNEY ' + json.dumps({'platform': platform}))
        for i, step in enumerate(scenario['steps']):
            if i in omit or (step.get('platforms') is not None and platform not in step['platforms']):
                continue
            if step['do'] == 'relaunch':
                due = 1000 + step['t']
                m.feed(f'FM_START sdk pid=80 {due + 100}')
                m.feed(f'FM_RESUMED {due + 200}')
            if step['do'] == 'checkpoint':
                m.feed(f"FM_CP {step['name']} {1000 + step['t']}")
            m.feed('FM_STEP ' + json.dumps({'i': i, 'do': step['do'], 'ok': True}))
        m.feed('FM_SUMMARY {"maxLateMs":1,"late":false,"failures":0}')
        m.feed('FM_DONE 61000')
        return m

    def test_summary_cannot_hide_a_gap_in_the_device_log(self):
        scenario = self.scenarios['S2']
        m = self.completed(scenario, 'flutter-android', omit=range(2, 11))
        self.assertEqual((len(m.steps), len(m.checkpoints)), (29, 6))
        self.assertIn('steps', m.journey_problem(scenario, 'flutter-android') or '')

    def test_matching_step_count_does_not_prove_coverage(self):
        scenario = self.scenarios['S2']
        m = self.completed(scenario, 'flutter-linux')
        m.steps[-1] = m.steps[0]
        self.assertIsNotNone(m.journey_problem(scenario, 'flutter-linux'))

    def test_each_checkpoint_needs_its_own_marker(self):
        scenario = self.scenarios['S2']
        m = self.completed(scenario, 'flutter-linux')
        m.checkpoints[-1] = m.checkpoints[0]
        self.assertIn('checkpoint', m.journey_problem(scenario, 'flutter-linux') or '')

    def test_missing_or_failed_driver_summary_is_invalid(self):
        scenario = self.scenarios['S2']
        for summary in (None, {'failures': 1, 'late': False}, {'failures': 0, 'late': True}):
            with self.subTest(summary=summary):
                m = self.completed(scenario, 'flutter-linux')
                m.summary = summary
                self.assertIsNotNone(m.journey_problem(scenario, 'flutter-linux'))

    def test_only_applicable_steps_are_required_in_any_completion_order(self):
        scenario = {'steps': [
            {'do': 'tap'}, {'do': 'checkpoint', 'platforms': ['flutter-android'], 'name': 'phone', 't': 500},
            {'do': 'waitFor'},
        ]}
        for platform in ('flutter-android', 'flutter-linux'):
            with self.subTest(platform=platform):
                m = self.completed(scenario, platform)
                m.steps.reverse()
                self.assertIsNone(m.journey_problem(scenario, platform))
                m.journey = None
                self.assertIsNotNone(m.journey_problem(scenario, platform))

    def test_incomplete_or_corrupt_driver_metadata(self):
        scenario = self.scenarios['S2']
        m = self.completed(scenario, 'flutter-android')
        self.assertIsNone(m.journey_problem(scenario, 'flutter-android'))
        self.assertIsNotNone(m.journey_problem(scenario, 'flutter-linux'))
        m.feed('FM_STEP {"i":1,')
        self.assertIn('unparsed FM_STEP', m.journey_problem(scenario, 'flutter-android'))
        m.errors.clear()
        m.ready = None
        self.assertIsNotNone(m.journey_problem(scenario, 'flutter-android'))

    def test_driver_success_alone_does_not_prove_a_kill(self):
        self.markers.feed('FM_REQ kill 36500')
        self.markers.feed('FM_REQ relaunch 38000')
        self.markers.feed('FM_DONE 81000')
        self.assertIsNotNone(self.markers.journey_problem(self.scenarios['S7e'], 'flutter-android'))

    def test_relaunch_must_be_in_a_different_process(self):
        self.markers.feed('FM_START sdk pid=45 38100')
        self.markers.feed('FM_RESUMED 38200')
        self.assertIn('new process', self.markers.journey_problem(self.scenarios['S7e'], 'flutter-android'))

    def test_a_premature_restart_is_invalid(self):
        self.markers.feed('FM_START sdk pid=80 37100')
        self.markers.feed('FM_RESUMED 37200')
        self.assertIn('before', self.markers.journey_problem(self.scenarios['S7e'], 'flutter-android'))

    def test_only_the_forced_stop_terminates_the_process(self):
        for action in ('kill', 'crash'):
            with self.subTest(action=action):
                desktop = Mock(restart_at=37000, interruption=None)
                fmh.Run._on_request(desktop, [action])
                self.assertEqual(desktop.interruption, action)
                self.assertEqual(desktop.proc.kill.called, action == 'kill')

                phone = Mock(restart_at=37000, markers=self.markers, pkg='app')
                phone.adb.epoch_ms.return_value = 38000
                phone.adb.shell.return_value = ''
                phone.extras.return_value = ['--es', 'fmResumeTime', '1000']
                android.Run.on_request(phone, [action])
                if action == 'kill':
                    phone.adb.run.assert_called_once_with('shell', 'am', 'force-stop', 'app', check=True)
                else:
                    phone.adb.run.assert_not_called()
                phone.extras.assert_called_once_with(fmResumeTime='1000')
                phone.start_activity.assert_called_once_with(['--es', 'fmResumeTime', '1000'])

    def test_a_surviving_process_is_not_relaunched(self):
        phone = Mock(restart_at=30500, markers=self.markers, pkg='app')
        phone.adb.epoch_ms.return_value = 31500
        phone.adb.shell.return_value = '45'
        android.Run.on_request(phone, ['crash'])
        phone.adb.shell.assert_called_once_with('pidof app')
        phone.extras.assert_not_called()

    def test_both_restarts_keep_the_original_clock_and_steps(self):
        for case in ('S7b', 'S7e'):
            with self.subTest(case=case):
                scenario = self.scenarios[case]
                due = 1000 + common.relaunch_ms(scenario)
                m = self.completed(scenario, 'flutter-android')
                self.assertEqual(m.ready, 1000)
                self.assertEqual(m.resumed, due + 200)
                self.assertIsNone(m.journey_problem(scenario, 'flutter-android'))
                m.steps.append(m.steps[-1])
                self.assertIsNotNone(m.journey_problem(scenario, 'flutter-android'))
                m.steps.pop()
                m.steps.pop()
                self.assertIsNotNone(m.journey_problem(scenario, 'flutter-android'))


class AndroidLaunchTests(unittest.TestCase):
    command = 'am start -W -n app/.MainActivity --es fmToken private-test-value'

    def test_refused_launch_reports_the_device_error_without_intent_extras(self):
        for code, output, error, expected in (
            (1, b'', b'Error: Activity not started, unknown error code -96', '-96'),
            (0, b'Error: Activity class does not exist', b'', 'am start'),
            (0, b'Status: timeout\nComplete\n', b'', 'timeout'),
            (1, b'', b'adb: device offline', 'exit 1'),
        ):
            reply = subprocess.CompletedProcess([], code, output, error + b'\n' + self.command.encode())
            with self.subTest(reply=error), patch.object(subprocess, 'run', return_value=reply):
                with self.assertRaisesRegex(RuntimeError, expected) as caught:
                    android.Adb('test', adb='adb').shell(self.command)
                self.assertNotIn('private-test-value', str(caught.exception))

    def test_warning_for_an_already_running_activity_keeps_the_startup_timing(self):
        output = b'Status: ok\nTotalTime: 53\nComplete\n'
        warning = b'Warning: Activity not started, its current task has been brought to the front'
        with patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, output, warning)):
            self.assertEqual(android.Adb('test', adb='adb').shell(self.command), output.decode())

    def test_foreground_failure_stops_the_reader_and_expiry_failure_skips_the_probe(self):
        for action in ('foreground', 'expiry'):
            with self.subTest(action=action), tempfile.TemporaryDirectory() as out:
                args = Mock(serial='test', results=out, target='test', gateway='http://localhost:18190',
                            run_id='refused', scenario='S6', evidence=False, capture=False, expire_and_relaunch=45)
                run = android.Run(args, 'core')
                run.scenario = {}
                run.markers.done = 1000
                failure = subprocess.CompletedProcess([], 1, b'', b'Error type 3')
                with patch.object(subprocess, 'run', return_value=failure), \
                        patch.object(run.adb, 'epoch_ms', return_value=60000), patch('time.sleep') as wait:
                    if action == 'foreground':
                        run.on_request(['foreground'])
                    else:
                        run.relaunch()
                    wait.assert_not_called()
                self.assertTrue(run.stop.is_set())
                self.assertIn('code 3', run.launch_error)
                self.assertIsNone(run.relaunched)

    def test_launch_error_stops_the_journey_and_reaches_the_run_report(self):
        with tempfile.TemporaryDirectory() as out, patch.object(common, 'Gateway') as gateway, \
                patch.object(common, 'git_state', return_value={}), patch.object(subprocess, 'Popen') as logcat, \
                patch.dict(os.environ, {'FM_TOKEN': 'private-test-value'}):
            args = Mock(serial='test', results=out, target='test', gateway='http://localhost:18190',
                        run_id='refused', scenario='S6', evidence=False, capture=False, keep_state=True,
                        expire_and_relaunch=0)
            run = android.Run(args, 'core')
            gateway.return_value.wait_quiet.return_value = ([], True)
            gateway.return_value.fxlog.return_value = []
            logcat.return_value.stdout = []

            def device(cmd, **kwargs):
                if cmd[-1].startswith('am start '):
                    return subprocess.CompletedProcess(cmd, 1, b'', b'Error: Activity not started, unknown error code -96')
                return subprocess.CompletedProcess(cmd, 0, b'', b'')

            with patch.object(subprocess, 'run', side_effect=device), patch.object(run, 'device', return_value={}), \
                    patch('time.sleep', side_effect=AssertionError('a refused launch must not wait for the journey')):
                report = run.execute()
            self.assertFalse(report['valid'])
            self.assertTrue(any('-96' in p for p in report['problems']))
            logcat.return_value.terminate.assert_called_once()
            for path in Path(run.dir).iterdir():
                if path.is_file():
                    self.assertNotIn(b'private-test-value', path.read_bytes())


if __name__ == '__main__':
    unittest.main()
