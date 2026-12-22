import 'dart:convert';
import 'dart:io';

import 'package:dartastic_opentelemetry/dartastic_opentelemetry.dart';
import 'package:dartastic_opentelemetry/proto/opentelemetry_proto_dart.dart'
    as proto;
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:traceway/src/traceway_client.dart';
import 'package:traceway/src/traceway_options.dart';

import 'support.dart';

// An app on a phone is rarely shut down: it goes to the background and the
// system kills it there, so `shutdown()` and the session's own end never
// run. These tests take that path. What the session used reaches the server
// before the kill, and the next launch closes the session the kill left
// open (field-test findings flutter-001 and flutter-002).

const _withReplay = TracewayOptions(remoteConfig: false, screenCapture: true);

int _ms(LogRecord record) => record.timestamp!.toInt() ~/ 1000000;

Iterable<LogRecord> _of(Harness h, String event, String session) =>
    h.named(event).where((r) => attr(r, 'session.id') == session);

/// The `app.memory.peak` observations [h] posted.
List<double> _memoryPeaks(Harness h) => [
      for (final post in h.requestsTo('/api/otel/v1/metrics'))
        for (final rm in proto.ExportMetricsServiceRequest.fromBuffer(
                otlpBody(post))
            .resourceMetrics)
          for (final sm in rm.scopeMetrics)
            for (final m in sm.metrics)
              if (m.name == 'app.memory.peak')
                for (final p in m.exponentialHistogram.dataPoints) p.sum,
    ];

Map<String, dynamic> _read(File file) =>
    jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;

void main() {
  late Directory dir;
  late File state;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('traceway_killed');
    state = File('${dir.path}/state.json');
  });

  tearDown(() async {
    await TracewayClient.resetForTest();
    await dir.delete(recursive: true);
  });

  /// A session that uploaded one replay clip, so its counters are not 0.
  Future<(Harness, String)> sessionWithReplay() async {
    final h = await startHarness(options: _withReplay, stateDirectory: dir);
    h.client.replaySource = FakeReplaySource();
    final session = h.client.currentSessionId!;
    h.client.captureException(StateError('boom'));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await h.client.replay.drain();
    expect(h.requestsTo('/api/recordings'), hasLength(1));
    return (h, session);
  }

  void toBackground(Harness h) {
    h.client.didChangeAppLifecycleState(AppLifecycleState.inactive);
    h.client.didChangeAppLifecycleState(AppLifecycleState.hidden);
    h.client.didChangeAppLifecycleState(AppLifecycleState.paused);
  }

  group('leaving on a desktop, where an app is only ever inactive and hidden',
      () {
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    /// The names of the metrics [h] posted.
    Set<String> posted(Harness h) => {
          for (final post in h.requestsTo('/api/otel/v1/metrics'))
            for (final rm in proto.ExportMetricsServiceRequest.fromBuffer(
                    otlpBody(post))
                .resourceMetrics)
              for (final sm in rm.scopeMetrics)
                for (final m in sm.metrics) m.name,
        };

    /// Waits for [done], which the leaving work reaches through the disk
    /// and the event loop; fails after 5 s instead of waiting for ever.
    Future<void> eventually(bool Function() done) async {
      final watch = Stopwatch()..start();
      while (!done() && watch.elapsed < const Duration(seconds: 5)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    bool left(Harness h) =>
        posted(h).contains('cart.add') &&
        File('${dir.path}/buffer.json').existsSync();

    for (final platform in [
      TargetPlatform.linux,
      TargetPlatform.macOS,
      TargetPlatform.windows,
    ]) {
      test('${platform.name}: a hidden window sends the metrics and saves '
          'the buffer', () async {
        debugDefaultTargetPlatformOverride = platform;
        final h = await startHarness(stateDirectory: dir);
        h.client.recordCount('cart.add');
        h.client.recordLog('before the window was minimized');
        // Minimized, or on a desktop that is not shown: Flutter never says
        // paused or detached here.
        h.client.didChangeAppLifecycleState(AppLifecycleState.inactive);
        h.client.didChangeAppLifecycleState(AppLifecycleState.hidden);
        await eventually(() => left(h));
        expect(posted(h), contains('cart.add'),
            reason: 'the run\'s metrics leave when the window is hidden');
        final buffer = _read(File('${dir.path}/buffer.json'));
        expect(jsonEncode(buffer), isNot(equals('{}')));
      });
    }

    test('on a phone hidden is only a step on the way to paused', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final h = await startHarness(stateDirectory: dir);
      h.client.recordCount('cart.add');
      h.client.recordLog('before the app left');
      h.client.didChangeAppLifecycleState(AppLifecycleState.inactive);
      h.client.didChangeAppLifecycleState(AppLifecycleState.hidden);
      await pumpEventQueue();
      expect(posted(h), isNot(contains('cart.add')));
      expect(File('${dir.path}/buffer.json').existsSync(), isFalse);
      h.client.didChangeAppLifecycleState(AppLifecycleState.paused);
      await eventually(() => left(h));
      expect(left(h), isTrue);
      // Once: the payload is not sent again by a later step.
      final posts = h.requestsTo('/api/otel/v1/metrics').length;
      h.client.didChangeAppLifecycleState(AppLifecycleState.detached);
      await pumpEventQueue();
      expect(h.requestsTo('/api/otel/v1/metrics'), hasLength(posts));
    });
  });

  test('going to the background sends what replay used so far', () async {
    final (h, session) = await sessionWithReplay();
    toBackground(h);
    // Nothing calls flush: going to the background sends what is queued.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final updates = _of(h, 'traceway.session.update', session).toList();
    expect(updates, isNotEmpty,
        reason: 'without it the server keeps what session.start said: '
            'no events, no bytes');
    expect(attr(updates.last, 'traceway.collection.events'), 1);
    expect(attr(updates.last, 'traceway.collection.bytes'), greaterThan(256));
    expect(attr(updates.last, 'traceway.replay.image_bytes'), 0);

    // The counters and the memory peak are stored with the session, for the
    // launch after a kill.
    final disk = _read(state);
    expect(disk['session']['id'], session);
    expect(disk['budget']['sessionId'], session);
    expect(disk['budget']['events'], 1);
    final memory =
        disk.entries.singleWhere((e) => e.key.startsWith('metricsMemory:'));
    expect(memory.value['s'], session);
    expect(memory.value['b'], greaterThan(0));
  });

  test('leaving the foreground is the session\'s last activity', () async {
    final (h, session) = await sessionWithReplay();
    h.client.markActivity();
    final tapped = DateTime.now().millisecondsSinceEpoch;
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final left = DateTime.now().millisecondsSinceEpoch;
    toBackground(h);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    // A session the app is killed in ends when it left, after its last
    // replay segment, not at the last tap.
    final stored = _read(state)['session'] as Map;
    expect(stored['id'], session);
    expect(stored['lastActivityMs'], greaterThanOrEqualTo(left));
    expect((stored['lastActivityMs'] as int) - tapped,
        greaterThanOrEqualTo(200));
  });

  test(
      'leaving starts at inactive: a slow device stopped before paused '
      'still ends the session then, with its memory peak', () async {
    final (h, session) = await sessionWithReplay();
    h.client.markActivity();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final left = DateTime.now().millisecondsSinceEpoch;
    h.client.didChangeAppLifecycleState(AppLifecycleState.inactive);
    // Stopped here, before paused.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final disk = _read(state);
    expect(disk['session']['id'], session);
    expect(disk['session']['lastActivityMs'], greaterThanOrEqualTo(left));
    final memory =
        disk.entries.singleWhere((e) => e.key.startsWith('metricsMemory:'));
    expect(memory.value['s'], session);
    expect(_of(h, 'traceway.session.update', session), isNotEmpty);
  });

  test('the next segment index survives a kill as soon as the upload finishes',
      () async {
    final first = await startHarness(options: _withReplay, stateDirectory: dir);
    first.client.replaySource = FakeReplaySource();
    final session = first.client.currentSessionId!;
    await first.client.flush();
    expect(_read(state)['session']['segmentIndex'], 0);

    expect(first.client.replay.flush(10000, null), isTrue);
    await first.client.replay.drain();
    expect(first.requestsTo('/api/recordings'), hasLength(1));
    // Take the disk state immediately, before the next delayed state write.
    final disk = _read(state);
    await TracewayClient.resetForTest();
    state.writeAsStringSync(jsonEncode(disk));
    final second = await startHarness(options: _withReplay, stateDirectory: dir);
    final source = FakeReplaySource();
    second.client.replaySource = source;
    expect(second.client.currentSessionId, session);
    expect(second.client.replay.flush(10000, null), isTrue);
    await second.client.replay.drain();
    expect(source.captures.single.clipId, '${session}_1');
    final counters = second.client.replay.budget.snapshot(session);
    expect(counters['traceway.collection.events'], 2);
  });

  test('a flush sends the counters, and only when they changed', () async {
    final (h, session) = await sessionWithReplay();
    await h.client.flush();
    final updates = _of(h, 'traceway.session.update', session).toList();
    expect(updates, isNotEmpty);
    expect(attr(updates.last, 'traceway.collection.events'), 1);
    await h.client.flush();
    expect(_of(h, 'traceway.session.update', session),
        hasLength(updates.length));
  });

  test(
      'the next launch after the session expired ends it, with its counters '
      'and memory peak, before the new session starts', () async {
    final (first, session) = await sessionWithReplay();
    toBackground(first);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    // The system kills the app in the background: what is on disk now is all
    // the next launch has.
    final disk = _read(state);
    await TracewayClient.resetForTest();
    // The app is opened again 20 minutes later; the session expired meanwhile.
    const away = 20 * 60 * 1000;
    final stored = Map<String, dynamic>.from(disk['session'] as Map);
    final startedAt = (stored['startedAtMs'] as int) - away;
    final lastActivity = (stored['lastActivityMs'] as int) - away;
    disk['session'] = {
      ...stored,
      'startedAtMs': startedAt,
      'lastActivityMs': lastActivity,
    };
    state.writeAsStringSync(jsonEncode(disk));
    final memory = disk.entries
        .singleWhere((e) => e.key.startsWith('metricsMemory:'))
        .value as Map;

    final next = await startHarness(options: _withReplay, stateDirectory: dir);
    await next.client.flush();
    final ends = _of(next, 'session.end', session).toList();
    expect(ends, hasLength(1),
        reason: 'the SDK closes the session the kill left open, instead of '
            'leaving it to the server 15 minutes after its last data');
    final end = ends.single;
    expect(_ms(end), lastActivity);
    expect(attr(end, 'traceway.session.started_at'), startedAt);
    expect(attr(end, 'traceway.collection.events'), 1);
    expect(attr(end, 'traceway.collection.bytes'), disk['budget']['bytes']);
    expect(attr(end, 'traceway.replay.image_bytes'), 0);

    final current = next.client.currentSessionId;
    expect(current, isNot(session));
    expect(attr(next.named('session.start').single, 'session.id'), current);
    expect(next.eventNames.indexOf('session.end'),
        lessThan(next.eventNames.indexOf('session.start')));
    expect(_memoryPeaks(next), [memory['b']]);
  });

  /// Moves the stored session [by] ms into the past, as if the app had not
  /// run for that long.
  void age(int by) {
    final disk = _read(state);
    final stored = Map<String, dynamic>.from(disk['session'] as Map);
    disk['session'] = {
      ...stored,
      'startedAtMs': (stored['startedAtMs'] as int) - by,
      'lastActivityMs': (stored['lastActivityMs'] as int) - by,
    };
    state.writeAsStringSync(jsonEncode(disk));
  }

  test('an expired session keeps its own attributes across account changes',
      () async {
    final first = await startHarness(
        options: const TracewayOptions(
            remoteConfig: false, attributes: {'user.id': 'ada'}),
        stateDirectory: dir);
    final session = first.client.currentSessionId!;
    first.client.setAttribute('account.plan', 'basic');
    toBackground(first);
    await first.client.flush();
    final disk = _read(state);
    await TracewayClient.resetForTest();
    state.writeAsStringSync(jsonEncode(disk));
    age(20 * 60 * 1000);

    final next = await startHarness(
        options: const TracewayOptions(remoteConfig: false, attributes: {
          'user.id': 'grace',
          'user.email': 'grace@example.com',
        }),
        stateDirectory: dir);
    await next.client.flush();
    final end = _of(next, 'session.end', session).single;
    expect(attr(end, 'user.id'), 'ada');
    expect(attr(end, 'account.plan'), 'basic');
    expect(attr(end, 'user.email'), isNull);
    final start = next.named('session.start').single;
    expect(attr(start, 'user.id'), 'grace');
    expect(attr(start, 'user.email'), 'grace@example.com');
    expect(attr(start, 'account.plan'), isNull);
  });

  test('shutdown after expiry ends the session at its last activity', () async {
    TracewayClient.sessionInactivityOverride = const Duration(milliseconds: 100);
    addTearDown(() => TracewayClient.sessionInactivityOverride = null);
    final h = await startHarness(stateDirectory: dir);
    final session = h.client.currentSessionId!;
    final idleSince = DateTime.now().millisecondsSinceEpoch;
    // The 30-second periodic check has not fired yet.
    await Future<void>.delayed(const Duration(milliseconds: 150));
    await h.client.shutdown();
    final end = _of(h, 'session.end', session).single;
    expect(_ms(end), lessThanOrEqualTo(idleSince));
    expect(_read(state)['session'], isNull);
  });

  test('a session shutdown ended is not ended again by a later launch',
      () async {
    final h = await startHarness(options: _withReplay, stateDirectory: dir);
    final session = h.client.currentSessionId!;
    await TracewayClient.resetForTest();
    expect(_of(h, 'session.end', session), hasLength(1));
    age(20 * 60 * 1000);
    final next = await startHarness(options: _withReplay, stateDirectory: dir);
    await next.client.flush();
    expect(_of(next, 'session.end', session), isEmpty);
    expect(next.client.currentSessionId, isNot(session));
  });

  test(
      'a launch that reports no sessions still ends the one an earlier '
      'launch reported', () async {
    final (first, session) = await sessionWithReplay();
    toBackground(first);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final disk = _read(state);
    await TracewayClient.resetForTest();
    state.writeAsStringSync(jsonEncode(disk));
    age(20 * 60 * 1000);
    final next = await startHarness(
        options: const TracewayOptions(remoteConfig: false, sessions: false),
        stateDirectory: dir);
    await next.client.flush();
    final end = _of(next, 'session.end', session).single;
    expect(attr(end, 'traceway.collection.events'), 1);
    expect(next.named('session.start'), isEmpty);
  });

  test('enabling sessions does not report an earlier opted-out session',
      () async {
    final first = await startHarness(
        options: const TracewayOptions(remoteConfig: false, sessions: false),
        stateDirectory: dir);
    final session = first.client.currentSessionId!;
    await first.client.flush();
    final disk = _read(state);
    await TracewayClient.resetForTest();
    state.writeAsStringSync(jsonEncode(disk));
    age(20 * 60 * 1000);
    final next = await startHarness(stateDirectory: dir);
    await next.client.flush();
    expect(_of(next, 'session.end', session), isEmpty);
    expect(next.named('session.start'), hasLength(1));
  });

  test('a quick restart with reporting off closes only the reported activity',
      () async {
    final first = await startHarness(
        options: const TracewayOptions(
            remoteConfig: false, attributes: {'user.id': 'ada'}),
        stateDirectory: dir);
    final session = first.client.currentSessionId!;
    toBackground(first);
    await first.client.flush();
    final disk = _read(state);
    await TracewayClient.resetForTest();
    state.writeAsStringSync(jsonEncode(disk));
    age(60 * 1000);
    final lastActivity = _read(state)['session']['lastActivityMs'];

    final next = await startHarness(
        options: const TracewayOptions(
            remoteConfig: false,
            sessions: false,
            attributes: {'user.id': 'grace', 'region': 'west'}),
        stateDirectory: dir);
    expect(next.client.currentSessionId, session);
    next.client.markActivity();
    await next.client.shutdown();

    expect(next.named('session.start'), isEmpty);
    expect(next.named('traceway.session.update'), isEmpty);
    final end = _of(next, 'session.end', session).single;
    expect(_ms(end), lastActivity);
    expect(attr(end, 'user.id'), 'ada');
    expect(attr(end, 'region'), isNull);
    expect(_read(state)['openSession'], isNull);
  });

  test('turning reporting on starts at opt-in even on a quick restart',
      () async {
    const disabled = TracewayOptions(remoteConfig: false, sessions: false);
    final first = await startHarness(options: disabled, stateDirectory: dir);
    final unreported = first.client.currentSessionId!;
    await first.client.shutdown();

    final second = await startHarness(options: disabled, stateDirectory: dir);
    expect(second.client.currentSessionId, unreported);
    await second.client.shutdown();
    age(60 * 1000);

    final enabledAt = DateTime.now().millisecondsSinceEpoch;
    final next = await startHarness(stateDirectory: dir);
    await next.client.flush();
    expect(next.client.currentSessionId, isNot(unreported));
    final start = next.named('session.start').single;
    expect(_ms(start), greaterThanOrEqualTo(enabledAt));
    expect(attr(start, 'session.id'), next.client.currentSessionId);
    expect(_of(next, 'session.end', unreported), isEmpty);
    expect(_of(next, 'traceway.session.update', unreported), isEmpty);
  });

  test('a shorter inactivity timeout ends a killed session sooner',
      () async {
    TracewayClient.sessionInactivityOverride =
        const Duration(milliseconds: 400);
    addTearDown(() => TracewayClient.sessionInactivityOverride = null);
    final first = await startHarness(stateDirectory: dir);
    final session = first.client.currentSessionId!;
    toBackground(first);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final disk = _read(state);
    await TracewayClient.resetForTest();
    state.writeAsStringSync(jsonEncode(disk));
    await Future<void>.delayed(const Duration(milliseconds: 500));
    final next = await startHarness(stateDirectory: dir);
    await next.client.flush();
    expect(_of(next, 'session.end', session), hasLength(1));
    expect(next.client.currentSessionId, isNot(session));
  });
}
