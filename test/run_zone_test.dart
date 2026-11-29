// `Traceway.run` from a `main()` that set nothing up before it: no binding
// exists when this file starts, so `run` makes it, as in such an app. Keep
// this file free of `testWidgets` and of anything else that makes a binding.
import 'dart:async';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:traceway/src/otel/events.dart';
import 'package:traceway/traceway.dart';

import 'support.dart';

/// An app that waits for what `main()` started before `Traceway.run`.
class _App extends StatefulWidget {
  const _App(this.config, this.waiting, this.outcome, this.uncaught);
  final Future<String> config;

  /// Called once the app waits for [config].
  final void Function() waiting;
  final void Function(String outcome) outcome;

  /// Thrown a moment later where nothing catches it.
  final Object uncaught;

  @override
  State<_App> createState() => _AppState();
}

class _AppState extends State<_App> {
  @override
  void initState() {
    super.initState();
    widget.config.then((value) => widget.outcome('value: $value'),
        onError: (Object error) => widget.outcome('error: $error'));
    widget.waiting();
    Timer(const Duration(milliseconds: 60), () => throw widget.uncaught);
  }

  @override
  Widget build(BuildContext context) => const SizedBox();
}

void main() {
  test(
      'a future main() made before Traceway.run completes in the app when '
      'it fails, as it does without the SDK; an uncaught error of the app '
      'is still recorded once', () async {
    final h = await startHarness();
    final previous = PlatformDispatcher.instance.onError;
    final platformErrors = <Object>[];
    PlatformDispatcher.instance.onError = (error, stack) {
      platformErrors.add(error);
      return true;
    };
    addTearDown(() async {
      PlatformDispatcher.instance.onError = previous;
      await TracewayClient.resetForTest();
    });
    final outcome = Completer<String>();
    final uncaught = StateError('uncaught in the app');
    // As `main()` runs: in the root zone.
    Zone.root.run(() {
      // What `main()` starts before `run`: it fails once the app waits
      // for it.
      final config = Completer<String>();
      Traceway.run(
        token: 'test-token',
        baseUrl: 'https://traceway.test',
        child: _App(
            config.future,
            () => Timer(const Duration(milliseconds: 20),
                () => config.completeError(StateError('no config'))),
            outcome.complete,
            uncaught),
      );
    });
    final result = await outcome.future.timeout(const Duration(seconds: 5),
        onTimeout: () => 'never completed');
    expect(result, 'error: Bad state: no config');
    await Future<void>.delayed(const Duration(milliseconds: 150));
    await h.client.flush();
    expect(
        h.named(eventException).map((r) => attr(r, 'exception.message')),
        contains('Bad state: uncaught in the app'));
    expect(
        h
            .named(eventException)
            .where((r) =>
                attr(r, 'exception.message') == 'Bad state: uncaught in the app')
            .length,
        1);
    expect(platformErrors.where((e) => identical(e, uncaught)), hasLength(1));
    // What the app handled is not an uncaught error.
    expect(h.named(eventException).map((r) => attr(r, 'exception.message')),
        isNot(contains('Bad state: no config')));
  });
}
