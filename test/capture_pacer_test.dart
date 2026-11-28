import 'dart:convert';
import 'dart:isolate';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:traceway/src/replay/replay_source.dart';
import 'package:traceway/src/traceway_client.dart';
import 'package:traceway/src/traceway_options.dart';
import 'package:traceway/src/wireframe/capture_pacer.dart';
import 'package:traceway/src/wireframe/vnode.dart';
import 'package:traceway/src/wireframe/wireframe_capture.dart';
import 'package:traceway/src/wireframe/wireframe_clip.dart';
import 'package:traceway/src/wireframe/wireframe_recorder.dart';

import 'support.dart';

/// A clock and timers that move only when the test says so.
class _Clock {
  int now = 0;
  int _seq = 0;
  final List<(int, int, void Function())> _due = [];

  void Function() schedule(int delayMs, void Function() callback) {
    final entry = (now + delayMs, _seq++, callback);
    _due.add(entry);
    return () => _due.remove(entry);
  }

  /// Runs every timer due until [until], in order, with the clock at each.
  void advanceTo(int until) {
    while (true) {
      _due.sort((a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2));
      if (_due.isEmpty || _due.first.$1 > until) break;
      final next = _due.removeAt(0);
      now = next.$1;
      next.$3();
    }
    now = until;
  }
}

CapturePacer _pacer(_Clock clock, int Function() read, {int fps = 5}) =>
    CapturePacer(
        fps: fps, read: read, nowMs: () => clock.now, schedule: clock.schedule)
      ..start();

List<int> _gaps(List<int> starts) =>
    [for (var i = 1; i < starts.length; i++) starts[i] - starts[i - 1]];

WireframeFrame _frame(int i, DateTime at) => WireframeFrame(
      VNode.element(screenNodeId, 'div', const {
        'id': 'tw',
        'style': 'width:400px;height:800px',
      }, [
        VNode.element(100, 'div', {'style': 'top:${i * 10}px'},
            [VNode.text(101, 'row $i')]),
      ]),
      const Size(400, 800),
      at,
    );

/// A replay source that reports pacing, as the wireframe recorder does.
class _PacedSource extends FakeReplaySource implements CaptureStatsSource {
  int resets = 0;

  @override
  Map<String, Object> get captureAttributes => const {
        'traceway.replay.capture_rate': 4.8,
        'traceway.replay.captures': 12,
        'traceway.replay.dropped_captures': 3,
        'traceway.replay.capture_ui_ms': 2.1,
        'traceway.replay.capture_total_ms': 2.4,
      };

  @override
  void resetCaptureStats() => resets++;
}

void main() {
  group('CapturePacer, on a fake clock', () {
    test('never starts more than 5 captures a second', () {
      final clock = _Clock();
      final starts = <int>[];
      late CapturePacer pacer;
      // The screen changes all the time.
      pacer = _pacer(clock, () {
        starts.add(clock.now);
        pacer.markDirty();
        return 1000;
      }, fps: 60);
      pacer.markDirty();
      clock.advanceTo(10000);
      expect(starts.length, inInclusiveRange(50, 51));
      expect(_gaps(starts).every((gap) => gap >= 200), isTrue);
      for (final start in starts) {
        expect(starts.where((s) => s >= start && s < start + 1000).length,
            lessThanOrEqualTo(5));
      }
      expect(pacer.stats.medianRate, 5.0);
    });

    test('captures nothing while the screen is clean', () {
      final clock = _Clock();
      final starts = <int>[];
      final pacer = _pacer(clock, () {
        starts.add(clock.now);
        return 1000;
      });
      clock.advanceTo(3000);
      expect(starts, isEmpty);
      pacer.markDirty();
      clock.advanceTo(6000);
      expect(starts, [3000]);
      expect(pacer.settled, isTrue);
    });

    test('a busy capture drops the ticks instead of queueing them', () {
      final clock = _Clock();
      final starts = <int>[];
      late CapturePacer pacer;
      pacer = _pacer(clock, () {
        starts.add(clock.now);
        // The rest of this capture goes on elsewhere.
        pacer.processingStarted();
        return 1000;
      });
      pacer.markDirty();
      clock.advanceTo(50);
      pacer.markDirty();
      clock.advanceTo(700);
      // The ticks at 200, 400 and 600 found the first capture still busy.
      expect(starts, [0]);
      expect(pacer.stats.dropped, 3);
      pacer.processingFinished();
      clock.advanceTo(2000);
      // One capture of the screen as it is then, not one per lost tick.
      expect(starts, [0, 800]);
      // That capture took 700 ms in all, more than the interval.
      expect(pacer.intervalMs, 400);
    });

    test(
        'slow captures lower the rate down to one a second, fast ones bring '
        'it back', () {
      final clock = _Clock();
      final starts = <int>[];
      var readUs = 20000;
      late CapturePacer pacer;
      pacer = _pacer(clock, () {
        starts.add(clock.now);
        pacer.markDirty();
        return readUs;
      });
      pacer.markDirty();
      clock.advanceTo(5000);
      // 20 ms on the UI isolate is more than half a 60 Hz frame.
      expect(_gaps(starts).take(4), [400, 800, 1000, 1000]);
      expect(pacer.intervalMs, 1000);

      readUs = 1000;
      final slowCount = starts.length;
      clock.advanceTo(15000);
      final recovering = _gaps(starts.sublist(slowCount - 1));
      for (var i = 1; i < recovering.length; i++) {
        expect(recovering[i], lessThanOrEqualTo(recovering[i - 1]));
      }
      expect(recovering.last, 200);
      expect(pacer.intervalMs, 200);
    });

    test('the reads use at most 100 ms of the UI isolate in any second', () {
      final clock = _Clock();
      final starts = <int>[];
      late CapturePacer pacer;
      // One read takes 120 ms: the bank is spent until it leaves the second.
      pacer = _pacer(clock, () {
        starts.add(clock.now);
        pacer.markDirty();
        return 120000;
      });
      pacer.markDirty();
      clock.advanceTo(5000);
      // The rate alone would have read at 400 and 1800: those ticks are
      // dropped until the earlier read is a second old.
      expect(starts, [0, 1000, 2000, 3000, 4000, 5000]);
      expect(pacer.stats.dropped, 2);
    });

    test('a capture asked for soon still waits for the interval', () {
      final clock = _Clock();
      final starts = <int>[];
      final pacer = _pacer(clock, () {
        starts.add(clock.now);
        return 1000;
      });
      pacer.markDirty();
      clock.advanceTo(50);
      pacer.markDirtySoon();
      clock.advanceTo(199);
      expect(starts, [0]);
      clock.advanceTo(200);
      expect(starts, [0, 200]);
    });

    test('measures every capture', () {
      final clock = _Clock();
      late CapturePacer pacer;
      pacer = _pacer(clock, () {
        if (clock.now < 1000) pacer.markDirty();
        return 2000;
      });
      pacer.markDirty();
      clock.advanceTo(3000);
      final attributes = pacer.stats.toAttributes();
      // At 0, 200, 400, 600, 800 and 1000.
      expect(attributes['traceway.replay.captures'], 6);
      expect(attributes['traceway.replay.capture_rate'], 5.0);
      expect(attributes['traceway.replay.dropped_captures'], 0);
      expect(attributes['traceway.replay.capture_ui_ms'], 2.0);
      expect(attributes['traceway.replay.capture_total_ms'], 2.0);
      pacer.stats.reset();
      expect(pacer.stats.toAttributes()['traceway.replay.captures'], 0);
    });
  });

  group('the fps clamp', () {
    test('15 becomes 5, 0 or less the default', () {
      expect(CapturePacer.clampFps(15), 5);
      expect(CapturePacer.clampFps(5), 5);
      expect(CapturePacer.clampFps(3), 3);
      expect(CapturePacer.clampFps(0), 5);
      expect(CapturePacer.clampFps(-2), 5);
      expect(const TracewayOptions().fps, 5);
      expect(WireframeRecorder(rootKey: GlobalKey(), maxFrames: 2, fps: 15).fps,
          5);
      expect(WireframeRecorder(rootKey: GlobalKey(), maxFrames: 2, fps: 0).fps,
          5);
    });
  });

  group('off the UI isolate', () {
    test('a clip of several screens is assembled on another isolate',
        () async {
      final t0 = DateTime.utc(2026, 1, 1, 12);
      var now = t0;
      final recorder =
          WireframeRecorder(rootKey: GlobalKey(), maxFrames: 50, now: () => now);
      for (var i = 0; i < 12; i++) {
        recorder.addFrameForTest(_frame(i, t0.add(Duration(milliseconds: 200 * i))));
      }
      now = t0.add(const Duration(seconds: 3));
      final clip = (await recorder.captureRecording('c', since: t0))!;
      expect(recorder.lastClipIsolate, 'traceway wireframe clip');
      expect(recorder.lastClipIsolate, isNot(Isolate.current.debugName));
      // The same events as assembling it here.
      final input = WireframeClipInput(
        frames: [
          for (var i = 0; i < 12; i++)
            _frame(i, t0.add(Duration(milliseconds: 200 * i))),
        ],
        pointers: const [],
        start: t0,
        end: now,
        fontStack: 'sans-serif',
      );
      final here = assembleWireframeClip(input);
      expect(jsonEncode(clip.events), jsonEncode(here.events));
      expect(clip.events.where((e) => e['type'] == 3), hasLength(11));

      // A clip of a few screens costs less here than an isolate.
      final small = WireframeRecorder(
          rootKey: GlobalKey(), maxFrames: 50, now: () => now);
      for (var i = 0; i < 3; i++) {
        small.addFrameForTest(_frame(i, t0.add(Duration(milliseconds: 200 * i))));
      }
      await small.captureRecording('s', since: t0);
      expect(small.lastClipIsolate, Isolate.current.debugName);
    });
  });

  group('WireframeRecorder', () {
    testWidgets(
        'a screen that redraws every frame is read at most 5 times a second, '
        'once per tick, and not at all once it is still', (tester) async {
      final ticks = ValueNotifier(0);
      final key = GlobalKey();
      await tester.pumpWidget(RepaintBoundary(
        key: key,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: ValueListenableBuilder<int>(
            valueListenable: ticks,
            builder: (_, n, __) => Text('frame $n'),
          ),
        ),
      ));
      final recorder = WireframeRecorder(
          rootKey: key,
          maxFrames: 100,
          fps: 15,
          now: () => tester.binding.clock.now())
        ..start();
      for (var i = 0; i < 125; i++) {
        ticks.value = i;
        await tester.pump(const Duration(milliseconds: 16));
      }
      final captures =
          recorder.captureAttributes['traceway.replay.captures']! as int;
      // 2 s of frames: at most 5 a second (fewer if a read was slow on
      // this machine and the pacer backed off), each its own screen.
      expect(captures, inInclusiveRange(4, 11));
      expect(
          recorder.captureAttributes['traceway.replay.capture_rate']! as double,
          lessThanOrEqualTo(5.0));
      expect(recorder.bufferedFrameCount, captures);
      await tester.pump(const Duration(milliseconds: 300));
      final settled =
          recorder.captureAttributes['traceway.replay.captures']! as int;
      await tester.pump(const Duration(seconds: 2));
      expect(recorder.captureAttributes['traceway.replay.captures'], settled);
      expect(recorder.isSettled, isTrue);
      recorder.stop();
    });

    testWidgets('a picture that becomes ready waits for the next tick',
        (tester) async {
      final key = GlobalKey();
      await tester.pumpWidget(RepaintBoundary(
          key: key,
          child: const Directionality(
              textDirection: TextDirection.ltr, child: Text('screen'))));
      final recorder = WireframeRecorder(
          rootKey: key, maxFrames: 10, now: () => tester.binding.clock.now())
        ..start();
      await tester.pump(const Duration(milliseconds: 1));
      expect(recorder.captureAttributes['traceway.replay.captures'], 1);
      // What the glyphs' and images' onReady do.
      recorder.markDirty();
      await tester.pump(const Duration(milliseconds: 100));
      expect(recorder.captureAttributes['traceway.replay.captures'], 1);
      await tester.pump(const Duration(seconds: 1));
      expect(recorder.captureAttributes['traceway.replay.captures'], 2);
      recorder.stop();
    });
  });

  group('session events', () {
    tearDown(TracewayClient.resetForTest);

    test('carry the capture rate and the dropped captures', () async {
      final h = await startHarness(
          options: const TracewayOptions(remoteConfig: false, screenCapture: true));
      final source = _PacedSource();
      h.client.replaySource = source;
      h.client.captureException(StateError('boom'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await h.client.flush();
      final update = h.named('traceway.session.update').last;
      expect(attr(update, 'traceway.replay.capture_rate'), 4.8);
      expect(attr(update, 'traceway.replay.dropped_captures'), 3);
      expect(attr(update, 'traceway.replay.capture_ui_ms'), 2.1);
      expect(attr(update, 'traceway.replay.capture_total_ms'), 2.4);
      await h.client.shutdown();
      expect(attr(h.named('session.end').single, 'traceway.replay.captures'),
          12);
    });
  });
}
