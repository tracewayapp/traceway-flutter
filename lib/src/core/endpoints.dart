import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../connection_string.dart' show normalizeBaseUrl;
import '../traceway_telemetry.dart';

String destinationDigest(List<String> parts) =>
    sha256.convert(utf8.encode(jsonEncode(parts))).toString();

/// Where one OTLP signal is sent, and with which headers.
class OtlpDestination {
  const OtlpDestination(this.url, this.headers, {this.external = false});

  final String url;
  final Map<String, String> headers;

  /// Not Traceway: a receiver from [TracewayTelemetry].
  final bool external;

  /// Identifies the destination, for state kept per destination (queued
  /// batches, pending metrics), so a changed receiver is never sent what
  /// was meant for the previous one.
  String get key {
    final normalized = {
      for (final e in headers.entries) e.key.toLowerCase(): e.value
    };
    return destinationDigest([
      external ? 'collector' : 'traceway',
      url,
      for (final name in normalized.keys.toList()..sort()) ...[
        name,
        normalized[name]!
      ],
    ]);
  }
}

class TracewayEndpoints {
  const TracewayEndpoints({
    required this.base,
    required this.logs,
    required this.traces,
    required this.metrics,
    required this.opamp,
    required this.recordings,
  });

  /// Where the Traceway server is reachable, without a trailing slash. Empty
  /// when the SDK runs standalone.
  final String base;
  final String logs;
  final String traces;
  final String metrics;
  final String opamp;
  final String recordings;

  /// True for the SDK's own requests, which must not be recorded as network
  /// telemetry.
  bool isOwn(String url) =>
      base.isNotEmpty &&
      (_matchesEndpoint(url, '$base/api/otel/') ||
          _matchesEndpoint(url, recordings));
}

/// Whether [url] is [endpoint] itself, a path under it, or carries a query or
/// fragment on it — not a sibling path that merely shares its prefix (like
/// `/api/recordings-list` for `/api/recordings`).
bool _matchesEndpoint(String url, String endpoint) {
  if (!url.startsWith(endpoint)) return false;
  if (url.length == endpoint.length || endpoint.endsWith('/')) return true;
  final next = url.codeUnitAt(endpoint.length);
  return next == 0x2f /* / */ || next == 0x3f /* ? */ || next == 0x23 /* # */;
}

/// Derives every endpoint the SDK talks to from `baseUrl`, the Traceway
/// server, normalized as [normalizeBaseUrl] does (an `/api` or `/api/report`
/// suffix, which 1.x and 2.0 connection strings carried, is dropped, and a
/// URL without a scheme gets one). Throws an [ArgumentError] for a URL that
/// is not HTTP(S) or has no host; the start API checks it first.
TracewayEndpoints resolveEndpoints(String baseUrl) {
  final base = normalizeBaseUrl(baseUrl);
  if (base == null) {
    throw ArgumentError('baseUrl must be an HTTP(S) URL such as '
        'https://cloud.tracewayapp.com, got $baseUrl');
  }
  return TracewayEndpoints(
    base: base,
    logs: '$base/api/otel/v1/logs',
    traces: '$base/api/otel/v1/traces',
    metrics: '$base/api/otel/v1/metrics',
    opamp: '$base/api/otel/v1/opamp',
    recordings: '$base/api/recordings',
  );
}

/// The destination of every OTLP signal: Traceway's, or the receiver the
/// app configured in [TracewayTelemetry].
class TelemetryRoutes {
  TelemetryRoutes._(this.logs, this.traces, this.metrics, this.traceway);

  final OtlpDestination logs;
  final OtlpDestination traces;
  final OtlpDestination metrics;

  /// Traceway's own log endpoint, for exceptions, messages and the SDK's
  /// control records when ordinary logs go elsewhere. Null when the SDK runs
  /// standalone.
  final OtlpDestination? traceway;

  /// Whether logs go somewhere other than Traceway while Traceway still
  /// receives issues and session records.
  bool get splitsLogs => logs.external && traceway != null;

  /// True for requests to any destination of the SDK.
  bool isOwn(String url) =>
      (logs.external && _matchesEndpoint(url, logs.url)) ||
      (traces.external && _matchesEndpoint(url, traces.url)) ||
      (metrics.external && _matchesEndpoint(url, metrics.url));

  /// [endpoints] and [token] are null when the SDK runs standalone; then
  /// [telemetry] must name a destination for every signal.
  static TelemetryRoutes resolve(
    TracewayEndpoints? endpoints,
    String? token,
    TracewayTelemetry? telemetry,
  ) {
    final auth = <String, String>{
      if (token != null) 'Authorization': 'Bearer $token',
    };
    OtlpDestination route(
      String kind,
      TracewayTelemetryEndpoint? endpoint,
      String? tracewayUrl,
    ) {
      final base = telemetry?.baseUrl;
      if (endpoint == null && base == null) {
        if (tracewayUrl == null) {
          throw ArgumentError(
              'TracewayTelemetry has no destination for $kind: standalone '
              'telemetry needs a base url or all three signal endpoints');
        }
        return OtlpDestination(tracewayUrl, auth);
      }
      final url = _checkedUrl(endpoint?.url ?? base!);
      return OtlpDestination(
        endpoint != null
            ? url
            : '${url.replaceFirst(RegExp(r'/+$'), '')}/v1/$kind',
        {...?telemetry?.headers, ...?endpoint?.headers},
        external: true,
      );
    }

    return TelemetryRoutes._(
      route('logs', telemetry?.logs, endpoints?.logs),
      route('traces', telemetry?.traces, endpoints?.traces),
      route('metrics', telemetry?.metrics, endpoints?.metrics),
      endpoints == null ? null : OtlpDestination(endpoints.logs, auth),
    );
  }

  static String _checkedUrl(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null ||
        !(uri.scheme == 'http' || uri.scheme == 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw ArgumentError('TracewayTelemetry url must be an HTTP(S) URL '
          'without credentials, query, or fragment: $raw');
    }
    return uri.toString();
  }
}
