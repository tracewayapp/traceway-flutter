import 'dart:async';

import '../core/settings.dart';
import '../guarded.dart';
import 'collection_budget.dart';
import 'recordings_transport.dart';
import 'replay_source.dart';

/// Runs the screen recording according to the replay mode, like the browser
/// SDK runs rrweb:
///
/// - `off` stops recording and forgets the frames.
/// - `buffer` keeps the last frames in the recorder's ring buffer (150
///   frames, about 30 s by default) and uploads a clip only when a trigger or
///   capture flushes it.
/// - `stream` (a capture or trigger that asks for replay, or a rule) uploads
///   the session as consecutive segments, one every [segmentMs]; after the
///   first, a window in which a wireframe recorder captured nothing new (a
///   screen that stayed as it was) uploads none. The app leaving is
///   something new: the segment cut on the way out ends with it away.
///
/// The session's segments never overlap: each starts where the previous one
/// uploaded for the session ended, so the dashboard plays them in a row.
///
/// A clip that fails to encode while the app is away is tried again once
/// when it comes back: iOS invalidates the hardware encoder in the
/// background, and the frames are still in the recorder's ring then.
class ReplayController {
  ReplayController({
    required this.transport,
    required this.sessionId,
    required this.nextSegmentIndex,
    this.segmentMs = 8000,
    CollectionBudget? budget,
    DateTime Function()? now,
    this.onBudgetExceeded,
  })  : budget = budget ?? CollectionBudget(),
        _now = now ?? DateTime.now;

  final RecordingsTransport transport;
  final String? Function() sessionId;
  final int Function() nextSegmentIndex;
  final CollectionBudget budget;

  /// Called when a clip is dropped because its session used its budget.
  final void Function()? onBudgetExceeded;

  /// How long a streamed segment is. Must stay below the frame ring buffer's
  /// length, or frames are evicted before they are uploaded.
  int segmentMs;
  final DateTime Function() _now;

  ReplaySource? _source;

  /// The recorder clips come from, if one is attached.
  ReplaySource? get source => _source;
  Mode _mode = Mode.off;
  int _maxAgeMs = 600000;

  /// The clips being encoded, each with the session its budget is charged
  /// to.
  final Map<Future<void>, String?> _encodings = {};
  Timer? _segmentTimer;

  /// The end of the last frames uploaded as part of the current session.
  DateTime? _sessionCursor;

  /// Whether the stream has uploaded a segment since it started: the first
  /// one goes up even when the screen has not changed since.
  bool _streamed = false;

  /// Whether the app left the foreground (inactive, then paused) and has not
  /// come back yet.
  bool _away = false;

  /// The clips whose encode failed while the app was away, oldest first,
  /// each to be tried once more when it comes back. Replay is kept in memory
  /// only: when the app is killed in the background they are lost.
  final List<_Retry> _retries = [];

  // A finished clip can outlive its recorder. A retry needs the original
  // buffer, which is cleared on detach, even if the same recorder returns.
  int _attachment = 0;

  /// How many failed clips wait for the app to come back, the newest kept.
  static const int maxRetries = 3;

  /// Counts [dropUnsent]: a clip asked for before the last one is not sent.
  int _generation = 0;

  Mode get mode => _mode;

  void attach(ReplaySource? source) {
    final previous = _source;
    if (previous != null && !identical(previous, source)) {
      // A detached recorder can miss a policy change before it returns.
      _attachment++;
      _retries.clear();
      previous.stop();
      previous.clearBuffer();
    }
    if (source == null) _stopTimer();
    _source = source;
    _sync();
  }

  /// [sessionSampled] is whether the session falls inside
  /// `replay.sessionSampleRate`; sessions outside it never stream.
  void apply(Mode mode, {required int maxAgeMs, bool sessionSampled = true}) {
    _maxAgeMs = maxAgeMs;
    final effective =
        mode == Mode.stream && !sessionSampled ? Mode.buffer : mode;
    final previous = _mode;
    if (previous == Mode.stream && effective == Mode.buffer) {
      if (_sessionStarting) {
        // A session that starts outside the sample streamed only for the
        // moment between its start and this call, with the mode of the
        // session before it, which uploaded its last segment when it
        // ended: nothing of this one is uploaded, and it buffers as if it
        // had begun that way.
        _sessionCursor = null;
      } else {
        // What was recorded since the last segment still belongs to the
        // session that was streaming.
        _cutSegment();
      }
    }
    _sessionStarting = false;
    _mode = effective;
    if (effective == Mode.stream && previous != Mode.stream) {
      final now = _now();
      final cursor = _sessionCursor;
      // Right after a lookback flush (a capture), streaming continues where
      // the flushed clip ended; otherwise it starts now.
      if (cursor == null || now.difference(cursor).inMilliseconds > 1000) {
        _sessionCursor = now;
      }
      _streamed = false;
    }
    _sync();
  }

  void _sync() {
    final source = _source;
    if (_mode != Mode.stream) _stopTimer();
    if (_mode == Mode.off) {
      // Even a detached recorder can have an encode still in flight.
      dropUnsent();
      _sessionCursor = null;
      if (source != null && source.isRunning) source.stop();
      source?.clearBuffer();
      return;
    }
    if (source == null) return;
    if (!source.isRunning) source.start();
    if (_mode == Mode.stream) {
      _segmentTimer ??= Timer.periodic(Duration(milliseconds: segmentMs),
          (_) => guarded('replay segment', () => _cutSegment(timed: true)));
    }
  }

  void _stopTimer() {
    _segmentTimer?.cancel();
    _segmentTimer = null;
  }

  /// Masking or the image policy became stricter: the clips made so far
  /// that have not gone to the network (waiting for their first upload or a
  /// retry, or still being made) show what may no longer be uploaded.
  void dropUnsent() {
    _generation++;
    _retries.clear();
    _encodings.clear();
    transport.discard();
  }

  /// Uploads the frames of the last [lookbackMs]. With [exceptionId] the
  /// clip is that exception's; without, it is part of the session (a
  /// capture's lookback). Returns false when no clip can be made.
  bool flush(int lookbackMs, String? exceptionId) {
    final source = _source;
    if (_mode == Mode.off || source == null) return false;
    final until = _now();
    final windowMs = lookbackMs < _maxAgeMs ? lookbackMs : _maxAgeMs;
    final since = until.subtract(Duration(milliseconds: windowMs));
    final hasException = exceptionId != null && exceptionId.isNotEmpty;

    if (_mode == Mode.stream) {
      if (!hasException) {
        // The session already streams; a capture's lookback adds nothing.
        _cutSegment();
        return true;
      }
      // The exception gets a clip of its own. It is not part of the
      // session, whose segments are streamed anyway.
      if (!source.hasFrames(since: since, until: until)) return false;
      _encode(since: since, until: until, exceptionId: exceptionId);
      return true;
    }

    final session = sessionId();
    if (session == null && !hasException) return false;
    var from = since;
    final cursor = _sessionCursor;
    // (A cursor later than now: the wall clock was set back since. The
    // window is the lookback then, not empty until the clock has caught
    // up.)
    if (session != null &&
        cursor != null &&
        cursor.isAfter(from) &&
        !cursor.isAfter(until)) {
      from = cursor;
    }
    var clipped = false;
    if (hasException && from != since) {
      // Part of the window already went up with the session: the exception
      // still gets a clip of the whole window, outside the session.
      if (!source.hasFrames(since: since, until: until)) return false;
      _encode(since: since, until: until, exceptionId: exceptionId);
      clipped = true;
    }
    if (!source.hasFrames(since: from, until: until)) return clipped;
    _encode(
      since: from,
      until: until,
      exceptionId: hasException && !clipped ? exceptionId : null,
      session: session,
      index: session == null ? null : nextSegmentIndex(),
    );
    if (session != null) _sessionCursor = until;
    return true;
  }

  /// Streams what was recorded since the last segment of the session.
  /// [session] overrides the current session, for the one that just ended.
  /// A [timed] cut waits while an earlier clip is still encoding: on a
  /// device too slow to keep up the next segment covers more instead of
  /// clips piling up in memory, and frames the ring buffer drops meanwhile
  /// are lost. [throughNow]: the window takes in what is stamped this very
  /// millisecond (the away frame of the app leaving), which a window ending
  /// now leaves to the next one.
  void _cutSegment({
    String? session,
    bool timed = false,
    bool throughNow = false,
    int? untilMs,
  }) {
    final source = _source;
    final id = session ?? sessionId();
    if (source == null || id == null || _mode != Mode.stream) return;
    if (timed && _encodings.isNotEmpty) return;
    final Object recorder = source;
    final now = _now();
    var until = throughNow ? now.add(const Duration(milliseconds: 1)) : now;
    if (untilMs != null) {
      final cap = DateTime.fromMillisecondsSinceEpoch(untilMs, isUtc: now.isUtc);
      if (cap.isBefore(until)) until = cap;
    }
    final since = _sessionCursor ??
        until.subtract(Duration(milliseconds: segmentMs));
    _sessionCursor = until;
    if (!since.isBefore(until) ||
        !source.hasFrames(since: since, until: until)) {
      return;
    }
    // A screen that stayed as it was since the last segment is not sent
    // again, as the browser SDK sends nothing for an idle page. The next
    // segment starts with the whole screen, as every segment does, so it
    // plays on its own after the gap.
    if (_streamed &&
        recorder is ChangeSource &&
        !guardedOr('replay changes', true,
            () => recorder.hasChanges(since: since, until: until))) {
      return;
    }
    _streamed = true;
    _encode(since: since, until: until, session: id, index: nextSegmentIndex());
  }

  /// [retry] is a clip that failed while the app was away, tried again under
  /// the session, index and budget it was first made for.
  void _encode({
    required DateTime since,
    required DateTime until,
    String? exceptionId,
    String? session,
    int? index,
    _Retry? retry,
  }) {
    final source = _source!;
    final clipId = exceptionId ?? '${session}_$index';
    // An exception's clip outside the session still counts against the
    // budget of the session it happened in.
    final budgetSession =
        retry == null ? session ?? sessionId() : retry.budgetSession;
    final generation = _generation;
    final attachment = _attachment;
    final future = () async {
      try {
        SessionRecordingPayload? clip;
        final Object recorder = source;
        try {
          // Taken now, before anything is awaited: the frames are chosen
          // when the clip is asked for.
          clip = recorder is SessionScopedReplaySource
              ? await recorder.captureRecording(clipId,
                  since: since, until: until, sessionId: budgetSession)
              : await source.captureRecording(clipId,
                  since: since, until: until);
        } catch (_) {
          // Failed like a clip that came back empty.
        }
        if (_mode == Mode.off || generation != _generation) return;
        if (clip == null) {
          // The platform encoder may not work in the background: tried
          // again once the app is back, while the frames are in the ring.
          if (_away && retry == null && attachment == _attachment) {
            _retries.add((
              since: since,
              until: until,
              exceptionId: exceptionId,
              session: session,
              index: index,
              budgetSession: budgetSession,
            ));
            if (_retries.length > maxRetries) _retries.removeAt(0);
          }
          return;
        }
        if (clip.events.isEmpty) return;
        // Two overlapping encodes can both have seen the same room.
        // Recheck synchronously with admission and keep the layout.
        var size = clip.approxBytes;
        final pictures = <int, int>{};
        if (clip.pictures.isNotEmpty) {
          var room = budget.imageRoom(budgetSession);
          final charged = budget.chargedImages(budgetSession);
          for (final MapEntry(key: id, value: bytes) in clip.pictures.entries) {
            if (!charged.contains(id)) {
              if (bytes > room) {
                if (clip is! WireframeRecordingPayload) return;
                final removed = clip.omitPicture(id);
                if (size != null) size -= removed;
                continue;
              }
              room -= bytes;
            }
            pictures[id] = bytes;
          }
        }
        final segment = RecordingSegment(
          exceptionId: exceptionId,
          sessionId: session,
          segmentIndex: index,
          events: clip.events,
          startedAt: clip.startedAt,
          endedAt: clip.endedAt,
          approxBytes: size,
        );
        if (!budget.admit(
            budgetSession, 256 + segment.bytes, clip.events.length)) {
          onBudgetExceeded?.call();
          return;
        }
        // Its pictures leave the device with it: counted now, each once per
        // session, not when they were made.
        budget.chargeImages(budgetSession, pictures);
        // A kill after upload but before the delayed state write would
        // let the next run overwrite this segment.
        final saving = index == null ? null : budget.flush();
        if (saving != null) {
          await saving;
          if (generation != _generation) return;
        }
        transport.send([segment]);
      } catch (_) {
        // Anything else that fails loses the clip, never the app.
      }
    }();
    _encodings[future] = budgetSession;
    future.whenComplete(() => _encodings.remove(future));
  }

  /// Whether [sessionId] has replay: uploaded, or a clip charged to it
  /// still being encoded or waiting for the app to come back to be tried
  /// again, which goes up in the mode it was recorded in.
  bool hasReplayFor(String sessionId) =>
      _encodings.containsValue(sessionId) ||
      _retries.any((retry) => retry.budgetSession == sessionId) ||
      budget.hasUploaded(sessionId);

  /// The session ended: a streaming one uploads its last segment under the
  /// session it belongs to. [untilMs], when given (an idle or max-duration
  /// expiry), caps the segment end at the session's end time instead of now.
  /// Returns a future that completes once this session's in-flight encodes
  /// have finished, or null when none are running.
  Future<void>? onSessionEnd(String endedSessionId, {int? untilMs}) {
    _cutSegment(session: endedSessionId, untilMs: untilMs);
    _sessionCursor = null;
    final pending = [
      for (final entry in _encodings.entries)
        if (entry.value == endedSessionId) entry.key,
    ];
    return pending.isEmpty ? null : Future.wait(pending).then((_) {});
  }

  /// The SDK is shutting down: a streaming session uploads what it
  /// recorded since its last segment, and the timer cuts no other while
  /// that one is sent. [drain] waits for it; [stop] follows.
  void finish(String sessionId) {
    _cutSegment(session: sessionId);
    _stopTimer();
  }

  /// A session started. The client applies the mode for it next: until
  /// then the mode is the one the session before it had.
  void onSessionStart() {
    _sessionCursor = _mode == Mode.stream ? _now() : null;
    _streamed = false;
    _sessionStarting = true;
  }

  /// Whether a session started and [apply] has not been called for it yet.
  bool _sessionStarting = false;

  /// The app is leaving the foreground: a streaming session cuts its
  /// segment now, while the platform encoder still works. Inactive comes
  /// before hidden and paused; one that passes (the control centre) only
  /// makes a shorter segment.
  void onInactive() {
    _away = true;
    _cutSegment();
  }

  /// The app went to the background and may be killed there (on a desktop:
  /// its window is hidden): a streaming session uploads what it has, ending
  /// with the app away. The recorder is told first, so the segment ends
  /// with the away frame whichever of the two hears of the background
  /// first. A recorder that records no such thing captured nothing since
  /// [onInactive], and nothing is encoded.
  void onPaused() {
    _away = true;
    final Object? recorder = _source;
    final left = recorder is ChangeSource &&
        guardedOr('replay away', false, recorder.appLeft);
    _cutSegment(throughNow: left);
  }

  /// The app is back: the clips that failed to encode while it was away are
  /// tried once more, from the frames still in the ring.
  void onResumed() {
    _away = false;
    final retries = List.of(_retries);
    _retries.clear();
    if (_source == null || _mode == Mode.off) return;
    for (final retry in retries) {
      _encode(
        since: retry.since,
        until: retry.until,
        exceptionId: retry.exceptionId,
        session: retry.session,
        index: retry.index,
        retry: retry,
      );
    }
  }

  /// How long [drain] waits for clips being encoded: a platform encoder
  /// that never answers must not keep `flush` or `shutdown` from
  /// completing. Such a clip still uploads if it is ever made.
  Duration drainTimeout = const Duration(seconds: 10);

  /// Waits for clips currently being encoded, up to [drainTimeout], without
  /// waiting for network uploads.
  Future<void> drainEncodings() => Future.wait(List.of(_encodings.keys))
      .timeout(drainTimeout, onTimeout: () => const [])
      .then((_) {});

  /// Waits for clips being encoded, up to [drainTimeout], and for their
  /// upload. Clips waiting for the app to come back are not waited for.
  Future<void> drain() async {
    await drainEncodings();
    await transport.flush();
  }

  void stop() {
    _stopTimer();
    _generation++;
    _encodings.clear();
    _retries.clear();
    transport.close();
    _source?.stop();
  }
}

/// A clip that failed to encode while the app was away: its window, what it
/// belongs to, and the session its budget is charged to.
typedef _Retry = ({
  DateTime since,
  DateTime until,
  String? exceptionId,
  String? session,
  int? index,
  String? budgetSession,
});
