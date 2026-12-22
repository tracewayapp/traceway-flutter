import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:traceway_example/main.dart';
import 'package:traceway_example/wireframe_suite/driver.dart'
    show SimulatedKeyboard, simulatedKeyboard;

void main() {
  testWidgets('gallery keyboard and time picker use the reference settings', (
    tester,
  ) async {
    addTearDown(() => simulatedKeyboard.value = 0);
    simulatedKeyboard.value = 300;
    await tester.pumpWidget(
      const MediaQuery(
        data: MediaQueryData(
          platformBrightness: Brightness.light,
          alwaysUse24HourFormat: true,
          size: Size(400, 680),
        ),
        child: SimulatedKeyboard(child: SizedBox.shrink(key: Key('scene'))),
      ),
    );
    final media = MediaQuery.of(tester.element(find.byKey(const Key('scene'))));
    expect(media.platformBrightness, Brightness.dark);
    expect(media.alwaysUse24HourFormat, isFalse);
    expect(media.viewInsets.bottom, 300);
    expect(media.size, const Size(400, 680));
  });

  testWidgets('Counter increments and the flush button is reachable', (
    tester,
  ) async {
    await tester.pumpWidget(const MyApp());
    expect(find.text('Counter: 0'), findsOneWidget);

    await tester.tap(find.text('Increment Counter'));
    await tester.pump();
    expect(find.text('Counter: 1'), findsOneWidget);

    final flush = find.text('Flush (Force Send)');
    await tester.scrollUntilVisible(
      flush,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(flush);
    await tester.pump();
    expect(find.textContaining('Flush completed'), findsOneWidget);
  });
}
