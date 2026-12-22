"""Regression tests for the local E2E runner and replay checks."""
from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch

import run
from wireframe import run as gallery


class GalleryRecordingTests(unittest.TestCase):
    def test_only_expect_touch_moves_if_the_subset_exercised_them(self):
        events = [dict(type=4, timestamp=1), dict(type=2, timestamp=1)]
        for source in [0] * 9 + [2] * 5:
            events.append(dict(type=3, timestamp=2, data=dict(source=source)))

        def verify(subset, dragged):
            check = gallery.Check()
            tour = dict(checkpoints=[dict(at=2, sentTouchMove=dragged)])
            with redirect_stdout(io.StringIO()):
                gallery.check_recording(check, events, tour, subset=subset)
            return check.failures

        self.assertEqual(verify(subset=True, dragged=False), [])
        self.assertIn('touch moves', str(verify(subset=True, dragged=True)))
        self.assertIn('touch moves', str(verify(subset=False, dragged=False)))
        events.append(dict(type=3, timestamp=3, data=dict(source=6)))
        self.assertEqual(verify(subset=True, dragged=True), [])
        self.assertIn('touch moves', str(verify(subset=False, dragged=True)))

    def test_scheduled_snapshots_count_once_regardless_of_the_scene_at_the_boundary(self):
        tour = {'scenarios': [{'id': 'first', 'at': 100}, {'id': 'second', 'at': 200}]}

        def measure(boundary, mutation):
            events = sorted([
                {'type': 3, 'timestamp': 100, 'data': {}},
                {'type': 4, 'timestamp': boundary, 'data': {}},
                {'type': 2, 'timestamp': boundary, 'data': {'node': 'x' * 42000}},
                {'type': 3, 'timestamp': mutation, 'data': {'source': 0, 'adds': 'y' * 9000}},
                {'type': 3, 'timestamp': 299, 'data': {}},
            ], key=lambda event: event['timestamp'])
            sizes = gallery.scenario_bytes(events, tour)
            self.assertEqual(sum(row['bytes'] for row in sizes.values()), len(json.dumps(events)))
            return [row['bytes'] for row in sizes.values()]

        first = measure(199, 150)
        self.assertEqual(first, measure(200, 150))
        self.assertGreater(first[0], first[1])
        self.assertEqual(first[::-1], measure(200, 250))


class GalleryBaselineTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.baseline = self.root / 'base/linux-400x680'
        self.baseline.mkdir(parents=True)
        self.screen = self.baseline / 'home.png'
        self.screen.write_bytes(b'original')
        self.metrics = self.baseline / 'metrics.json'
        self.original = {'checkpoints': {'home': {}, 'other': {}}, 'scenarios': {'other': {'bytes': 20}}}
        self.metrics.write_text(json.dumps(self.original))

    def update(self, only='home', ssim=0.9, missing=False):
        out = self.root / 'out'
        args = ['run.py', '--app', __file__, '--out', str(out), '--only', only, '--update-baseline',
                '--baseline', str(self.baseline.parent), '--playwright', str(out), '--rrweb-player', str(out)]
        tour = dict(done=True, exit=0, failed=[], session='one', window='400x680', secrets=[],
                    scenarios=[dict(id='home', at=1)], checkpoints=[dict(name='home', scenario='home', at=2)])

        def replay(_):
            screens = {}
            if not missing:
                (out / 'replay/home.png').write_bytes(b'current')
                screens['home'] = dict(fidelity=dict(ssim=ssim, edges=1, color=1), golden=dict(changed=0.8))
            (out / 'visual.json').write_text(json.dumps(dict(checkpoints=screens)))
            return Mock(returncode=0)

        server = Mock()
        server.return_value.recording.return_value = [dict(type=4, timestamp=2)]
        with patch('sys.argv', args), redirect_stdout(io.StringIO()), patch.object(gallery.time, 'sleep'), \
                patch.object(gallery.platform, 'system', return_value='Linux'), \
                patch.object(gallery.shutil, 'which', return_value='node'), \
                patch.multiple(gallery, Server=server, run_app=Mock(return_value=tour),
                               check_recording=Mock(return_value={}), check_checkpoints=Mock(return_value={})), \
                patch.object(gallery.subprocess, 'run', side_effect=replay), self.assertRaises(SystemExit) as result:
            gallery.main()
        return result.exception.code

    def test_update_rejects_below_floor_rendering_without_touching_the_baseline(self):
        self.assertEqual(self.update(ssim=0.1), 1)
        self.assertEqual(self.screen.read_bytes(), b'original')
        self.assertEqual(json.loads(self.metrics.read_text()), self.original)

    def test_update_requires_a_rendering_for_each_selected_checkpoint(self):
        self.assertEqual(self.update(missing=True), 1)
        self.assertEqual(self.screen.read_bytes(), b'original')

    def test_a_typo_in_a_subset_cannot_silently_skip_a_scenario(self):
        self.assertEqual(self.update(only='home,misspelled'), 1)
        self.assertEqual(self.screen.read_bytes(), b'original')

    def test_subset_accepts_changed_pixels_and_trims_ids_like_the_app(self):
        self.assertEqual(self.update(only=' home '), 0)
        self.assertEqual(self.screen.read_bytes(), b'current')
        saved = json.loads(self.metrics.read_text())
        self.assertIn('other', saved['checkpoints'])
        self.assertEqual(saved['scenarios'], self.original['scenarios'])

    def test_existing_output_directory_keeps_unrelated_files(self):
        app = self.root / 'out/app'
        app.mkdir(parents=True)
        for name in ('source.dart', 'unrelated.png'):
            (app / name).write_bytes(b'keep')
        self.assertEqual(self.update(), 0)
        for name in ('source.dart', 'unrelated.png'):
            self.assertEqual((app / name).read_bytes(), b'keep')


class SessionReplayTests(unittest.TestCase):
    session = {'id': 'run-session', 'startedAt': '2026-01-01T00:00:00Z'}
    frame = [{'type': 4, 'timestamp': 1}, {'type': 2, 'timestamp': 1}]

    def read(self, status, body, storage=None):
        api = Mock(project={'id': 'project'})
        api.call.return_value = status, body
        return run.SessionReplay(api, self.session, storage)

    def test_failed_or_empty_reads_cannot_confirm_cancellation(self):
        for status, body in [(503, 'unavailable'), (404, None), (200, {'events': []}),
                             (200, {'events': [{'type': 4}]})]:
            with self.subTest(status=status, body=body):
                first = self.read(status, body)
                self.assertFalse(self.read(status, body).unchanged_since(first))

    def test_cancellation_compares_events_even_when_the_snapshot_count_stays_the_same(self):
        before = self.read(200, {'events': self.frame})
        self.assertTrue(self.read(200, {'events': self.frame}).unchanged_since(before))
        later = self.read(200, {'events': self.frame + [{'type': 3, 'timestamp': 2}]})
        self.assertFalse(later.unchanged_since(before))

    def test_a_resize_can_add_a_snapshot_without_a_new_segment(self):
        with tempfile.TemporaryDirectory() as storage:
            path = Path(storage, 'project', 'sessions', 'run-session')
            path.mkdir(parents=True)
            body = {'events': self.frame * 2}
            (path / '0.json').write_text(json.dumps(body))
            replay = self.read(200, body, storage)
            self.assertTrue(replay.valid)
            self.assertEqual(replay.count, 1)
            self.assertIn('2 full snapshots', str(self.read(200, body)))
            (path / '2.json').write_text(json.dumps(body))
            self.assertFalse(self.read(200, {'events': self.frame * 4}, storage).valid)


class SnapshotTests(unittest.TestCase):
    def test_request_url_filter_is_sent_to_the_server(self):
        api = Mock()
        run.session_spans(api, None, 'run-session', '/api/recordings')
        api.page.assert_called_once_with('/api/spans/search', None, {'attributeFilters': [
            {'key': 'session.id', 'value': 'run-session'},
            {'key': 'url.full', 'value': '/api/recordings', 'contains': True}]})

    def test_only_the_scripts_sessions_spans_and_issues_are_counted(self):
        identity = {'key': 'service.instance.id', 'value': 'mine'}
        span = {'scopeName': 'traceway-flutter', 'spanId': 'one'}
        log = {'resourceAttributes': {'service.instance.id': 'mine'},
               'logAttributes': {'event.name': 'exception', 'traceway.exception.id': 'issue'}}

        def page(path, since, extra=None):
            filters = (extra or {}).get('attributeFilters')
            if path == '/api/logs':
                self.assertEqual(filters, [dict(identity, scope='resource')])
                return [log]
            if path == '/api/sessions':
                self.assertEqual(filters, [identity])
                return [{'id': 'session', 'attributes': {'service.instance.id': 'mine'}}]
            if path == '/api/spans/search':
                self.assertEqual(filters, [{'key': 'session.id', 'value': 'session'}])
                return [span]  # The API omits attributes from search rows.
            self.assertEqual(path, '/api/exception-stack-traces')
            return [{'exceptionHash': 'other'}, {'exceptionHash': 'matched'}]

        api = Mock(page=page)
        api.call.return_value = (200, {'exception': {'exceptionHash': 'matched'}})
        names, spans, issues, sessions = run.snapshot(api, None, 'mine')
        api.call.assert_called_once_with('POST', '/api/exception-stack-traces/by-id/issue', {})
        self.assertEqual(names['exception'], [log])
        self.assertEqual(spans, [span])
        self.assertEqual(issues, [{'exceptionHash': 'matched'}])
        self.assertEqual([s['id'] for s in sessions], ['session'])


class MetricScopeTests(unittest.TestCase):
    def test_back_to_back_runs_do_not_share_minute_buckets(self):
        def filter_for(minute):
            queries = []

            def reply(method, path, body=None):
                if path == '/api/dashboards':
                    return 200, {'dashboards': [{'id': 1, 'templateKey': 'flutter-performance'}]}
                if path == '/api/dashboards/1':
                    return 200, {'widgets': [{'title': 'Sessions', 'config': {
                        'sources': [{'name': 'app.session', 'aggregation': 'sum'}]}}]}
                self.assertEqual(path, '/api/metrics/query')
                queries.extend(body['queries'])
                return 200, {'results': [{'series': {}}]}

            start = run.datetime.datetime(2026, 1, 1, 10, minute, 5, tzinfo=run.datetime.timezone.utc)
            with patch.object(run.time, 'sleep'), patch('builtins.print'):
                run.check_metrics(Mock(call=reply), start, Mock())
            self.assertEqual(sum(q['name'] == 'app.session' for q in queries), 2)  # includes the widget
            slots = {q.get('tagFilters', {}).get('custom.e2e_slot') for q in queries}
            self.assertEqual(len(slots), 1)
            self.assertNotIn(None, slots)
            return slots.pop()

        self.assertNotEqual(filter_for(1), filter_for(3))


class ConfigCleanupTests(unittest.TestCase):
    def test_desktop_runners_leave_the_developers_installation_alone(self):
        for runner in (run, gallery):
            with self.subTest(runner=runner.__name__), tempfile.TemporaryDirectory() as out:
                data = Path(out) / '.local/share'
                state = data / 'com.example.traceway_example/traceway_v2'
                state.mkdir(parents=True)
                marker = state / 'saved'
                marker.touch()
                if runner is run:
                    args = ['run.py', '--base', 'http://localhost', '--email', 'test', '--password', 'pass', '--', 'app']
                    setup, start = patch.object(run, 'Api'), patch.object(run.subprocess, 'Popen')
                else:
                    args = ['run.py', '--app', __file__, '--out', out + '/gallery']
                    setup, start = patch.object(gallery, 'Server'), patch.object(gallery, 'run_app')
                with patch.dict(os.environ, HOME=out, XDG_DATA_HOME=str(data)), patch('sys.argv', args), \
                        setup, start as launch:
                    launch.side_effect = OSError('aborted')
                    with self.assertRaisesRegex(OSError, 'aborted'):
                        runner.main()
                self.assertTrue(marker.exists())
                env = launch.call_args.kwargs['env'] if runner is run else launch.call_args.args[1]
                self.assertNotEqual(env['XDG_DATA_HOME'], str(data))

    def test_startup_failure_leaves_existing_rules_alone(self):
        project = {'id': 'p', 'name': 'Test', 'framework': 'flutter', 'token': 'token'}
        existing = {'id': 42, 'name': 'existing project rule'}
        replies = {
            '/api/login': {'token': 'session', 'projects': [project]},
            '/api/projects': [project],
            '/api/sdk-config/rules': {'data': [existing]},
        }
        calls = []

        def call(method, path, *args, **kwargs):
            calls.append((method, path))
            return 200, replies.get(path)

        with tempfile.TemporaryDirectory() as out:
            args = ['run.py', '--base', 'http://localhost', '--email', 'test', '--password', 'pass',
                    '--project', 'Test', '--state-dir', '', '--', 'app']
            with patch.object(run.Api, 'call', side_effect=call), patch('sys.argv', args), \
                    patch.object(run.tempfile, 'mkdtemp', return_value=out), \
                    patch.object(run.subprocess, 'Popen', side_effect=OSError('aborted')), self.assertRaisesRegex(OSError, 'aborted'):
                run.main()
        self.assertFalse([path for method, path in calls if method == 'DELETE'])

    def test_cleanup_removes_only_successful_creations_still_outstanding(self):
        api = run.Api.__new__(run.Api)
        api.pending_deletes = set()
        api.call = Mock(side_effect=[(201, {'id': 1}), (201, {'id': 2}), (409, {'id': 42}),
                                     (204, None), (200, None)])
        api.create_config('rules', {})
        api.create_config('captures', {})
        api.create_config('rules', {})
        with self.assertRaises(ValueError):
            api.remove_config('/api/sdk-config/rules/42')
        api.remove_config('/api/sdk-config/captures/2')
        check = Mock()
        api.cleanup(check)
        api.cleanup(check)
        check.assert_called_once_with(True, 'cleaned up /api/sdk-config/rules/1', '200')
        self.assertEqual(api.pending_deletes, set())


if __name__ == '__main__':
    unittest.main()
