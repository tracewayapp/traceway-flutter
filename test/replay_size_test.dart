// What a wireframe segment weighs, for the figures the README gives: the
// whole screen once (the stylesheet with it), then what changed.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:traceway/src/wireframe/wireframe_recorder.dart';

void main() {
  testWidgets(
      'a 10 s segment of a list being scrolled is tens of kilobytes of JSON '
      'and a few kilobytes gzipped, as it is uploaded', (tester) async {
    final key = GlobalKey();
    final controller = ScrollController();
    await tester.pumpWidget(RepaintBoundary(
      key: key,
      child: MaterialApp(
        home: Scaffold(
          appBar: AppBar(title: const Text('Orders')),
          body: ListView(controller: controller, children: [
            for (var i = 0; i < 200; i++)
              ListTile(
                  leading: const Icon(Icons.shopping_bag),
                  title: Text('Order #$i'),
                  subtitle: Text('3 items, total ${i * 7}.50')),
          ]),
        ),
      ),
    ));
    final t0 = DateTime.utc(2026, 1, 1, 12);
    var now = t0;
    final recorder =
        WireframeRecorder(rootKey: key, maxFrames: 60, now: () => now)..start();
    // 10 s: the list is scrolled a little every 400 ms.
    for (var ms = 0; ms < 10000; ms += 100) {
      if (ms % 400 == 0) controller.jumpTo(ms / 10);
      now = now.add(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
    }
    final clip = (await tester.runAsync(() => recorder.captureRecording('c',
        since: t0, until: t0.add(const Duration(seconds: 10)))))!;
    recorder.stop();
    final json = utf8.encode(jsonEncode(clip.events));
    final zipped = gzip.encode(json);
    // ignore: avoid_print
    print('a 10 s segment: ${clip.events.length} events, ${json.length} bytes '
        'of JSON, ${zipped.length} gzipped');
    expect(clip.events.where((e) => e['type'] == 2), hasLength(1));
    expect(clip.events.where((e) => e['type'] == 3).length, greaterThan(10));
    // 31 KB and 3 KB when this was written (Flutter 3.50).
    expect(json.length, inInclusiveRange(10 * 1024, 100 * 1024));
    expect(zipped.length, lessThan(10 * 1024));
  });
}
