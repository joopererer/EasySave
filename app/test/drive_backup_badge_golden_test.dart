import 'package:easysave/services/badge_style.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/widgets/backup_badge_painter.dart';
import 'package:easysave/widgets/drive_backup_badge.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// build 105 golden sheet: 3 designs (A / B / C) x 5 states x 3 backgrounds
/// (light photo, dark photo, dark theme). Each cell puts the 22dp badge where
/// the UI puts it: under the count label, right-aligned.
void main() {
  const states = <(String, DriveBackupState)>[
    ('已备份', DriveBackupState.done),
    ('上传中', DriveBackupState.uploading),
    ('排队中', DriveBackupState.queued),
    ('等待网络', DriveBackupState.waitingNetwork),
    ('失败', DriveBackupState.failed),
    ('云端缺失', DriveBackupState.cloudMissing),
    ('仅在云端', DriveBackupState.cloudOnly),
    ('下载回手机', DriveBackupState.restoring),
  ];

  final backgrounds = <(String, Color, Color, ThemeData)>[
    ('浅色图', const Color(0xFFF6F5F0), Colors.black87, ThemeData.light(useMaterial3: true)),
    ('深色图', const Color(0xFF1E222A), Colors.white, ThemeData.light(useMaterial3: true)),
    ('深色模式', const Color(0xFF2B2B2B), Colors.white, ThemeData.dark(useMaterial3: true)),
  ];

  Widget cell(Color photo, BadgeStyle style, DriveBackupState state) {
    return Container(
      width: 84,
      height: 84,
      decoration: BoxDecoration(
        color: photo,
        borderRadius: BorderRadius.circular(10),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [photo, Color.lerp(photo, Colors.grey, 0.18)!],
        ),
      ),
      padding: const EdgeInsets.fromLTRB(6, 6, 6, 4),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.end,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Text(
            '1/3',
            style: TextStyle(
              fontSize: 11,
              color: photo.computeLuminance() > 0.4 ? Colors.black87 : Colors.white,
            ),
          ),
          const SizedBox(height: 2),
          ValueListenableBuilder<BadgeStyle>(
            valueListenable: BadgeStyleController.notifier,
            builder: (_, _, _) => DriveBackupBadge(state: state),
          ),
        ],
      ),
    );
  }

  Widget sheet(BadgeStyle style) {
    return Theme(
      data: ThemeData.light(useMaterial3: true),
      child: Container(
        width: states.length * 84 + (states.length - 1) * 8 + 28,
        padding: const EdgeInsets.all(14),
        color: const Color(0xFFEDEDED),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final (bgLabel, photo, textColor, _) in backgrounds) ...[
              Text(
                '方案 ${style.name.toUpperCase()} · $bgLabel',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: textColor == Colors.white ? Colors.black87 : textColor,
                ),
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  for (final (label, st) in states) ...[
                    Column(
                      children: [
                        cell(photo, style, st),
                        const SizedBox(height: 4),
                        Text(label, style: const TextStyle(fontSize: 11, color: Colors.black87)),
                      ],
                    ),
                    if (label != states.last.$1) const SizedBox(width: 8),
                  ],
                ],
              ),
              const SizedBox(height: 12),
            ],
          ],
        ),
      ),
    );
  }

  testWidgets('DriveBackupBadge golden: 3 designs x 8 states x 3 backgrounds',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(780, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    for (final style in BadgeStyle.values) {
      BadgeStyleController.set(style);
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          home: MediaQuery(
            data: const MediaQueryData(disableAnimations: true),
            child: Scaffold(
              backgroundColor: const Color(0xFFEDEDED),
              body: SingleChildScrollView(child: sheet(style)),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await expectLater(
        find.byType(Scaffold),
        matchesGoldenFile('goldens/drive_backup_badges_${style.name}.png'),
      );
    }
  });

  testWidgets('switching the developer option repaints every badge at once',
      (tester) async {
    BadgeStyleController.set(BadgeStyle.b);
    addTearDown(() => BadgeStyleController.set(BadgeStyle.b));
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Row(
            children: [
              DriveBackupBadge(state: DriveBackupState.done),
              DriveBackupBadge(state: DriveBackupState.failed),
            ],
          ),
        ),
      ),
    );
    final badgePaint = find.descendant(
      of: find.byType(DriveBackupBadge).first,
      matching: find.byType(CustomPaint),
    );
    final bBefore = tester.widget<CustomPaint>(badgePaint);

    BadgeStyleController.set(BadgeStyle.c);
    await tester.pump();
    final cAfter = tester.widget<CustomPaint>(badgePaint);
    expect((bBefore.painter! as BackupBadgePainter).style, BadgeStyle.b);
    expect((cAfter.painter! as BackupBadgePainter).style, BadgeStyle.c);
    expect(find.byType(DriveBackupBadge), findsNWidgets(2));
  });
}
