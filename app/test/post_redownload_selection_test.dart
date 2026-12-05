import 'package:easysave/core/models.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/widgets/history_browser_flow.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('Only confirmation returns the selected media indices', (tester) async {
    Set<int>? submitted;
    final record = HistoryRecord(
      platform: 'xhs',
      postId: 'selection',
      postUrl: 'https://xhslink.com/selection',
      fileCount: 0,
      createdAt: DateTime(2026),
    );
    final post = ParsedPost(
      platform: record.platform,
      id: record.postId,
      url: record.postUrl,
      author: PostAuthor(),
      items: [
        MediaItem(type: 'image', url: ''),
        MediaItem(type: 'video', url: ''),
      ],
    );
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: Builder(builder: (context) => TextButton(
        onPressed: () async {
          final result = await showPostRedownloadSelection(
            context, record, (_) async => (reason: null, post: post),
          );
          submitted = result?.indices;
        },
        child: const Text('打开'),
      ))),
    ));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(submitted, isNull);
    expect(find.text('重新下载（2）'), findsOneWidget);
    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();
    final empty = find.widgetWithText(FilledButton, '重新下载（0）');
    expect(tester.widget<FilledButton>(empty).onPressed, isNull);
    await tester.tap(find.byKey(const ValueKey('redownload_item_1')));
    await tester.pumpAndSettle();
    expect(submitted, isNull);
    await tester.tap(find.text('重新下载（1）'));
    await tester.pumpAndSettle();
    expect(submitted, {1});
  });
}
