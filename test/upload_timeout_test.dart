// An upload that takes too long is aborted, not left running behind the
// retry that follows it.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:traceway/src/core/endpoints.dart';
import 'package:traceway/src/core/timed_post.dart';
import 'package:traceway/src/opamp/client.dart';
import 'package:traceway/src/opamp/messages.dart';
import 'package:traceway/src/persistence/outbox.dart';
import 'package:traceway/src/replay/recordings_transport.dart';

/// A server that never answers. Like `IOClient`, it stops a request when
/// the request asks for it (`Abortable.abortTrigger`), and only then.
class _Hanging extends http.BaseClient {
  final List<http.BaseRequest> requests = [];

  /// The requests the SDK gave up on that were stopped.
  int aborted = 0;

  /// The requests still on their way: sockets open, bodies still going up.
  int get open => requests.length - aborted;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    requests.add(request);
    final answer = Completer<http.StreamedResponse>();
    if (request case http.Abortable(:final abortTrigger?)) {
      abortTrigger.whenComplete(() {
        aborted++;
        answer.completeError(http.RequestAbortedException(request.url));
      });
    }
    return answer.future;
  }
}

class _LocalHttp extends HttpOverrides {}

void main() {
  testWidgets('an OTLP request that times out is aborted before it is sent '
      'again', (tester) async {
    final server = _Hanging();
    int? status;
    unawaited(postOtlp(
      server,
      const OtlpDestination('https://h/v1/logs', {}),
      List.filled(2000, 7),
      retryDelays: liveRetryDelays,
    ).then((s) => status = s));
    // The first attempt, its 10 s, and the second attempt 200 ms later.
    await tester.pump(const Duration(seconds: 10, milliseconds: 500));
    expect(server.requests, hasLength(2));
    expect(server.open, 1, reason: 'the attempt given up is still open');
    // Every attempt, and its delay.
    await tester.pump(const Duration(seconds: 30));
    expect(status, 0);
    expect(server.requests, hasLength(3));
    expect(server.open, 0);
  });

  testWidgets('a replay upload that times out is aborted before it is sent '
      'again', (tester) async {
    final server = _Hanging();
    final transport = RecordingsTransport(
      url: 'https://h/api/recordings',
      token: 'tok',
      httpClient: server,
      retryDelaysMs: const [5000],
    );
    transport.send([
      RecordingSegment(sessionId: 's1', segmentIndex: 0, events: [
        {'type': 4, 'data': 'x'}
      ]),
    ]);
    // Its 30 s, and the second attempt 5 s later.
    await tester.pump(const Duration(seconds: 31));
    await tester.pump(const Duration(seconds: 5));
    expect(server.requests, hasLength(2));
    expect(server.open, 1, reason: 'the attempt given up is still open');
    await tester.pump(const Duration(seconds: 31));
    expect(server.open, 0);
    expect(transport.failedSegments, 1);
  });

  testWidgets('a config poll that times out is aborted', (tester) async {
    final server = _Hanging();
    final client = OpampHttpClient(
      endpoint: 'https://h/api/otel/v1/opamp',
      instanceUid: Uint8List(16),
      capabilities: 0,
      describe: () =>
          AgentDescription(identifying: const {}, nonIdentifying: const {}),
      onRemoteConfig: (_) => const ApplyResult.applied(),
      httpClient: server,
    )..start();
    await tester.pump(const Duration(seconds: 11));
    client.stop();
    expect(server.requests, hasLength(1));
    expect(server.open, 0, reason: 'the poll given up is still open');
  });
  test("dart:io's client closes the connection of a request that timed out",
      () async {
    // Takes the request and never answers.
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    var posts = 0;
    final hungUp = Completer<void>();
    server.listen((socket) {
      var post = false;
      void closed() {
        if (post && !hungUp.isCompleted) hungUp.complete();
        socket.destroy();
      }

      socket.listen((data) {
        // Something else on a test machine may connect too.
        if (!post && String.fromCharCodes(data.take(5)) == 'POST ') {
          post = true;
          posts++;
        }
      }, onDone: closed, onError: (Object _) => closed());
    });
    // The test binding answers 400 for dart:io's own client: this one is
    // dart:io's as an app has it.
    final client = IOClient(_LocalHttp().createHttpClient(null));
    addTearDown(client.close);
    Object? error;
    try {
      await postWithTimeout(
        client,
        Uri.parse('http://127.0.0.1:${server.port}/v1/logs'),
        headers: const {'Content-Type': 'application/x-protobuf'},
        body: List.filled(2000, 7),
        timeout: const Duration(milliseconds: 300),
      );
    } catch (e) {
      error = e;
    }
    expect(error, isNotNull);
    // The server sees the client hang up; without the abort the socket
    // stays open for as long as the server keeps it.
    await hungUp.future.timeout(const Duration(seconds: 10));
    expect(posts, 1);
  });
}
