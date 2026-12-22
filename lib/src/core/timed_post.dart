import 'dart:async';

import 'package:http/http.dart' as http;

/// Retry-After in seconds. Cap it at one day before converting to
/// milliseconds so a large header cannot overflow to a negative delay.
int? retryAfterMs(http.Response response) {
  final seconds = int.tryParse(
    response.headers['retry-after'] ?? '',
    radix: 10,
  );
  if (seconds == null || seconds <= 0) return null;
  return seconds.clamp(1, Duration.secondsPerDay) * 1000;
}

/// POSTs [body] to [url] and gives the server [timeout] to answer in full.
/// A request that takes longer is aborted, not left on its way: its socket
/// is closed and what was left of its body is not uploaded behind the retry
/// that follows. Throws like `http.Client.post`, and a [TimeoutException]
/// or the client's abort error when the time is up.
Future<http.Response> postWithTimeout(
  http.Client client,
  Uri url, {
  required Map<String, String> headers,
  required List<int> body,
  required Duration timeout,
}) async {
  final abort = Completer<void>();
  final request = http.AbortableRequest('POST', url, abortTrigger: abort.future)
    ..headers.addAll(headers)
    ..bodyBytes = body;
  final timer = Timer(timeout, () {
    if (!abort.isCompleted) abort.complete();
  });
  try {
    // A client that cannot abort (a mock, a wrapper) is still not waited
    // for past the time.
    return await () async {
      return http.Response.fromStream(await client.send(request));
    }()
        .timeout(timeout);
  } catch (_) {
    // Whatever ended the wait, nothing of the request goes on.
    if (!abort.isCompleted) abort.complete();
    rethrow;
  } finally {
    timer.cancel();
  }
}
