// One read of the screen is bounded: past 3000 render objects the walk
// stops, and the frame is made of what it has.
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:traceway/src/wireframe/vnode.dart';
import 'package:traceway/src/wireframe/wireframe_capture.dart';

Iterable<VNode> _all(VNode n) sync* {
  yield n;
  for (final c in n.children) {
    yield* _all(c);
  }
}

/// [count] boxes, all on the 800 x 600 screen at once.
Widget _dense(GlobalKey key, int count) => RepaintBoundary(
      key: key,
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Stack(children: [
          for (var i = 0; i < count; i++)
            Positioned(
              left: (i % 160) * 5.0,
              top: (i ~/ 160) * 5.0,
              width: 4,
              height: 4,
              child: ColoredBox(color: Color(0xFF000000 | (i * 7919 & 0xFFFFFF))),
            ),
        ]),
      ),
    );

void main() {
  testWidgets('a screen of 12,000 boxes is read up to the node cap, and the '
      'frame is still made', (tester) async {
    final key = GlobalKey();
    await tester.pumpWidget(_dense(key, 12000));
    final capture = WireframeCapture();
    final frame =
        capture.capture(key.currentContext! as Element, DateTime.utc(2026))!;
    final nodes = _all(frame.screen!).length;
    expect(nodes, lessThanOrEqualTo(3000 + 8), reason: '$nodes nodes');
    // Cut short, not empty: what was read is in the frame.
    expect(nodes, greaterThan(2900));
    expect(capture.lastError, isNull);
    expect(capture.truncated, isTrue);
    expect(WireframeCapture.maxNodes, 3000);
  });

  testWidgets(
      'the walk is bounded off screen too: a list that is not lazy stops '
      'it at maxVisited render objects', (tester) async {
    final key = GlobalKey();
    await tester.pumpWidget(RepaintBoundary(
      key: key,
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: SingleChildScrollView(
          child: Column(children: [
            const Text('top'),
            for (var i = 0; i < WireframeCapture.maxVisited + 5000; i++)
              const SizedBox(height: 20, width: 20),
          ]),
        ),
      ),
    ));
    final capture = WireframeCapture();
    final frame =
        capture.capture(key.currentContext! as Element, DateTime.utc(2026))!;
    expect(capture.truncated, isTrue);
    // What it read before it stopped is in the frame.
    expect(_all(frame.screen!).any((n) => n.isText && n.text == 'top'), isTrue);
  });

  testWidgets('a screen under the cap is read whole', (tester) async {
    final key = GlobalKey();
    await tester.pumpWidget(_dense(key, 2000));
    final capture = WireframeCapture();
    final frame =
        capture.capture(key.currentContext! as Element, DateTime.utc(2026))!;
    expect(
        _all(frame.screen!).where((n) => (n.attributes['style'] ?? '')
            .contains('width:4px')),
        hasLength(2000));
    expect(capture.truncated, isFalse);
    // The frame knows its size: a clip of a few such screens is not
    // assembled on the UI isolate.
    expect(frame.nodes, _all(frame.screen!).length);
  });
}
