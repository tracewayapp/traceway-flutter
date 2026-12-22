import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../guarded.dart';
import '../replay/replay_source.dart';
import '../traceway_image_policy.dart';
import 'capture_pacer.dart';
import 'wireframe_capture.dart';
import 'wireframe_clip.dart';
import 'wireframe_css.dart';
import 'wireframe_glyphs.dart';
import 'wireframe_images.dart';
import 'wireframe_roots.dart';

export 'wireframe_clip.dart' show WireframePointer, WireframePointerKind;

/// Records the screen as a wireframe in rrweb's format instead of as
/// video: the app's widget tree becomes an HTML document, and what changes
/// from frame to frame becomes rrweb mutations. The dashboard replays it
/// with the same player as a browser session.
///
/// Frames the app draws, touches, a scroll that ends and pictures that
/// become ready only mark the screen dirty; a [CapturePacer] reads it at
/// most [fps] times a second (5 at most), drops ticks and lowers the rate
/// when the reads fall behind or use their share of the UI isolate, and
/// reports what it did ([captureAttributes]). A read walks the tree into
/// an immutable frame on the UI isolate. Frames share the nodes that did
/// not change, so the ring of the last [maxFrames] frames stays small. A
/// clip is assembled when it is asked for, on a background isolate unless
/// it is small: a full snapshot of the screen as it was when the clip
/// starts, then the mutations and touches up to its end, so every clip and
/// segment plays on its own.
class WireframeRecorder
    with WidgetsBindingObserver
    implements
        ReplaySource,
        CaptureStatsSource,
        ChangeSource,
        SessionScopedReplaySource {
  WireframeRecorder({
    required this.rootKey,
    required int maxFrames,
    int fps = CapturePacer.maxFps,
    this.debug = false,
    this.screenName,
    DateTime Function()? now,
    int Function()? uptimeMs,
  })  : fps = CapturePacer.clampFps(fps),
        _roots = WireframeRoots(rootKey),
        _maxFrames = maxFrames < 2 ? 2 : maxFrames,
        _now = now ?? DateTime.now,
        _pacesOnWallClock = uptimeMs == null && now != null,
        _injectedClock = uptimeMs != null || now != null,
        _uptimeMs = uptimeMs ??
            (now == null
                ? _stopwatchMs()
                : () => now().millisecondsSinceEpoch) {
    if (fps > CapturePacer.maxFps) {
      debugOnce(
          'wireframe fps',
          () => 'Traceway: fps $fps is more than the wireframe captures: '
              'it records at most ${CapturePacer.maxFps} times a second');
    }
    _pacer = CapturePacer(
      fps: this.fps,
      read: _read,
      nowMs: _uptimeMs,
      schedule: (delayMs, callback) {
        final timer = Timer(Duration(milliseconds: delayMs),
            () => guarded('wireframe capture', callback));
        return timer.cancel;
      },
    );
    // An icon's or an image's picture that becomes ready changes the
    // screen.
    _capture.glyphs = _glyphs..onReady = markDirty;
    _capture
      ..images = _images
      ..imagePolicy = TracewayImagePolicy.wifi;
    _images.onReady = markDirty;
  }

  late final CapturePacer _pacer;

  final WireframeGlyphs _glyphs = WireframeGlyphs();
  final WireframeImages _images = WireframeImages();

  /// The key of the widget whose subtree is recorded.
  final GlobalKey rootKey;
  final WireframeRoots _roots;

  /// Captures a second at most: 1 to 5.
  final int fps;
  final bool debug;

  /// The route on top, shown as the replay's address.
  final String? Function()? screenName;
  final DateTime Function() _now;

  /// The pacer's clock: time that only moves forward, not the wall clock
  /// the frames are stamped with ([_now]), which the user or the network
  /// may set back, and the next capture would wait for as long. A test's
  /// `now` paces too unless it gives its own.
  final int Function() _uptimeMs;
  final bool _pacesOnWallClock;
  final bool _injectedClock;

  static int Function() _stopwatchMs() {
    final watch = Stopwatch()..start();
    return () => watch.elapsedMilliseconds;
  }

  final int _maxFrames;
  final WireframeCapture _capture = WireframeCapture();
  final List<WireframeFrame> _frames = [];
  final List<WireframePointer> _pointers = [];
  static const int _maxPointers = 4000;
  static const int _moveIntervalMs = 50;

  bool _running = false;
  bool _paused = false;
  bool _armed = false;

  /// The last widget error logged, so it is logged once.
  String? _lastErrorMessage;
  final Map<int, int> _lastMoveMs = {};

  /// Masks what is typed into text fields, as rrweb's `maskAllInputs`
  /// does. On by default; remote settings can switch it off
  /// (`replay.maskAllInputs`).
  bool get maskAllInputs => _capture.maskAllInputs;
  set maskAllInputs(bool value) {
    if (value == _capture.maskAllInputs) return;
    _capture.maskAllInputs = value;
    _capture.reset();
    if (value) {
      // The frames held show what was typed: none of them may go up now.
      // The screen is captured again, masked, as soon as the rate allows.
      _frames.clear();
      _typingField = null;
      _typedText = null;
      _captureSoon();
    }
  }

  /// What the replay may show of the app's images: the effective
  /// `replay.images` policy, `wifi` until the client sets it (see
  /// [WireframeCapture.imagePolicy]). Whether a frame inlines pictures is
  /// decided when it is captured, so a picture recorded on Wi-Fi stays in
  /// its clip when the network changes; a stricter policy (`always` to
  /// `wifi` or `off`, `wifi` to `off`) drops the frames held, which may show
  /// what it no longer allows, and the screen is taken again at once.
  TracewayImagePolicy get imagePolicy => _capture.imagePolicy;
  set imagePolicy(TracewayImagePolicy value) {
    final previous = _capture.imagePolicy;
    if (value == previous) return;
    _capture.imagePolicy = value;
    _capture.reset();
    // The frames held show the images: none of them may go up now.
    if (value.index < previous.index) _frames.clear();
    _captureSoon();
  }

  /// Whether images are drawn at all (the policy is not `off`).
  bool get networkImages => imagePolicy != TracewayImagePolicy.off;

  /// Whether the device is on an unmetered network, for the `wifi` policy;
  /// metered until the client says otherwise.
  set unmetered(bool Function() value) => _capture.unmetered = value;

  /// The session's replay image budget.
  set imageBudget(ImageBudget? value) => _images.budget = value;

  /// Whether nothing is left to do for the screen as it is: no capture is
  /// due and no glyph or image picture is being made. The wireframe suite
  /// waits for it before a checkpoint.
  bool get isSettled => _pacer.settled && !_images.busy && !_glyphs.busy;

  /// The screen may have changed: it is read at the pacer's next tick.
  void markDirty() {
    if (_running && !_paused) _pacer.markDirty();
  }

  void _captureSoon() {
    if (_running && !_paused) _pacer.markSettled();
  }

  /// The screen came to rest (a scroll ended): captured once as soon as
  /// the rate and the time bank allow, whatever the backoff.
  void markSettled() => _captureSoon();

  bool _routeSettleDue = false;

  /// A route was pushed, popped or replaced: the screen is dirty now, and
  /// once the next frame has built the new route it is captured as a settle
  /// capture, as soon as 200 ms since the last capture and the time bank
  /// allow, whatever the backoff.
  void routeChanged() {
    if (!_running || _paused) return;
    markDirty();
    if (_routeSettleDue) return;
    _routeSettleDue = true;
    final binding = SchedulerBinding.instance;
    binding.addPostFrameCallback((_) {
      _routeSettleDue = false;
      guarded('wireframe route', _captureSoon);
    });
    binding.ensureVisualUpdate();
  }

  /// The text field being typed into, and its text after the last frame:
  /// a change between two frames is a keystroke.
  EditableTextState? _typingField;
  String? _typedText;
  int _keystrokes = 0;

  /// Text changes seen in the focused field, for tests.
  @visibleForTesting
  int get keystrokes => _keystrokes;

  void _checkTyping() {
    final context = FocusManager.instance.primaryFocus?.context;
    EditableTextState? field;
    if (context != null && context.mounted) {
      field = context is StatefulElement && context.state is EditableTextState
          ? context.state as EditableTextState
          : context.findAncestorStateOfType<EditableTextState>();
    }
    if (field == null || !field.mounted) {
      _typingField = null;
      _typedText = null;
      return;
    }
    final text = field.textEditingValue.text;
    if (identical(field, _typingField) && text != _typedText) {
      _keystrokes++;
      if (_running && !_paused) _pacer.markTyped();
    }
    _typingField = field;
    _typedText = text;
  }

  @override
  Map<String, Object> get captureAttributes => _pacer.stats.toAttributes();

  @override
  void resetCaptureStats() => _pacer.stats.reset();

  /// Whether the pacer follows the clock the frames are stamped with.
  @visibleForTesting
  bool get pacesOnWallClock => _pacesOnWallClock;

  /// The pacer's interval now, for tests.
  @visibleForTesting
  int get captureIntervalMs => _pacer.intervalMs;

  /// The pacer, for tests that put it in a backoff.
  @visibleForTesting
  CapturePacer get pacer => _pacer;

  /// Number of distinct screens held; never more than the ring's capacity.
  @visibleForTesting
  int get bufferedFrameCount => _frames.length;

  /// Number of pointers whose last move is remembered, for the throttle.
  @visibleForTesting
  int get trackedPointerCount => _lastMoveMs.length;

  @override
  bool get isRunning => _running;

  @override
  void start() {
    if (_running) return;
    _running = true;
    WidgetsBinding.instance.addObserver(this);
    _paused = _away(WidgetsBinding.instance.lifecycleState);
    _arm();
    if (!_paused) _pacer.start();
    markDirty();
    if (debug) {
      print('Traceway: wireframe recorder started (up to ${fps}fps)');
    }
  }

  @override
  void stop() {
    if (!_running) return;
    _running = false;
    _pacer.stop();
    _typingField = null;
    _typedText = null;
    WidgetsBinding.instance.removeObserver(this);
    _pushBlank();
  }

  @override
  void clearBuffer() {
    _frames.clear();
    _pointers.clear();
    _typingField = null;
    _typedText = null;
    _capture.reset();
  }

  /// Whether the app cannot be seen. An inactive app (a desktop window
  /// without focus, an iOS app under the control center) is still on
  /// screen and keeps being recorded.
  static bool _away(AppLifecycleState? state) =>
      state == AppLifecycleState.hidden ||
      state == AppLifecycleState.paused ||
      state == AppLifecycleState.detached;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) =>
      guarded('wireframe lifecycle', () {
        final paused = _away(state);
        if (paused == _paused) return;
        _paused = paused;
        if (paused) {
          _pacer.stop();
          _pushBlank();
        } else {
          _pacer.start();
          markDirty();
        }
      });

  // ---- capturing ----------------------------------------------------------

  /// After every frame the app draws while recording, the screen is dirty:
  /// a flag, nothing more. The read itself runs from the pacer's timer,
  /// after the frame, never inside it.
  void _arm() {
    if (_armed || !_running) return;
    _armed = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _armed = false;
      if (!_running) return;
      guarded('wireframe schedule', markDirty);
      guarded('wireframe typing', _checkTyping);
      _arm();
    });
  }

  /// One read of the tree into an immutable frame, on the UI isolate; how
  /// long it took, in microseconds.
  int _read() {
    if (!_running || _paused) return 0;
    final root = _roots.root;
    if (root == null) return 0;
    final now = _now();
    final startedMs = _uptimeMs();
    final watch = Stopwatch()..start();
    try {
      final frame = _capture.capture(root, now, href: screenName?.call());
      watch.stop();
      if (frame != null) _push(frame);
      final error = _capture.lastError;
      if (error != null) {
        _capture.lastError = null;
        final message = '$error';
        if (debug && message != _lastErrorMessage) {
          print('Traceway: wireframe left out a widget: $message');
        }
        _lastErrorMessage = message;
      }
    } catch (e) {
      watch.stop();
      // A widget the walk does not expect costs this frame, never the app.
      _capture.reset();
      if (debug) print('Traceway: wireframe capture error: $e');
    }
    // A clock a test gave measures the read too: where time only moves
    // when the test says so, what a read costs on the machine the tests run
    // on must not decide when the next capture comes.
    return _injectedClock
        ? (_uptimeMs() - startedMs) * 1000
        : watch.elapsedMicroseconds;
  }

  @visibleForTesting
  void addFrameForTest(WireframeFrame frame) => _push(frame);

  /// The wall clock was set back (by the user, or a time sync) when the
  /// newest thing recorded is stamped after [now]: by the clock it is still
  /// to come, and the frames after it would be stamped before it. A clip
  /// finds its frames by their stamps, in the order recorded, so it would
  /// show a screen from long ago, or nothing, until the clock had caught
  /// up. Everything recorded is moved back by as much, which keeps its
  /// order and the time between its parts.
  void _followClock(DateTime now) {
    var newest = _frames.isEmpty ? null : _frames.last.timestamp;
    if (_pointers.isNotEmpty &&
        (newest == null || _pointers.last.timestamp.isAfter(newest))) {
      newest = _pointers.last.timestamp;
    }
    if (newest == null || !newest.isAfter(now)) return;
    final back = newest.difference(now);
    for (var i = 0; i < _frames.length; i++) {
      final f = _frames[i];
      _frames[i] = WireframeFrame(f.screen, f.size, f.timestamp.subtract(back),
          href: f.href, nodes: f.nodes, pictures: f.pictures);
    }
    for (var i = 0; i < _pointers.length; i++) {
      final p = _pointers[i];
      _pointers[i] = WireframePointer(
          p.kind, p.position, p.timestamp.subtract(back), p.touch);
    }
  }

  void _push(WireframeFrame frame) {
    _followClock(frame.timestamp);
    final last = _frames.isEmpty ? null : _frames.last;
    if (last != null &&
        identical(last.screen, frame.screen) &&
        last.size == frame.size) {
      return;
    }
    _frames.add(frame);
    if (_frames.length > _maxFrames) _frames.removeAt(0);
  }

  /// Nothing is on screen from now on: the app went to the background or
  /// the recorder stopped. True when the away frame was added: none is
  /// while one is the last.
  bool _pushBlank() {
    if (_frames.isEmpty || _frames.last.screen == null) return false;
    final now = _now();
    _followClock(now);
    final last = _frames.last;
    _frames.add(WireframeFrame(null, last.size, now, href: last.href));
    if (_frames.length > _maxFrames) _frames.removeAt(0);
    return true;
  }

  /// The client heard that the app left, before or after this recorder's
  /// own observer did. True when the away frame is stamped now: added by
  /// this call, or just before it by [didChangeAppLifecycleState].
  @override
  bool appLeft() {
    if (!_running) return false;
    if (_pushBlank()) return true;
    final now = _now();
    _followClock(now);
    return _frames.isNotEmpty &&
        _frames.last.screen == null &&
        !_frames.last.timestamp.isBefore(now);
  }

  // ---- pointers -----------------------------------------------------------

  void pointerDown(int pointer, Offset position, {required bool touch}) {
    // A mouse hovers with the id of its last press, after the press came
    // up, and each press has a new one: forgotten here, or one id would be
    // kept per click. A pointer still down only loses its throttle once.
    _lastMoveMs.clear();
    _addPointer(
        WireframePointer(WireframePointerKind.down, position, _now(), touch));
  }

  void pointerMove(int pointer, Offset position, {required bool touch}) {
    final now = _now();
    final ms = _uptimeMs();
    final last = _lastMoveMs[pointer];
    if (last != null && ms - last < _moveIntervalMs) return;
    _lastMoveMs[pointer] = ms;
    _addPointer(
        WireframePointer(WireframePointerKind.move, position, now, touch));
  }

  void pointerUp(int pointer, Offset position,
      {required bool touch, required bool tap}) {
    _lastMoveMs.remove(pointer);
    _addPointer(WireframePointer(
        tap ? WireframePointerKind.tap : WireframePointerKind.up,
        position,
        _now(),
        touch));
  }

  void pointerCancel(int pointer, Offset position, {required bool touch}) {
    _lastMoveMs.remove(pointer);
    _addPointer(
        WireframePointer(WireframePointerKind.cancel, position, _now(), touch));
  }

  void _addPointer(WireframePointer pointer) {
    if (!_running || _paused) return;
    // A touch changes what the screen shows.
    markDirty();
    _followClock(pointer.timestamp);
    _pointers.add(pointer);
    if (_pointers.length > _maxPointers) {
      _pointers.removeRange(0, _pointers.length - _maxPointers);
    }
  }

  // ---- clips --------------------------------------------------------------

  @override
  bool hasFrames({DateTime? since, DateTime? until}) {
    _followClock(_now());
    if (since != null && until != null && !since.isBefore(until)) return false;
    if (since != null) {
      final at = _frameAtIn(_frames, since);
      if (at >= 0 && _frames[at].screen != null) return true;
    }
    // The app leaving in the window is something to show too; the away
    // frame carried over from before it is not.
    return _frames.any((f) =>
        (f.screen != null || since != null) &&
        (since == null || !f.timestamp.isBefore(since)) &&
        (until == null || f.timestamp.isBefore(until)));
  }

  /// A frame in the window is a change of the screen or, without a screen,
  /// the app leaving: a replay has to show that it left, also when the
  /// screen it left was at rest.
  @override
  bool hasChanges({required DateTime since, required DateTime until}) {
    _followClock(_now());
    return _frames.any((f) =>
            !f.timestamp.isBefore(since) && f.timestamp.isBefore(until)) ||
        _pointers.any((p) =>
            !p.timestamp.isBefore(since) && p.timestamp.isBefore(until));
  }

  @override
  Future<SessionRecordingPayload?> captureRecording(
    String clipId, {
    DateTime? since,
    DateTime? until,
    String? sessionId,
  }) async {
    final now = _now();
    _followClock(now);
    final frames = List.of(_frames);
    final end = until ?? now;
    var index = since == null ? -1 : _frameAtIn(frames, since);
    DateTime start;
    if (index >= 0 && frames[index].screen != null) {
      start = since!;
    } else {
      // The app was away when the window starts, or nothing was recorded
      // yet: the clip starts with the first thing recorded in the window,
      // a screen or the app leaving (the away frame stamped where the
      // window starts, right after a segment was cut).
      index = -1;
      for (var i = 0; i < frames.length; i++) {
        final f = frames[i];
        if (since != null && f.timestamp.isBefore(since)) continue;
        if (f.screen == null && since == null) continue;
        if (!f.timestamp.isBefore(end)) break;
        index = i;
        break;
      }
      if (index < 0) return null;
      start = frames[index].timestamp;
    }
    var last = index;
    while (last + 1 < frames.length &&
        frames[last + 1].timestamp.isBefore(end)) {
      last++;
    }
    // What the session may still upload of pictures, read now: the clip is
    // assembled against it, on another isolate when it is large.
    final budget = _images.budget;
    int? imageRoom;
    var charged = const <int>{};
    if (budget != null) {
      final session =
          sessionId ?? guardedOr('image budget', null, () => budget.sessionId);
      imageRoom = guardedOr('image budget', 0, () => budget.room(session));
      charged = guardedOr(
          'image budget', const <int>{}, () => budget.charged(session));
    }
    final input = WireframeClipInput(
      frames: frames.sublist(index, last + 1),
      pointers: [
        for (final p in _pointers)
          if (!p.timestamp.isBefore(start) && p.timestamp.isBefore(end)) p,
      ],
      start: start,
      end: end,
      fontStack: wireframeFontStack(defaultTargetPlatform),
      imageRoom: imageRoom,
      chargedPictures: charged,
    );
    final built = Stopwatch()..start();
    var nodes = 0;
    for (final frame in input.frames) {
      nodes += frame.nodes;
    }
    var background =
        input.frames.length > inlineClipFrames || nodes > inlineClipNodes;
    WireframeClip clip;
    if (background) {
      try {
        // The diff, the serialisation and the measuring of a clip with
        // several screens run on another isolate, not between frames.
        clip = await assembleWireframeClipInBackground(input);
      } catch (_) {
        background = false;
        clip = assembleWireframeClip(input);
      }
    } else {
      // A few small screens cost less to assemble than an isolate to
      // start.
      clip = assembleWireframeClip(input);
    }
    built.stop();
    _lastClipIsolate = clip.isolate;
    if (clip.omittedPictures > 0) WireframeImages.budgetUsedUp();
    if (debug) {
      final stats = _pacer.stats;
      print('Traceway: wireframe clip of ${clip.events.length} events, '
          '${clip.bytes ~/ 1024}KB, '
          '${(end.millisecondsSinceEpoch - start.millisecondsSinceEpoch) / 1000}s, '
          'built in ${built.elapsedMilliseconds} ms '
          '${background ? 'on a background isolate' : 'inline'} '
          '(per capture: UI ${stats.meanReadMs.toStringAsFixed(2)} ms, '
          'total ${stats.meanTotalMs.toStringAsFixed(2)} ms, over '
          '${stats.captures}; ${stats.medianRate ?? '-'}/s, '
          '${stats.dropped} dropped, interval ${_pacer.intervalMs} ms)');
    }
    return WireframeRecordingPayload(
      clipId: clipId,
      events: clip.events,
      startedAt: start,
      endedAt: end,
      approxBytes: clip.bytes,
      pictures: clip.pictures,
      omitPicture: clip.omitPicture,
    );
  }

  /// A clip of more frames than this, or of frames with more nodes than
  /// [inlineClipNodes] between them, is assembled on a background isolate:
  /// a few frames of a dense screen cost as much as many of a simple one.
  static const int inlineClipFrames = 8;
  static const int inlineClipNodes = 1500;

  String? _lastClipIsolate;

  /// The debug name of the isolate that assembled the last clip.
  @visibleForTesting
  String? get lastClipIsolate => _lastClipIsolate;

  /// The index of the frame showing at [at]: the last one taken at or
  /// before it, or -1.
  static int _frameAtIn(List<WireframeFrame> frames, DateTime at) {
    for (var i = frames.length - 1; i >= 0; i--) {
      if (!frames[i].timestamp.isAfter(at)) return i;
    }
    return -1;
  }
}
