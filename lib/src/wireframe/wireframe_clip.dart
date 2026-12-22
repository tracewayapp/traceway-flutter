import 'dart:isolate';
import 'dart:ui' show Offset, Size;

import '../replay/json_size.dart';
import 'segment_images.dart';
import 'vnode.dart';
import 'wireframe_capture.dart';
import 'wireframe_diff.dart';

/// What a pointer did. A tap is an up that the `Traceway` widget saw
/// within the touch slop and before the long-press timeout; it also
/// becomes rrweb's Click.
enum WireframePointerKind { down, move, up, tap, cancel }

/// One entry of the recorder's pointer log, in logical pixels of the
/// screen. Moves are already throttled to one per 50 ms per pointer.
class WireframePointer {
  WireframePointer(this.kind, this.position, this.timestamp, this.touch);
  final WireframePointerKind kind;
  final Offset position;
  final DateTime timestamp;

  /// A finger or stylus (rrweb touch events) rather than a mouse.
  final bool touch;
}

/// What a clip is made of, taken on the UI isolate: the frames from the
/// one showing at [start] to the last before [end], and the pointers in
/// between. Plain data, so it can be handed to another isolate whole (the
/// frames keep sharing the nodes that did not change, which the diff
/// relies on).
class WireframeClipInput {
  WireframeClipInput({
    required this.frames,
    required this.pointers,
    required this.start,
    required this.end,
    required this.fontStack,
    this.imageRoom,
    this.chargedPictures = const {},
  });

  final List<WireframeFrame> frames;
  final List<WireframePointer> pointers;
  final DateTime start;
  final DateTime end;

  /// The replay's font family list, read on the UI isolate (a test may
  /// override the target platform there).
  final String fontStack;

  /// The session's image budget as it was when the clip was asked for: how
  /// many bytes of pictures not counted yet the clip may carry (null
  /// without a budget), and the ids of the pictures counted already. The
  /// budget itself stays on the UI isolate; the clip says what it carried
  /// ([WireframeClip.pictures]) and is counted when it is uploaded.
  final int? imageRoom;
  final Set<int> chargedPictures;
}

class WireframeClip {
  WireframeClip(
    this.events,
    this.bytes,
    this.isolate, {
    this.pictures = const {},
    this.omittedPictures = 0,
    this.styles = const {},
  });
  final List<Map<String, Object?>> events;

  /// The pictures the events inline: picture id to encoded bytes.
  final Map<int, int> pictures;
  final Map<int, List<Map<String, Object?>>> styles;

  /// Drops every occurrence of a picture that no longer fits, returning
  /// the reduction in the clip's measured JSON size.
  int omitPicture(int id) {
    var removed = 0;
    for (final node in styles[id]!) {
      final attrs = node['attributes'] as Map<String, Object?>;
      removed += (attrs['_cssText'] as String).length;
      node['attributes'] = {...attrs, '_cssText': ''};
    }
    return removed;
  }

  /// How many pictures the session's image budget left out.
  final int omittedPictures;

  /// The size the events have as JSON, measured without encoding them.
  final int bytes;

  /// The debug name of the isolate that assembled it.
  final String? isolate;
}

/// rrweb sends the positions a pointer moved through together, in one
/// event about every 500 ms (its `mousemoveCallback`), not one event per
/// position: the per-session budget counts events.
const int _moveBatchMs = 500;

/// [input] on another isolate: the diff against each previous frame, the
/// serialisation, the picture limit and the size come back as finished
/// events, off the UI isolate.
Future<WireframeClip> assembleWireframeClipInBackground(
        WireframeClipInput input) =>
    Isolate.run(() => assembleWireframeClip(input),
        debugName: 'traceway wireframe clip');

/// The clip's rrweb events: a full snapshot of the screen as it was at the
/// start, then the mutations and touches up to the end, so every clip and
/// segment plays on its own.
WireframeClip assembleWireframeClip(WireframeClipInput input) {
  final frames = input.frames;
  final start = input.start;
  final end = input.end;
  final screenEvents = <Map<String, Object?>>[];
  void meta(WireframeFrame frame, DateTime at) => screenEvents.add({
        'type': 4,
        'data': {
          'href': frame.href ?? '/',
          'width': frame.size.width.round(),
          'height': frame.size.height.round(),
        },
        'timestamp': at.millisecondsSinceEpoch,
      });
  void snapshot(WireframeFrame frame, DateTime at) {
    meta(frame, at);
    screenEvents.add({
      'type': 2,
      'data': {
        'node': serializeDocument(
            frame.screen ?? _awayScreen(frame.size, input.fontStack)),
        'initialOffset': const {'left': 0, 'top': 0},
      },
      'timestamp': at.millisecondsSinceEpoch,
    });
  }

  var previous = frames.first;
  snapshot(previous, start);
  final pictures = {...previous.pictures};
  for (var i = 1; i < frames.length; i++) {
    final frame = frames[i];
    if (!frame.timestamp.isBefore(end)) break;
    if (!identical(frame.pictures, previous.pictures)) {
      pictures.addAll(frame.pictures);
    }
    final before = previous.screen, after = frame.screen;
    // A Meta event only ever comes with a full snapshot: rrweb's player
    // seeks from the last Meta before the time it seeks to and takes the
    // snapshot after it as the screen, so a Meta alone (to change the
    // address on a route change) would drop the screen the next mutations
    // apply to. Another route is a mutation; the address stays the clip's
    // first, which is the one the dashboard shows.
    if (before == null || after == null || previous.size != frame.size) {
      snapshot(frame, frame.timestamp);
    } else {
      final mutation = diffScreens(before, after);
      if (mutation != null) {
        screenEvents.add({
          'type': 3,
          'data': mutation,
          'timestamp': frame.timestamp.millisecondsSinceEpoch,
        });
      }
    }
    previous = frame;
  }

  // The session's image budget first, then the segment's own limit, which
  // takes every picture out: then the clip carries none.
  final budgeted = budgetWireframeSegmentPictures(screenEvents, pictures,
      room: input.imageRoom, charged: input.chargedPictures);
  final cut = limitWireframeSegmentImages(screenEvents);
  final pointerEvents = <Map<String, Object?>>[];
  final moves = <WireframePointer>[];
  void flushMoves() {
    if (moves.isEmpty) return;
    pointerEvents.add(_moveEvent(moves));
    moves.clear();
  }

  for (final p in input.pointers) {
    if (p.timestamp.isBefore(start) || !p.timestamp.isBefore(end)) continue;
    if (p.kind != WireframePointerKind.move) {
      // A press or release stays between the moves before and after it.
      flushMoves();
      pointerEvents.addAll(_pointerEvents(p));
      continue;
    }
    if (moves.isNotEmpty &&
        (moves.first.touch != p.touch ||
            p.timestamp.difference(moves.first.timestamp).inMilliseconds >
                _moveBatchMs)) {
      flushMoves();
    }
    moves.add(p);
  }
  flushMoves();
  final events = _merge(screenEvents, pointerEvents);
  final endMs = end.millisecondsSinceEpoch;
  if ((events.last['timestamp'] as int) < endMs) {
    // The screen stayed as it was until the clip ends: the replay's
    // timeline runs to then.
    events.add({
      'type': 5,
      'data': {'tag': 'traceway.end', 'payload': const {}},
      'timestamp': endMs,
    });
  }
  // Measured, not encoded: a clip with pictures carries their base64,
  // and the upload encodes it once, off the UI isolate.
  return WireframeClip(
      events, approxJsonLength(events), Isolate.current.debugName,
      pictures: cut ? const {} : budgeted.carried,
      styles: cut ? const {} : budgeted.styles,
      omittedPictures: budgeted.omitted);
}

List<Map<String, Object?>> _merge(
    List<Map<String, Object?>> a, List<Map<String, Object?>> b) {
  final out = <Map<String, Object?>>[];
  var i = 0, j = 0;
  while (i < a.length || j < b.length) {
    if (j >= b.length ||
        (i < a.length &&
            (a[i]['timestamp'] as int) <= (b[j]['timestamp'] as int))) {
      out.add(a[i++]);
    } else {
      out.add(b[j++]);
    }
  }
  return out;
}

List<Map<String, Object?>> _pointerEvents(WireframePointer p) {
  final ms = p.timestamp.millisecondsSinceEpoch;
  final x = p.position.dx.round(), y = p.position.dy.round();
  Map<String, Object?> interaction(int type) => {
        'type': 3,
        'data': {
          'source': 2,
          'type': type,
          'id': screenNodeId,
          'x': x,
          'y': y,
          'pointerType': p.touch ? 2 : 0,
        },
        'timestamp': ms,
      };
  switch (p.kind) {
    case WireframePointerKind.down:
      return [interaction(p.touch ? 7 : 1)];
    case WireframePointerKind.move:
      return [_moveEvent([p])];
    case WireframePointerKind.up:
      return [interaction(p.touch ? 9 : 0)];
    case WireframePointerKind.tap:
      return [interaction(p.touch ? 9 : 0), interaction(2)];
    case WireframePointerKind.cancel:
      return [interaction(p.touch ? 10 : 0)];
  }
}

/// One rrweb MouseMove or TouchMove event for [moves], all of one kind,
/// as rrweb records it: stamped when the last position was reached, each
/// position with its time before then as a negative `timeOffset`. The
/// replayer moves the pointer to each at the event's time plus its offset.
Map<String, Object?> _moveEvent(List<WireframePointer> moves) {
  final ms = moves.last.timestamp.millisecondsSinceEpoch;
  return {
    'type': 3,
    'data': {
      'source': moves.first.touch ? 6 : 1,
      'positions': [
        for (final p in moves)
          {
            'x': p.position.dx.round(),
            'y': p.position.dy.round(),
            'id': screenNodeId,
            'timeOffset': p.timestamp.millisecondsSinceEpoch - ms,
          },
      ],
    },
    'timestamp': ms,
  };
}

/// What the replay shows while the app is in the background.
VNode _awayScreen(Size size, String fontStack) => VNode.element(
      screenNodeId,
      'div',
      {
        'id': 'tw',
        'style': 'width:${size.width.round()}px;height:${size.height.round()}px;'
            'font-family:$fontStack;'
            'background:#1e1e1e',
      },
      [
        VNode.element(
          awayScreenTextBoxId,
          'div',
          const {
            'style': 'left:0;top:45%;width:100%;text-align:center;'
                'color:#9e9e9e;font-size:14px',
          },
          [VNode.text(awayScreenTextId, 'App in the background')],
        ),
      ],
    );
