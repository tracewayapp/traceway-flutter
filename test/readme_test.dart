// The figures the README gives are the code's.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:traceway/src/core/refusal_gate.dart';
import 'package:traceway/src/replay/collection_budget.dart';
import 'package:traceway/src/wireframe/capture_pacer.dart';
import 'package:traceway/src/wireframe/wireframe_capture.dart';

void main() {
  final readme = File('README.md').readAsStringSync();
  final wireframe = File('docs/wireframe.md').readAsStringSync();

  test('the capture rules: the bank, the rate and the node cap', () {
    expect(CapturePacer.bankUs, 100000);
    expect(CapturePacer.bankWindowMs, 1000);
    expect(readme, contains('under 100 ms of the UI isolate'));
    expect(readme, contains('within a tenth of the time'));
    expect(readme, contains('one read stops at ${WireframeCapture.maxNodes} nodes'));
    expect(wireframe, contains('it stops at ${WireframeCapture.maxNodes} nodes'));
    expect(WireframeCapture.maxVisited, 30000);
    expect(wireframe, contains('30,000 render objects'));
    // What the code does not guarantee is not promised.
    expect(readme, isNot(contains('within 100 ms of the UI isolate in any second')));
    expect(wireframe, isNot(contains('at most 100 ms of the UI isolate in any rolling second')));
  });

  test('the picture budget counts the pictures uploaded, not the ones made',
      () {
    expect(CollectionBudget.defaultMaxImageBytes, 4 * 1024 * 1024);
    expect(readme, contains('a session uploads at most 4 MiB of pictures'));
    expect(readme, contains('within 128 KiB of inline picture data per segment'));
    // Counted once per session, when a segment carries it: not per copy
    // uploaded, and not when it is encoded.
    expect(readme, contains('once per session however many segments carry it'));
    expect(readme, isNot(contains('a session encodes at most 4 MiB')));
    expect(readme, isNot(contains('4 MiB of pictures per session, counted')));
    expect(wireframe, isNot(contains('each encoded byte counts')));
  });

  test('the pauses after a refused token: 1 minute, doubling to 30', () {
    expect(refusedPauseMs, 60 * 1000);
    expect(refusedPauseMaxMs, 30 * 60 * 1000);
    expect([401, 403, 404, 400, 413, 422, 429, 500].where(isRefusal),
        [401, 403, 404]);
    expect(
        readme,
        contains('(a 401, 403 or 404) is not asked again with every batch: '
            'uploads to that endpoint pause for 1 minute, then for 2, 4, 8, '
            '16 and 30 minutes while it keeps refusing'));
    expect(
        readme,
        contains('What is collected during a pause is dropped, exceptions '
            'and messages included; batches already queued on disk wait '
            'there'));
  });

  test('a segment is not said to be a few kilobytes of JSON', () {
    // Measured in replay_size_test.dart: tens of kilobytes of JSON, a few
    // gzipped.
    expect(readme, isNot(contains('a few kilobytes of JSON')));
    expect(readme, isNot(contains('a few kilobytes per segment')));
  });
}
