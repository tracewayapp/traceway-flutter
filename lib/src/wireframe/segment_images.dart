/// The serialized ASCII data URLs in one independently playable rrweb segment.
/// A repeated stylesheet costs its full length every time it is emitted.
const int _maxRasterUrlChars = 128 * 1024;

// The recorder generates one rule per raster picture or rasterized icon.
// Other CSS and text shown by the app are not encoded pictures.
int _rasterChars(String rule) {
  const prefix = 'url(data:image/';
  var total = 0;
  var from = 0;
  while (true) {
    final url = rule.indexOf(prefix, from);
    if (url < 0) return total;
    final close = rule.indexOf(')', url + prefix.length);
    if (close < 0) return total;
    total += close - (url + 4); // Exclude the CSS “url(” and “)”.
    from = close + 1;
  }
}

/// Walk the rrweb nodes and attribute mutations actually emitted. A UI frame
/// that reuses a style without serializing it costs nothing.
Iterable<Map<String, Object?>> _serializedNodes(
  List<Map<String, Object?>> events,
) sync* {
  for (final event in events) {
    final data = event['data'];
    if (data is! Map) continue;
    if (event['type'] == 2) {
      final stack = [data['node'] as Map<String, Object?>];
      while (stack.isNotEmpty) {
        final node = stack.removeLast();
        yield node;
        final children = node['childNodes'];
        if (children is List && children.isNotEmpty) {
          stack.addAll(children.reversed.cast<Map<String, Object?>>());
        }
      }
    } else if (event['type'] == 3 && data['source'] == 0) {
      for (final addition in data['adds'] as List) {
        yield addition['node'] as Map<String, Object?>;
      }
      yield* (data['attributes'] as List).cast<Map<String, Object?>>();
    }
  }
}

final _remoteBackground = RegExp(r'background-image:url\("[^"]*"\);');

/// One picture a frame's screen holds: the id that names it to the
/// session's image budget, and what it weighs encoded.
typedef SegmentPicture = ({int id, int bytes});

/// Leaves out of [events] the pictures the session's image budget has no
/// room for, and says which ones the segment carries (picture id to encoded
/// bytes) and how many it left out. [pictures] are the pictures of the
/// frames serialized, by the id of their style node. One counted already
/// ([charged]) is carried for nothing; another only while [room] bytes are
/// not passed by it and the ones this segment added before it. Without a
/// budget ([room] null) every picture is carried. A picture left out keeps
/// its node and its layout, as one over the segment's own limit does.
({
  Map<int, int> carried,
  int omitted,
  Map<int, List<Map<String, Object?>>> styles,
}) budgetWireframeSegmentPictures(
  List<Map<String, Object?>> events,
  Map<int, SegmentPicture> pictures, {
  required int? room,
  required Set<int> charged,
}) {
  final carried = <int, int>{};
  final omitted = <int>{};
  final styles = <int, List<Map<String, Object?>>>{};
  if (pictures.isEmpty) return (carried: carried, omitted: 0, styles: styles);
  var added = 0;
  for (final node in _serializedNodes(events)) {
    final picture = pictures[node['id']];
    final attrs = node['attributes'];
    if (picture == null || attrs is! Map<String, Object?>) continue;
    final css = attrs['_cssText'];
    if (css is! String || css.isEmpty) continue;
    // Decided once: a clip with several full snapshots serializes the
    // same style again.
    if (!carried.containsKey(picture.id) && !omitted.contains(picture.id)) {
      if (room == null || charged.contains(picture.id)) {
        carried[picture.id] = picture.bytes;
      } else if (added + picture.bytes <= room) {
        added += picture.bytes;
        carried[picture.id] = picture.bytes;
      } else {
        omitted.add(picture.id);
      }
    }
    if (omitted.contains(picture.id)) {
      node['attributes'] = {...attrs, '_cssText': ''};
    } else {
      // Another clip may use the remaining room while this one is being
      // built. Keep just the emitted nodes so a recheck needn't walk it.
      (styles[picture.id] ??= []).add(node);
    }
  }
  return (carried: carried, omitted: omitted.length, styles: styles);
}

/// Keep the recorded layout and event sequence when the pictures in this
/// segment would exceed the allowance. Attribute maps can be shared with the
/// frame ring and other exports, so replace them only in this serialization.
/// True when the pictures were taken out.
bool limitWireframeSegmentImages(List<Map<String, Object?>> events) {
  var chars = 0;
  for (final node in _serializedNodes(events)) {
    final attrs = node['attributes'];
    if (attrs is! Map || attrs['_cssText'] is! String) continue;
    chars += _rasterChars(attrs['_cssText'] as String);
    if (chars > _maxRasterUrlChars) break;
  }
  if (chars <= _maxRasterUrlChars) return false;

  final remoteImageIds = <int>{};
  for (final node in _serializedNodes(events)) {
    final attrs = node['attributes'];
    if (attrs is! Map<String, Object?>) continue;
    final changes = <String, Object?>{};
    final css = attrs['_cssText'];
    if (css is String && _rasterChars(css) > 0) {
      // The image and icon classes have layout-only placeholders in the
      // shared stylesheet. Keep the style node ID for subsequent mutations.
      changes['_cssText'] = '';
    }
    final id = node['id'] as int;
    final tag = node['tagName'];
    if (tag == 'img') {
      node['tagName'] = 'div';
      remoteImageIds.add(id);
    } else if (tag != null) {
      remoteImageIds.remove(id);
    }
    final remoteImage = remoteImageIds.contains(id);
    if (remoteImage && (tag == 'img' || attrs.containsKey('class'))) {
      changes['class'] = '${attrs['class'] ?? ''} im'.trim();
    }
    final style = attrs['style'];
    if (style is String && style.contains('background-image:url("')) {
      changes['style'] = style.replaceAll(
        _remoteBackground,
        'background-color:rgba(158,158,158,.22);',
      );
    }
    if (changes.isNotEmpty || remoteImage && attrs.containsKey('src')) {
      final updated = {...attrs, ...changes};
      if (remoteImage) updated.remove('src');
      node['attributes'] = updated;
    }
  }
  return true;
}
