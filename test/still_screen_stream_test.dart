// Stream mode on a screen that does not change: the first segment goes up,
// then nothing until something is captured again, as the browser SDK sends
// nothing for an idle page.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:traceway/src/core/settings.dart';
import 'package:traceway/src/replay/recordings_transport.dart';
import 'package:traceway/src/replay/replay_controller.dart';
import 'package:traceway/src/wireframe/wireframe_recorder.dart';

void main() {
  testWidgets(
      'a still screen uploads its first segment only; a change afterwards '
      'uploads one segment that plays on its own', (tester) async {
    final posts = <http.Request>[];
    List<Map<String, dynamic>> segments() => [
          for (final post in posts)
            for (final segment
                in (jsonDecode(utf8.decode(gzip.decode(post.bodyBytes)))
                    as Map)['segments'] as List)
              (segment as Map).cast<String, dynamic>(),
        ];

    final key = GlobalKey();
    final label = ValueNotifier('still');
    await tester.pumpWidget(RepaintBoundary(
      key: key,
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: ValueListenableBuilder<String>(
          valueListenable: label,
          builder: (_, text, __) => Text(text),
        ),
      ),
    ));

    final t0 = DateTime.utc(2026, 1, 1, 12);
    var now = t0;
    var index = 0;
    final recorder =
        WireframeRecorder(rootKey: key, maxFrames: 40, now: () => now);
    final controller = ReplayController(
      transport: RecordingsTransport(
        url: 'https://h/api/recordings',
        token: 'tok',
        httpClient: MockClient((request) async {
          posts.add(request);
          return http.Response('{}', 200);
        }),
      ),
      sessionId: () => 's1',
      nextSegmentIndex: () => index++,
      segmentMs: 10000,
      now: () => now,
    )
      ..attach(recorder)
      ..apply(Mode.stream, maxAgeMs: 600000);

    /// The app's clock and its timers move together; a frame is drawn
    /// every 100 ms, as an app that repaints without changing does.
    Future<void> run(Duration time) async {
      for (var ms = 0; ms < time.inMilliseconds; ms += 100) {
        now = now.add(const Duration(milliseconds: 100));
        tester.binding.scheduleFrame();
        await tester.pump(const Duration(milliseconds: 100));
      }
      // The uploads' bodies are made in the real event loop.
      await tester.runAsync(controller.drain);
    }

    // One minute of a screen that does not change: 6 segment windows.
    await run(const Duration(seconds: 60));
    expect(recorder.bufferedFrameCount, 1);
    expect(segments(), hasLength(1),
        reason: 'a still screen is uploaded once, not every 10 s');
    expect(segments().single['segmentIndex'], 0);

    // Something changes in the 7th window.
    await run(const Duration(seconds: 5));
    label.value = 'changed';
    await run(const Duration(seconds: 5));
    expect(segments(), hasLength(2));
    final second = segments().last;
    // The next index: the windows left out are not gaps in the numbering.
    expect(second['segmentIndex'], 1);
    final events = (second['events'] as List).cast<Map<String, dynamic>>();
    // It starts with the screen as it was when its window started, whole,
    // and the change follows as a mutation.
    expect(events.where((e) => e['type'] == 2), hasLength(1));
    expect(events.where((e) => e['type'] == 3), isNotEmpty);
    expect(DateTime.parse(second['startedAt'] as String),
        t0.add(const Duration(seconds: 60)));
    expect(jsonEncode(events), contains('changed'));

    // Still again: nothing more.
    await run(const Duration(seconds: 30));
    expect(segments(), hasLength(2));
    controller.stop();
  });

  testWidgets(
      'leaving a screen at rest uploads the app going to the background, '
      'once', (tester) async {
    final posts = <http.Request>[];
    List<Map<String, dynamic>> segments() => [
          for (final post in posts)
            for (final segment
                in (jsonDecode(utf8.decode(gzip.decode(post.bodyBytes)))
                    as Map)['segments'] as List)
              (segment as Map).cast<String, dynamic>(),
        ]..sort((a, b) =>
            (a['segmentIndex'] as int).compareTo(b['segmentIndex'] as int));
    bool away(Map<String, dynamic> segment) =>
        jsonEncode(segment['events']).contains('App in the background');

    final key = GlobalKey();
    final label = ValueNotifier('still');
    await tester.pumpWidget(RepaintBoundary(
      key: key,
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: ValueListenableBuilder<String>(
          valueListenable: label,
          builder: (_, text, __) => Text(text),
        ),
      ),
    ));

    final t0 = DateTime.utc(2026, 1, 1, 12);
    var now = t0;
    var index = 0;
    final recorder =
        WireframeRecorder(rootKey: key, maxFrames: 40, now: () => now);
    final controller = ReplayController(
      transport: RecordingsTransport(
        url: 'https://h/api/recordings',
        token: 'tok',
        httpClient: MockClient((request) async {
          posts.add(request);
          return http.Response('{}', 200);
        }),
      ),
      sessionId: () => 's1',
      nextSegmentIndex: () => index++,
      segmentMs: 10000,
      now: () => now,
    )
      ..attach(recorder)
      ..apply(Mode.stream, maxAgeMs: 600000);
    addTearDown(() {
      controller.stop();
      tester.binding
          .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });

    Future<void> run(Duration time) async {
      for (var ms = 0; ms < time.inMilliseconds; ms += 100) {
        now = now.add(const Duration(milliseconds: 100));
        tester.binding.scheduleFrame();
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.runAsync(controller.drain);
    }

    /// The app leaves as Flutter tells its observers: inactive, hidden and
    /// paused one after the other, [apart] between them (none on most
    /// devices: the binding makes up the steps in one turn). The client
    /// calls the controller on inactive and on paused.
    Future<void> leave({Duration apart = Duration.zero}) async {
      tester.binding
          .handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      controller.onInactive();
      now = now.add(apart);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      now = now.add(apart);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      controller.onPaused();
      await tester.runAsync(controller.drain);
    }

    Future<void> comeBack() async {
      tester.binding
          .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      controller.onResumed();
      await run(const Duration(seconds: 10));
    }

    // The first segment, then a screen that stays as it is.
    await run(const Duration(seconds: 25));
    expect(segments(), hasLength(1));
    expect(away(segments().single), isFalse);

    // Nothing changed since the last segment, and the app leaves.
    final left = now;
    await leave();
    expect(segments().where(away), hasLength(1),
        reason: 'the replay shows the app going to the background');
    final gone = segments().last;
    expect(gone['segmentIndex'], 1);
    expect(DateTime.parse(gone['endedAt'] as String).isAfter(left), isTrue);
    final events = (gone['events'] as List).cast<Map<String, dynamic>>();
    expect(events.first['type'], 4, reason: 'it plays on its own');
    expect(events[1]['type'], 2);

    // Away for a minute: the timer finds nothing new.
    for (var i = 0; i < 6; i++) {
      now = now.add(const Duration(seconds: 10));
      await tester.pump(const Duration(seconds: 10));
    }
    await tester.runAsync(controller.drain);
    expect(segments(), hasLength(2));

    // Back: the next segment starts with the screen, not with the away
    // screen.
    await comeBack();
    expect(segments(), hasLength(3));
    expect(away(segments().last), isFalse);
    expect(jsonEncode(segments().last['events']), contains('still'));

    // A change, cut as the app goes inactive, and the steps a moment
    // apart: the away screen still goes up, after that segment.
    label.value = 'changed';
    await run(const Duration(seconds: 2));
    await leave(apart: const Duration(milliseconds: 3));
    expect(segments().where(away), hasLength(2));
    expect(away(segments().last), isTrue);
    expect([for (final s in segments()) s['segmentIndex']],
        List.generate(segments().length, (i) => i));

    // And with the change cut in the same moment the app leaves.
    await comeBack();
    final before = segments().length;
    label.value = 'changed again';
    await run(const Duration(seconds: 2));
    await leave();
    expect(segments().length, greaterThan(before));
    expect(away(segments().last), isTrue,
        reason: 'the session\'s last segment ends with the app away');
    expect(segments().where(away), hasLength(3));

    // On a desktop a hidden window is the last the app hears, and the
    // client, the older observer, hears it before the recorder does.
    await comeBack();
    await run(const Duration(seconds: 10));
    final settled = segments().length;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    controller.onInactive();
    controller.onPaused();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.runAsync(controller.drain);
    expect(segments(), hasLength(settled + 1));
    expect(away(segments().last), isTrue);
    expect(recorder.bufferedFrameCount,
        lessThanOrEqualTo(40)); // the away frame was added once
    // Hidden for a minute: nothing more.
    for (var i = 0; i < 6; i++) {
      now = now.add(const Duration(seconds: 10));
      await tester.pump(const Duration(seconds: 10));
    }
    await tester.runAsync(controller.drain);
    expect(segments(), hasLength(settled + 1));
  });
}
