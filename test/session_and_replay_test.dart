import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:traceway/src/core/settings.dart';
import 'package:traceway/src/persistence/state_store.dart';
import 'package:traceway/src/replay/collection_budget.dart';
import 'package:traceway/src/replay/recordings_transport.dart';
import 'package:traceway/src/replay/replay_controller.dart';
import 'package:traceway/src/session/session_manager.dart';
import 'package:traceway/src/traceway_client.dart';
import 'package:traceway/src/traceway_options.dart';
import 'package:traceway/video.dart' show SessionRecordingPayload;

import 'support.dart';

void main() {
  group('shutdown', () {
    tearDown(TracewayClient.resetForTest);

    test('while streaming, uploads the session\'s last segment', () async {
      final h = await startHarness(
          options: const TracewayOptions(
              remoteConfig: false,
              screenCapture: true,
              collection: {
            'replay': {'mode': 'stream'}
          }));
      final source = FakeReplaySource();
      h.client.replaySource = source;
      expect(h.client.replay.mode, Mode.stream);
      final session = h.client.currentSessionId!;
      expect(source.captures, isEmpty);

      // A logout, or consent withdrawn, some seconds after the last
      // segment: what was recorded since is the end of the session.
      final before = DateTime.now();
      await h.client.shutdown();
      expect(source.captures.map((capture) => capture.clipId),
          ['${session}_0']);
      expect(source.captures.single.until!.isBefore(before), isFalse);
      final posted = [
        for (final post in h.requestsTo('/api/recordings'))
          for (final segment
              in (jsonDecode(utf8.decode(gzip.decode(post.bodyBytes)))
                  as Map)['segments'] as List)
            (segment as Map)['sessionId'],
      ];
      expect(posted, [session]);
      expect(source.running, isFalse);
    });

    test('a throttled last segment is not sent again after shutdown', () async {
      final h = await startHarness(
        options: const TracewayOptions(
          remoteConfig: false,
          screenCapture: true,
          collection: {
            'replay': {'mode': 'stream'}
          },
        ),
        handler: (request) async => request.url.path.endsWith('/recordings')
            ? http.Response('', 429, headers: {'retry-after': '1'})
            : null,
      );
      h.client.replaySource = FakeReplaySource();
      await h.client.shutdown();
      expect(h.requestsTo('/api/recordings'), hasLength(1));
      await Future<void>.delayed(const Duration(milliseconds: 1150));
      expect(h.requestsTo('/api/recordings'), hasLength(1));
      expect(h.client.replay.transport.pending, 0);
    });
  });

  group('SessionManager', () {
    late int now;
    late List<String> events;
    SessionManager manager(StateStore store) => SessionManager(
          store: store,
          now: () => now,
          onStart: (s, resumed) =>
              events.add('${resumed ? 'resume' : 'start'}:${s.id}'),
          onEnd: (s, endedAt) => events.add('end:${s.id}@$endedAt'),
          onEndedBetweenRuns: (s, endedAt) =>
              events.add('ended:${s.id}@$endedAt'),
        );

    setUp(() {
      now = 1000000;
      events = [];
    });

    test('waits for activity after timeout even across an idle hour', () {
      final m = manager(StateStore(null))..start();
      final first = m.currentId!;
      now += 60000;
      m.markActivity();
      final lastActivity = now;
      now += defaultInactivityMs;
      m.check();
      for (var i = 0; i < 120; i++) {
        now += 30000;
        m.check();
      }
      expect(m.currentId, isNull);
      expect(events, ['start:$first', 'end:$first@$lastActivity']);
      m.markActivity();
      expect(m.currentId, isNot(first));
      expect(events, [
        'start:$first',
        'end:$first@$lastActivity',
        'start:${m.currentId}',
      ]);
      m.stop();
    });

    test('ends at the maximum duration even with activity', () {
      final m = manager(StateStore(null))..start();
      final first = m.currentId!;
      for (var i = 0; i < 13; i++) {
        now += 5 * 60000;
        m.markActivity();
      }
      expect(m.currentId, isNot(first));
      m.stop();
    });

    test('leaving after the idle timeout cannot revive the session', () {
      final store = StateStore(null);
      final m = manager(store)..start();
      addTearDown(m.stop);
      final first = m.currentId!;
      final last = now;
      now += defaultInactivityMs + 1; // Before the next periodic check.
      m.leftForeground();
      expect(m.currentId, isNull);
      expect(store.get('session'), isNull);
      expect(events, ['start:$first', 'end:$first@$last']);
      m.markActivity();
      expect(m.currentId, isNot(first));
    });

    test('a late check still ends an active session at its duration limit', () {
      final m = manager(StateStore(null))..start();
      addTearDown(m.stop);
      final first = m.currentId!;
      final limit = now + defaultMaxDurationMs;
      for (var i = 0; i < 11; i++) {
        now += 5 * 60000;
        m.markActivity();
      }
      now = limit + 20000;
      m.markActivity();
      expect(events, [
        'start:$first',
        'end:$first@$limit',
        'start:${m.currentId}',
      ]);
      expect(m.current!.startedAtMs, now);
    });

    test('a session saved ahead of the clock is not resumed', () {
      final store = StateStore(null);
      final first = manager(store)..start();
      final id = first.currentId;
      first.nextSegmentIndex();
      first.stop();
      now -= 600000;
      final second = manager(store)..start();
      addTearDown(second.stop);
      expect(second.currentId, isNot(id));
      expect(second.nextSegmentIndex(), 0);
      expect(events, ['start:$id', 'start:${second.currentId}']);
    });

    test('a damaged segment counter cannot overwrite a saved recording', () {
      for (final index in [-1, 0x100000000, 'broken', 1.5, null]) {
        final store = StateStore(null);
        store.set('session', {
          'id': 'earlier',
          'startedAtMs': now - 1000,
          'lastActivityMs': now - 100,
          if (index != null) 'segmentIndex': index,
        });
        final m = manager(store)..start();
        addTearDown(m.stop);
        expect(m.currentId, isNot('earlier'), reason: 'saved index $index');
        expect(m.nextSegmentIndex(), 0);
        expect(events.last, 'start:${m.currentId}');
      }
    });

    test('a restart inside the inactivity window resumes the session', () {
      final store = StateStore(null);
      final a = manager(store)..start();
      final id = a.currentId!;
      expect(a.nextSegmentIndex(), 0);
      a.stop();
      now += 60000;
      final b = manager(store)..start();
      expect(b.currentId, id);
      expect(b.nextSegmentIndex(), 1);
      expect(events.last, 'resume:$id');
      b.stop();
      now += defaultInactivityMs;
      final c = manager(store)..start();
      expect(c.currentId, isNot(id));
      c.stop();
    });

    test(
        'a launch after the stored session expired ends it at its last '
        'activity, once, before the new one starts', () {
      final store = StateStore(null);
      final a = manager(store)..start();
      final id = a.currentId!;
      now += 60000;
      a.markActivity();
      final lastActivity = now;
      // Killed in the background: what is stored is what the next launch has.
      a.stop();
      now += defaultInactivityMs + 1000;
      final b = manager(store)..start();
      final next = b.currentId!;
      expect(next, isNot(id));
      expect(events,
          ['start:$id', 'ended:$id@$lastActivity', 'start:$next']);
      b.stop();
      now += defaultInactivityMs + 1000;
      final c = manager(store)..start();
      expect(events.where((e) => e.startsWith('ended:$id')), hasLength(1));
      expect(events.where((e) => e.startsWith('ended:$next')), hasLength(1));
      c.stop();
    });

    test('a session that ended while the app ran is not ended again', () {
      final store = StateStore(null);
      final a = manager(store)..start();
      final id = a.currentId!;
      now += defaultInactivityMs;
      a.check();
      expect(events.last, startsWith('end:$id'));
      a.stop();
      now += defaultInactivityMs;
      manager(store)
        ..start()
        ..stop();
      expect(events.where((e) => e.startsWith('ended:')), isEmpty);
    });

    test('leaving the foreground is the last activity, stored at once', () {
      final store = StateStore(null);
      final m = manager(store)..start();
      final id = m.currentId!;
      now += 60000;
      m.markActivity();
      now += 2000;
      final left = now;
      m.leftForeground();
      expect((store.get('session') as Map)['lastActivityMs'], left);
      // Killed in the background, and launched after the session expired.
      m.stop();
      now += defaultInactivityMs + 1;
      manager(store)
        ..start()
        ..stop();
      expect(events, contains('ended:$id@$left'));
    });

    test('persist stores the last activity as it is now', () {
      final store = StateStore(null);
      final m = manager(store)..start();
      final started = now;
      now += 2000;
      // Within 5 s of the last write: not stored yet.
      m.markActivity();
      expect((store.get('session') as Map)['lastActivityMs'], started);
      m.persist();
      expect((store.get('session') as Map)['lastActivityMs'], now);
      m.stop();
    });
  });

  group('StateStore', () {
    test('persists values across instances', () async {
      final dir = Directory.systemTemp.createTempSync('traceway_state');
      addTearDown(() => dir.deleteSync(recursive: true));
      final a = StateStore(dir);
      await a.load();
      a.set('k', {'n': 1});
      a.set('gone', 'x');
      a.set('gone', null);
      await a.flush();
      final b = StateStore(dir);
      await b.load();
      expect(b.get('k'), {'n': 1});
      expect(b.get('gone'), isNull);
    });

    test('a corrupt file starts empty', () async {
      final dir = Directory.systemTemp.createTempSync('traceway_state');
      addTearDown(() => dir.deleteSync(recursive: true));
      File('${dir.path}/state.json').writeAsStringSync('{not json');
      final store = StateStore(dir);
      await store.load();
      expect(store.get('k'), isNull);
    });
  });

  group('RecordingsTransport', () {
    RecordingSegment segment() => RecordingSegment(
          exceptionId: 'e1',
          events: [
            {'type': 'flutter_video', 'data': 'AAAA', 'format': 'mp4'}
          ],
          startedAt: DateTime.utc(2026, 1, 1),
          endedAt: DateTime.utc(2026, 1, 1, 0, 0, 10),
        );

    test('posts gzipped JSON with the bearer token', () async {
      late http.Request seen;
      final transport = RecordingsTransport(
        url: 'https://h/api/recordings',
        token: 'tok',
        httpClient: MockClient((request) async {
          seen = request;
          return http.Response('{}', 200);
        }),
      );
      transport.send([segment()]);
      await transport.flush();
      expect(seen.headers['Authorization'], 'Bearer tok');
      expect(seen.headers['Content-Encoding'], 'gzip');
      final body = jsonDecode(utf8.decode(gzip.decode(seen.bodyBytes))) as Map;
      final sent = (body['segments'] as List).single as Map;
      expect(sent['exceptionId'], 'e1');
      expect(sent['startedAt'], '2026-01-01T00:00:00.000Z');
      expect(sent.containsKey('sessionId'), isFalse);
      expect(transport.sentSegments, 1);
    });

    test('retries a transient failure and then delivers', () async {
      var calls = 0;
      final transport = RecordingsTransport(
        url: 'https://h/api/recordings',
        token: 'tok',
        retryDelaysMs: const [1, 1, 1],
        httpClient:
            MockClient((_) async => http.Response('', ++calls < 3 ? 503 : 200)),
      );
      transport.send([segment()]);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(calls, 3);
      expect(transport.sentSegments, 1);
      expect(transport.pending, 0);
    });

    testWidgets('a flush with new segments respects Retry-After', (tester) async {
      var calls = 0;
      final response = Completer<http.Response>();
      final transport = RecordingsTransport(
        url: 'https://h/api/recordings',
        token: 'tok',
        httpClient: MockClient(
          (_) async => ++calls == 1
              ? response.future
              : http.Response('', 200),
        ),
      );
      addTearDown(transport.discard);
      transport.send([segment()]);
      final uploading = transport.flush();
      await tester.pump();
      expect(calls, 1);
      // Another clip and a background flush arrive during the request.
      transport.send([segment()]);
      final flushing = transport.flush();
      response.complete(http.Response('', 429, headers: {'retry-after': '7'}));
      await Future.wait([uploading, flushing]);
      await transport.flush();
      await tester.pump(const Duration(milliseconds: 6999));
      expect(calls, 1);
      await tester.pump(const Duration(milliseconds: 1));
      expect(calls, 3);
      expect(transport.sentSegments, 2);
    });

    testWidgets('Retry-After outlasts the final attempt of a failed batch',
        (tester) async {
      var calls = 0;
      final transport = RecordingsTransport(
        url: 'https://h/api/recordings',
        token: 'tok',
        retryDelaysMs: const [],
        httpClient: MockClient((_) async => ++calls == 1
            ? http.Response('', 429, headers: {'retry-after': '7'})
            : http.Response('', 200)),
      );
      addTearDown(transport.discard);
      transport.send([segment()]);
      await transport.flush();
      expect(transport.failedSegments, 1);
      expect(transport.pending, 0);
      transport.send([segment()]);
      await transport.flush();
      await tester.pump(const Duration(milliseconds: 6999));
      expect(calls, 1);
      await tester.pump(const Duration(milliseconds: 1));
      expect(calls, 2);
      expect(transport.sentSegments, 1);
      expect(transport.pending, 0);
    });

    for (final inFlight in [false, true]) {
      testWidgets(
          'discard keeps Retry-After received ${inFlight ? 'after' : 'before'} '
          'the settings change', (tester) async {
        final response = Completer<http.Response>();
        final requests = <http.Request>[];
        final transport = RecordingsTransport(
          url: 'https://h/api/recordings',
          token: 'tok',
          httpClient: MockClient((request) async {
            requests.add(request);
            return requests.length == 1 ? response.future : http.Response('', 200);
          }),
        );
        transport.send([segment(), segment()]);
        final upload = transport.flush();
        await tester.pump();
        expect(requests, hasLength(1));
        if (inFlight) transport.discard();
        response.complete(http.Response('', 503, headers: {'retry-after': '7'}));
        await upload;
        if (!inFlight) transport.discard();
        expect(transport.pending, 0);
        transport.send([segment()]);
        await transport.flush();
        await tester.pump(const Duration(milliseconds: 6999));
        expect(requests, hasLength(1));
        await tester.pump(const Duration(milliseconds: 1));
        expect(requests, hasLength(2));
        expect(transport.sentSegments, 1);
        expect(transport.pending, 0);
      });
    }

    test('keeps at most maxQueuedBytes waiting, dropping the oldest', () async {
      final transport = RecordingsTransport(
        url: 'https://h/api/recordings',
        token: 'tok',
        maxQueuedBytes: 10,
        httpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      for (var i = 0; i < 5; i++) {
        transport.send([segment()]);
      }
      expect(transport.pending, 2);
      expect(transport.failedSegments, 3);
      await transport.flush();
      expect(transport.sentSegments, 2);
    });

    test('a retry cannot exceed the queue limit after a new upload arrives',
        () async {
      final response = Completer<http.Response>();
      final started = Completer<void>();
      final sizes = <int>[];
      final transport = RecordingsTransport(
        url: 'https://h/api/recordings',
        token: 'tok',
        maxQueuedBytes: 10,
        httpClient: MockClient((request) async {
          final body = jsonDecode(utf8.decode(gzip.decode(request.bodyBytes)));
          sizes.add((body['segments'] as List).length);
          if (sizes.length > 1) return http.Response('', 200);
          started.complete();
          return response.future;
        }),
      );
      transport.send([segment(), segment()]); // Eight bytes in flight.
      final first = transport.flush();
      await started.future;
      transport.send([segment()]); // Four more bytes.
      response.complete(http.Response('', 503));
      await first;
      expect(transport.pending, 1);
      expect(transport.failedSegments, 2);
      await transport.flush();
      expect(sizes, [2, 1]);
      expect(transport.sentSegments, 1);
    });

    test('gives up after the retry budget, and at once on a permanent error',
        () async {
      var calls = 0;
      final failing = RecordingsTransport(
        url: 'https://h/api/recordings',
        token: 'tok',
        retryDelaysMs: const [1, 1, 1],
        httpClient: MockClient((_) async {
          calls++;
          return http.Response('', 500);
        }),
      );
      failing.send([segment()]);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(calls, 4);
      expect(failing.failedSegments, 1);
      expect(failing.pending, 0);

      calls = 0;
      final rejected = RecordingsTransport(
        url: 'https://h/api/recordings',
        token: 'tok',
        httpClient: MockClient((_) async {
          calls++;
          return http.Response('', 413);
        }),
      );
      rejected.send([segment()]);
      await rejected.flush();
      expect(calls, 1);
      expect(rejected.failedSegments, 1);
    });

    test('a batch discarded while its body is made is not posted', () async {
      var calls = 0;
      final transport = RecordingsTransport(
        url: 'https://h/api/recordings',
        token: 'tok',
        httpClient: MockClient((_) async {
          calls++;
          return http.Response('{}', 200);
        }),
      );
      transport.send([segment()]);
      final flushing = transport.flush();
      transport.discard();
      await flushing;
      expect(calls, 0);
      expect(transport.sentSegments, 0);
      expect(transport.pending, 0);
    });
  });

  group('ReplayController', () {
    late List<http.Request> posts;
    late DateTime now;
    var index = 0;
    String? session = 's1';
    ReplayController controller({int segmentMs = 8000}) => ReplayController(
          transport: RecordingsTransport(
            url: 'https://h/api/recordings',
            token: 'tok',
            httpClient: MockClient((request) async {
              posts.add(request);
              return http.Response('{}', 200);
            }),
          ),
          sessionId: () => session,
          nextSegmentIndex: () => index++,
          segmentMs: segmentMs,
          now: () => now,
        );

    List<Map<String, dynamic>> segments() => [
          for (final post in posts)
            for (final segment
                in (jsonDecode(utf8.decode(gzip.decode(post.bodyBytes)))
                    as Map)['segments'] as List)
              (segment as Map).cast<String, dynamic>(),
        ];

    setUp(() {
      posts = [];
      now = DateTime.utc(2026, 1, 1, 12);
      index = 0;
      session = 's1';
    });

    test('a capture flush without an exception is part of the session',
        () async {
      final source = FakeReplaySource();
      final c = controller()
        ..attach(source)
        ..apply(Mode.buffer, maxAgeMs: 600000);
      expect(c.flush(30000, null), isTrue);
      await c.drain();
      final segment = segments().single;
      expect(segment['sessionId'], 's1');
      expect(segment['segmentIndex'], 0);
      expect(segment.containsKey('exceptionId'), isFalse);
    });

    test('a video add-on can implement the 2.2 payload interface', () async {
      final c = controller()
        ..attach(_VideoSource())
        ..apply(Mode.buffer, maxAgeMs: 600000);
      expect(c.flush(30000, null), isTrue);
      await c.drain();
      expect(segments().single['events'], _VideoPayload('clip').events);
    });

    test('without a session or an exception there is nothing to attach to',
        () async {
      session = null;
      final source = FakeReplaySource();
      final c = controller()
        ..attach(source)
        ..apply(Mode.buffer, maxAgeMs: 600000);
      expect(c.flush(30000, null), isFalse);
      expect(c.flush(30000, ''), isFalse);
      await c.drain();
      expect(source.captures, isEmpty);
      expect(posts, isEmpty);
    });

    test('the window is the smaller of the lookback and the buffer age',
        () async {
      final source = FakeReplaySource();
      final c = controller()
        ..attach(source)
        ..apply(Mode.buffer, maxAgeMs: 4000);
      expect(c.flush(30000, 'e1'), isTrue);
      await c.drain();
      final capture = source.captures.single;
      expect(capture.until, now);
      expect(now.difference(capture.since!).inMilliseconds, 4000);
      expect(segments().single['exceptionId'], 'e1');
    });

    test('clips of one session never overlap, and every exception gets its window',
        () async {
      final source = FakeReplaySource();
      final c = controller()
        ..attach(source)
        ..apply(Mode.buffer, maxAgeMs: 600000);
      c.flush(30000, 'e1');
      final first = now;
      now = now.add(const Duration(seconds: 5));
      c.flush(30000, 'e2');
      await c.drain();
      final windows = {
        for (final capture in source.captures)
          capture.clipId: (capture.since, capture.until)
      };
      expect(windows['e2'], (now.subtract(const Duration(seconds: 30)), now));
      expect(windows['s1_1'], (first, now));
      final session = segments().where((s) => s['sessionId'] == 's1').toList();
      expect(session.map((s) => s['segmentIndex']), [0, 1]);
      final clip = segments().singleWhere((s) => s['exceptionId'] == 'e2');
      expect(clip.containsKey('sessionId'), isFalse);
    });

    test('stream uploads consecutive segments that start where the last ended',
        () async {
      final source = FakeReplaySource();
      final c = controller(segmentMs: 50)
        ..attach(source)
        ..apply(Mode.buffer, maxAgeMs: 600000);
      // A capture: its lookback first, then streaming from there.
      c.flush(30000, null);
      final flushedUntil = now;
      c.apply(Mode.stream, maxAgeMs: 600000);
      expect(c.mode, Mode.stream);
      for (var i = 0; i < 3; i++) {
        now = now.add(const Duration(seconds: 8));
        await Future<void>.delayed(const Duration(milliseconds: 70));
      }
      now = now.add(const Duration(seconds: 2));
      c.apply(Mode.buffer, maxAgeMs: 600000);
      await c.drain();
      final windows = source.captures.map((c) => (c.since, c.until)).toList();
      expect(windows.length, greaterThanOrEqualTo(4));
      expect(windows[1].$1, flushedUntil);
      for (var i = 1; i < windows.length; i++) {
        expect(windows[i].$1, windows[i - 1].$2, reason: 'segment $i');
      }
      final uploaded = segments();
      expect(uploaded.every((s) => s['sessionId'] == 's1'), isTrue);
      expect(uploaded.every((s) => !s.containsKey('exceptionId')), isTrue);
      expect(uploaded.map((s) => s['segmentIndex']),
          List.generate(uploaded.length, (i) => i));
    });

    test('an exception while streaming gets its own clip outside the session',
        () async {
      final source = FakeReplaySource();
      final c = controller()
        ..attach(source)
        ..apply(Mode.stream, maxAgeMs: 600000);
      now = now.add(const Duration(seconds: 3));
      expect(c.flush(30000, 'e1'), isTrue);
      await c.drain();
      final clip = segments().single;
      expect(clip['exceptionId'], 'e1');
      expect(clip.containsKey('sessionId'), isFalse);
      expect(now.difference(source.captures.single.since!).inSeconds, 30);
    });

    test('a slow encoder makes the next segment longer, not a queue', () async {
      final source = SlowReplaySource();
      final c = controller(segmentMs: 20)
        ..attach(source)
        ..apply(Mode.stream, maxAgeMs: 600000);
      for (var i = 0; i < 5; i++) {
        now = now.add(const Duration(seconds: 8));
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
      expect(source.pending, 1, reason: 'one encode at a time');
      source.release();
      now = now.add(const Duration(seconds: 8));
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(source.windows, hasLength(2));
      expect(source.windows[1].$1, source.windows[0].$2);
      expect(source.windows[1].$2.difference(source.windows[1].$1).inSeconds,
          greaterThan(30));
      source.release();
      c.apply(Mode.buffer, maxAgeMs: 600000);
      source.release();
      await c.drain();
    });

    test('a session that is not sampled for replay keeps buffering', () {
      final c = controller()
        ..apply(Mode.stream, maxAgeMs: 600000, sessionSampled: false);
      expect(c.mode, Mode.buffer);
    });

    test('a session outside the replay sample gets no segment when it '
        'follows a streamed one', () async {
      final source = FakeReplaySource();
      final c = controller()
        ..attach(source)
        ..apply(Mode.stream, maxAgeMs: 600000);
      addTearDown(c.stop);
      now = now.add(const Duration(seconds: 4));
      // The session ends in the app (idle, or its longest time): the next
      // touch starts another, which is not sampled. The client tells the
      // controller in this order.
      c.onSessionEnd('s1');
      session = 's2';
      c.onSessionStart();
      now = now.add(const Duration(milliseconds: 1));
      c.apply(Mode.stream, maxAgeMs: 600000, sessionSampled: false);
      await c.drain();
      expect(c.mode, Mode.buffer);
      expect(source.captures.map((capture) => capture.clipId), ['s1_0']);
      expect(segments().map((segment) => segment['sessionId']), ['s1']);
      expect(c.hasReplayFor('s2'), isFalse);
      expect(c.budget.snapshot('s2')['traceway.collection.events'], 0);

      // A session that leaves the sample while it streams (the rate was
      // lowered) still uploads what it recorded since its last segment.
      session = 's3';
      c.onSessionStart();
      c.apply(Mode.stream, maxAgeMs: 600000);
      now = now.add(const Duration(seconds: 3));
      c.apply(Mode.stream, maxAgeMs: 600000, sessionSampled: false);
      await c.drain();
      expect(source.captures.last.clipId, startsWith('s3_'));
    });

    testWidgets('finish cuts the last segment and stops the timer',
        (tester) async {
      final source = FakeReplaySource();
      final c = controller(segmentMs: 8000)
        ..attach(source)
        ..apply(Mode.stream, maxAgeMs: 600000);
      addTearDown(c.stop);
      now = now.add(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 3));
      c.finish('s1');
      final cut = now;
      expect(source.captures.single.until, cut);
      // A flush that takes longer than a segment cuts no second one.
      now = now.add(const Duration(seconds: 20));
      await tester.pump(const Duration(seconds: 20));
      expect(source.captures, hasLength(1));
    });

    test('the wall clock set back: a lookback flush still makes the '
        'session\'s clip', () async {
      final source = FakeReplaySource();
      final c = controller()
        ..attach(source)
        ..apply(Mode.buffer, maxAgeMs: 600000);
      expect(c.flush(30000, null), isTrue);
      // The user, or the network's time, sets the clock back ten minutes:
      // the end of the last clip is, by the clock, still to come.
      now = now.subtract(const Duration(minutes: 10));
      now = now.add(const Duration(seconds: 5));
      expect(c.flush(30000, null), isTrue,
          reason: 'not held back until the clock has caught up');
      await c.drain();
      expect(source.captures, hasLength(2));
      expect(source.captures.last.since,
          now.subtract(const Duration(seconds: 30)));
      expect(source.captures.last.until, now);
      // From then on the clips follow each other again.
      final second = now;
      now = now.add(const Duration(seconds: 5));
      expect(c.flush(30000, null), isTrue);
      await c.drain();
      expect(source.captures.last.since, second);
    });

    test('the wall clock set back: the stream goes on from the next cut',
        () async {
      final source = FakeReplaySource();
      final c = controller()
        ..attach(source)
        ..apply(Mode.stream, maxAgeMs: 600000);
      addTearDown(c.stop);
      now = now.add(const Duration(seconds: 4));
      c.onInactive();
      expect(source.captures, hasLength(1));
      now = now.subtract(const Duration(minutes: 10));
      now = now.add(const Duration(seconds: 4));
      // The window from the last cut to now is empty by the clock; the
      // cursor moves back with it.
      c.onInactive();
      final moved = now;
      now = now.add(const Duration(seconds: 4));
      c.onInactive();
      await c.drain();
      expect(source.captures, hasLength(2));
      expect(source.captures.last.since, moved);
      expect(source.captures.last.until, now);
    });

    test('the last streamed segment belongs to the session that ended',
        () async {
      final source = FakeReplaySource();
      final c = controller()
        ..attach(source)
        ..apply(Mode.stream, maxAgeMs: 600000);
      now = now.add(const Duration(seconds: 4));
      session = null;
      c.onSessionEnd('s1');
      await c.drain();
      expect(segments().single['sessionId'], 's1');
    });

    test('a session stops uploading video once its budget is used', () async {
      final source = FakeReplaySource();
      final c = ReplayController(
        transport: RecordingsTransport(
          url: 'https://h/api/recordings',
          token: 'tok',
          httpClient: MockClient((request) async {
            posts.add(request);
            return http.Response('{}', 200);
          }),
        ),
        sessionId: () => session,
        nextSegmentIndex: () => index++,
        budget: CollectionBudget(maxBytes: 600),
        now: () => now,
      )
        ..attach(source)
        ..apply(Mode.buffer, maxAgeMs: 600000);
      for (var i = 0; i < 4; i++) {
        c.flush(30000, 'e$i');
        now = now.add(const Duration(seconds: 60));
        await c.drain();
      }
      expect(segments(), hasLength(2));
      final snapshot = c.budget.snapshot('s1');
      expect(snapshot['traceway.collection.events'], 2);
      expect(snapshot['traceway.collection.dropped'], 2);
      expect(c.budget.snapshot('s2')['traceway.collection.events'], 0);
    });

    test('a session has replay while its first clip is still encoding',
        () async {
      final source = SlowReplaySource();
      final c = controller()
        ..attach(source)
        ..apply(Mode.buffer, maxAgeMs: 600000);
      expect(c.hasReplayFor('s1'), isFalse);
      expect(c.flush(30000, null), isTrue);
      expect(source.pending, 1);
      expect(c.budget.hasUploaded('s1'), isFalse);
      expect(c.hasReplayFor('s1'), isTrue);
      expect(c.hasReplayFor('s2'), isFalse);
      source.release();
      await c.drain();
      expect(c.hasReplayFor('s1'), isTrue);
      expect(c.budget.hasUploaded('s1'), isTrue);
    });

    test('a clip still being made when the unsent ones are dropped is not '
        'uploaded; the next one is', () async {
      final source = SlowReplaySource();
      final c = controller()
        ..attach(source)
        ..apply(Mode.buffer, maxAgeMs: 600000);
      expect(c.flush(30000, 'e1'), isTrue);
      c.dropUnsent();
      source.release();
      await c.drain();
      expect(posts, isEmpty);

      now = now.add(const Duration(seconds: 60));
      expect(c.flush(30000, 'e2'), isTrue);
      source.release();
      await c.drain();
      expect(segments().single['exceptionId'], 'e2');
    });

    for (final detached in [false, true]) {
      test(
        'off and back on invalidates an unfinished clip (detached: $detached)',
        () async {
          final source = SlowReplaySource();
          final c = controller()
            ..attach(source)
            ..apply(Mode.buffer, maxAgeMs: 600000);
          expect(c.flush(30000, 'before'), isTrue);
          final clears = source.clears;
          if (detached) c.attach(null);
          c.apply(Mode.off, maxAgeMs: 600000);
          c.apply(Mode.buffer, maxAgeMs: 600000);
          if (detached) c.attach(source);
          source.release();
          await c.drain();
          expect(posts, isEmpty);
          expect(c.hasReplayFor('s1'), isFalse);
          expect(source.clears, greaterThan(clears));

          now = now.add(const Duration(seconds: 60));
          expect(c.flush(30000, 'after'), isTrue);
          source.release();
          await c.drain();
          expect(segments().single['exceptionId'], 'after');
        },
      );
    }

    test(
      'a late encode failure cannot retry on a replacement recorder',
      () async {
        final old = SlowReplaySource();
        final replacement = FakeReplaySource();
        final c = controller()
          ..attach(old)
          ..apply(Mode.buffer, maxAgeMs: 600000)
          ..onInactive();
        expect(c.flush(30000, 'before'), isTrue);
        c.attach(replacement);
        old
          ..empty = true
          ..release();
        await c.drain();
        c.onResumed();
        await c.drain();
        expect(replacement.captures, isEmpty);
        expect(posts, isEmpty);
        expect(c.hasReplayFor('s1'), isFalse);
      },
    );

    test(
      'a reattached recorder no longer has the old frames for a retry',
      () async {
        final source = FailingReplaySource()..failures = 1;
        final c = controller()
          ..attach(source)
          ..apply(Mode.buffer, maxAgeMs: 600000)
          ..onInactive();
        expect(c.flush(30000, 'before'), isTrue);
        c.attach(null);
        c.attach(source);
        await c.drain();
        c.onResumed();
        await c.drain();
        expect(source.captures, hasLength(1));
        expect(posts, isEmpty);
      },
    );

    test('stricter privacy drops a clip waiting for its index to be saved',
        () async {
      final store = _DelayedStore();
      final c = controller()
        ..attach(FakeReplaySource())
        ..apply(Mode.buffer, maxAgeMs: 600000);
      c.budget.store = store;
      expect(c.flush(30000, null), isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(store.saving, isTrue);
      expect(c.transport.pending, 0);
      c.dropUnsent();
      store.release.complete();
      await c.drain();
      expect(posts, isEmpty);
    });

    test('stricter privacy drops a failed encode waiting for resume', () async {
      final source = FailingReplaySource()..failures = 1;
      final c = controller()
        ..attach(source)
        ..apply(Mode.buffer, maxAgeMs: 600000)
        ..onInactive();
      expect(c.flush(30000, 'before'), isTrue);
      await c.drain();
      expect(c.hasReplayFor('s1'), isTrue);
      c.dropUnsent();
      c.onResumed();
      await c.drain();
      expect(source.captures, hasLength(1));
      expect(posts, isEmpty);
    });

    test('a clip that encodes to nothing leaves the session without replay',
        () async {
      final source = SlowReplaySource()..empty = true;
      final c = controller()
        ..attach(source)
        ..apply(Mode.buffer, maxAgeMs: 600000);
      source.empty = false;
      expect(c.flush(30000, null), isTrue);
      source.empty = true;
      expect(c.hasReplayFor('s1'), isTrue);
      source.release();
      await c.drain();
      expect(c.hasReplayFor('s1'), isFalse);
    });

    test('inactive cuts the streamed segment while the app is in the '
        'foreground', () async {
      final source = FakeReplaySource();
      final c = controller()
        ..attach(source)
        ..apply(Mode.stream, maxAgeMs: 600000);
      addTearDown(c.stop);
      final started = now;
      now = now.add(const Duration(seconds: 3));
      c.onInactive();
      final cut = now;
      expect(source.captures.single.since, started);
      expect(source.captures.single.until, cut);
      // Nothing was captured since: paused encodes nothing.
      c.onPaused();
      expect(source.captures, hasLength(1));
      // An inactive that passes only made a shorter segment: the next one
      // starts where it ended.
      c.onResumed();
      now = now.add(const Duration(seconds: 2));
      c.onInactive();
      await c.drain();
      expect(source.captures.last.since, cut);
      final uploaded = segments()
        ..sort((a, b) =>
            (a['segmentIndex'] as int).compareTo(b['segmentIndex'] as int));
      expect(uploaded.map((s) => [s['sessionId'], s['segmentIndex']]), [
        ['s1', 0],
        ['s1', 1],
      ]);
    });

    test('a segment that fails to encode while the app is away is made again '
        'on resume, under its session and index', () async {
      final source = FailingReplaySource()..failures = 1;
      final c = controller()
        ..attach(source)
        ..apply(Mode.stream, maxAgeMs: 600000);
      addTearDown(c.stop);
      final started = now;
      now = now.add(const Duration(seconds: 4));
      c.onInactive();
      final cut = now;
      c.onPaused();
      await c.drain();
      expect(source.captures, hasLength(1));
      expect(posts, isEmpty);
      // The session ended in the background: the segment is still its own.
      session = null;
      c.onSessionEnd('s1');
      session = 's2';
      c.onSessionStart();
      c.onResumed();
      await c.drain();
      expect(source.captures, hasLength(2));
      expect(source.captures.last, (clipId: 's1_0', since: started, until: cut));
      final segment = segments().single;
      expect(segment['sessionId'], 's1');
      expect(segment['segmentIndex'], 0);
      expect(index, 1, reason: 'the retry takes no new index');
      expect(c.budget.snapshot('s1')['traceway.collection.events'], 1);
      expect(c.budget.snapshot('s2')['traceway.collection.events'], 0);
    });

    test('an exception clip that throws while the app is away is made again '
        'on resume', () async {
      final source = FailingReplaySource()
        ..failures = 1
        ..throws = true;
      final c = controller()
        ..attach(source)
        ..apply(Mode.buffer, maxAgeMs: 600000);
      c.onInactive();
      expect(c.flush(30000, 'e1'), isTrue);
      await c.drain();
      expect(posts, isEmpty);
      c.onResumed();
      await c.drain();
      expect(source.captures.map((c) => c.clipId), ['e1', 'e1']);
      expect(source.captures[1].since, source.captures[0].since);
      expect(source.captures[1].until, source.captures[0].until);
      final clip = segments().single;
      expect(clip['exceptionId'], 'e1');
      expect(clip['segmentIndex'], 0);
    });

    test('only a clip that fails while the app is away is made again',
        () async {
      final source = FailingReplaySource()..failures = 1;
      final c = controller()
        ..attach(source)
        ..apply(Mode.stream, maxAgeMs: 600000);
      addTearDown(c.stop);
      // Fails in the foreground: lost, as before.
      now = now.add(const Duration(seconds: 2));
      expect(c.flush(30000, null), isTrue);
      await c.drain();
      // Encodes while away: uploaded once.
      now = now.add(const Duration(seconds: 2));
      c.onInactive();
      c.onPaused();
      await c.drain();
      c.onResumed();
      await c.drain();
      expect(source.captures.map((c) => c.clipId), ['s1_0', 's1_1']);
      expect(segments().single['segmentIndex'], 1);
    });

    test('at most a few failed clips wait for the app, each made once more',
        () async {
      session = null;
      final source = FailingReplaySource()
        ..failures = 100
        ..throws = true;
      final c = controller()
        ..attach(source)
        ..apply(Mode.buffer, maxAgeMs: 600000);
      c.onInactive();
      for (var i = 0; i < 5; i++) {
        now = now.add(const Duration(seconds: 1));
        expect(c.flush(30000, 'e$i'), isTrue);
      }
      await c.drain();
      expect(source.captures, hasLength(5));
      // Back, and away again before the retries fail: they are not kept
      // for another try.
      c.onResumed();
      c.onInactive();
      await c.drain();
      expect(source.captures.skip(5).map((c) => c.clipId), ['e2', 'e3', 'e4']);
      c.onResumed();
      await c.drain();
      expect(source.captures, hasLength(8));
      expect(posts, isEmpty);
    });

    test('a clip waiting for the app to come back is replay for its session',
        () async {
      final source = FailingReplaySource()..failures = 2;
      final c = controller()
        ..attach(source)
        ..apply(Mode.buffer, maxAgeMs: 600000);
      c.onInactive();
      expect(c.flush(30000, null), isTrue);
      await c.drain();
      expect(c.budget.hasUploaded('s1'), isFalse);
      expect(c.hasReplayFor('s1'), isTrue);
      expect(c.hasReplayFor('s2'), isFalse);
      // Its retry fails too: nothing is left for the session.
      c.onResumed();
      expect(c.hasReplayFor('s1'), isTrue, reason: 'encoding again');
      await c.drain();
      expect(source.captures, hasLength(2));
      expect(c.hasReplayFor('s1'), isFalse);
    });

    test('off stops the source, clears frames and refuses to flush', () async {
      final source = FakeReplaySource();
      final c = controller()
        ..attach(source)
        ..apply(Mode.buffer, maxAgeMs: 600000);
      expect(source.running, isTrue);
      c.apply(Mode.off, maxAgeMs: 600000);
      expect(source.running, isFalse);
      expect(source.clears, greaterThan(0));
      expect(c.flush(30000, 'e1'), isFalse);
      await c.drain();
      expect(posts, isEmpty);
    });

    test('onSessionEnd caps the final segment at untilMs on idle expiry',
        () async {
      final source = FakeReplaySource();
      final started = now;
      final c = controller()
        ..attach(source)
        ..apply(Mode.stream, maxAgeMs: 600000);
      final endedAt = started.add(const Duration(seconds: 5));
      // 15 minutes later when the idle expiry check runs.
      now = started.add(const Duration(minutes: 15, seconds: 5));
      await c.onSessionEnd('s1', untilMs: endedAt.millisecondsSinceEpoch);
      await c.drain();
      expect(source.captures, hasLength(1));
      expect(source.captures.single.since, started);
      expect(source.captures.single.until, endedAt);

      // If the cursor already reached or passed untilMs, no overlapping
      // segment is cut.
      source.captures.clear();
      c.onSessionStart();
      c.apply(Mode.stream, maxAgeMs: 600000);
      final beforeStart = now.subtract(const Duration(seconds: 1));
      final pending =
          c.onSessionEnd('s1', untilMs: beforeStart.millisecondsSinceEpoch);
      expect(pending, isNull);
      expect(source.captures, isEmpty);
    });
  });
}

class _VideoSource extends FakeReplaySource {
  @override
  Future<SessionRecordingPayload> captureRecording(
    String clipId, {
    DateTime? since,
    DateTime? until,
  }) async => _VideoPayload(clipId);
}

// An add-on implementing the exported interface should not need to know
// how to remove pictures from a wireframe.
class _VideoPayload implements SessionRecordingPayload {
  _VideoPayload(this.clipId);
  @override
  final String clipId;
  @override
  final events = const [
    {'type': 'flutter_video', 'data': 'AAECAw==', 'format': 'mp4'},
  ];
  @override
  final pictures = const <int, int>{};
  @override
  int? get approxBytes => null;
  @override
  DateTime? get startedAt => null;
  @override
  DateTime? get endedAt => null;
}

class _DelayedStore extends StateStore {
  _DelayedStore() : super(null);
  final release = Completer<void>();
  bool saving = false;

  @override
  bool get persistent => true;

  @override
  Future<void> flush() async {
    saving = true;
    await super.flush();
    await release.future;
  }
}

/// Encodes only when told to, like a device too slow for its encoder.
class SlowReplaySource extends FakeReplaySource {
  final List<(DateTime, DateTime)> windows = [];
  final List<Completer<void>> _waiting = [];
  int get pending => _waiting.length;

  void release() {
    for (final waiting in List.of(_waiting)) {
      waiting.complete();
    }
    _waiting.clear();
  }

  @override
  Future<SessionRecordingPayload?> captureRecording(
    String clipId, {
    DateTime? since,
    DateTime? until,
  }) async {
    windows.add((since!, until!));
    final waiting = Completer<void>();
    _waiting.add(waiting);
    await waiting.future;
    return super.captureRecording(clipId, since: since, until: until);
  }
}

/// Fails the next [failures] encodes, by coming back empty or, with
/// [throws], by throwing: like the platform encoder in the background on
/// iOS.
class FailingReplaySource extends FakeReplaySource {
  int failures = 0;
  bool throws = false;

  @override
  Future<SessionRecordingPayload?> captureRecording(
    String clipId, {
    DateTime? since,
    DateTime? until,
  }) async {
    final clip =
        await super.captureRecording(clipId, since: since, until: until);
    if (failures <= 0) return clip;
    failures--;
    if (throws) throw StateError('encoder session invalidated');
    return null;
  }
}
