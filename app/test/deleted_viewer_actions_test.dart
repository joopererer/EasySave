import 'dart:async';

import 'package:easysave/core/models.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/widgets/gallery_browser.dart';
import 'package:easysave/widgets/history_browser_flow.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _viewer({
  String? reason,
  required Future<GalleryBrowserRefresh?> Function(int) onDownload,
}) => MaterialApp(
  home: GalleryBrowserPage(
    items: [
      GalleryBrowserItem(
        index: 4,
        itemIndex: 5,
        type: 'image',
        url: '',
        status: FileStatus.deleted,
        isDeleted: true,
      ),
    ],
    authorName: '',
    title: 'Deleted post',
    platform: 'xhs',
    postUrl: '',
    onCheckDeletedSource: (_) async => reason,
    onRedownloadDeletedItem: onDownload,
  ),
);

void main() {
  testWidgets('A deleted item downloads only its own index and locks the button', (
    tester,
  ) async {
    final pending = Completer<GalleryBrowserRefresh?>();
    final downloads = <int>[];
    await tester.pumpWidget(_viewer(onDownload: (index) {
      downloads.add(index);
      return pending.future;
    }));
    expect(find.byKey(const Key('viewer_unhide_5')), findsOneWidget);
    expect(downloads, isEmpty);
    expect(find.byType(SnackBar), findsNothing);
    final button = find.byKey(const Key('viewer_unhide_5'));
    await tester.tap(button);
    await tester.pump();
    expect(find.text('下载中…'), findsOneWidget);
    expect(tester.widget<FilledButton>(button).onPressed, isNull);
    await tester.tap(button);
    expect(downloads, [4]);
    pending.complete(null);
    await tester.pumpAndSettle();
    expect(find.text('重新下载'), findsWidgets);
  });

  for (final (code, reason) in [
    (ParseErrorCode.postNotFound, '原帖已删除'),
    (ParseErrorCode.privateOrUnavailable, '原帖不可见'),
    (ParseErrorCode.loginRequired, '需要登录'),
  ]) {
    testWidgets('An unavailable post shows $reason without a download action', (
      tester,
    ) async {
      expect(unavailableDeletedSource(code), reason);
      await tester.pumpWidget(_viewer(
        reason: unavailableDeletedSource(code),
        onDownload: (_) async => throw StateError('download unavailable'),
      ));
      await tester.tap(find.byKey(const Key('viewer_unhide_5')));
      await tester.pumpAndSettle();
      expect(find.text('已删除 · $reason'), findsOneWidget);
      expect(find.byKey(const Key('viewer_unhide_5')), findsNothing);
    });
  }
}
