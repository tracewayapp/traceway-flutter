import 'dart:convert';
import 'dart:io';

import 'package:flutter/scheduler.dart';
import 'package:http/http.dart' as http;

/// Environment metadata injected via --dart-define at build time.
const _device = String.fromEnvironment('BENCH_DEVICE', defaultValue: 'local');
const _apiLevel = String.fromEnvironment('BENCH_API', defaultValue: 'unknown');
const _branch = String.fromEnvironment('BENCH_BRANCH', defaultValue: 'local');
const _commit = String.fromEnvironment('BENCH_COMMIT', defaultValue: 'unknown');
const _runId = String.fromEnvironment('BENCH_RUN_ID', defaultValue: '0');

/// A single benchmark measurement.
class BenchmarkMetric {
  final String scenario;
  final String metric;
  final double value;
  final String unit;
  final DateTime timestamp;

  BenchmarkMetric({
    required this.scenario,
    required this.metric,
    required this.value,
    required this.unit,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  Map<String, dynamic> toJson() => {
    'scenario': scenario,
    'metric': metric,
    'value': value,
    'unit': unit,
    'device': _device,
    'api_level': _apiLevel,
    'branch': _branch,
    'commit': _commit,
    'run_id': _runId,
    'ts': timestamp.toUtc().toIso8601String(),
  };
}

/// Measure the compressed request once per upload attempt, including the
/// final flush. Forward the original request so aborts and streaming work.
class BenchmarkHttpClient extends http.BaseClient {
  BenchmarkHttpClient(this._inner, this._scenario, this._record);

  final http.Client _inner;
  final String _scenario;
  final void Function(BenchmarkMetric) _record;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final size = request.contentLength;
    if (size != null &&
        request.url.path.endsWith('/api/recordings') &&
        request.headers['content-encoding'] == 'gzip') {
      _record(
        BenchmarkMetric(
          scenario: _scenario,
          metric: 'payload_gzip_bytes',
          value: size.toDouble(),
          unit: 'bytes',
        ),
      );
    }
    return _inner.send(request);
  }

  @override
  void close() => _inner.close();
}

/// Collects RAM, frame timing, and wall-clock metrics during a benchmark run.
class BenchmarkCollector {
  final List<int> _frameBuildDurations = [];
  final List<int> _frameRasterDurations = [];
  final List<int> _frameTotalDurations = [];
  bool _collectingFrames = false;

  int _rssAtStart = 0;

  // ── Memory ──────────────────────────────────────────────────────────

  void snapshotMemoryStart() {
    _rssAtStart = ProcessInfo.currentRss;
  }

  List<BenchmarkMetric> snapshotMemory(String scenario) {
    final rssNow = ProcessInfo.currentRss;
    final maxRss = ProcessInfo.maxRss;
    return [
      BenchmarkMetric(
        scenario: scenario,
        metric: 'rss_bytes',
        value: rssNow.toDouble(),
        unit: 'bytes',
      ),
      BenchmarkMetric(
        scenario: scenario,
        metric: 'max_rss_bytes',
        value: maxRss.toDouble(),
        unit: 'bytes',
      ),
      BenchmarkMetric(
        scenario: scenario,
        metric: 'rss_delta_bytes',
        value: (rssNow - _rssAtStart).toDouble(),
        unit: 'bytes',
      ),
    ];
  }

  // ── Frame Timing ────────────────────────────────────────────────────

  void startFrameTiming() {
    _frameBuildDurations.clear();
    _frameRasterDurations.clear();
    _frameTotalDurations.clear();
    _collectingFrames = true;
    SchedulerBinding.instance.addTimingsCallback(_onTimings);
  }

  void _onTimings(List<FrameTiming> timings) {
    if (!_collectingFrames) return;
    for (final t in timings) {
      _frameBuildDurations.add(t.buildDuration.inMicroseconds);
      _frameRasterDurations.add(t.rasterDuration.inMicroseconds);
      _frameTotalDurations.add(t.totalSpan.inMicroseconds);
    }
  }

  void cancelFrameTiming() {
    if (!_collectingFrames) return;
    _collectingFrames = false;
    SchedulerBinding.instance.removeTimingsCallback(_onTimings);
  }

  List<BenchmarkMetric> stopFrameTiming(String scenario) {
    cancelFrameTiming();

    final metrics = <BenchmarkMetric>[];

    if (_frameBuildDurations.isEmpty) return metrics;

    _frameBuildDurations.sort();
    _frameRasterDurations.sort();
    _frameTotalDurations.sort();

    metrics.addAll([
      _percentileMetric(scenario, 'frame_build', _frameBuildDurations, 50),
      _percentileMetric(scenario, 'frame_build', _frameBuildDurations, 90),
      _percentileMetric(scenario, 'frame_build', _frameBuildDurations, 99),
      BenchmarkMetric(
        scenario: scenario,
        metric: 'frame_build_max_us',
        value: _frameBuildDurations.last.toDouble(),
        unit: 'microseconds',
      ),
      _percentileMetric(scenario, 'frame_raster', _frameRasterDurations, 50),
      _percentileMetric(scenario, 'frame_raster', _frameRasterDurations, 90),
      _percentileMetric(scenario, 'frame_raster', _frameRasterDurations, 99),
      _percentileMetric(scenario, 'frame_total', _frameTotalDurations, 50),
      _percentileMetric(scenario, 'frame_total', _frameTotalDurations, 99),
      BenchmarkMetric(
        scenario: scenario,
        metric: 'jank_frame_count',
        value: _frameTotalDurations.where((d) => d > 16667).length.toDouble(),
        unit: 'count',
      ),
      BenchmarkMetric(
        scenario: scenario,
        metric: 'total_frame_count',
        value: _frameTotalDurations.length.toDouble(),
        unit: 'count',
      ),
    ]);

    return metrics;
  }

  BenchmarkMetric _percentileMetric(
    String scenario,
    String prefix,
    List<int> sorted,
    int p,
  ) {
    final idx = ((p / 100.0) * (sorted.length - 1)).round();
    return BenchmarkMetric(
      scenario: scenario,
      metric: '${prefix}_p${p}_us',
      value: sorted[idx].toDouble(),
      unit: 'microseconds',
    );
  }

  // ── Wall Clock ──────────────────────────────────────────────────────

  BenchmarkMetric wallClock(String scenario, Stopwatch sw) {
    return BenchmarkMetric(
      scenario: scenario,
      metric: 'wall_clock_ms',
      value: sw.elapsedMilliseconds.toDouble(),
      unit: 'milliseconds',
    );
  }

  // ── Exception Capture Timing ────────────────────────────────────────

  BenchmarkMetric exceptionCaptureAvg(
    String scenario,
    List<int> captureTimesUs,
  ) {
    if (captureTimesUs.isEmpty) {
      return BenchmarkMetric(
        scenario: scenario,
        metric: 'exception_capture_avg_us',
        value: 0,
        unit: 'microseconds',
      );
    }
    final avg = captureTimesUs.reduce((a, b) => a + b) / captureTimesUs.length;
    return BenchmarkMetric(
      scenario: scenario,
      metric: 'exception_capture_avg_us',
      value: avg,
      unit: 'microseconds',
    );
  }

  // ── Output ──────────────────────────────────────────────────────────

  // A device can retain a previous install's Download file. Give this
  // invocation its own backup and identify the same samples in logcat.
  static final _suite = DateTime.now().microsecondsSinceEpoch;
  static int _sample = 0;

  static Future<void> emitResults(List<BenchmarkMetric> metrics) async {
    final lines = StringBuffer();
    for (final m in metrics) {
      final row = m.toJson()
        ..['suite_start_us'] = _suite
        ..['sample_index'] = _sample++;
      final line = 'BENCHMARK_RESULT:${jsonEncode(row)}';
      print(line);
      lines.writeln(line);
    }

    // Firebase Test Lab pulls /sdcard/Download. Logcat remains available
    // when the app cannot write to shared storage.
    if (!Platform.isAndroid) return;
    try {
      final file = File('/sdcard/Download/traceway_benchmark_$_suite.jsonl');
      await file.writeAsString(lines.toString(), mode: FileMode.append);
    } on FileSystemException {
      print('Could not write benchmark backup. Use the logcat results.');
    }
  }
}
