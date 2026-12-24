import 'package:easysave/pages/storage_usage_page.dart';
import 'package:easysave/widgets/shared.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('platform badges share one size and use brand colours', (
    tester,
  ) async {
    const platforms = ['xhs', 'instagram', 'x', 'tiktok', 'other'];
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: Column(
            children: [
              for (final platform in platforms)
                PlatformTitle(platform: platform, text: '标题\n$platform ' * 40),
            ],
          ),
        ),
      ),
    );
    final badges = find.byType(PlatformBadge);
    expect(badges, findsNWidgets(platforms.length));
    for (var i = 0; i < platforms.length; i++) {
      expect(tester.getSize(badges.at(i)), const Size.square(18));
      final title = find.descendant(
        of: find.byType(PlatformTitle).at(i),
        matching: find.byType(Text),
      );
      final text = tester.widget<Text>(title);
      expect(text.data, isNot(contains('\n')));
      expect((text.maxLines, text.overflow), (1, TextOverflow.ellipsis));
      expect(tester.getSize(title).height, lessThan(30));
    }
    BoxDecoration tile(int i) =>
        tester
                .widget<Container>(
                  find.descendant(
                    of: badges.at(i),
                    matching: find.byType(Container),
                  ),
                )
                .decoration!
            as BoxDecoration;
    expect(tile(0).color, PlatformBadge.colorOf('xhs'));
    expect(tile(0).color, isNot(PlatformBadge.colorOf('other')));
    expect(tile(1).gradient, isNotNull);
  });

  testWidgets('storage: a clear button does not change the spacing', (
    tester,
  ) async {
    const channel = MethodChannel('easysave/storage_usage');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => {
        'bytes': {'hd': 2048, 'webCache': 1024},
        'counts': {'hd': 1, 'webCache': 1},
        'available': 1,
        'skipped': 0,
      },
    );
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    tester.view.physicalSize = const Size(1080, 24000);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: StorageUsagePage()));
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('clear_hd')), findsOneWidget);
    expect(find.byType(TextButton), findsOneWidget);
    final gaps = [
      for (final bar in find.byType(LinearProgressIndicator).evaluate())
        () {
          final column = find
              .ancestor(
                of: find.byWidget(bar.widget),
                matching: find.byType(Column),
              )
              .first;
          final title = find
              .descendant(of: column, matching: find.byType(Text))
              .first;
          return (
            tester.getTopLeft(find.byWidget(bar.widget)).dy -
                tester.getBottomLeft(title).dy,
            tester.getTopLeft(title).dy - tester.getTopLeft(column).dy,
          );
        }(),
    ];
    expect(gaps.length, greaterThan(1));
    expect(gaps.toSet(), hasLength(1));
  });
}
