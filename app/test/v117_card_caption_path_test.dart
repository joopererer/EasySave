import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/history_search.dart';
import 'package:easysave/widgets/history_cards.dart';
import 'package:easysave/widgets/history_search_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'real search row starts at the last comma and highlights both socks hits',
    (tester) async {
      const raw =
          '提前一天把常用的物件收好，方便出门时直接带走。'
          '先收外套和雨伞，再把洗漱用品装进小袋，最后给这双袜子留个位置。'
          '#旅行袜子[话题]#';
      final post = HistoryRecord(
        platform: 'xhs',
        postId: 'socks',
        postUrl: 'https://www.xiaohongshu.com/explore/socks',
        title: '出门前整理行李',
        caption: raw,
        authorName: '小鹿在巴黎',
        fileCount: 0,
        files: const [],
        createdAt: DateTime(2026, 12, 12),
      );
      final result = HistorySearchIndex([
        post,
      ], const HistoryTagCatalog()).search('袜子').single;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 390,
              child: ListPostRow(
                record: post,
                searchMatches: result.matches,
                onTap: () {},
                onReparse: () {},
                onOpenOriginal: () {},
              ),
            ),
          ),
        ),
      );
      final summary = find.byType(HistorySearchSummary);
      final text = tester.widget<Text>(
        find.descendant(
          of: summary,
          matching: find.byWidgetPredicate((w) => w is Text && w.maxLines == 2),
        ),
      );
      final visible = (text.textSpan! as TextSpan).children!.map((span) {
        if (span is TextSpan) return span.toPlainText();
        final highlight = (span as WidgetSpan).child as DecoratedBox;
        return (highlight.child! as Text).data!;
      }).join();
      expect(visible, '…最后给这双袜子留个位置。#旅行袜子');
      expect(visible, isNot(contains('[话题]')));
      final hits = find.descendant(of: summary, matching: find.text('袜子'));
      expect(hits, findsNWidgets(2));
      expect(
        tester.getRect(summary).contains(tester.getCenter(hits.first)),
        isTrue,
      );
      expect(post.caption, raw);
    },
  );
}
