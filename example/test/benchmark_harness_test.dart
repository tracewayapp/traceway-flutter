import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../integration_test/benchmark_harness.dart';
import '../integration_test/benchmark_scenarios.dart';

void main() {
  testWidgets('benchmark opens a visible item after a fling and returns', (
    tester,
  ) async {
    final controller = ScrollController(initialScrollOffset: 1200);
    addTearDown(controller.dispose);
    var visits = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListView.builder(
            key: const Key('stressList'),
            controller: controller,
            itemCount: 200,
            itemExtent: 80,
            itemBuilder: (context, index) => ListTile(
              title: Text('Item $index'),
              onTap: () {
                visits++;
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => Scaffold(appBar: AppBar()),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
    final list = find.byKey(const Key('stressList'));
    await tester.fling(list, const Offset(0, -250), 1800);
    await tester.pump(const Duration(milliseconds: 50));
    expect(controller.position.isScrollingNotifier.value, isTrue);

    await navigateBenchmarkList(tester);
    expect(visits, 1);
    expect(list, findsOneWidget);
    expect(find.byType(BackButton), findsNothing);
  });

  test('backup and log records identify attempts across scenarios', () async {
    final lines = <String>[];
    final metric = BenchmarkMetric(
      scenario: 'scrollBurst__sdkCapture',
      metric: 'payload_gzip_bytes',
      value: 1024,
      unit: 'bytes',
    );
    await runZoned(
      () async {
        await BenchmarkCollector.emitResults([metric, metric]);
        await BenchmarkCollector.emitResults([metric]);
      },
      zoneSpecification: ZoneSpecification(
        print: (self, parent, zone, line) => lines.add(line),
      ),
    );
    const marker = 'BENCHMARK_RESULT:';
    expect(lines, hasLength(3));
    final rows = lines.map((line) => jsonDecode(line.substring(marker.length)));
    final suite = rows.first['suite_start_us'];
    expect(suite, isPositive);
    expect(rows.map((row) => row['suite_start_us']), everyElement(suite));
    expect(rows.map((row) => row['sample_index']).toSet(), hasLength(3));
  });

  test(
    'benchmark results include only compressed recording requests',
    () async {
      final uploaded = <http.Request>[];
      final metrics = <BenchmarkMetric>[];
      final client = BenchmarkHttpClient(
        MockClient((request) async {
          uploaded.add(request);
          return http.Response('', 202);
        }),
        'scrollBurst__sdkCaptureDisk',
        metrics.add,
      );
      addTearDown(client.close);
      final replay = Uri.parse('https://example.test/traceway/api/recordings');
      final first = gzip.encode([1, 2, 3]);
      final second = gzip.encode([4, 5, 6, 7]);
      const headers = {'Content-Encoding': 'gzip'};

      await client.post(replay.resolve('logs'), headers: headers, body: first);
      await client.post(replay, body: 'uncompressed');
      final response = await client.post(replay, headers: headers, body: first);
      await client.post(replay, headers: headers, body: second);

      expect(response.statusCode, 202);
      expect(uploaded, hasLength(4));
      expect(uploaded[2].bodyBytes, first);
      expect(uploaded[3].bodyBytes, second);
      expect(metrics.map((m) => m.value), [first.length, second.length]);
      for (final m in metrics) {
        expect(m.toJson(), containsPair('metric', 'payload_gzip_bytes'));
        expect(m.scenario, 'scrollBurst__sdkCaptureDisk');
        expect(m.unit, 'bytes');
      }
    },
  );
}
