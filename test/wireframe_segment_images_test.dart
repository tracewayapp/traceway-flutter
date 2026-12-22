import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:http/testing.dart';
import 'package:traceway/src/core/settings.dart';
import 'package:traceway/src/persistence/state_store.dart';
import 'package:traceway/src/replay/collection_budget.dart';
import 'package:traceway/src/replay/json_size.dart';
import 'package:traceway/src/replay/recordings_transport.dart';
import 'package:traceway/src/replay/replay_controller.dart';
import 'package:traceway/src/wireframe/segment_images.dart';
import 'package:traceway/src/wireframe/vnode.dart';
import 'package:traceway/src/wireframe/wireframe_capture.dart';
import 'package:traceway/src/wireframe/wireframe_images.dart';
import 'package:traceway/src/wireframe/wireframe_recorder.dart';

class _LocalHttp extends HttpOverrides {}

class _FailingBudget implements ImageBudget {
  @override
  String? get sessionId => throw StateError('sessionId');

  @override
  bool hasRoom(String? sessionId) => throw StateError('hasRoom');

  @override
  int room(String? sessionId) => throw StateError('room');

  @override
  Set<int> charged(String? sessionId) => throw StateError('charged');
}

/// The image budget of [session] in [budget], as the client gives it to
/// its recorder.
class _SessionBudget implements ImageBudget {
  _SessionBudget(this.budget, this.session);
  final CollectionBudget budget;
  String? session;

  @override
  String? get sessionId => session;

  @override
  bool hasRoom(String? sessionId) => budget.hasImageRoom(sessionId);

  @override
  int room(String? sessionId) => budget.imageRoom(sessionId);

  @override
  Set<int> charged(String? sessionId) => budget.chargedImages(sessionId);
}

void main() {
  final start = DateTime.utc(2026, 1, 1);
  DateTime at(int seconds) => start.add(Duration(seconds: seconds));
  String url(int chars, {String mime = 'png', String char = 'A'}) =>
      'data:image/$mime;base64,${char * chars}';
  VNode rule(int id, String data, {bool glyph = false}) =>
      VNode.element(id, 'style', {
        '_cssText': glyph
            ? '.ic.g$id::before{mask:url($data) no-repeat}'
            : '.im.p$id{background:url($data) center/cover no-repeat}',
      }, []);
  VNode screen(List<VNode> rules) => VNode.element(screenNodeId, 'div', {}, [
    ...rules,
    VNode.element(100, 'div', {
      'class': 'im p20',
      'style': 'width:37px;height:29px',
    }, []),
    VNode.element(101, 'div', {'class': 'mk'}, [VNode.text(102, '****')]),
    VNode.element(103, 'img', {
      'src': 'https://images.example/a.jpg',
      'class': 'w',
      'style': 'width:20px;height:30px',
    }, []),
    VNode.element(104, 'div', {
      'style':
          'width:30px;background-image:url("https://images.example/b.jpg");',
    }, []),
  ]);
  WireframeRecorder recorder() =>
      WireframeRecorder(rootKey: GlobalKey(), maxFrames: 10, now: () => at(5));
  WireframeFrame frame(VNode s, int time,
          {double width = 200,
          Map<int, SegmentPicture> pictures = const {}}) =>
      WireframeFrame(s, Size(width, 100), at(time),
          href: '/checkout', pictures: pictures);

  Future<List<dynamic>> send(WireframeRecorder r, int since, int until) async {
    final clip = (await r.captureRecording(
      'clip',
      since: at(since),
      until: at(until),
    ))!;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final dir = await Directory.systemTemp.createTemp('wireframe_segment_');
    final stored = File('${dir.path}/recordings.json.gz');
    final client = IOClient(_LocalHttp().createHttpClient(null));
    addTearDown(() async {
      client.close();
      await server.close(force: true);
      await dir.delete(recursive: true);
    });
    server.listen((request) async {
      if (request.method != 'POST' || request.uri.path != '/api/recordings') {
        request.response.statusCode = HttpStatus.notFound;
      } else {
        final sink = stored.openWrite();
        await sink.addStream(request);
        await sink.close();
        request.response.write('{}');
      }
      await request.response.close();
    });
    final transport = RecordingsTransport(
      url: 'http://127.0.0.1:${server.port}/api/recordings',
      token: 'test',
      httpClient: client,
      retryDelaysMs: const [],
    );
    transport.send([
      RecordingSegment(
        sessionId: 'demo',
        segmentIndex: 3,
        events: clip.events,
        approxBytes: clip.approxBytes,
      ),
    ]);
    await transport.flush();
    final doc = jsonDecode(
      utf8.decode(gzip.decode(await stored.readAsBytes())),
    );
    return doc['segments'].single['events'] as List;
  }

  test(
    'exactly 128 KiB of raster URL strings survives encoding and upload; one more character clears the segment',
    () async {
      // Four valid base64 strings and their MIME prefixes add to 131072. One
      // JPEG prefix instead of PNG makes 131073, independent of gzip size.
      for (final over in [false, true]) {
        final r = recorder();
        final pictures = [
          for (var i = 0; i < 4; i++)
            rule(
              20 + i,
              url(
                i == 3 ? 32752 : 32744,
                mime: i == 3 && over ? 'jpeg' : 'png',
              ),
              glyph: i == 0,
            ),
        ];
        r.addFrameForTest(frame(screen(pictures), 0));
        final events = await send(r, 0, 1);
        final json = jsonEncode(events);
        expect(json.contains('data:image'), !over);
        expect(json.contains('https://images.example/'), !over);
        expect(json, contains('width:37px;height:29px'));
        expect(json, contains('****'));
        expect(events.map((e) => e['type']), [4, 2, 5]);
      }
    },
  );

  test(
    'large text and reused image class names do not consume raster allowance',
    () async {
      final picture = url(16);
      final text = 'url(data:image/png;base64,${'A' * 138000})';
      final r = recorder();
      r.addFrameForTest(
        frame(
          screen([
            rule(20, picture),
            VNode.element(30, 'p', {'class': 'im p20'}, [VNode.text(31, text)]),
          ]),
          0,
        ),
      );
      final events = jsonEncode(await send(r, 0, 1));
      expect(events, contains(text));
      expect(events, contains('background:url($picture)'));
      expect(events, contains('https://images.example/a.jpg'));
    },
  );

  test(
    'snapshots, added styles and updated style attributes count their repeated occurrences; the next clip starts fresh',
    () async {
      final r = recorder();
      final a = url(44000);
      final b = url(44000, char: 'B');
      final first = screen([rule(20, a)]);
      final second = screen([rule(20, b), rule(21, a, glyph: true)]);
      r.addFrameForTest(frame(first, 0));
      r.addFrameForTest(frame(second, 1));
      r.addFrameForTest(frame(second, 2, width: 220));
      final mutated = await send(r, 0, 2);
      expect(jsonEncode(mutated), isNot(contains('data:image')));
      expect(mutated.map((e) => e['type']), [4, 2, 3, 5]);
      expect(mutated[2]['data']['adds'], isNotEmpty);
      expect(mutated[2]['data']['attributes'], isNotEmpty);
      final resized = await send(r, 1, 3);
      expect(jsonEncode(resized), isNot(contains('data:image')));
      expect(resized.map((e) => e['type']), [4, 2, 4, 2, 5]);
      final next = await send(r, 2, 3);
      expect(jsonEncode(next), contains(a));
      expect(jsonEncode(next), contains(b));
      expect(jsonEncode(await send(r, 0, 1)), contains(a));
    },
  );
  test(
      'a picture on screen goes up again with every segment that shows it, '
      'and each segment says it carries it', () async {
    final r = recorder()
      ..addFrameForTest(frame(screen([rule(20, url(1000))]), 1,
          pictures: {20: (id: 7, bytes: 750)}));
    final first = (await r.captureRecording('a', since: at(0), until: at(3)))!;
    // Nothing new was captured: the same screen, carried over.
    final second = (await r.captureRecording('b', since: at(3), until: at(5)))!;
    for (final clip in [first, second]) {
      expect(clip.events.where((e) => e['type'] == 2), hasLength(1));
      expect(jsonEncode(clip.events), contains(url(1000)));
      expect(clip.pictures, {7: 750});
    }
  });

  // The session's 4 MiB of pictures counts the pictures that leave the
  // device: a picture is counted when a segment that carries it is taken
  // for upload, once per session, and never for being made.
  group('the session\'s picture budget', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    // Three pictures of 60, 60 and 30 encoded bytes on one screen.
    final a = url(80), b = url(80, char: 'B'), c = url(40, char: 'C');
    const sizes = <int, SegmentPicture>{
      20: (id: 1, bytes: 60),
      21: (id: 2, bytes: 60),
      22: (id: 3, bytes: 30),
    };
    VNode three() => screen([rule(20, a), rule(21, b), rule(22, c)]);

    int counted(CollectionBudget budget, String session) =>
        budget.snapshot(session)['traceway.replay.image_bytes']!;

    test('a clip carries the pictures that fit, in order, and says which',
        () async {
      final budget = CollectionBudget(maxImageBytes: 100);
      final r = recorder()
        ..imageBudget = _SessionBudget(budget, 's1')
        ..addFrameForTest(frame(three(), 0, pictures: sizes));
      final clip = (await r.captureRecording('c', since: at(0), until: at(1)))!;
      // 60 fits, another 60 does not, 30 still does.
      expect(clip.pictures, {1: 60, 3: 30});
      final json = jsonEncode(clip.events);
      expect(json, contains(a));
      expect(json, isNot(contains(b)));
      expect(json, contains(c));
      // The picture left out keeps its style node, empty: its image is the
      // placeholder of the `im` class.
      expect(json, contains('"_cssText":""'));
      expect(json, contains('width:37px;height:29px'));
      // Nothing was uploaded: nothing is counted.
      expect(counted(budget, 's1'), 0);
      expect(budget.imageRoom('s1'), 100);
    });

    test('a clip assembled on a background isolate does the same', () async {
      final budget = CollectionBudget(maxImageBytes: 100);
      final r = WireframeRecorder(
          rootKey: GlobalKey(), maxFrames: 40, now: () => at(60))
        ..imageBudget = _SessionBudget(budget, 's1');
      for (var i = 0; i <= WireframeRecorder.inlineClipFrames + 2; i++) {
        // Another screen object every second, the same pictures on it.
        r.addFrameForTest(frame(three(), i, pictures: sizes));
      }
      final clip =
          (await r.captureRecording('c', since: at(0), until: at(30)))!;
      expect(r.lastClipIsolate, 'traceway wireframe clip');
      expect(clip.pictures, {1: 60, 3: 30});
      expect(jsonEncode(clip.events), isNot(contains(b)));
    });

    test('without a budget, and over the segment\'s own limit', () async {
      final free = recorder()
        ..addFrameForTest(frame(three(), 0, pictures: sizes));
      expect(
          (await free.captureRecording('c', since: at(0), until: at(1)))!
              .pictures,
          {1: 60, 2: 60, 3: 30});
      // Past 128 KiB of picture data the segment keeps none: it carries
      // none, whatever the budget had room for.
      final heavy = url(140000);
      final r = recorder()
        ..imageBudget = _SessionBudget(CollectionBudget(), 's1')
        ..addFrameForTest(frame(screen([rule(20, heavy)]), 0,
            pictures: {20: (id: 9, bytes: 105000)}));
      final clip = (await r.captureRecording('c', since: at(0), until: at(1)))!;
      expect(jsonEncode(clip.events), isNot(contains('data:image')));
      expect(clip.pictures, isEmpty);
    });

    test('a budget that fails costs the pictures, never the clip', () async {
      final r = recorder()
        ..imageBudget = _FailingBudget()
        ..addFrameForTest(frame(three(), 0, pictures: sizes));
      final clip = (await r.captureRecording('c', since: at(0), until: at(1)))!;
      expect(clip.pictures, isEmpty);
      expect(jsonEncode(clip.events), isNot(contains('data:image')));
      expect(jsonEncode(clip.events), contains('width:37px;height:29px'));
    });

    /// A recorder and a controller on one clock, a session's budget between
    /// them as in the client, and the bodies uploaded.
    ({
      WireframeRecorder recorder,
      ReplayController controller,
      _SessionBudget session,
      List<String> uploads,
      void Function(int seconds) at,
    }) rig(CollectionBudget budget) {
      var now = at(0);
      final uploads = <String>[];
      var index = 0;
      final session = _SessionBudget(budget, 's1');
      final r = WireframeRecorder(
          rootKey: GlobalKey(), maxFrames: 40, now: () => now)
        ..imageBudget = session;
      final controller = ReplayController(
        transport: RecordingsTransport(
          url: 'https://h/api/recordings',
          token: 'tok',
          httpClient: MockClient((request) async {
            uploads.add(utf8.decode(gzip.decode(request.bodyBytes)));
            return http.Response('{}', 200);
          }),
        ),
        sessionId: () => session.session,
        nextSegmentIndex: () => index++,
        budget: budget,
        now: () => now,
      )..attach(r);
      addTearDown(controller.stop);
      return (
        recorder: r,
        controller: controller,
        session: session,
        uploads: uploads,
        at: (seconds) => now = at(seconds),
      );
    }

    test(
        'pictures are counted when their segment is uploaded, once a '
        'session; a new session counts them again', () async {
      final budget = CollectionBudget(maxImageBytes: 100);
      final t = rig(budget);
      t.controller.apply(Mode.buffer, maxAgeMs: 600000);
      t.recorder.addFrameForTest(frame(three(), 0, pictures: sizes));
      expect(counted(budget, 's1'), 0, reason: 'recorded, not uploaded');

      t.at(10);
      expect(t.controller.flush(30000, 'error-1'), isTrue);
      await t.controller.drain();
      expect(t.uploads, hasLength(1));
      expect(t.uploads.last, allOf(contains(a), contains(c)));
      expect(t.uploads.last, isNot(contains(b)));
      expect(counted(budget, 's1'), 90);

      // The next error's clip shows the same screen: the two pictures go
      // up again and are not counted again; the third still has no room.
      t.at(20);
      expect(t.controller.flush(30000, 'error-2'), isTrue);
      await t.controller.drain();
      expect(t.uploads, hasLength(3),
          reason: 'the error\'s clip and the session\'s');
      for (final upload in t.uploads.skip(1)) {
        expect(upload, allOf(contains(a), contains(c)));
        expect(upload, isNot(contains(b)));
      }
      expect(counted(budget, 's1'), 90);

      // A new session has its own 100 bytes.
      t.session.session = 's2';
      t.controller.onSessionStart();
      t.at(30);
      expect(t.controller.flush(30000, 'error-3'), isTrue);
      await t.controller.drain();
      expect(t.uploads.last, allOf(contains(a), contains(c)));
      expect(counted(budget, 's2'), 90);
    });

    test('two clips assembled together share the remaining image allowance',
        () async {
      final budget = CollectionBudget(maxImageBytes: 100);
      final t = rig(budget);
      t.controller.apply(Mode.stream, maxAgeMs: 600000);
      t.recorder.addFrameForTest(frame(screen([rule(20, a)]), 1,
          pictures: {20: sizes[20]!}));
      t.at(5);
      t.controller.flush(0, null);
      // The first encode has not finished. The second runs on a separate
      // isolate and sees room for both new pictures. Only c still fits
      // when it returns.
      for (var i = 5; i < 16; i++) {
        t.recorder.addFrameForTest(
            frame(screen([rule(21, b), rule(22, c)]), i,
                pictures: {21: sizes[21]!, 22: sizes[22]!}));
      }
      t.at(16);
      t.controller.flush(0, null);
      await t.controller.drain();
      expect(t.uploads, hasLength(2));
      expect(t.recorder.lastClipIsolate, 'traceway wireframe clip');
      expect(t.uploads.first, contains(a));
      expect(t.uploads.last, isNot(contains(b)));
      expect(t.uploads.last, contains(c));
      expect(t.uploads.last, contains('"_cssText":""'));
      expect(t.uploads.last, contains('width:37px;height:29px'));
      expect(counted(budget, 's1'), 90);
      final bytes = t.uploads.fold<int>(0, (total, body) {
        final events = (jsonDecode(body)['segments'] as List).single['events'];
        return total + 256 + approxJsonLength(events);
      });
      expect(budget.snapshot('s1')['traceway.collection.bytes'], bytes);
    });

    test('a clip that is refused or dropped counts none', () async {
      // No room for any segment in the session's replay budget.
      final refused = CollectionBudget(maxBytes: 10, maxImageBytes: 100);
      var t = rig(refused);
      t.controller.apply(Mode.buffer, maxAgeMs: 600000);
      t.recorder.addFrameForTest(frame(three(), 0, pictures: sizes));
      t.at(10);
      t.controller.flush(30000, 'error-1');
      await t.controller.drain();
      expect(t.uploads, isEmpty);
      expect(refused.snapshot('s1')['traceway.collection.dropped'],
          greaterThan(0));
      expect(counted(refused, 's1'), 0);

      // Dropped before it went to the network (masking became stricter).
      final dropped = CollectionBudget(maxImageBytes: 100);
      t = rig(dropped);
      t.controller.apply(Mode.buffer, maxAgeMs: 600000);
      t.recorder.addFrameForTest(frame(three(), 0, pictures: sizes));
      t.at(10);
      t.controller.flush(30000, 'error-1');
      t.controller.dropUnsent();
      await t.controller.drain();
      expect(t.uploads, isEmpty);
      expect(counted(dropped, 's1'), 0);
      // What it would have carried is still there for the next clip.
      t.at(20);
      t.controller.flush(30000, 'error-2');
      await t.controller.drain();
      expect(t.uploads.last, allOf(contains(a), contains(c)));
      expect(counted(dropped, 's1'), 90);
    });

    test(
        'a session that streams counts each picture with the segment that '
        'first carries it: in all, what its pictures weigh', () async {
      final budget = CollectionBudget();
      final t = rig(budget);
      t.controller.apply(Mode.stream, maxAgeMs: 600000);
      t.at(1);
      t.recorder.addFrameForTest(frame(screen([rule(20, a)]), 1,
          pictures: {20: sizes[20]!}));
      t.at(5);
      t.controller.flush(0, null);
      await t.controller.drain();
      expect(t.uploads, hasLength(1));
      expect(counted(budget, 's1'), 60);

      // Two more pictures come on screen; the first stays.
      t.recorder.addFrameForTest(frame(three(), 6, pictures: sizes));
      t.at(10);
      t.controller.flush(0, null);
      await t.controller.drain();
      expect(t.uploads, hasLength(2));
      expect(t.uploads.last, allOf(contains(a), contains(b), contains(c)));
      expect(counted(budget, 's1'), 150);

      // A touch makes another segment of the same screen: nothing new.
      t.at(12);
      t.recorder.start();
      t.recorder.pointerDown(1, const Offset(5, 5), touch: true);
      t.at(15);
      t.controller.flush(0, null);
      await t.controller.drain();
      expect(t.uploads, hasLength(3));
      expect(t.uploads.last, contains(a));
      expect(counted(budget, 's1'), 150);
    });

    test('oversized saved counters cannot wrap into available room', () {
      const largest = 0x7fffffffffffffff;
      final store = StateStore(null);
      store.set('budget', {
        'sessionId': 's',
        'bytes': largest,
        'events': largest,
        'dropped': largest,
      });
      final budget = CollectionBudget(store: store);
      expect(budget.admit('s', 1), isFalse);
      final counts = budget.snapshot('s');
      expect(counts['traceway.collection.bytes'], largest);
      expect(counts['traceway.collection.dropped'], largest);
    });

    test('a late segment cannot reset either session budget', () {
      final store = StateStore(null);
      final budget = CollectionBudget(maxBytes: 100, store: store);
      budget.use('old');
      expect(budget.admit('old', 90), isTrue);
      budget.use('new');
      expect(budget.admit('new', 80), isTrue);
      budget.chargeImages('new', {1: 60});
      expect(budget.admit('old', 20), isFalse);
      expect(budget.admit('old', 10), isTrue);
      expect(budget.snapshot('new')['traceway.collection.bytes'], 80);
      expect(counted(budget, 'new'), 60);
      expect(budget.chargedImages('new'), {1});
      final restored = CollectionBudget(maxBytes: 100, store: store);
      expect(restored.admit('new', 21), isFalse);
      expect(counted(restored, 'new'), 60);
    });

    test('a stale encode cannot displace the active session without a store',
        () {
      final budget = CollectionBudget(maxBytes: 100)
        ..use('first')
        ..use('second')
        ..use('active');
      expect(budget.admit('active', 90), isTrue);
      expect(budget.hasUploaded('first'), isFalse);
      budget.snapshot(null);
      expect(budget.admit('first', 1), isFalse);
      expect(budget.admit('active', 11), isFalse);
      expect(budget.admit('second', 100), isTrue);
    });

    test('the budget: 4 MiB a session, counted once a picture, kept', () {
      final store = StateStore(null);
      final budget = CollectionBudget(store: store);
      expect(budget.maxImageBytes, 4 * 1024 * 1024);
      expect(budget.imageRoom('s1'), 4 * 1024 * 1024);
      budget.chargeImages('s1', {1: 4 * 1024 * 1024 - 10, 2: 4});
      // Carried again by a later segment: not counted again.
      budget.chargeImages('s1', {1: 4 * 1024 * 1024 - 10, 3: 2});
      expect(budget.chargedImages('s1'), {1, 2, 3});
      expect(budget.imageRoom('s1'), 4);
      expect(budget.hasImageRoom('s1'), isTrue);
      budget.chargeImages('s1', {4: 4});
      expect(budget.hasImageRoom('s1'), isFalse);
      expect(budget.snapshot('s1')['traceway.replay.image_bytes'],
          4 * 1024 * 1024);
      // The total is saved with the session: a restart inside it goes on
      // counting from there.
      final restarted = CollectionBudget(store: store);
      expect(restarted.imageRoom('s1'), 0);
      expect(restarted.chargedImages('s1'), isEmpty);
      // Another session starts at 0.
      expect(budget.chargedImages('s2'), isEmpty);
      expect(budget.hasImageRoom('s2'), isTrue);
      expect(budget.snapshot('s2')['traceway.replay.image_bytes'], 0);
    });

    test(
        'onSessionEnd queries the ended session image budget even after '
        'current session becomes null or changes', () async {
      var now = at(0);
      String? currentSession = 's1';
      final budget = CollectionBudget(maxImageBytes: 250)..use('s1');
      // Exhaust s1's image budget before the final segment.
      budget.chargeImages('s1', {999: 250});
      final sessionBudget = _SessionBudget(budget, 's1');
      final r = WireframeRecorder(
          rootKey: GlobalKey(), maxFrames: 10, now: () => now)
        ..imageBudget = sessionBudget;
      final posted = <Map<String, dynamic>>[];
      final transport = RecordingsTransport(
        url: 'https://traceway.test/api/recordings',
        token: 'tok',
        httpClient: MockClient((request) async {
          final body = jsonDecode(utf8.decode(gzip.decode(request.bodyBytes)))
              as Map<String, dynamic>;
          posted.addAll((body['segments'] as List).cast<Map<String, dynamic>>());
          return http.Response('{}', 200);
        }),
      );
      var segIndex = 0;
      final controller = ReplayController(
        transport: transport,
        sessionId: () => currentSession,
        nextSegmentIndex: () => segIndex++,
        budget: budget,
        now: () => now,
      )
        ..attach(r)
        ..apply(Mode.stream, maxAgeMs: 600000);

      r.addFrameForTest(frame(screen([rule(20, url(100))]), 1,
          pictures: {20: (id: 1, bytes: 120)}));
      now = at(3);

      // SessionManager clears currentSession BEFORE calling onSessionEnd.
      currentSession = null;
      sessionBudget.session = null;
      await controller.onSessionEnd('s1', untilMs: at(3).millisecondsSinceEpoch);
      await controller.drain();

      expect(posted, hasLength(1));
      expect(posted.single['sessionId'], 's1');
      // s1's budget was already full (250/250), so picture 1 must be omitted
      // instead of mistakenly reading the unscoped `null` budget.
      expect(jsonEncode(posted.single['events']), isNot(contains('data:image/')));
      expect(budget.imageRoom(null), 250,
          reason: 'unscoped null budget must stay untouched');
    });
  });
}
