import 'dart:async';

import 'package:easysave/services/history_db.dart';
import 'package:flutter_test/flutter_test.dart';

export '../test_helpers.dart' show waitFor;

/// Renders frames until [ready] holds. [timeout] is real time, because the
/// database and the platform channels do not follow the simulated clock. Give
/// a [frameDuration] when the page needs a timer to fire, such as the window
/// that joins refreshes. Tests without a [WidgetTester] use [waitFor].
///
/// The default covers a busy machine. A longer [timeout] needs a reason at the
/// call and never exceeds two minutes.
Future<void> pumpUntilUi(
  WidgetTester tester, {
  required String description,
  required bool Function() ready,
  Duration frameDuration = Duration.zero,
  Duration timeout = const Duration(seconds: 10),
}) async {
  assert(timeout <= const Duration(minutes: 2));
  const longestPause = Duration(milliseconds: 20);
  final waited = Stopwatch()..start();
  for (var round = 0; !ready(); round++) {
    if (waited.elapsed >= timeout) {
      fail(
        'pumpUntilUi timed out after ${timeout.inSeconds}s '
        '($round rounds) waiting for: $description',
      );
    }
    // Yield to real database and platform work, then render the next frame.
    // The simulated clock must not run ahead of that work, or the page's own
    // deadlines pass first.
    final pause = frameDuration > Duration.zero
        ? (frameDuration < longestPause ? frameDuration : longestPause)
        : Duration(milliseconds: round < 20 ? 0 : 5);
    await tester.runAsync(() => Future<void>.delayed(pause));
    await tester.pump(frameDuration);
  }
}

// A catalog transaction queues behind any catalog read started by the page.
Future<void> waitForHistoryCatalogTransactions(WidgetTester tester) async {
  var completed = false;
  Object? failure;
  StackTrace? failureStack;
  Future<void> readBarrier() async {
    try {
      final database = await HistoryDb.instance();
      await database.readTagCatalog();
    } catch (error, stack) {
      failure = error;
      failureStack = stack;
    } finally {
      completed = true;
    }
  }

  await tester.runAsync(() async {
    unawaited(readBarrier());
  });
  await pumpUntilUi(
    tester,
    description: 'history catalog transaction queue drains',
    ready: () => completed,
  );
  if (failure case final error?) {
    Error.throwWithStackTrace(error, failureStack!);
  }
}
