import 'package:flutter_test/flutter_test.dart';
import 'package:traceway/src/stack_trace_formatter.dart';

const _releaseTrace = '''
*** *** *** *** *** *** *** *** *** *** *** *** *** *** *** ***
pid: 58347, tid: 8806539456, name io.flutter.platform
os: macos arch: arm64 comp: no sim: no
build_id: 'fe664295997135e7b67b648ba66ca9eb'
isolate_dso_base: 1130a0000, vm_dso_base: 1130a0000
    #00 abs 00000001131eca6b _kDartIsolateSnapshotInstructions+0x141e6b
    #01 abs 00000001131ec99b _kDartIsolateSnapshotInstructions+0x141d9b''';

const _dart314Trace = '''
*** *** *** *** *** *** *** *** *** *** *** *** *** *** *** ***
pid: 5483, tid: 8309268992, name io.flutter.1.ui
os: ios arch: arm64 comp: no sim: no
build_id: '0572fe4271f97c3eb5bd560daa8303c9'
isolate_dso_base: 10a020000, vm_dso_base: 0
isolate_instructions: 10a024000, vm_instructions: 0
    #00 abs 000000010a1e2787 virt 00000000001c2787 _kDartSnapshotText+0x1be787
    #01 abs 000000010a2358ab virt 00000000002158ab _kDartSnapshotText+0x2118ab''';

const _debugTrace =
    '#0      chargeCard (package:flutter_demo/main.dart:20:3)\n'
    '#1      main (package:flutter_demo/main.dart:42:3)';

void main() {
  group('isNonSymbolicTrace', () {
    test('true for release/AOT trace', () {
      expect(isNonSymbolicTrace(_releaseTrace), isTrue);
    });

    test('true for a Dart 3.14 release trace', () {
      expect(isNonSymbolicTrace(_dart314Trace), isTrue);
    });

    test('false for debug/JIT trace', () {
      expect(isNonSymbolicTrace(_debugTrace), isFalse);
    });
  });

  group('extractBuildId', () {
    test('reads the header build id', () {
      expect(extractBuildId(_releaseTrace), 'fe664295997135e7b67b648ba66ca9eb');
    });

    test('null when absent', () {
      expect(extractBuildId(_debugTrace), isNull);
    });
  });
}
