// A server that refuses the token or the address (401, 403, 404) is not
// asked again with every batch: the sender pauses for a minute, then 2, 4,
// 8, 16 and 30 minutes while the server keeps refusing, and the first
// upload it takes ends that. Every upload path of the SDK, on a clock the
// test moves.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartastic_opentelemetry/dartastic_opentelemetry.dart';
import 'package:dartastic_opentelemetry/proto/opentelemetry_proto_dart.dart'
    as proto;
import 'package:dartastic_opentelemetry/testing.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:traceway/src/core/control_state.dart';
import 'package:traceway/src/core/endpoints.dart';
import 'package:traceway/src/core/refusal_gate.dart';
import 'package:traceway/src/core/settings.dart';
import 'package:traceway/src/guarded.dart';
import 'package:traceway/src/metrics/metrics_recorder.dart';
import 'package:traceway/src/persistence/outbox.dart';
import 'package:traceway/src/persistence/state_store.dart';
import 'package:traceway/src/replay/recordings_transport.dart';
import 'package:traceway/src/traceway_client.dart';
import 'package:traceway/src/traceway_options.dart';

import 'support.dart';

const _logs = OtlpDestination('https://traceway.test/api/otel/v1/logs', {});
const _traces =
    OtlpDestination('https://traceway.test/api/otel/v1/traces', {});
const _metrics =
    OtlpDestination('https://traceway.test/api/otel/v1/metrics', {});
const _recordings = 'https://traceway.test/api/recordings';

/// The clock the pauses are measured on: it moves when the test says so.
class _Clock {
  static const int _start = 1796000000000;
  int _ms = _start;

  int now() => _ms;

  /// Seconds since the test began.
  int get seconds => (_ms - _start) ~/ 1000;

  void advance(Duration time) => _ms += time.inMilliseconds;
}

/// A server that answers every request with the status [answer] gives for
/// it; 0 is no answer at all.
class _Server {
  _Server(this._clock, this.answer);

  final _Clock _clock;
  final int Function(http.Request request) answer;

  /// The requests made, and the second each was made in.
  final List<http.Request> requests = [];
  final List<int> at = [];

  late final http.Client client = MockClient((request) async {
    requests.add(request);
    at.add(_clock.seconds);
    final status = answer(request);
    if (status == 0) throw const SocketException('offline');
    return http.Response('', status);
  });

  /// The paths asked, without what they share.
  List<String> get asked => [
        for (final request in requests) request.url.pathSegments.last,
      ];
}

/// A server that answers its requests with [statuses], in order.
_Server _answering(_Clock clock, List<int> statuses) {
  var next = 0;
  return _Server(clock, (_) => statuses[next++]);
}

/// The seconds in which a server that always refuses is asked, by a sender
/// that has a batch every 10 seconds for 100 minutes: at once, then once
/// after each pause of 1, 2, 4, 8, 16, 30 and 30 minutes.
const _askedWhenRefused = [0, 60, 180, 420, 900, 1860, 3660, 5460];

/// One batch for the sender, done with when the future completes.
typedef _Batch = Future<void> Function(int number);

/// A batch every 10 seconds for [batches] of them (100 minutes by default).
Future<void> _everyTenSeconds(_Clock clock, _Batch batch,
    {int batches = 600}) async {
  for (var i = 0; i < batches; i++) {
    await batch(i);
    clock.advance(const Duration(seconds: 10));
  }
}

/// A disk queue for logs and traces that sends to [server], in a directory
/// of its own.
Outbox _outbox(_Clock clock, _Server server) {
  final dir = Directory.systemTemp.createTempSync('traceway_refused');
  addTearDown(() => dir.deleteSync(recursive: true));
  final outbox = Outbox(
    directory: dir,
    destinations: {'logs': _logs, 'traces': _traces},
    httpClient: server.client,
    gates: RefusalGates(now: clock.now),
  )..claim();
  addTearDown(outbox.dispose);
  return outbox;
}

/// The batches still on disk, by their text.
List<String> _left(Outbox outbox) => [
      for (final file in outbox.directory!.listSync().whereType<File>())
        if (file.path.endsWith('.pb')) utf8.decode(file.readAsBytesSync()),
    ]..sort();

ReadableLogRecord _record(String body) => SDKLogRecord(
      instrumentationScope: OTel.instrumentationScope(name: 'test'),
      body: body,
    );

Span _span(String name) =>
    OTel.tracerProvider().getTracer('test').startSpan(name, root: true)..end();

RecordingSegment _segment(int index) => RecordingSegment(
      sessionId: 's1',
      segmentIndex: index,
      events: [
        {'type': 4, 'data': 'x'}
      ],
    );

MetricsRecorder _recorder(_Clock clock, _Server server, {StateStore? store}) {
  final state = store ?? StateStore(null);
  return MetricsRecorder(
    control: ControlState(defaultSettings(), ceilingsFrom()),
    sessionId: () => 'session-a',
    installationId: () => 'install-1',
    resource: () => const {'service.name': 'shop'},
    // As the client sends them.
    send: (body) => postOtlp(server.client, _metrics, body),
    store: () => state,
    scopeName: 'traceway-flutter',
    scopeVersion: 'test',
    now: clock.now,
  );
}

RecordingsTransport _transport(_Clock clock, _Server server) =>
    RecordingsTransport(
      url: _recordings,
      token: 'tok',
      httpClient: server.client,
      gate: RefusalGate(_recordings, now: clock.now),
    );

/// The senders that keep nothing of a refused batch: each hands its server
/// one batch per call.
final Map<String, _Batch Function(_Clock, _Server)> _senders = {
  'the live log export': (clock, server) {
    final exporter =
        OtlpLogExporter(_logs, _outbox(clock, server), server.client);
    return (i) async {
      expect(await exporter.export([_record('batch $i')]),
          ExportResult.success);
    };
  },
  'the live span export': (clock, server) {
    final exporter =
        OtlpSpanExporter(_traces, _outbox(clock, server), server.client);
    return (i) => exporter.export([_span('GET $i')]);
  },
  'the metrics upload': (clock, server) {
    final recorder = _recorder(clock, server);
    return (i) async {
      recorder.count('cart.add');
      await recorder.flush();
    };
  },
  'the replay upload': (clock, server) {
    final transport = _transport(clock, server);
    return (i) async {
      transport.send([_segment(i)]);
      await transport.flush();
    };
  },
};

void main() {
  setUp(() async {
    await TracewayClient.resetForTest();
    await OTel.initialize(
      serviceName: 'refused-test',
      enableMetrics: false,
      detectPlatformResources: false,
      spanProcessor: SimpleSpanProcessor(InMemorySpanExporter()),
      logRecordProcessor: SimpleLogRecordProcessor(InMemoryLogExporter()),
    );
  });
  tearDown(TracewayClient.resetForTest);

  group('RefusalGate', () {
    test('pauses for 1, 2, 4, 8, 16, 30 and 30 minutes of refusals in a row',
        () {
      final clock = _Clock();
      final gate = RefusalGate(_logs.url, now: clock.now);
      expect(gate.paused, isFalse);
      for (final minutes in [1, 2, 4, 8, 16, 30, 30, 30]) {
        gate.answered(401);
        clock.advance(Duration(minutes: minutes, milliseconds: -1));
        expect(gate.paused, isTrue, reason: 'within $minutes min');
        clock.advance(const Duration(milliseconds: 1));
        expect(gate.paused, isFalse, reason: 'after $minutes min');
      }
    });

    test('a 2xx sets the next pause back to a minute; a 429, a 5xx, a 400 '
        'and no answer change nothing', () {
      final clock = _Clock();
      final gate = RefusalGate(_logs.url, now: clock.now);
      void refusedFor(Duration pause) {
        gate.answered(403);
        clock.advance(pause - const Duration(milliseconds: 1));
        expect(gate.paused, isTrue);
        clock.advance(const Duration(milliseconds: 1));
        expect(gate.paused, isFalse);
      }

      refusedFor(const Duration(minutes: 1));
      refusedFor(const Duration(minutes: 2));
      for (final status in [0, 429, 500, 503, 400, 413, 422]) {
        gate.answered(status);
        expect(gate.paused, isFalse, reason: '$status');
      }
      refusedFor(const Duration(minutes: 4));
      gate.answered(204);
      refusedFor(const Duration(minutes: 1));
    });

    test('a refusal that arrives during the pause is the same refusal', () {
      final clock = _Clock();
      final gate = RefusalGate(_logs.url, now: clock.now);
      // Two requests on their way at once, both refused.
      gate.answered(401);
      clock.advance(const Duration(seconds: 1));
      gate.answered(401);
      clock.advance(const Duration(seconds: 59));
      expect(gate.paused, isFalse);
      gate.answered(401);
      clock.advance(const Duration(seconds: 119));
      expect(gate.paused, isTrue);
      clock.advance(const Duration(seconds: 1));
      expect(gate.paused, isFalse);
    });

    test('a clock set back does not make the pause longer than 30 minutes',
        () {
      final clock = _Clock();
      final gate = RefusalGate(_logs.url, now: clock.now);
      gate.answered(401);
      expect(gate.paused, isTrue);
      // By the clock, the pause would now end in a day and a minute.
      clock.advance(const Duration(days: -1));
      expect(gate.paused, isFalse);
    });

    testWidgets('a live batch that waits for its next attempt when the '
        'endpoint is refused is dropped with it', (tester) async {
      final clock = _Clock();
      final server = _answering(clock, [503, 200]);
      final outbox = _outbox(clock, server);
      ExportResult? result;
      unawaited(OtlpLogExporter(_logs, outbox, server.client)
          .export([_record('live')]).then((r) => result = r));
      // Its first attempt got a 503; the second is due 200 ms later.
      await tester.pump(const Duration(milliseconds: 100));
      expect(server.requests, hasLength(1));
      expect(result, isNull);
      // Meanwhile another upload to the endpoint is refused.
      outbox.gates.of(_logs.url).answered(401);
      await tester.pump(const Duration(seconds: 2));
      expect(result, ExportResult.success);
      expect(server.requests, hasLength(1));
      expect(_left(outbox), isEmpty);
    });

    test('each URL has its own, shared by whoever asks for it', () {
      final clock = _Clock();
      final gates = RefusalGates(now: clock.now);
      gates.of(_logs.url).answered(404);
      expect(gates.of(_logs.url).paused, isTrue);
      expect(gates.of(_traces.url).paused, isFalse);
    });
  });

  for (final MapEntry(key: name, value: sender) in _senders.entries) {
    group(name, () {
      test('is refused for 100 minutes: the server is asked at once and '
          'after 1, 3, 7, 15, 31, 61 and 91 minutes', () async {
        final clock = _Clock();
        final server = _Server(clock, (_) => 401);
        await _everyTenSeconds(clock, sender(clock, server));
        expect(server.at, _askedWhenRefused);
      });

      for (final status in [401, 403, 404]) {
        test('after a $status nothing is sent for a minute', () async {
          final clock = _Clock();
          final server = _Server(clock, (_) => status);
          final batch = sender(clock, server);
          await batch(0);
          expect(server.requests, hasLength(1));
          clock.advance(const Duration(seconds: 59, milliseconds: 999));
          await batch(1);
          expect(server.requests, hasLength(1));
          clock.advance(const Duration(milliseconds: 1));
          await batch(2);
          expect(server.requests, hasLength(2));
        });
      }

      test('a 2xx after a pause ends the backoff: the next refusal pauses '
          'for one minute again', () async {
        final clock = _Clock();
        final server = _answering(clock, [401, 401, 200, 200, 401, 401]);
        // Refused at 0 (until 60) and at 60 (until 180), taken at 180 and
        // 190, refused at 200: one minute, not four.
        await _everyTenSeconds(clock, sender(clock, server), batches: 27);
        expect(server.at, [0, 60, 180, 190, 200, 260]);
      });

      for (final status in [400, 413, 422]) {
        test('a $status drops that batch only: the next one is sent',
            () async {
          final clock = _Clock();
          final server = _Server(clock, (_) => status);
          await _everyTenSeconds(clock, sender(clock, server), batches: 3);
          expect(server.at, [0, 10, 20]);
        });
      }

      test('a clock set back during a pause does not hold the next batch',
          () async {
        final clock = _Clock();
        final server = _Server(clock, (_) => 401);
        final batch = sender(clock, server);
        await batch(0);
        clock.advance(const Duration(days: -1));
        await batch(1);
        expect(server.requests, hasLength(2));
      });
    });
  }

  group('the live exports', () {
    test('a batch dropped during the pause is not written to the disk queue',
        () async {
      final clock = _Clock();
      final server = _Server(clock, (_) => 401);
      final outbox = _outbox(clock, server);
      final logs = OtlpLogExporter(_logs, outbox, server.client);
      final spans = OtlpSpanExporter(_traces, outbox, server.client);
      await _everyTenSeconds(clock, batches: 12, (i) async {
        expect(await logs.export([_record('batch $i')]), ExportResult.success);
        await spans.export([_span('GET $i')]);
      });
      expect(server.asked, ['logs', 'traces', 'logs', 'traces']);
      expect(_left(outbox), isEmpty);
    });

    test('a refused logs endpoint does not pause the spans', () async {
      final clock = _Clock();
      final server = _Server(
          clock, (request) => request.url.path.endsWith('/logs') ? 401 : 200);
      final outbox = _outbox(clock, server);
      final logs = OtlpLogExporter(_logs, outbox, server.client);
      final spans = OtlpSpanExporter(_traces, outbox, server.client);
      await _everyTenSeconds(clock, batches: 3, (i) async {
        await logs.export([_record('batch $i')]);
        await spans.export([_span('GET $i')]);
      });
      expect(server.asked, ['logs', 'traces', 'traces', 'traces']);
    });

    test('a refused live export pauses the disk queue of the same endpoint',
        () async {
      final clock = _Clock();
      final server = _Server(
          clock, (request) => request.url.path.endsWith('/logs') ? 403 : 200);
      final outbox = _outbox(clock, server);
      outbox.add('logs', utf8.encode('stored logs'));
      outbox.add('traces', utf8.encode('stored spans'));
      await OtlpLogExporter(_logs, outbox, server.client)
          .export([_record('live')]);
      await outbox.drain();
      expect(server.asked, ['logs', 'traces']);
      expect(_left(outbox), ['stored logs']);
    });

    test('the refusal is said once in the debug output', () async {
      final lines = <String>[];
      final print = debugPrint;
      debugPrint = (message, {wrapWidth}) => lines.add('$message');
      guardedDebugLogging = true;
      addTearDown(() {
        debugPrint = print;
        guardedDebugLogging = false;
      });
      final clock = _Clock();
      final server = _Server(clock, (_) => 401);
      const said = OtlpDestination('https://said-once.test/v1/logs', {});
      final exporter =
          OtlpLogExporter(said, _outbox(clock, server), server.client);
      await _everyTenSeconds(clock, batches: 20, (i) async {
        await exporter.export([_record('batch $i')]);
      });
      expect(server.at, [0, 60, 180]);
      expect(lines, [
        'Traceway: https://said-once.test/v1/logs answered 401: the token or '
            'the address is refused. Uploads to it pause, for a minute at '
            'first and up to 30 minutes while it keeps refusing',
      ]);
    });
  });

  group('the disk queue', () {
    /// A batch for [kind] written to the queue, and the queue sent.
    _Batch stored(Outbox outbox, [String kind = 'logs']) => (i) async {
          expect(outbox.add(kind, utf8.encode('$kind ${'$i'.padLeft(3, '0')}')),
              isTrue);
          await outbox.drain();
        };

    test('is refused for 100 minutes: the server is asked at once and after '
        '1, 3, 7, 15, 31, 61 and 91 minutes, and what waits stays on disk',
        () async {
      final clock = _Clock();
      final server = _Server(clock, (_) => 401);
      final outbox = _outbox(clock, server);
      // Ten batches an earlier run left, and the queue sent every 10 s.
      for (var i = 0; i < 10; i++) {
        outbox.add('logs', utf8.encode('logs 00$i'));
      }
      await _everyTenSeconds(clock, (_) => outbox.drain());
      expect(server.at, _askedWhenRefused);
      // The oldest batch on disk is the one each request carried, and no
      // refusal deleted a batch it was not the answer to.
      expect([
        for (final request in server.requests) utf8.decode(otlpBody(request)),
      ], [
        'logs 000', 'logs 001', 'logs 002', 'logs 003', //
        'logs 004', 'logs 005', 'logs 006', 'logs 007',
      ]);
      expect(_left(outbox), ['logs 008', 'logs 009']);
    });

    test('nothing is written to the queue for a destination that is paused: '
        'not an exception or a message, not a batch', () async {
      final clock = _Clock();
      final server = _Server(
          clock, (request) => request.url.path.endsWith('/logs') ? 401 : 200);
      final outbox = _outbox(clock, server);
      outbox.add('logs', utf8.encode('before the pause'));
      await OtlpLogExporter(_logs, outbox, server.client)
          .export([_record('live')]);
      // What the router asks before it sends an exception or a message: no
      // means it goes the live way, where it is dropped.
      expect(outbox.persistLog(_record('an exception')), isFalse);
      expect(outbox.add('logs', utf8.encode('restored breadcrumbs')), isFalse);
      // The spans have an endpoint of their own.
      expect(outbox.add('traces', utf8.encode('spans')), isTrue);
      expect(_left(outbox), ['before the pause', 'spans']);

      clock.advance(const Duration(seconds: 60));
      expect(outbox.add('logs', utf8.encode('after the pause')), isTrue);
      expect(_left(outbox), ['after the pause', 'before the pause', 'spans']);
    });

    for (final status in [401, 403, 404]) {
      test('a $status drops the refused batch; the others wait on disk for '
          'a minute, and are sent once the server takes them', () async {
        final clock = _Clock();
        var refuse = true;
        final server = _Server(
            clock,
            (request) =>
                refuse && request.url.path.endsWith('/logs') ? status : 200);
        final outbox = _outbox(clock, server);
        for (final batch in ['logs 1', 'logs 2', 'logs 3']) {
          outbox.add('logs', utf8.encode(batch));
        }
        outbox.add('traces', utf8.encode('spans 1'));
        await outbox.drain();
        // The spans have an endpoint of their own.
        expect(server.asked, ['logs', 'traces']);
        expect(_left(outbox), ['logs 2', 'logs 3']);

        refuse = false;
        clock.advance(const Duration(seconds: 59, milliseconds: 999));
        await outbox.drain();
        expect(server.requests, hasLength(2));
        expect(_left(outbox), ['logs 2', 'logs 3']);

        clock.advance(const Duration(milliseconds: 1));
        await outbox.drain();
        expect(server.asked, ['logs', 'traces', 'logs', 'logs']);
        expect(_left(outbox), isEmpty);
      });
    }

    test('a probe that gets no answer or a 503 is kept as before and leaves '
        'the backoff where it was', () async {
      final clock = _Clock();
      final server = _answering(clock, [401, 0, 503, 401, 200, 401, 401]);
      final outbox = _outbox(clock, server);
      final batch = stored(outbox);
      await batch(0);
      clock.advance(const Duration(seconds: 60));
      // The probe at 60 gets no answer, at 65 a 503, at 70 the second
      // refusal: 2 minutes.
      await batch(1);
      expect(_left(outbox), ['logs 001']);
      clock.advance(const Duration(seconds: 5));
      await outbox.drain();
      expect(_left(outbox), ['logs 001']);
      clock.advance(const Duration(seconds: 5));
      await outbox.drain();
      expect(server.at, [0, 60, 65, 70]);
      expect(_left(outbox), isEmpty);
      clock.advance(const Duration(seconds: 119, milliseconds: 999));
      expect(outbox.add('logs', utf8.encode('too early')), isFalse);
      await outbox.drain();
      expect(server.at, [0, 60, 65, 70]);
      clock.advance(const Duration(milliseconds: 1));
      await batch(2);
      expect(server.at, [0, 60, 65, 70, 190]);
      expect(_left(outbox), isEmpty);
      // Taken at 190: refused again, the pause is a minute.
      await batch(3);
      clock.advance(const Duration(seconds: 60));
      await batch(4);
      expect(server.at, [0, 60, 65, 70, 190, 190, 250]);
    });

    for (final status in [400, 413, 422]) {
      test('a $status drops that batch only: the next one is sent', () async {
        final clock = _Clock();
        final server = _Server(clock, (_) => status);
        final outbox = _outbox(clock, server);
        await _everyTenSeconds(clock, stored(outbox), batches: 3);
        expect(server.at, [0, 10, 20]);
        expect(_left(outbox), isEmpty);
      });
    }
  });

  group('the metrics upload', () {
    for (final status in [401, 403, 404]) {
      test('a payload dropped during the pause after a $status is not stored '
          'for a resend, not even as the app leaves', () async {
        final clock = _Clock();
        final server = _Server(clock, (_) => status);
        final store = StateStore(null);
        final recorder = _recorder(clock, server, store: store);
        recorder.count('cart.add');
        await recorder.flush(final_: true);
        expect(server.requests, hasLength(1));
        expect(store.get('metricsPending'), isNull);
        clock.advance(const Duration(seconds: 30));
        recorder.count('cart.add');
        await recorder.flush(final_: true);
        recorder.count('cart.add');
        await recorder.flush();
        expect(server.requests, hasLength(1));
        expect(store.get('metricsPending'), isNull);
      });
    }

    test('a 404 does not spend the one resend of a stored payload', () async {
      final clock = _Clock();
      final server = _answering(clock, [503, 404, 200, 200]);
      final store = StateStore(null);
      final recorder = _recorder(clock, server, store: store);
      recorder.count('cart.add');
      await recorder.flush();
      expect(store.get('metricsPending'), hasLength(1));
      clock.advance(const Duration(seconds: 10));
      recorder.count('cart.add');
      await recorder.flush();
      // A resend is not waited for by the flush that starts it.
      await pumpEventQueue();
      // The 404 is a refusal, not an upload that worked: the stored payload
      // waits.
      expect(server.at, [0, 10]);
      expect(store.get('metricsPending'), hasLength(1));
      clock.advance(const Duration(seconds: 60));
      recorder.count('cart.add');
      await recorder.flush();
      await pumpEventQueue();
      expect(server.at, [0, 10, 70, 70]);
      expect(store.get('metricsPending'), isNull);
      final resent = proto.ExportMetricsServiceRequest.fromBuffer(
          otlpBody(server.requests.last));
      expect(
          resent.resourceMetrics.single.resource.attributes
              .any((a) => a.key == 'traceway.retry' && a.value.boolValue),
          isTrue);
    });
  });

  group('the replay upload', () {
    for (final status in [401, 403, 404]) {
      test('a $status drops the segments that wait behind the refused one, '
          'and the ones of the next minute, as failed', () async {
        final clock = _Clock();
        final server = _Server(clock, (_) => status);
        var told = 0;
        final transport = RecordingsTransport(
          url: _recordings,
          token: 'tok',
          httpClient: server.client,
          gate: RefusalGate(_recordings, now: clock.now),
          onFailed: () => told++,
        );
        transport
          ..send([_segment(0)])
          ..send([_segment(1)])
          ..send([_segment(2)]);
        expect(transport.pending, 3);
        await transport.flush();
        expect(server.requests, hasLength(1));
        expect(transport.pending, 0);
        expect(transport.failedSegments, 3);
        expect(told, 3);

        clock.advance(const Duration(seconds: 59, milliseconds: 999));
        transport.send([_segment(3)]);
        expect(transport.pending, 0);
        expect(transport.failedSegments, 4);
        expect(told, 4);
        await transport.flush();
        expect(server.requests, hasLength(1));
      });
    }
  });

  group('through the client', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('traceway_refused'));
    tearDown(() async {
      await TracewayClient.resetForTest();
      dir.deleteSync(recursive: true);
    });

    /// A client that sends its logs, spans and metrics itself, to a server
    /// that answers [status] for the paths ending in one of [refused] and
    /// 200 for the others.
    Future<(TracewayClient, _Server)> start(
      _Clock clock, {
      required List<String> refused,
      bool Function()? refusing,
      int status = 401,
      Directory? legacy,
      TracewayOptions options = const TracewayOptions(remoteConfig: false),
    }) async {
      final server = _Server(
          clock,
          (request) => refused.contains(request.url.pathSegments.last) &&
                  (refusing == null || refusing())
              ? status
              : 200);
      final client = await TracewayClient.initializeForTest(
        null,
        options,
        token: 'tok',
        baseUrl: 'https://traceway.test',
        overrides: TracewayTestOverrides(
          httpClient: server.client,
          stateDirectory: dir,
          legacyDirectory: legacy,
          now: clock.now,
        ),
      );
      return (client, server);
    }

    /// The log records in the client's disk queue: the text of each, or
    /// else its event name.
    List<String> queued() {
      final outbox = Directory('${dir.path}/outbox');
      if (!outbox.existsSync()) return [];
      final files = [
        for (final file in outbox.listSync().whereType<File>())
          if (file.path.endsWith('.logs.pb')) file,
      ]..sort((a, b) => a.path.compareTo(b.path));
      return [
        for (final file in files)
          for (final resource in proto.ExportLogsServiceRequest.fromBuffer(
                  file.readAsBytesSync())
              .resourceLogs)
            for (final scope in resource.scopeLogs)
              for (final record in scope.logRecords)
                record.body.stringValue.isNotEmpty
                    ? record.body.stringValue
                    : record.eventName,
      ];
    }

    /// A logs batch of one record that says [text].
    List<int> batchOf(String text) =>
        proto.ExportLogsServiceRequest(resourceLogs: [
          proto.ResourceLogs(scopeLogs: [
            proto.ScopeLogs(logRecords: [
              proto.LogRecord(
                  eventName: 'message',
                  body: proto.AnyValue(stringValue: text)),
            ]),
          ]),
        ]).writeToBuffer();

    test('a refused token: one request for the logs and one for the metrics, '
        'then none for a minute; an exception or a message of the pause is '
        'not written to the disk queue', () async {
      final clock = _Clock();
      final (client, server) =
          await start(clock, refused: ['logs', 'metrics']);
      int asked(String path) => server.asked.where((p) => p == path).length;

      // The session's start is refused; so is the first metrics payload.
      await client.flush();
      expect((asked('logs'), asked('metrics')), (1, 1));

      // What is recorded during the pause is dropped, exceptions and
      // messages too: nothing is asked, and nothing is kept for later.
      for (var i = 0; i < 3; i++) {
        clock.advance(const Duration(seconds: 10));
        client.captureException(StateError('boom $i'), StackTrace.current);
        client.captureMessage('message $i');
        client.recordCount('cart.add');
        await client.flush();
      }
      expect((asked('logs'), asked('metrics')), (1, 1));
      expect(queued(), isEmpty);

      // After the minute an exception is written to the queue before it is
      // sent, as ever: refused, it goes, and the pause is two minutes.
      clock.advance(const Duration(seconds: 30));
      client.captureException(StateError('after a minute'), StackTrace.current);
      expect(queued(), ['exception']);
      client.recordCount('cart.add');
      await client.flush();
      expect((asked('logs'), asked('metrics')), (2, 2));
      expect(queued(), isEmpty);
      clock.advance(const Duration(seconds: 119));
      client.captureException(StateError('too early'), StackTrace.current);
      client.recordCount('cart.add');
      await client.flush();
      expect((asked('logs'), asked('metrics')), (2, 2));
      expect(queued(), isEmpty);
    });

    test('batches queued before the pause wait on disk through it and are '
        'sent once the server takes uploads; an exception and a message of '
        'the pause are not added to them', () async {
      // What an earlier run left in the queue.
      const auth = {'Authorization': 'Bearer tok'};
      final earlier = Outbox(
        directory: Directory('${dir.path}/outbox'),
        destinations: {
          'logs': OtlpDestination(_logs.url, auth),
          'traces': OtlpDestination(_traces.url, auth),
        },
        httpClient: MockClient((_) async => http.Response('', 200)),
      )..claim();
      expect(earlier.add('logs', batchOf('stored 1')), isTrue);
      expect(earlier.add('logs', batchOf('stored 2')), isTrue);
      earlier.dispose();

      final clock = _Clock();
      var refusing = true;
      // Nothing else of this client goes to the logs endpoint.
      final (client, server) = await start(
        clock,
        refused: ['logs'],
        refusing: () => refusing,
        options: const TracewayOptions(
            remoteConfig: false, captureMetrics: false, sessions: false),
      );
      // The oldest batch is refused and goes; the other waits.
      await client.flush();
      expect(server.asked, ['logs']);
      expect(queued(), ['stored 2']);

      clock.advance(const Duration(seconds: 10));
      client.captureException(StateError('boom'), StackTrace.current);
      client.captureMessage('a message');
      await client.flush();
      expect(server.asked, ['logs']);
      expect(queued(), ['stored 2']);

      refusing = false;
      clock.advance(const Duration(seconds: 50));
      await client.flush();
      expect(server.asked, ['logs', 'logs']);
      expect(queued(), isEmpty);
      final sent = proto.ExportLogsServiceRequest.fromBuffer(
          otlpBody(server.requests.last));
      expect(
          sent.resourceLogs.single.scopeLogs.single.logRecords.single.body
              .stringValue,
          'stored 2');
    });

    test('breadcrumbs restored after a restart are not written to the disk '
        'queue during a pause, nor is the exception that asks for them',
        () async {
      const options =
          TracewayOptions(remoteConfig: false, captureMetrics: false);
      final clock = _Clock();
      var (client, _) = await start(clock, refused: [], options: options);
      for (var i = 0; i < 3; i++) {
        client.recordLog('breadcrumb $i');
      }
      // The buffer is saved, and the next start of the session restores it.
      await client.flush();
      expect(File('${dir.path}/buffer.json').existsSync(), isTrue);
      await TracewayClient.resetForTest();

      final (restarted, server) =
          await start(clock, refused: ['logs'], options: options);
      client = restarted;
      // The first record of this run is refused, and the pause begins: the
      // restored breadcrumbs are still in the buffer.
      await client.flush();
      expect(server.asked, ['logs']);
      expect(queued(), isEmpty);

      clock.advance(const Duration(seconds: 10));
      client.captureException(StateError('boom'), StackTrace.current);
      await client.flush();
      expect(server.asked, ['logs']);
      expect(queued(), isEmpty);
      // They were taken for the exception: they are not written later.
      clock.advance(const Duration(seconds: 50));
      await client.flush();
      expect(queued(), isEmpty);
    });

    test('refused logs do not pause the metrics', () async {
      final clock = _Clock();
      final (client, server) = await start(clock, refused: ['logs']);
      for (var i = 0; i < 3; i++) {
        client.recordCount('cart.add');
        await client.flush();
        clock.advance(const Duration(seconds: 10));
      }
      expect(server.asked.where((p) => p == 'logs'), hasLength(1));
      expect(server.asked.where((p) => p == 'metrics'), hasLength(3));
    });

    test('reports a 1.x build left are not posted again with every flush '
        'while the server refuses them, and stay on disk', () async {
      final pending = Directory('${dir.path}/traceway_pending')..createSync();
      final owned = Directory('${pending.path}/${const OtlpDestination(
        'https://traceway.test/api/report',
        {'Authorization': 'Bearer tok'},
      ).key}')
        ..createSync();
      for (var i = 0; i < 3; i++) {
        File('${owned.path}/report$i.json').writeAsStringSync(jsonEncode({
          'createdAt': DateTime.now().toUtc().toIso8601String(),
          'exception': {
            'stackTrace': 'report $i',
            'recordedAt': DateTime.now().toUtc().toIso8601String(),
            'attributes': <String, String>{},
            'isMessage': true,
          },
        }));
      }
      final clock = _Clock();
      // Nothing else of this client goes to the logs endpoint.
      final (client, server) = await start(
        clock,
        refused: ['logs'],
        legacy: pending,
        options: const TracewayOptions(
            remoteConfig: false, captureMetrics: false, sessions: false),
      );
      await client.flush();
      await client.flush();
      expect(server.asked, ['logs']);
      expect(owned.listSync(), hasLength(3));

      clock.advance(const Duration(seconds: 60));
      await client.flush();
      expect(server.asked, ['logs', 'logs']);
      expect(owned.listSync(), hasLength(3));
    });
  });
}
