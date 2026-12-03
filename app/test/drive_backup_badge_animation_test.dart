import 'package:easysave/services/badge_style.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/widgets/backup_badge_painter.dart';
import 'package:easysave/widgets/drive_backup_badge.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUp(() {
    BadgeStyleController.set(BadgeStyle.b);
  });

  tearDown(() {
    BadgeStyleController.set(BadgeStyle.b);
  });

  testWidgets(
    'uploading and verifying spin continuously as indeterminate arcs across A/B/C and ignore progress',
    (tester) async {
      for (final style in BadgeStyle.values) {
        BadgeStyleController.set(style);
        for (final state in [
          DriveBackupState.uploading,
          DriveBackupState.verifying,
        ]) {
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: DriveBackupBadge(
                  key: ValueKey('${style.name}_${state.name}'),
                  state: state,
                  progress: 0.12,
                ),
              ),
            ),
          );

          final badgeState = tester.state<DriveBackupBadgeState>(
            find.byType(DriveBackupBadge),
          );
          expect(badgeState.isAnimatingForTesting, isTrue);

          final painter0 = tester
              .widget<CustomPaint>(
                find.descendant(
                  of: find.byType(DriveBackupBadge),
                  matching: find.byType(CustomPaint),
                ),
              )
              .painter! as BackupBadgePainter;
          expect(painter0.progress, isNull, reason: 'must ignore real progress');
          expect(painter0.style, style);

          await tester.pump(const Duration(milliseconds: 275));
          final painter1 = tester
              .widget<CustomPaint>(
                find.descendant(
                  of: find.byType(DriveBackupBadge),
                  matching: find.byType(CustomPaint),
                ),
              )
              .painter! as BackupBadgePainter;
          expect(painter1.rotation, greaterThan(painter0.rotation));
          expect(painter1.progress, isNull);
        }
      }
    },
  );

  testWidgets('queued and terminal states do not animate', (tester) async {
    for (final state in [
      DriveBackupState.queued,
      DriveBackupState.waitingNetwork,
      DriveBackupState.waitingWifi,
      DriveBackupState.done,
      DriveBackupState.failed,
      DriveBackupState.cloudMissing,
    ]) {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: DriveBackupBadge(state: state)),
        ),
      );
      await tester.pump();
      final badgeState = tester.state<DriveBackupBadgeState>(
        find.byType(DriveBackupBadge),
      );
      expect(
        badgeState.isAnimatingForTesting,
        isFalse,
        reason: '${state.name} must not animate',
      );
    }
  });

  testWidgets('reduce motion / disableAnimations shows static ring and stops ticker', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(disableAnimations: true),
          child: Scaffold(
            body: DriveBackupBadge(state: DriveBackupState.uploading),
          ),
        ),
      ),
    );
    await tester.pump();
    final badgeState = tester.state<DriveBackupBadgeState>(
      find.byType(DriveBackupBadge),
    );
    expect(badgeState.isAnimatingForTesting, isFalse);

    await tester.pump(const Duration(milliseconds: 400));
    final painter = tester
        .widget<CustomPaint>(
          find.descendant(
            of: find.byType(DriveBackupBadge),
            matching: find.byType(CustomPaint),
          ),
        )
        .painter! as BackupBadgePainter;
    expect(painter.rotation, 0.0);
  });

  testWidgets('uploading badge animates only while visible in viewport and stops off-screen', (
    tester,
  ) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            height: 300,
            child: ListView(
              controller: controller,
              cacheExtent: 500,
              children: const [
                SizedBox(
                  height: 120,
                  child: Align(
                    alignment: Alignment.center,
                    child: DriveBackupBadge(
                      key: ValueKey('top_badge'),
                      state: DriveBackupState.uploading,
                    ),
                  ),
                ),
                SizedBox(height: 500),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final badgeFinder = find.byKey(const ValueKey('top_badge'));
    expect(tester.state<DriveBackupBadgeState>(badgeFinder).isAnimatingForTesting, isTrue);

    // Scroll far enough that the top badge leaves the 300px viewport while
    // remaining mounted inside cacheExtent=500.
    controller.jumpTo(220);
    await tester.pump();
    await tester.pump();
    final offscreenFinder = find.byKey(
      const ValueKey('top_badge'),
      skipOffstage: false,
    );
    expect(
      tester.state<DriveBackupBadgeState>(offscreenFinder).isAnimatingForTesting,
      isFalse,
      reason: 'off-screen badge must stop animating immediately',
    );

    // Scroll back into viewport -> animation resumes.
    controller.jumpTo(0);
    await tester.pump();
    await tester.pump();
    expect(
      tester.state<DriveBackupBadgeState>(badgeFinder).isAnimatingForTesting,
      isTrue,
    );
  });
}
