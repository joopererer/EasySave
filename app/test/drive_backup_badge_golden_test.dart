import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/widgets/drive_backup_badge.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Widget buildSpecimen({
    required String title,
    required Color cardBg,
    required Color textColor,
    required ThemeData theme,
  }) {
    final states = [
      ('已备份', DriveBackupState.done),
      ('排队中', DriveBackupState.queued),
      ('上传中', DriveBackupState.uploading),
      ('等待网络', DriveBackupState.waitingNetwork),
      ('备份失败', DriveBackupState.failed),
    ];
    return Theme(
      data: theme,
      child: Container(
        width: 540,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: theme.scaffoldBackgroundColor,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.grey.withValues(alpha: 0.3)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: textColor,
              ),
            ),
            const SizedBox(height: 10),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                for (final (label, st) in states)
                  Column(
                    children: [
                      Container(
                        width: 92,
                        height: 92,
                        decoration: BoxDecoration(
                          color: cardBg,
                          borderRadius: BorderRadius.circular(10),
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: [
                              cardBg,
                              Color.lerp(cardBg, Colors.grey, 0.18)!,
                            ],
                          ),
                        ),
                        child: Stack(
                          children: [
                            Positioned(
                              top: 6,
                              right: 6,
                              child: DriveBackupBadge(state: st, compact: true),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        label,
                        style: TextStyle(fontSize: 11, color: textColor),
                      ),
                    ],
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  testWidgets('DriveBackupBadge 4-state visual comparison across light, dark, and dark-theme',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(600, 560));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        home: Scaffold(
          backgroundColor: const Color(0xFFEDEDED),
          body: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                buildSpecimen(
                  title: 'Light Photo Background (Light Theme)',
                  cardBg: const Color(0xFFF6F5F0),
                  textColor: Colors.black87,
                  theme: ThemeData.light(useMaterial3: true),
                ),
                buildSpecimen(
                  title: 'Dark Photo Background (Light Theme)',
                  cardBg: const Color(0xFF1E222A),
                  textColor: Colors.black87,
                  theme: ThemeData.light(useMaterial3: true),
                ),
                buildSpecimen(
                  title: 'Dark Theme Surface',
                  cardBg: const Color(0xFF2B2B2B),
                  textColor: Colors.white,
                  theme: ThemeData.dark(useMaterial3: true),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    await expectLater(
      find.byType(Scaffold),
      matchesGoldenFile('goldens/drive_backup_badges_comparison.png'),
    );
  });
}

