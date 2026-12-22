import '../persistence/state_store.dart';

/// Bounds what replay uploads per session, as the browser SDK does: 50 MiB
/// and 10,000 events (a video clip is one event; a wireframe clip counts
/// each of its rrweb events). A streaming capture that runs for hours stops
/// uploading replay once a session has used its budget; the counts are
/// reported on the session's lifecycle events and in
/// `traceway.collection.health`. The pictures a wireframe inlines have a
/// budget of their own inside it, [maxImageBytes] of encoded image data per
/// session, as on Android and iOS: it counts the pictures that leave the
/// device ([chargeImages]), each once, when a segment that carries it is
/// taken for upload. A picture that is made and never uploaded costs
/// nothing.
class CollectionBudget {
  CollectionBudget({
    this.maxBytes = 50 * 1024 * 1024,
    this.maxEvents = 10000,
    this.maxImageBytes = defaultMaxImageBytes,
    StateStore? store,
  }) : _store = store;

  static const int defaultMaxImageBytes = 4 * 1024 * 1024;

  final int maxBytes;
  final int maxEvents;
  final int maxImageBytes;
  StateStore? _store;
  // The last segment of the previous session can finish after the next
  // one starts. Only the current session owns the persisted counters.
  _Usage? _current;
  _Usage? _previous;
  final _unscoped = _Usage(null);
  bool _managed = false;

  set store(StateStore store) {
    _store = store;
    _current = _previous = null;
    _managed = false;
  }

  /// The state file holds both the counts and the next segment index.
  Future<void>? flush() {
    final store = _store;
    return store != null && store.persistent ? store.flush() : null;
  }

  /// The session manager selects the active session before any capture.
  void use(String sessionId) {
    _managed = true;
    _select(sessionId);
  }

  _Usage _select(String id) {
    if (_current?.id == id) return _current!;
    final next = _previous?.id == id ? _previous! : _read(id);
    _previous = _current;
    return _current = next;
  }

  _Usage? _find(String? id) {
    if (id == null) return _unscoped;
    if (_current?.id == id) return _current;
    if (_previous?.id == id) return _previous;
    return null;
  }

  // Without a session manager the first segment selects the session.
  // With one, refuse clips so old their totals are no longer available.
  _Usage? _forUpload(String? id) =>
      _find(id) ?? (_managed || id == null ? null : _select(id));

  _Usage _counts(String? id) => _find(id) ?? _read(id!);

  bool admit(String? sessionId, int bytes, [int events = 1]) {
    final usage = _forUpload(sessionId);
    if (usage == null) return false;
    // A corrupt saved total can be close to the largest native integer.
    // Check the remaining room before adding to it.
    if (bytes > maxBytes - usage.bytes || events > maxEvents - usage.events) {
      final dropped = usage.dropped + events;
      if (dropped >= usage.dropped) usage.dropped = dropped;
      _save(usage);
      return false;
    }
    usage.bytes += bytes;
    usage.events += events;
    _save(usage);
    return true;
  }

  /// Whether [sessionId] may still record a picture.
  bool hasImageRoom(String? sessionId) => imageRoom(sessionId) > 0;

  /// How many bytes of pictures not counted yet [sessionId] may still
  /// upload.
  int imageRoom(String? sessionId) {
    final room = maxImageBytes - _counts(sessionId).imageBytes;
    return room > 0 ? room : 0;
  }

  /// The ids of the pictures counted against [sessionId] already: a later
  /// segment carries them again without counting them again.
  Set<int> chargedImages(String? sessionId) =>
      _find(sessionId)?.chargedImages ?? const {};

  /// Counts the pictures a segment of [sessionId] carries ([pictures]: id
  /// to encoded bytes) against its image budget, each once per session.
  /// Called when the segment is taken for upload, where its bytes are
  /// counted ([admit]); a segment that is dropped or refused counts none.
  void chargeImages(String? sessionId, Map<int, int> pictures) {
    if (pictures.isEmpty) return;
    final usage = _forUpload(sessionId);
    if (usage == null) return;
    var counted = false;
    pictures.forEach((id, bytes) {
      if (bytes <= 0 || !usage.chargedImages.add(id)) return;
      usage.imageBytes += bytes;
      counted = true;
    });
    if (counted) _save(usage);
  }

  _Usage _read(String id) {
    final usage = _Usage(id);
    final saved = _store?.get('budget');
    if (saved is Map && saved['sessionId'] == id) {
      int read(String key) {
        final value = saved[key];
        return value is int && value >= 0 ? value : 0;
      }

      usage.bytes = read('bytes');
      usage.events = read('events');
      usage.dropped = read('dropped');
      usage.imageBytes = read('imageBytes');
    }
    return usage;
  }

  void _save(_Usage usage) {
    if (!identical(usage, _current)) return;
    _store?.set('budget', {
      'sessionId': usage.id,
      'bytes': usage.bytes,
      'events': usage.events,
      'dropped': usage.dropped,
      'imageBytes': usage.imageBytes,
    });
  }

  /// Whether [sessionId] has uploaded any replay.
  bool hasUploaded(String sessionId) => _counts(sessionId).events > 0;

  Map<String, int> snapshot(String? sessionId) {
    final usage = _counts(sessionId);
    return {
      'traceway.collection.bytes': usage.bytes,
      'traceway.collection.events': usage.events,
      'traceway.collection.dropped': usage.dropped,
      'traceway.collection.max_bytes': maxBytes,
      'traceway.collection.max_events': maxEvents,
      'traceway.replay.image_bytes': usage.imageBytes,
    };
  }
}

class _Usage {
  _Usage(this.id);
  final String? id;
  int bytes = 0;
  int events = 0;
  int dropped = 0;
  int imageBytes = 0;
  final Set<int> chargedImages = {};
}
