// build 114: count badge geometry & non-overlap widget tests:
// 1. CountBadge "6" and "10" share identical height (18dp), font size (11dp),
//    and tabular figures in both list-row and waterfall-card modes.
// 2. In ListPostRow (76x76 thumbnail), the top-right count badge ("6" / "10")
//    does not overlap the top-left "视频" WhiteBadge or bottom-right DriveBackupBadge.
// 3. In WaterfallPostCard, the top-right CountBadge ("6" / "10") does not
//    overlap the duration badge or the DriveBackupBadge below it.

import 'dart:convert';

import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/widgets/drive_backup_badge.dart';
import 'package:easysave/widgets/history_cards.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

HistoryRecord _videoMultiPost(int count, {String idSuffix = ''}) {
  final now = DateTime(2026, 12, 2, 12, 0);
  return HistoryRecord(
    platform: 'xhs',
    postId: 'post_${count}_$idSuffix',
    postUrl: 'https://www.xiaohongshu.com/explore/post_${count}_$idSuffix',
    title: 'Multi item video post $count',
    authorName: 'tester',
    fileCount: count,
    createdAt: now,
    itemsJson: jsonEncode([
      {
        'type': 'video',
        'duration': 14.0,
        'width': 1080,
        'height': 1440,
        'url': 'https://example.com/1.mp4',
      },
      for (var i = 2; i <= count; i++)
        {
          'type': 'image',
          'width': 1080,
          'height': 1440,
          'url': 'https://example.com/$i.jpg',
        },
    ]),
    files: [
      HistoryFile(
        filename: 'post_${count}_1.mp4',
        savedAt: now.millisecondsSinceEpoch,
        itemIndex: 1,
        isImage: false,
        status: FileStatus.found,
      ),
      for (var i = 2; i <= count; i++)
        HistoryFile(
          filename: 'post_${count}_$i.jpg',
          savedAt: now.millisecondsSinceEpoch,
          itemIndex: i,
          isImage: true,
          status: FileStatus.found,
        ),
    ],
  );
}

void main() {
  testWidgets(
    'CountBadge "6" and "10" have identical height, fontSize, and tabularFigures',
    (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                Row(
                  children: [
                    CountBadge(key: ValueKey('list-6'), count: 6, icon: false),
                    CountBadge(key: ValueKey('list-10'), count: 10, icon: false),
                  ],
                ),
                Row(
                  children: [
                    CountBadge(key: ValueKey('wf-6'), count: 6, icon: true),
                    CountBadge(key: ValueKey('wf-10'), count: 10, icon: true),
                  ],
                ),
              ],
            ),
          ),
        ),
      );

      for (final pair in [
        ('list-6', 'list-10', '6', '10'),
        ('wf-6', 'wf-10', '6', '10'),
      ]) {
        final box6 = tester.getRect(find.byKey(ValueKey(pair.$1)));
        final box10 = tester.getRect(find.byKey(ValueKey(pair.$2)));
        expect(box6.height, CountBadge.kHeight);
        expect(box10.height, CountBadge.kHeight);
        expect(box6.height, box10.height);
        expect(box6.width, greaterThanOrEqualTo(CountBadge.kHeight));
        expect(box10.width, greaterThanOrEqualTo(box6.width));
      }

      final texts6 = tester.widgetList<Text>(find.text('6')).toList();
      final texts10 = tester.widgetList<Text>(find.text('10')).toList();
      expect(texts6.length, 2);
      expect(texts10.length, 2);
      for (final t in [...texts6, ...texts10]) {
        expect(t.style?.fontSize, CountBadge.kFontSize);
        expect(
          t.style?.fontFeatures,
          contains(const FontFeature.tabularFigures()),
        );
      }
    },
  );

  testWidgets(
    'ListPostRow places "6" and "10" CountBadge at top-right with consistent size and zero overlap against "视频" and DriveBackupBadge',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                SizedBox(
                  width: 360,
                  child: ListPostRow(
                    key: const ValueKey('row-6'),
                    record: _videoMultiPost(6, idSuffix: 'list'),
                    onTap: () {},
                    onReparse: () {},
                    onOpenOriginal: () {},
                    driveBackupState: DriveBackupState.done,
                  ),
                ),
                SizedBox(
                  width: 360,
                  child: ListPostRow(
                    key: const ValueKey('row-10'),
                    record: _videoMultiPost(10, idSuffix: 'list'),
                    onTap: () {},
                    onReparse: () {},
                    onOpenOriginal: () {},
                    driveBackupState: DriveBackupState.uploading,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      final row6 = find.byKey(const ValueKey('row-6'));
      final row10 = find.byKey(const ValueKey('row-10'));

      final badge6Finder = find.descendant(
        of: row6,
        matching: find.byType(CountBadge),
      );
      final badge10Finder = find.descendant(
        of: row10,
        matching: find.byType(CountBadge),
      );

      final rect6 = tester.getRect(badge6Finder);
      final rect10 = tester.getRect(badge10Finder);
      expect(rect6.height, CountBadge.kHeight);
      expect(rect10.height, CountBadge.kHeight);
      expect(rect6.height, rect10.height);

      final text6 = tester.widget<Text>(
        find.descendant(of: badge6Finder, matching: find.text('6')),
      );
      final text10 = tester.widget<Text>(
        find.descendant(of: badge10Finder, matching: find.text('10')),
      );
      expect(text6.style?.fontSize, CountBadge.kFontSize);
      expect(text10.style?.fontSize, CountBadge.kFontSize);

      for (final (row, countRect) in [(row6, rect6), (row10, rect10)]) {
        final videoRect = tester.getRect(
          find.descendant(of: row, matching: find.byType(WhiteBadge)),
        );
        final cloudRect = tester.getRect(
          find.descendant(of: row, matching: find.byType(DriveBackupBadge)),
        );
        // CountBadge sits in the top-right: right of "视频" and above cloud badge.
        expect(countRect.left, greaterThanOrEqualTo(videoRect.right));
        expect(countRect.bottom, lessThanOrEqualTo(cloudRect.top));
        expect(countRect.overlaps(videoRect), isFalse);
        expect(countRect.overlaps(cloudRect), isFalse);
        expect(videoRect.overlaps(cloudRect), isFalse);
      }
    },
  );

  testWidgets(
    'WaterfallPostCard renders "6" and "10" CountBadge with identical height/fontSize and no overlap with duration or DriveBackupBadge',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 170,
                  child: WaterfallPostCard(
                    key: const ValueKey('wf-card-6'),
                    record: _videoMultiPost(6, idSuffix: 'wf'),
                    onTap: () {},
                    driveBackupState: DriveBackupState.done,
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  width: 170,
                  child: WaterfallPostCard(
                    key: const ValueKey('wf-card-10'),
                    record: _videoMultiPost(10, idSuffix: 'wf'),
                    onTap: () {},
                    driveBackupState: DriveBackupState.done,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      final card6 = find.byKey(const ValueKey('wf-card-6'));
      final card10 = find.byKey(const ValueKey('wf-card-10'));

      final badge6 = find.descendant(
        of: card6,
        matching: find.byType(CountBadge),
      );
      final badge10 = find.descendant(
        of: card10,
        matching: find.byType(CountBadge),
      );

      final rect6 = tester.getRect(badge6);
      final rect10 = tester.getRect(badge10);
      expect(rect6.height, CountBadge.kHeight);
      expect(rect10.height, CountBadge.kHeight);
      expect(rect6.height, rect10.height);

      final text6 = tester.widget<Text>(
        find.descendant(of: badge6, matching: find.text('6')),
      );
      final text10 = tester.widget<Text>(
        find.descendant(of: badge10, matching: find.text('10')),
      );
      expect(text6.style?.fontSize, CountBadge.kFontSize);
      expect(text10.style?.fontSize, CountBadge.kFontSize);

      for (final (card, countRect) in [(card6, rect6), (card10, rect10)]) {
        final durationRect = tester.getRect(
          find.descendant(of: card, matching: find.byType(DarkBadge)),
        );
        final cloudRect = tester.getRect(
          find.descendant(of: card, matching: find.byType(DriveBackupBadge)),
        );
        expect(countRect.overlaps(durationRect), isFalse);
        expect(countRect.overlaps(cloudRect), isFalse);
      }
    },
  );
}
