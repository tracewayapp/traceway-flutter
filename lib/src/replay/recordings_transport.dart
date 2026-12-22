import 'dart:async';
import 'dart:convert';
import 'dart:io' show gzip;
import 'dart:isolate';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;

import '../core/refusal_gate.dart';
import '../core/timed_post.dart';
import '../guarded.dart';

class RecordingSegment {
  RecordingSegment({
    this.exceptionId,
    this.sessionId,
    this.segmentIndex,
    required this.events,
    this.startedAt,
    this.endedAt,
    this.approxBytes,
  });

  /// The `traceway.exception.id` of the exception this segment is a clip of.
  final String? exceptionId;
  final String? sessionId;
  final int? segmentIndex;
  final List<Map<String, dynamic>> events;
  final DateTime? startedAt;
  final DateTime? endedAt;

  /// Size of the events as JSON when known; see [SessionRecordingPayload].
  final int? approxBytes;

  /// What the segment weighs in the upload queue.
  int get bytes {
    final known = approxBytes;
    if (known != null) return known;
    var total = 0;
    for (final event in events) {
      final data = event['data'];
      if (data is String) total += data.length;
    }
    return total;
  }

  Map<String, dynamic> toJson() => {
        if (exceptionId != null) 'exceptionId': exceptionId,
        if (sessionId != null) 'sessionId': sessionId,
        if (segmentIndex != null) 'segmentIndex': segmentIndex,
        'events': events,
        if (startedAt != null) 'startedAt': startedAt!.toUtc().toIso8601String(),
        if (endedAt != null) 'endedAt': endedAt!.toUtc().toIso8601String(),
      };
}

class _Batch {
  _Batch(this.segments) {
    for (final segment in segments) {
      bytes += segment.bytes;
    }
  }
  final List<RecordingSegment> segments;
  int bytes = 0;
  int attempts = 0;

  /// The gzipped request body, made once for every attempt.
  List<int>? body;
}

/// Batches up to this size are encoded where they are sent; larger ones
/// (clips with pictures) in a background isolate, so the UI isolate never
/// JSON-encodes and gzips them.
const int inlineEncodeMaxBytes = 16 * 1024;

List<int> _encodeBody(Map<String, Object?> body) =>
    gzip.encode(JsonUtf8Encoder().convert(body));

const List<int> _defaultRetryDelaysMs = [5000, 30000, 120000];
typedef _Delay = ({int ms, bool fromServer, bool requeue});

/// The server refuses this one batch for good: it is dropped, and the next
/// is sent. A 401, 403 or 404 refuses them all: see [RefusalGate].
const Set<int> _permanentFailures = {400, 413, 422};
const int _defaultMaxQueuedBytes = 10 * 1024 * 1024;

/// Sends replay clips to the dedicated, non-OpenTelemetry recordings
/// endpoint. Failed batches are retried a few times with growing delays and
/// then dropped, so a server that keeps rejecting them cannot grow memory.
/// What waits is bounded by [maxQueuedBytes] too: a device that streams
/// while offline drops its oldest segments.
///
/// After a 401, 403 or 404 (a wrong or revoked token, a wrong address) the
/// transport pauses, for a minute at first and up to 30 minutes while the
/// server keeps refusing: what waits is given up with the refused batch,
/// and so is every segment handed over during the pause, without a request.
class RecordingsTransport {
  RecordingsTransport({
    required this.url,
    required this.token,
    http.Client? httpClient,
    List<int>? retryDelaysMs,
    this.maxQueuedBytes = _defaultMaxQueuedBytes,
    this.onFailed,
    RefusalGate? gate,
  })  : _http = httpClient ?? http.Client(),
        _retryDelaysMs = retryDelaysMs ?? _defaultRetryDelaysMs,
        _gate = gate ?? RefusalGate(url);

  final String url;
  final String token;
  final http.Client _http;
  final List<int> _retryDelaysMs;
  final int maxQueuedBytes;

  /// The pause of [url] after it refused a batch: the client's gate for
  /// that URL, or one of this transport's own.
  final RefusalGate _gate;

  /// Called when segments were given up: dropped from a full queue,
  /// rejected by the server (or handed over while it is paused after a
  /// refusal), or out of retries.
  final void Function()? onFailed;
  final List<_Batch> _queue = [];
  int _queuedBytes = 0;
  ({Timer timer, bool fromServer})? _scheduled;
  Future<void>? _inFlight;
  int _generation = 0;
  bool _closed = false;

  int failedSegments = 0;
  int sentSegments = 0;

  /// Upload bodies encoded in a background isolate so far.
  @visibleForTesting
  static int backgroundEncodes = 0;

  Future<List<int>> _body(_Batch batch) async {
    final ready = batch.body;
    if (ready != null) return ready;
    final body = <String, Object?>{
      'segments': batch.segments.map((s) => s.toJson()).toList(),
    };
    final List<int> encoded;
    if (batch.bytes <= inlineEncodeMaxBytes) {
      encoded = _encodeBody(body);
    } else {
      backgroundEncodes++;
      List<int>? background;
      try {
        background = await Isolate.run(() => _encodeBody(body),
            debugName: 'traceway replay upload');
      } catch (_) {
        // No isolate to be had (a platform or a test without one): here.
      }
      encoded = background ?? _encodeBody(body);
    }
    return batch.body = encoded;
  }

  int get pending => _queue.fold(0, (n, b) => n + b.segments.length);

  void send(List<RecordingSegment> segments) {
    if (_closed || segments.isEmpty) return;
    final batch = _Batch(segments);
    // Paused after a refusal: given up as the refused batch was.
    if (_gate.paused) {
      _failed(batch);
      return;
    }
    _queue.add(batch);
    _queuedBytes += batch.bytes;
    _trimQueue();
    if (_scheduled == null) _schedule(0);
  }

  void _trimQueue() {
    while (_queuedBytes > maxQueuedBytes && _queue.length > 1) {
      final dropped = _queue.removeAt(0);
      _queuedBytes -= dropped.bytes;
      _failed(dropped);
    }
  }

  /// Forgets what waits to be sent; a request already made is not retried.
  void discard() {
    _generation++;
    _queue.clear();
    _queuedBytes = 0;
    // Retry-After covers this endpoint, including newly masked recordings.
    if (!_closed && _scheduled?.fromServer == true) return;
    _scheduled?.timer.cancel();
    _scheduled = null;
  }

  /// The final flush is over. No retry may outlive this client.
  void close() {
    _closed = true;
    discard();
  }

  Future<void> flush() async {
    final running = _inFlight;
    if (running != null) await running;
    // A flush can skip our backoff. An active Retry-After still applies,
    // including one received while the flush was waiting for a request.
    if (_scheduled?.fromServer == true) return;
    _scheduled?.timer.cancel();
    _scheduled = null;
    await _drain();
  }

  void _schedule(int ms, {bool fromServer = false}) {
    // A segment added during an upload may have scheduled an immediate
    // drain. The response's retry delay takes precedence.
    _scheduled?.timer.cancel();
    final timer = Timer(Duration(milliseconds: ms), () {
      _scheduled = null;
      unawaited(guardedAsync('replay upload', _drain));
    });
    _scheduled = (timer: timer, fromServer: fromServer);
  }

  Future<void> _drain() {
    final running = _inFlight;
    if (running != null) return running;
    final future = () async {
      while (_queue.isNotEmpty) {
        final batch = _queue.removeAt(0);
        _queuedBytes -= batch.bytes;
        final generation = _generation;
        final retry = await _post(batch, generation);
        if (_closed) return;
        if (retry != null) {
          // Consent may have changed while waiting for the response. Keep
          // the server's delay without putting the old clip back.
          final discarded = generation != _generation;
          if (discarded && !retry.fromServer) continue;
          if (!discarded && retry.requeue) {
            _queue.insert(0, batch);
            _queuedBytes += batch.bytes;
            // Newer batches may have filled the queue during this request.
            _trimQueue();
          }
          _schedule(retry.ms, fromServer: retry.fromServer);
          return;
        }
      }
    }()
        .whenComplete(() => _inFlight = null);
    _inFlight = future;
    return future;
  }

  /// Returns the delay before the next request, if any. A batch discarded
  /// while its body was made is never posted.
  Future<_Delay?> _post(_Batch batch, int generation) async {
    batch.attempts++;
    http.Response response;
    try {
      final body = await _body(batch);
      if (generation != _generation) return null;
      // Past its time the upload is aborted: what is left of a clip does
      // not keep going up behind the retry.
      response = await postWithTimeout(
        _http,
        Uri.parse(url),
        headers: {
          'Content-Type': 'application/json',
          'Content-Encoding': 'gzip',
          'Authorization': 'Bearer $token',
        },
        body: body,
        timeout: const Duration(seconds: 30),
      );
    } catch (_) {
      return _retryDelay(batch, null);
    }
    _gate.answered(response.statusCode);
    if (response.statusCode >= 200 && response.statusCode < 300) {
      sentSegments += batch.segments.length;
      return null;
    }
    if (isRefusal(response.statusCode)) {
      // What waits would be refused as well: it goes with this batch.
      _failed(batch);
      _queue.forEach(_failed);
      _queue.clear();
      _queuedBytes = 0;
      return null;
    }
    if (_permanentFailures.contains(response.statusCode)) {
      _failed(batch);
      return null;
    }
    return _retryDelay(batch, retryAfterMs(response));
  }

  _Delay? _retryDelay(_Batch batch, int? requested) {
    // Retry-After also covers the next batch if this was the last attempt.
    final requeue = batch.attempts <= _retryDelaysMs.length;
    if (!requeue) {
      _failed(batch);
      if (requested == null) return null;
    }
    return (
      ms: requested ?? _retryDelaysMs[batch.attempts - 1],
      fromServer: requested != null,
      requeue: requeue,
    );
  }

  void _failed(_Batch batch) {
    failedSegments += batch.segments.length;
    onFailed?.call();
  }
}
