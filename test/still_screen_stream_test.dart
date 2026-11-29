// Stream mode on a screen that does not change: the first segment goes up,
// then nothing until something is captured again, as the browser SDK sends
// nothing for an idle page.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:traceway/src/core/settings.dart';
import 'package:traceway/src/replay/recordings_transport.dart';
import 'package:traceway/src/replay/replay_controller.dart';
import 'package:traceway/src/wireframe/wireframe_recorder.dart';

void main() {
  testWidgets(
      'a still screen uploads its first segment only; a change afterwards '
      'uploads one segment that plays on its own', (tester) async {
    final posts = <http.Request>[];
    List<Map<String, dynamic>> segments() => [
          for (final post in posts)
            for (final segment
                in (jsonDecode(utf8.decode(gzip.decode(post.bodyBytes)))
                    as Map)['segments'] as List)
              (segment as Map).cast<String, dynamic>(),
        ];

    final key = GlobalKey();
    final label = ValueNotifier('still');
    await tester.pumpWidget(RepaintBoundary(
      key: key,
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: ValueListenableBuilder<String>(
          valueListenable: label,
          builder: (_, text, __) => Text(text),
        ),
      ),
    ));

    final t0 = DateTime.utc(2026, 1, 1, 12);
    var now = t0;
    var index = 0;
    final recorder =
        WireframeRecorder(rootKey: key, maxFrames: 40, now: () => now);
    final controller = ReplayController(
      transport: RecordingsTransport(
        url: 'https://h/api/recordings',
        token: 'tok',
        httpClient: MockClient((request) async {
          posts.add(request);
          return http.Response('{}', 200);
        }),
      ),
      sessionId: () => 's1',
      nextSegmentIndex: () => index++,
      segmentMs: 10000,
      now: () => now,
    )
      ..attach(recorder)
      ..apply(Mode.stream, maxAgeMs: 600000);

    /// The app's clock and its timers move together; a frame is drawn
    /// every 100 ms, as an app that repaints without changing does.
    Future<void> run(Duration time) async {
      for (var ms = 0; ms < time.inMilliseconds; ms += 100) {
        now = now.add(const Duration(milliseconds: 100));
        tester.binding.scheduleFrame();
        await tester.pump(const Duration(milliseconds: 100));
      }
      // The uploads' bodies are made in the real event loop.
      await tester.runAsync(controller.drain);
    }

    // One minute of a screen that does not change: 6 segment windows.
    await run(const Duration(seconds: 60));
    expect(recorder.bufferedFrameCount, 1);
    expect(segments(), hasLength(1),
        reason: 'a still screen is uploaded once, not every 10 s');
    expect(segments().single['segmentIndex'], 0);

    // Something changes in the 7th window.
    await run(const Duration(seconds: 5));
    label.value = 'changed';
    await run(const Duration(seconds: 5));
    expect(segments(), hasLength(2));
    final second = segments().last;
    // The next index: the windows left out are not gaps in the numbering.
    expect(second['segmentIndex'], 1);
    final events = (second['events'] as List).cast<Map<String, dynamic>>();
    // It starts with the screen as it was when its window started, whole,
    // and the change follows as a mutation.
    expect(events.where((e) => e['type'] == 2), hasLength(1));
    expect(events.where((e) => e['type'] == 3), isNotEmpty);
    expect(DateTime.parse(second['startedAt'] as String),
        t0.add(const Duration(seconds: 60)));
    expect(jsonEncode(events), contains('changed'));

    // Still again: nothing more.
    await run(const Duration(seconds: 30));
    expect(segments(), hasLength(2));
    controller.stop();
  });
}
