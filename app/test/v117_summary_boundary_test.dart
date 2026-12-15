import 'package:easysave/services/history_search.dart';
import 'package:easysave/widgets/history_search_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('XHS strips topic markers without shifting highlights', (
    tester,
  ) async {
    const raw = '#冬天[话题]# #袜子[话题]#';
    final visible = await render(tester, raw, 390, platform: 'xhs');
    expect(visible, isNot(contains('[话题]')));
    expect(visible, startsWith('#冬天 #'));
    expect(find.text('袜子'), findsOneWidget);
    expect(historyCaptionDisplay('xhs', raw).text, '#冬天 #袜子');
    expect(historyCaptionDisplay('instagram', raw).text, raw);
  });
  for (final separator in [' ', '，', '。', '[话题]#', '#']) {
    testWidgets(
      'summary aligns near $separator and keeps the first hit visible',
      (tester) async {
        const prefix = '此前内容很长需要截断';
        final context = separator == '[话题]#' ? '甲乙丙丁戊己庚辛壬癸' : '甲乙丙丁戊己庚辛壬癸子丑寅';
        final caption = '$prefix$separator$context袜子';
        final text = await render(tester, caption, 390);
        expect(text, startsWith('…${separator == '#' ? '#' : ''}$context'));
      },
    );
  }

  testWidgets('narrow cards never start inside a topic suffix', (tester) async {
    final text = await render(tester, '此前内容很长，#春天[话题]#甲乙丙丁戊己庚辛壬癸袜子', 116);
    expect(text, startsWith('…'));
    expect(text, isNot(contains(']#')));
  });
}

Future<String> render(
  WidgetTester tester,
  String caption,
  double width, {
  String platform = '',
}) async {
  final hit = caption.indexOf('袜子');
  await tester.pumpWidget(
    MaterialApp(
      home: Align(
        child: SizedBox(
          width: width,
          child: HistorySearchSummary(
            platform: platform,
            caption: caption,
            matches: [
              HistoryFieldMatch(
                HistorySearchField.caption,
                caption,
                hit,
                hit + 2,
                captionOffset: 0,
              ),
            ],
            style: const TextStyle(fontSize: 13, height: 1.45),
          ),
        ),
      ),
    ),
  );
  final box = tester.getRect(find.byType(HistorySearchSummary));
  final span = tester.getRect(find.text('袜子'));
  expect(box.contains(span.center), isTrue);
  expect(span.bottom, lessThanOrEqualTo(box.bottom));
  expect(span.width, greaterThan(0));
  return tester
      .widget<Text>(find.byWidgetPredicate((w) => w is Text && w.maxLines == 2))
      .textSpan!
      .toPlainText();
}
