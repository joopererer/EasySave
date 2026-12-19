import 'dart:async';

import 'package:easysave/services/history_db.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> pumpUntilUi(
  WidgetTester tester, {
  required String description,
  required bool Function() ready,
  Duration frameDuration = Duration.zero,
}) async {
  for (var iteration = 0; iteration < 500; iteration++) {
    if (ready()) return;
    // Yield to real database and platform work, then render the next frame.
    await tester.runAsync(() => Future<void>(() {}));
    await tester.pump(frameDuration);
  }
  if (!ready()) fail('UI condition unmet after 500 iterations: $description');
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
