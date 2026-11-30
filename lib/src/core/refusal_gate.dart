import '../guarded.dart';

/// The first pause after a refusal, and the longest: each refusal in a row
/// doubles the pause, up to half an hour.
const int refusedPauseMs = 60000;
const int refusedPauseMaxMs = 30 * 60000;

/// Whether [status] refuses the token or the address, and with it every
/// upload to that endpoint, not one batch: a wrong or revoked token, a
/// wrong server URL.
bool isRefusal(int status) => status == 401 || status == 403 || status == 404;

/// What the senders of one endpoint know of its refusals. After a 401, 403
/// or 404 nothing is sent to the endpoint for a minute: an app with a bad
/// token asked the server again with every batch, for as long as it ran.
/// The upload after the pause shows whether the server takes them again;
/// each further refusal doubles the pause, up to 30 minutes, and a 2xx ends
/// the doubling. What a sender does with a batch while [paused] is its own
/// business: it drops it the way it drops a refused one.
class RefusalGate {
  RefusalGate(this.url, {int Function()? now})
      : _now = now ?? (() => DateTime.now().millisecondsSinceEpoch);

  /// The endpoint, for the debug line.
  final String url;
  final int Function() _now;

  /// Refusals in a row; a 2xx sets it back to none.
  int _refusals = 0;

  /// Until when nothing is sent after a refusal, in ms since the epoch.
  int _pausedUntil = 0;

  /// Whether nothing may be sent now.
  bool get paused {
    final left = _pausedUntil - _now();
    // A pause longer than the longest there is means the device's clock
    // was set back: it is over.
    return left > 0 && left <= refusedPauseMaxMs;
  }

  /// Notes the server's answer to an upload; 0 is no answer. Every status
  /// that is neither a refusal nor a 2xx (a 429, a 5xx, a 400) leaves the
  /// gate as it is.
  void answered(int status) {
    if (status >= 200 && status < 300) {
      accepted();
    } else if (isRefusal(status)) {
      refused(status);
    }
  }

  /// The server took an upload: the next refusal pauses for a minute again.
  void accepted() => _refusals = 0;

  /// The server answered an upload with [status], a refusal: the pause
  /// starts. A refusal that arrives during a pause answers a request made
  /// before it began, and is the same refusal: it does not lengthen it.
  void refused(int status) {
    if (paused) return;
    // 32 minutes is past the longest pause: no need to shift further.
    final pause = refusedPauseMs << (_refusals < 5 ? _refusals : 5);
    _refusals++;
    _pausedUntil =
        _now() + (pause > refusedPauseMaxMs ? refusedPauseMaxMs : pause);
    debugOnce(
        'refused $url $status',
        () => 'Traceway: $url answered $status: the token or the address is '
            'refused. Uploads to it pause, for a minute at first and up to '
            '30 minutes while it keeps refusing');
  }
}

/// One [RefusalGate] per endpoint URL, so that senders of the same endpoint
/// (a live export and the disk queue behind it) share its pause, and a
/// refusal of one endpoint does not pause another.
class RefusalGates {
  RefusalGates({int Function()? now}) : _now = now;

  final int Function()? _now;
  final Map<String, RefusalGate> _gates = {};

  RefusalGate of(String url) =>
      _gates[url] ??= RefusalGate(url, now: _now);
}
