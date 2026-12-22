/// A source that paces its captures and reports how: the effective rate,
/// the dropped ticks and the time per capture, as session attributes.
abstract interface class CaptureStatsSource {
  Map<String, Object> get captureAttributes;

  /// A new session starts counting from 0.
  void resetCaptureStats();
}

/// A source that records only what changes, and so can tell when nothing
/// did: a streamed segment of a screen that stayed as it was is not
/// uploaded.
abstract interface class ChangeSource {
  /// Whether anything was captured at or after [since] and before [until]:
  /// a screen that differs from the one before it, the app leaving, or a
  /// touch. The screen carried over from before [since] is not.
  bool hasChanges({required DateTime since, required DateTime until});

  /// The app left the foreground: nothing is on screen from now on. Told
  /// before the segment on the way out is cut. True when what records it is
  /// stamped at this very moment, by this call or just before it by the
  /// source's own observer of the app's state: the segment's window then
  /// ends after it.
  bool appLeft();
}

/// What the replay controller needs from a screen recorder: the video
/// recorder (`ScreenRecorder`) or the wireframe recorder
/// (`WireframeRecorder`). Lets tests stand in for both.
abstract class ReplaySource {
  bool get isRunning;
  void start();
  void stop();
  void clearBuffer();

  /// Whether any frame was captured at or after [since] and before [until].
  bool hasFrames({DateTime? since, DateTime? until});

  /// Makes one clip of what was on screen at or after [since] and before
  /// [until]. The frames are chosen when this is called.
  Future<SessionRecordingPayload?> captureRecording(
    String clipId, {
    DateTime? since,
    DateTime? until,
  });
}

/// A [ReplaySource] whose clips depend on the target session (such as its
/// per-session image budget), which may differ from the currently active
/// session during session-end or background-retry encoding. Kept out of the
/// public [ReplaySource] interface implemented by video add-ons.
abstract interface class SessionScopedReplaySource {
  Future<SessionRecordingPayload?> captureRecording(
    String clipId, {
    DateTime? since,
    DateTime? until,
    String? sessionId,
  });
}

/// One screen-recording clip, as a [ReplaySource] hands it to the
/// controller: a video clip or a wireframe recording.
class SessionRecordingPayload {
  /// Names the clip while it is encoded; not sent.
  final String clipId;

  /// A single `flutter_video` event carrying the base64 MP4, or the rrweb
  /// events of a wireframe recording.
  final List<Map<String, dynamic>> events;

  /// About how many bytes the events take as JSON, when the recorder
  /// measured it; otherwise the size of the string data is counted.
  final int? approxBytes;

  /// Wall-clock timestamp of the first frame in this recording.
  final DateTime? startedAt;

  /// Wall-clock time the recording ends: for a video, when its last frame
  /// stops showing (the start plus the video's duration).
  final DateTime? endedAt;

  /// The pictures a wireframe recording inlines, by id with their encoded
  /// bytes: counted against the session's image budget when the clip is
  /// taken for upload. A video has none.
  final Map<int, int> pictures;

  const SessionRecordingPayload({
    required this.clipId,
    this.events = const [],
    this.startedAt,
    this.endedAt,
    this.approxBytes,
    this.pictures = const {},
  });
}

/// Only the wireframe recorder can trim inline pictures. Keep this out of
/// the public [SessionRecordingPayload] interface implemented by video add-ons.
final class WireframeRecordingPayload extends SessionRecordingPayload {
  const WireframeRecordingPayload({
    required super.clipId,
    required super.events,
    required super.startedAt,
    required super.endedAt,
    required super.approxBytes,
    required super.pictures,
    required this.omitPicture,
  });

  /// Removes all occurrences of a picture and returns the bytes saved.
  final int Function(int id) omitPicture;
}
