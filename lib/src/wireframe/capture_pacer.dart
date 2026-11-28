import 'dart:math';

/// Schedules [callback] after [delayMs]; the function it returns cancels it.
typedef PacerSchedule = void Function() Function(
    int delayMs, void Function() callback);

/// Decides when the screen is read for the wireframe, by the capture rules
/// every replay SDK follows:
///
/// - at most [maxFps] captures a second: [baseIntervalMs] (200 ms or more)
///   between the starts of two captures;
/// - only when the screen is dirty: frames, touches, a scroll that ends and
///   pictures that become ready only call [markDirty], and a capture always
///   reads the screen as it is then;
/// - never queued: a tick that comes while the previous capture is still
///   being processed elsewhere ([processingStarted]) is dropped;
/// - a time bank: the reads may take at most [bankUs] of this isolate in any
///   rolling second, and ticks are dropped while it is spent;
/// - falling behind (a read over [slowReadUs], or a capture taking longer
///   than the interval) doubles the interval, down to one capture a second
///   ([floorIntervalMs]); [recoverAfter] fast captures in a row halve it
///   again, back to [baseIntervalMs].
///
/// It measures every capture ([stats]): the time since the previous start,
/// the read on this isolate, and the whole capture.
class CapturePacer {
  CapturePacer({
    required int fps,
    required this.read,
    required int Function() nowMs,
    required PacerSchedule schedule,
  })  : baseIntervalMs = 1000 ~/ clampFps(fps),
        _intervalMs = 1000 ~/ clampFps(fps),
        _nowMs = nowMs,
        _schedule = schedule;

  static const int maxFps = 5;
  static const int floorIntervalMs = 1000;
  static const int bankWindowMs = 1000;
  static const int bankUs = 100000;
  static const int slowReadUs = 8000;
  static const int fastReadUs = 4000;
  static const int recoverAfter = 3;

  /// 1 to [maxFps]; 0 or less is the default, [maxFps].
  static int clampFps(int fps) =>
      fps <= 0 ? maxFps : (fps > maxFps ? maxFps : fps);

  /// The interval at the asked-for rate.
  final int baseIntervalMs;

  /// Reads the screen now, on this isolate, and returns how long that took
  /// in microseconds.
  final int Function() read;
  final int Function() _nowMs;
  final PacerSchedule _schedule;

  int _intervalMs;
  void Function()? _cancel;
  bool _running = false;
  bool _dirty = false;
  bool _busy = false;
  bool _reading = false;
  int? _lastStartMs;
  int _processedStartMs = 0;
  int _processedReadUs = 0;
  int _fast = 0;

  /// The reads of the last [bankWindowMs]: (start, microseconds).
  final List<(int, int)> _bank = [];

  final CaptureStats stats = CaptureStats();

  /// The interval now, between [baseIntervalMs] and [floorIntervalMs].
  int get intervalMs => _intervalMs;

  bool get isRunning => _running;

  /// Nothing to capture and nothing due.
  bool get settled => _cancel == null && !_dirty && !_busy;

  void start() {
    if (_running) return;
    _running = true;
    if (_dirty) _arm();
  }

  void stop() {
    _running = false;
    _cancel?.call();
    _cancel = null;
  }

  /// The screen may have changed: it is read at the next tick.
  void markDirty() {
    _dirty = true;
    // During a read the next tick waits for what the read says of the rate.
    if (!_reading) _arm();
  }

  /// The screen must be read again as soon as the rate allows (a stricter
  /// privacy setting dropped the frames held): a tick already due later is
  /// timed again.
  void markDirtySoon() {
    _cancel?.call();
    _cancel = null;
    markDirty();
  }

  /// Work for the capture just read goes on elsewhere: the next tick is
  /// dropped until [processingFinished].
  void processingStarted() {
    _busy = true;
  }

  void processingFinished() {
    if (!_busy) return;
    _busy = false;
    _finished(_processedReadUs,
        max(_processedReadUs, (_nowMs() - _processedStartMs) * 1000));
  }

  void _arm({int? atLeastMs}) {
    if (_cancel != null || !_running || !_dirty) return;
    final now = _nowMs();
    final last = _lastStartMs;
    var delay = last == null ? 0 : last + _intervalMs - now;
    if (atLeastMs != null && delay < atLeastMs) delay = atLeastMs;
    _cancel = _schedule(delay < 0 ? 0 : delay, _tick);
  }

  void _tick() {
    _cancel = null;
    if (!_running || !_dirty) return;
    final now = _nowMs();
    if (_busy) {
      // Never queued: this tick is lost, the next one reads the screen.
      stats.dropped++;
      _arm(atLeastMs: _intervalMs);
      return;
    }
    final refill = _bankRefillMs(now);
    if (refill > 0) {
      stats.dropped++;
      _arm(atLeastMs: refill);
      return;
    }
    _dirty = false;
    final last = _lastStartMs;
    if (last != null) stats._since(now - last);
    _lastStartMs = now;
    _processedStartMs = now;
    _reading = true;
    final int readUs;
    try {
      readUs = read();
    } finally {
      _reading = false;
    }
    _bank.add((now, readUs));
    if (_busy) {
      _processedReadUs = readUs;
      if (_dirty) _arm();
    } else {
      _finished(readUs, readUs);
    }
  }

  /// How long until the reads of the last second leave room for one more,
  /// or 0 when they do now.
  int _bankRefillMs(int now) {
    _bank.removeWhere((entry) => entry.$1 <= now - bankWindowMs);
    var spent = 0;
    for (final (_, us) in _bank) {
      spent += us;
    }
    if (spent < bankUs) return 0;
    // The oldest read leaves the window first.
    var left = spent;
    for (final (at, us) in _bank) {
      left -= us;
      if (left < bankUs) return max(1, at + bankWindowMs - now);
    }
    return bankWindowMs;
  }

  void _finished(int readUs, int totalUs) {
    stats._capture(readUs, totalUs);
    final slow = readUs > slowReadUs || totalUs > _intervalMs * 1000;
    if (slow) {
      _fast = 0;
      _intervalMs = min(_intervalMs * 2, max(floorIntervalMs, baseIntervalMs));
    } else if (readUs <= fastReadUs && totalUs * 2 <= _intervalMs * 1000) {
      if (++_fast >= recoverAfter && _intervalMs > baseIntervalMs) {
        _fast = 0;
        _intervalMs = max(baseIntervalMs, _intervalMs ~/ 2);
      }
    } else {
      _fast = 0;
    }
    stats.intervalMs = _intervalMs;
    if (_dirty) _arm();
  }
}

/// What the captures cost and how often they ran, since [reset].
class CaptureStats {
  int captures = 0;

  /// Ticks dropped: the previous capture was still being processed, or the
  /// time bank was spent.
  int dropped = 0;
  int readUs = 0;
  int totalUs = 0;
  int maxReadUs = 0;

  /// The pacer's interval after the last capture.
  int intervalMs = 0;

  /// The times between two capture starts, per millisecond up to 2 s. A
  /// longer gap is a pause in the app, not a rate.
  final List<int> _gaps = List.filled(2001, 0);

  void reset() {
    captures = dropped = readUs = totalUs = maxReadUs = 0;
    _gaps.fillRange(0, _gaps.length, 0);
  }

  void _since(int ms) {
    if (ms < 0 || ms > 2000) return;
    _gaps[ms]++;
  }

  void _capture(int read, int total) {
    captures++;
    readUs += read;
    totalUs += total;
    if (read > maxReadUs) maxReadUs = read;
  }

  /// The median rate while capturing, in captures a second, or null before
  /// two captures came within 2 s of each other.
  double? get medianRate {
    final count = _gaps.fold<int>(0, (a, b) => a + b);
    if (count == 0) return null;
    var seen = 0;
    for (var i = 0; i < _gaps.length; i++) {
      seen += _gaps[i];
      if (seen * 2 >= count) return i == 0 ? null : (10000 / i).round() / 10;
    }
    return null;
  }

  double get meanReadMs =>
      captures == 0 ? 0 : (readUs / captures / 10).round() / 100;
  double get meanTotalMs =>
      captures == 0 ? 0 : (totalUs / captures / 10).round() / 100;

  /// The session attributes: the effective rate and the dropped ticks, and
  /// the mean time per capture on the UI isolate and in all.
  Map<String, Object> toAttributes() {
    final rate = medianRate;
    return {
      if (rate != null) 'traceway.replay.capture_rate': rate,
      'traceway.replay.captures': captures,
      'traceway.replay.dropped_captures': dropped,
      'traceway.replay.capture_ui_ms': meanReadMs,
      'traceway.replay.capture_total_ms': meanTotalMs,
    };
  }
}
