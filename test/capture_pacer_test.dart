import 'dart:convert';
import 'dart:isolate';

import 'package:flutter/material.dart' show MaterialApp, MaterialPageRoute;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:traceway/src/events/traceway_navigator_observer.dart';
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
      // The ticks at 200 and 600 found the first capture still busy, one
      // after the other: the first is its step, the second compounds it.
      expect(starts, [0]);
      expect(pacer.stats.dropped, 2);
      expect(pacer.intervalMs, 800);
      pacer.processingFinished();
      clock.advanceTo(2000);
      // One capture of the screen as it is then, not one per lost tick.
      expect(starts, [0, 1400]);
    });

    test(
        'one capture still processing past the interval lowers the rate one '
        'step, not one for its dropped tick and one more for its length', () {
      final clock = _Clock();
      final starts = <int>[];
      late CapturePacer pacer;
      pacer = _pacer(clock, () {
        starts.add(clock.now);
        // The first capture of a new route goes on elsewhere for 500 ms.
        if (starts.length == 1) pacer.processingStarted();
        pacer.markDirty();
        return 1000;
      });
      pacer.markDirty();
      clock.advanceTo(500);
      pacer.processingFinished();
      // The tick at 200 found it busy: its one step.
      expect(pacer.stats.dropped, 1);
      expect(pacer.intervalMs, 400);
      clock.advanceTo(3000);
      // The next captures come 400 ms apart, not 800, and fast ones bring
      // the rate back to 5 a second.
      expect(starts.take(6), [0, 600, 1000, 1400, 1600, 1800]);
    });

    test(
        'the first read of a new route, long enough to spend the time bank, '
        'lowers the rate one step, however many ticks its cost holds back',
        () {
      final clock = _Clock();
      final starts = <int>[];
      late CapturePacer pacer;
      pacer = _pacer(clock, () {
        starts.add(clock.now);
        pacer.markDirty();
        // 5 ms a read; the second, at 200, takes 110 ms.
        return starts.length == 2 ? 110000 : 5000;
      });
      pacer.markDirty();
      clock.advanceTo(1250);
      // Its length was its step (400 ms); the tick at 600 that the bank
      // dropped takes none, and the bank holds the next read to 1300:
      // 110 ms are a tenth of the 1100 ms since 200.
      expect(pacer.stats.dropped, 1);
      expect(pacer.intervalMs, 400);
      clock.advanceTo(4000);
      expect(starts.take(8), [0, 200, 1300, 1700, 2100, 2300, 2500, 2700]);
    });

    test(
        'a read over 8 ms steps the rate down once; reads that fit the bank '
        'bring it back to 5 a second and keep it there', () {
      final clock = _Clock();
      final starts = <int>[];
      late CapturePacer pacer;
      // 9 ms a read, as on an emulator: 45 ms a second at 5 a second.
      pacer = _pacer(clock, () {
        starts.add(clock.now);
        pacer.markDirty();
        return starts.length == 25 ? 30000 : 9000;
      });
      pacer.markDirty();
      clock.advanceTo(8000);
      final gaps = _gaps(starts);
      expect(gaps.take(4), [400, 400, 400, 200]);
      // A spike of 30 ms (150 ms a second at the full rate) steps it down
      // once more, and the rate comes back.
      final spike = 24;
      expect(gaps.sublist(spike, spike + 4), [400, 400, 400, 200]);
      expect(gaps.where((g) => g == 200).length, greaterThan(gaps.length * 0.7));
      expect(gaps.every((g) => g == 200 || g == 400), isTrue);
      expect(pacer.stats.medianRate, 5.0);
      expect(pacer.stats.dropped, 0);
    });

    test(
        'the time bank and the dropped ticks hold a slow device down, as far '
        'as it needs, and fast reads bring it back', () {
      final clock = _Clock();
      final starts = <int>[];
      final reads = <int, int>{};
      var readUs = 60000;
      late CapturePacer pacer;
      pacer = _pacer(clock, () {
        starts.add(clock.now);
        reads[clock.now] = readUs;
        pacer.markDirty();
        return readUs;
      });
      pacer.markDirty();
      clock.advanceTo(10000);
      // 60 ms a read: 2.5 a second would be 150 ms a second; 1.25 is 75.
      expect(_gaps(starts).skip(3), everyElement(800));
      for (final start in starts) {
        final spent = reads.entries
            .where((e) => e.key > start - 1000 && e.key <= start)
            .fold<int>(0, (sum, e) => sum + e.value);
        // The bank, plus the read that found it not yet spent.
        expect(spent, lessThanOrEqualTo(100000 + readUs));
      }
      readUs = 1000;
      final slow = starts.length;
      clock.advanceTo(20000);
      final recovering = _gaps(starts.sublist(slow - 1));
      expect(recovering.take(9), [800, 800, 800, 400, 400, 400, 200, 200, 200]);
      expect(pacer.intervalMs, 200);
    });

    test('the reads use at most a tenth of the UI isolate', () {
      final clock = _Clock();
      final starts = <int>[];
      late CapturePacer pacer;
      // One read takes 120 ms: the bank is spent until 1.2 s have passed,
      // of which it is a tenth.
      pacer = _pacer(clock, () {
        starts.add(clock.now);
        pacer.markDirty();
        return 120000;
      });
      pacer.markDirty();
      clock.advanceTo(5000);
      // The rate alone would have read at 400, 1600, 3200 and 4600: those
      // ticks are dropped until the earlier read is paid back. Every read
      // is heavy, so each but the first (whose length was its step already)
      // steps the rate down, to one a second.
      expect(starts, [0, 1200, 2400, 3600, 4800]);
      expect(pacer.stats.dropped, 4);
      expect(pacer.intervalMs, 1000);
    });

    test('a settle capture still waits for the interval', () {
      final clock = _Clock();
      final starts = <int>[];
      final pacer = _pacer(clock, () {
        starts.add(clock.now);
        return 1000;
      });
      pacer.markDirty();
      clock.advanceTo(50);
      pacer.markSettled();
      clock.advanceTo(199);
      expect(starts, [0]);
      clock.advanceTo(200);
      expect(starts, [0, 200]);
    });

    test(
        'a pause in typing is captured once, 300 ms after the last keystroke, '
        'whatever the backoff', () {
      final clock = _Clock();
      final starts = <int>[];
      var busy = true;
      late CapturePacer pacer;
      pacer = _pacer(clock, () {
        starts.add(clock.now);
        if (busy) pacer.processingStarted();
        return 1000;
      });
      // Captures that stay busy push the interval to one a second.
      pacer.markDirty();
      clock.advanceTo(50);
      pacer.markDirty();
      clock.advanceTo(1500);
      busy = false;
      pacer.processingFinished();
      clock.advanceTo(2500);
      expect(starts, [0, 2400]);
      expect(pacer.intervalMs, 1000);
      for (final at in [2500, 2600, 2700]) {
        clock.advanceTo(at);
        pacer.markTyped();
      }
      clock.advanceTo(6000);
      // At 3000, not at 3400 when the interval would have allowed it.
      expect(starts, [0, 2400, 3000]);
    });

    test('the typing settle waits for the time bank', () {
      final clock = _Clock();
      final starts = <int>[];
      final pacer = _pacer(clock, () {
        starts.add(clock.now);
        return 120000;
      });
      pacer.markDirty();
      clock.advanceTo(0);
      for (final at in [100, 200, 300]) {
        clock.advanceTo(at);
        pacer.markTyped();
      }
      clock.advanceTo(3000);
      // The settle at 600 finds the 120 ms read at 0 not paid back yet:
      // it is a tenth of the time at 1200.
      expect(starts, [0, 1200]);
    });

    test('a capture after the last keystroke makes the settle unnecessary',
        () {
      final clock = _Clock();
      final starts = <int>[];
      final pacer = _pacer(clock, () {
        starts.add(clock.now);
        return 1000;
      });
      pacer.markDirty();
      clock.advanceTo(100);
      pacer.markTyped();
      clock.advanceTo(3000);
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

  group('CapturePacer, the time bank carries an overdraw', () {
    test(
        'reads of 300 ms take a tenth of the isolate, not one read a second',
        () {
      final clock = _Clock();
      final starts = <int>[];
      late CapturePacer pacer;
      // A screen that is always dirty and takes 300 ms to read.
      pacer = _pacer(clock, () {
        starts.add(clock.now);
        pacer.markDirty();
        return 300000;
      });
      pacer.markDirty();
      clock.advanceTo(30000);
      // 30 s hold 3 s of reads: 10 of them, and the one that overdraws.
      expect(starts.length, lessThanOrEqualTo(11));
      expect(_gaps(starts).every((gap) => gap >= 3000), isTrue,
          reason: 'gaps ${_gaps(starts)}');
    });

    test('one read of 300 ms is paid back before the next read', () {
      final clock = _Clock();
      final starts = <int>[];
      late CapturePacer pacer;
      // 5 ms a read; the second, at 200, takes 300 ms.
      pacer = _pacer(clock, () {
        starts.add(clock.now);
        pacer.markDirty();
        return starts.length == 2 ? 300000 : 5000;
      });
      pacer.markDirty();
      clock.advanceTo(8000);
      expect(starts.take(2), [0, 200]);
      // 305 ms of reads since 0: a tenth of the time once 3050 ms passed.
      expect(starts[2], greaterThanOrEqualTo(3050));
      // Fast reads bring the rate back.
      expect(pacer.intervalMs, 200);
    });

    test(
        'settle captures of 90 ms, one after the other, stay within a tenth '
        'of the isolate too', () {
      final clock = _Clock();
      final starts = <int>[];
      late CapturePacer pacer;
      // A list flicked again and again: every read ends in a new rest.
      pacer = _pacer(clock, () {
        starts.add(clock.now);
        pacer.markSettled();
        return 90000;
      });
      pacer.markSettled();
      clock.advanceTo(20000);
      // 20 s hold 2 s of reads, and the last read's own length.
      expect(starts.length * 90, lessThanOrEqualTo(2000 + 90),
          reason: 'starts $starts');
    });

    test('reads within the bank are not held back', () {
      final clock = _Clock();
      final starts = <int>[];
      late CapturePacer pacer;
      // 15 ms a read at 5 a second: 75 ms a second.
      pacer = _pacer(clock, () {
        starts.add(clock.now);
        pacer.markDirty();
        return 15000;
      });
      pacer.markDirty();
      clock.advanceTo(10000);
      expect(pacer.stats.dropped, 0);
      expect(pacer.stats.medianRate, anyOf(5.0, 2.5));
    });

    test(
        'a read longer than the interval is followed by one read, not one '
        'per tick it covered', () {
      final clock = _Clock();
      final starts = <int>[];
      late CapturePacer pacer;
      // The read at 0 holds the isolate for 700 ms: the frames drawn
      // meanwhile mark the screen dirty, as do the ones after it.
      pacer = _pacer(clock, () {
        starts.add(clock.now);
        if (starts.length == 1) clock.now += 700;
        pacer.markDirty();
        return starts.length == 1 ? 700000 : 1000;
      });
      pacer.markDirty();
      clock.advanceTo(999);
      // The ticks due at 200, 400 and 600 are not made up for when the
      // read returns at 700: the one tick then is dropped by the bank.
      expect(starts, [0]);
      expect(pacer.stats.dropped, 1);
      expect(pacer.settled, isFalse);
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

    test('a clip of a few dense screens is assembled on another isolate too',
        () async {
      final t0 = DateTime.utc(2026, 1, 1, 12);
      var now = t0;
      final recorder =
          WireframeRecorder(rootKey: GlobalKey(), maxFrames: 50, now: () => now);
      // 3 frames, as the capture counts a screen of 600 nodes.
      for (var i = 0; i < 3; i++) {
        final frame = _frame(i, t0.add(Duration(milliseconds: 200 * i)));
        recorder.addFrameForTest(WireframeFrame(
            frame.screen, frame.size, frame.timestamp,
            nodes: 600));
      }
      now = t0.add(const Duration(seconds: 3));
      final clip = (await recorder.captureRecording('c', since: t0))!;
      expect(3 * 600, greaterThan(WireframeRecorder.inlineClipNodes));
      expect(recorder.lastClipIsolate, 'traceway wireframe clip');
      expect(clip.events.where((e) => e['type'] == 3), hasLength(2));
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

    testWidgets('a text change in the focused field counts as a keystroke',
        (tester) async {
      final key = GlobalKey();
      final controller = TextEditingController();
      final focus = FocusNode();
      addTearDown(controller.dispose);
      addTearDown(focus.dispose);
      await tester.pumpWidget(RepaintBoundary(
        key: key,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: MediaQuery(
            data: const MediaQueryData(),
            child: EditableText(
              controller: controller,
              focusNode: focus,
              style: const TextStyle(fontSize: 14),
              cursorColor: const Color(0xFF000000),
              backgroundCursorColor: const Color(0xFF888888),
            ),
          ),
        ),
      ));
      final recorder = WireframeRecorder(
          rootKey: key, maxFrames: 20, now: () => tester.binding.clock.now())
        ..start();
      focus.requestFocus();
      await tester.pump();
      // A frame with the field focused and its text as it was, as there is
      // on a device between the tap and the first key.
      tester.binding.scheduleFrame();
      await tester.pump();
      expect(recorder.keystrokes, 0);
      // What the keyboard does to the field.
      controller.text = 'a';
      await tester.pump();
      controller.text = 'ab';
      await tester.pump();
      expect(recorder.keystrokes, 2);
      focus.unfocus();
      await tester.pump();
      recorder.stop();
    });

    testWidgets(
        'a route change is captured once the new route has built, whatever '
        'the backoff', (tester) async {
      final h = (await tester.runAsync(() => startHarness(
          options: const TracewayOptions(
              remoteConfig: false, screenCapture: true))))!;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(TracewayClient.resetForTest);
      });
      final key = GlobalKey();
      final navigator = GlobalKey<NavigatorState>();
      await tester.pumpWidget(RepaintBoundary(
        key: key,
        child: MaterialApp(
          navigatorKey: navigator,
          navigatorObservers: [TracewayNavigatorObserver()],
          home: const Text('home'),
        ),
      ));
      final recorder = WireframeRecorder(
          rootKey: key, maxFrames: 50, now: () => tester.binding.clock.now());
      h.client.replaySource = recorder;
      expect(recorder.isRunning, isTrue);
      await tester.pump(const Duration(milliseconds: 1));
      int captures() =>
          recorder.captureAttributes['traceway.replay.captures']! as int;
      expect(captures(), 1);
      // Captures that stay busy put the pacer at one a second.
      recorder.pacer.processingStarted();
      for (var i = 0; i < 150; i++) {
        recorder.markDirty();
        await tester.pump(const Duration(milliseconds: 16));
      }
      recorder.pacer.processingFinished();
      expect(recorder.captureIntervalMs, 1000);
      // No read since the first: its processing finished counts it again.
      final before = captures();
      final frames = recorder.bufferedFrameCount;
      expect(frames, 1);
      navigator.currentState!.push(MaterialPageRoute<void>(
          builder: (_) => const Text('product')));
      // The route's first frame, and the capture after it.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1));
      expect(captures(), before + 1);
      expect(recorder.bufferedFrameCount, frames + 1);
      await tester.pumpAndSettle();
      recorder.stop();
    });

    testWidgets(
        'the wall clock set back an hour does not hold the captures back',
        (tester) async {
      final key = GlobalKey();
      final label = ValueNotifier('one');
      await tester.pumpWidget(RepaintBoundary(
          key: key,
          child: Directionality(
              textDirection: TextDirection.ltr,
              child: ValueListenableBuilder<String>(
                  valueListenable: label,
                  builder: (_, text, __) => Text(text)))));
      // The wall clock the frames are stamped with, and time as it passes.
      var wall = DateTime.utc(2026, 1, 1, 12);
      final recorder = WireframeRecorder(
          rootKey: key,
          maxFrames: 10,
          now: () => wall,
          uptimeMs: () => tester.binding.clock.now().millisecondsSinceEpoch)
        ..start();
      await tester.pump(const Duration(milliseconds: 1));
      expect(recorder.captureAttributes['traceway.replay.captures'], 1);
      // The user, or the network's time, sets the clock back.
      wall = wall.subtract(const Duration(hours: 1));
      label.value = 'two';
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));
      expect(recorder.captureAttributes['traceway.replay.captures'], 2);
      expect(recorder.bufferedFrameCount, 2);
      recorder.stop();
    });

    testWidgets(
        'after the wall clock is set back a clip shows what came before and '
        'after, in order', (tester) async {
      final key = GlobalKey();
      final label = ValueNotifier('one');
      await tester.pumpWidget(RepaintBoundary(
          key: key,
          child: Directionality(
              textDirection: TextDirection.ltr,
              child: ValueListenableBuilder<String>(
                  valueListenable: label,
                  builder: (_, text, __) => Text(text)))));
      var wall = DateTime.utc(2026, 1, 1, 12);
      final recorder = WireframeRecorder(
          rootKey: key,
          maxFrames: 10,
          now: () => wall,
          uptimeMs: () => tester.binding.clock.now().millisecondsSinceEpoch)
        ..start();
      Future<void> show(String text) async {
        wall = wall.add(const Duration(seconds: 2));
        label.value = text;
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 300));
      }

      await tester.pump(const Duration(milliseconds: 1));
      await show('two');
      recorder.pointerDown(1, const Offset(5, 5), touch: true);
      expect(recorder.bufferedFrameCount, 2);

      // Ten minutes back: what is in the ring is, by the clock, still to
      // come.
      wall = wall.subtract(const Duration(minutes: 10));
      await show('three');
      expect(recorder.bufferedFrameCount, 3);
      wall = wall.add(const Duration(seconds: 1));

      // The clip of an exception now: the last 30 s.
      final since = wall.subtract(const Duration(seconds: 30));
      expect(recorder.hasFrames(since: since, until: wall), isTrue);
      final clip = (await tester.runAsync(() =>
          recorder.captureRecording('clip', since: since, until: wall)))!;
      final text = jsonEncode(clip.events);
      expect(text, contains('three'), reason: 'the screen after the step');
      expect(text.indexOf('"one"'), greaterThan(0));
      expect(text.indexOf('"one"'), lessThan(text.indexOf('"two"')));
      expect(text.indexOf('"two"'), lessThan(text.indexOf('"three"')));
      final stamps = [for (final e in clip.events) e['timestamp'] as int];
      expect(stamps, [...stamps]..sort(), reason: 'in the order recorded');
      expect(stamps.first, greaterThanOrEqualTo(since.millisecondsSinceEpoch));
      expect(stamps.last, lessThanOrEqualTo(wall.millisecondsSinceEpoch));
      // The touch before the step is in it too, before the screen after.
      expect(clip.events.where((e) => (e['data'] as Map)['source'] == 2),
          isNotEmpty);

      // A segment of the last 2 s starts with the screen showing then.
      final recent = wall.subtract(const Duration(seconds: 2));
      expect(recorder.hasChanges(since: recent, until: wall), isTrue);
      final segment = (await tester.runAsync(() =>
          recorder.captureRecording('seg', since: recent, until: wall)))!;
      expect(jsonEncode(segment.events), contains('three'));
      recorder.stop();
    });

    test('a recorder paces on a clock of its own, not on the wall clock',
        () {
      // Nothing is injected, as in an app.
      final recorder = WireframeRecorder(rootKey: GlobalKey(), maxFrames: 2);
      expect(recorder.pacesOnWallClock, isFalse);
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
