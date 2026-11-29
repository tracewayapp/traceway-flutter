import 'dart:math';

/// Schedules [callback] after [delayMs]; the function it returns cancels it.
typedef PacerSchedule = void Function() Function(
    int delayMs, void Function() callback);

/// Decides when the screen is read for the wireframe, by the capture rules
/// every replay SDK follows:
///
/// - at most [maxFps] captures a second: [baseIntervalMs] (200 ms or more)
///   between the starts of two captures;
/// - only when the screen is dirty: frames, touches and pictures that
///   become ready only call [markDirty], and a capture always reads the
///   screen as it is then;
/// - never queued: a tick that comes while the previous capture is still
///   being processed elsewhere ([processingStarted]) is dropped;
/// - a time bank: a read starts only while the reads of the last second
///   took under [bankUs] of this isolate, and an overdraw is carried: after
///   a read that took the bank past that (one read of 300 ms, say), the
///   next waits until the reads are a tenth of the time again (3 s after
///   it started). Ticks are dropped while the bank is spent;
/// - what drives the backoff is the bank and the processing: a dropped tick,
///   or a capture taking longer than the interval, doubles the interval,
///   down to one capture a second ([floorIntervalMs]). One heavy capture
///   (the first of a new route) is one step, however many ticks its cost
///   holds back: the doubling compounds only while further ticks in a row
///   find the previous capture still processing, or while the next
///   captures are heavy too. A read over [slowReadUs] is one step down
///   from the full rate, no more, and not even that once the last
///   [recoverAfter] reads fit the bank at the full rate; the rate comes
///   back, a step after [recoverAfter] captures in a row, once reads that
///   long fit the bank at the faster rate;
/// - settle captures: when a scroll comes to rest ([markSettled]), the
///   route changes (the recorder calls [markSettled] after the new route's
///   first frame) or typing pauses ([markTyped], [typingSettleMs] after the
///   last keystroke), one capture as soon as [baseIntervalMs] since the
///   last and the bank allow, whatever the backoff, so the replay shows the
///   new screen and where things came to rest.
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
  static const int recoverAfter = 3;
  static const int typingSettleMs = 300;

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

  /// The last capture lowered the rate already: on its own, a capture
  /// lowers it one step at most.
  bool _stepped = false;

  /// Ticks dropped in a row while the last capture is still processing.
  int _busyTicks = 0;

  /// Captures in a row whose read would fit the bank at the full rate.
  int _fitAtFullRate = 0;

  /// A settle capture is due: the next tick keeps only the asked-for rate.
  bool _settle = false;
  int? _lastTypedMs;
  void Function()? _typingCancel;

  /// The reads of the last [bankWindowMs]: (start, microseconds).
  final List<(int, int)> _bank = [];

  /// What the reads older than that overdrew, as it was at [_carryAtMs]:
  /// the most any stretch that starts at one of them holds over its tenth.
  /// Every later read adds to it. Null before any read left the window.
  int? _carryUs;
  int _carryAtMs = 0;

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
    _typingCancel?.call();
    _typingCancel = null;
  }

  /// The screen may have changed: it is read at the next tick.
  void markDirty() {
    _dirty = true;
    // During a read the next tick waits for what the read says of the rate.
    if (!_reading) _arm();
  }

  /// The screen came to rest (a scroll ended, typing paused) or must be
  /// read again soon (a stricter privacy setting dropped the frames held):
  /// one capture as soon as [baseIntervalMs] since the last one and the
  /// bank allow, whatever the backoff. A tick already due later is timed
  /// again.
  void markSettled() {
    _settle = true;
    _cancel?.call();
    _cancel = null;
    markDirty();
  }

  /// A keystroke changed a text field: the screen is dirty, and once typing
  /// pauses for [typingSettleMs] the text is captured ([markSettled]),
  /// unless a capture after the last keystroke already has it.
  void markTyped() {
    _lastTypedMs = _nowMs();
    markDirty();
    _typingCancel?.call();
    _typingCancel = _schedule(typingSettleMs, () {
      _typingCancel = null;
      final typed = _lastTypedMs, last = _lastStartMs;
      if (!_running || typed == null || (last != null && last >= typed)) {
        return;
      }
      markSettled();
    });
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
    final interval = _settle ? baseIntervalMs : _intervalMs;
    var delay = last == null ? 0 : last + interval - now;
    if (atLeastMs != null && delay < atLeastMs) delay = atLeastMs;
    _cancel = _schedule(delay < 0 ? 0 : delay, _tick);
  }

  void _tick() {
    _cancel = null;
    if (!_running || !_dirty) return;
    final now = _nowMs();
    if (_busy) {
      // Never queued: this tick is lost, the next one reads the screen,
      // and the captures slow down: one step for this capture, and one
      // more for each further tick in a row that still finds it busy.
      stats.dropped++;
      if (_busyTicks++ > 0) {
        _backOff();
      } else {
        _stepDown();
      }
      _arm(atLeastMs: _settle ? baseIntervalMs : _intervalMs);
      return;
    }
    final refill = _bankRefillMs(now);
    if (refill > 0) {
      // The reads of the last second spent the bank: the last capture's
      // step, if it has not taken it yet.
      stats.dropped++;
      _stepDown();
      _arm(atLeastMs: refill);
      return;
    }
    _dirty = false;
    _settle = false;
    _stepped = false;
    _busyTicks = 0;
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
    final carry = _carryUs;
    if (carry != null) _carryUs = carry + readUs;
    if (_busy) {
      _processedReadUs = readUs;
      if (_dirty) _arm();
    } else {
      _finished(readUs, readUs);
    }
  }

  /// How long until the bank has room for one more read, or 0 when it has
  /// now. It has when the reads that started in the last second took under
  /// [bankUs], and no stretch longer than a second that ends now holds
  /// more than a tenth of itself in reads: an overdraw is carried
  /// ([_carryUs]) until time has paid it back.
  int _bankRefillMs(int now) {
    // The reads that left the last second: each stretch that starts at one
    // of them owes what it holds over its tenth.
    while (_bank.isNotEmpty && _bank.first.$1 <= now - bankWindowMs) {
      var held = 0;
      for (final (_, us) in _bank) {
        held += us;
      }
      final owed = held - _allowanceUs(now - _bank.first.$1);
      final carried = _carried(now);
      if (carried == null || owed > carried) {
        _carryUs = owed;
        _carryAtMs = now;
      }
      _bank.removeAt(0);
    }
    var waitMs = 0;
    final carried = _carried(now);
    if (carried != null && carried > 0) {
      waitMs = _paidBackMs(carried);
    }
    // The reads of the last second, the newest first: a stretch that
    // starts at one of them and holds the bank or more waits until it is
    // long enough for that to be its tenth, a second at least.
    var held = 0;
    for (var i = _bank.length - 1; i >= 0; i--) {
      final (at, us) = _bank[i];
      held += us;
      if (held < bankUs) continue;
      final int paidBack = max(bankWindowMs, _paidBackMs(held));
      final until = at + paidBack;
      if (until - now > waitMs) waitMs = until - now;
    }
    return waitMs;
  }

  /// How long a stretch must be for [us] of reads to be a tenth of it.
  static int _paidBackMs(int us) => (us * bankWindowMs + bankUs - 1) ~/ bankUs;

  /// A tenth of [ms], in microseconds: what the reads of a stretch that
  /// long may take.
  static int _allowanceUs(int ms) => ms * bankUs ~/ bankWindowMs;

  /// The overdraw carried from the reads older than a second, as it is at
  /// [now]: time pays it back at the bank's rate. Zero or less is none.
  int? _carried(int now) {
    final carry = _carryUs;
    return carry == null ? null : carry - _allowanceUs(now - _carryAtMs);
  }

  int get _ceilingMs => max(floorIntervalMs, baseIntervalMs);

  void _backOff() {
    _fast = 0;
    _stepped = true;
    _intervalMs = min(_intervalMs * 2, _ceilingMs);
  }

  /// The last capture's one step down, unless it took it already.
  void _stepDown() {
    if (!_stepped) _backOff();
  }

  void _finished(int readUs, int totalUs) {
    stats._capture(readUs, totalUs);
    final faster = max(baseIntervalMs, _intervalMs ~/ 2);
    _fitAtFullRate =
        readUs * 1000 ~/ baseIntervalMs <= bankUs ? _fitAtFullRate + 1 : 0;
    if (totalUs > _intervalMs * 1000) {
      // Still being processed when the next tick was due: one step, which
      // a tick that found it busy may have taken already.
      _stepDown();
    } else if (readUs > slowReadUs &&
        _intervalMs < 2 * baseIntervalMs &&
        _fitAtFullRate <= recoverAfter) {
      // A long read: one step down from the full rate, no further. Reads
      // this long that keep fitting the bank are this device's normal.
      _fast = 0;
      _stepped = true;
      _intervalMs = min(2 * baseIntervalMs, _ceilingMs);
    } else if (_intervalMs > baseIntervalMs &&
        readUs * 1000 ~/ faster <= bankUs) {
      // Reads this long fit the bank at the faster rate.
      if (++_fast >= recoverAfter) {
        _fast = 0;
        _intervalMs = faster;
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
