import 'package:easysave/pages/parse_page.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _link = 'https://www.xiaohongshu.com/explore/abcdef';

Future<EditableTextState> _open(WidgetTester tester) async {
  await tester.pumpWidget(
    const MaterialApp(home: ParsePage(initializeServices: false)),
  );
  final state = tester.state<EditableTextState>(find.byType(EditableText));
  // As the clipboard detection does.
  state.widget.controller.value = const TextEditingValue(
    text: _link,
    selection: TextSelection.collapsed(offset: _link.length),
  );
  await tester.pump();
  return state;
}

Offset _at(EditableTextState state, int offset) {
  final render = state.renderEditable;
  final caret = render.getLocalRectForCaret(TextPosition(offset: offset));
  return render.localToGlobal(caret.center);
}

void main() {
  for (final shift in [false, true]) {
    testWidgets('a tap places the caret, shift reported down=$shift', (
      tester,
    ) async {
      final state = await _open(tester);
      if (shift) {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      }
      for (final offset in [12, 20]) {
        await tester.tapAt(_at(state, offset));
        await tester.pump(kDoubleTapTimeout * 2);
        final selection = state.textEditingValue.selection;
        expect(selection.isCollapsed, isTrue, reason: '$selection');
        expect(selection.baseOffset, offset);
      }
      if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    });
  }

  testWidgets('a double tap selects a word, a long press opens the menu', (
    tester,
  ) async {
    final state = await _open(tester);
    await tester.tapAt(_at(state, 14));
    await tester.pump(kDoubleTapMinTime);
    await tester.tapAt(_at(state, 14));
    await tester.pumpAndSettle();
    final word = state.textEditingValue.selection;
    expect(word.isCollapsed, isFalse);
    expect(word.start <= 14 && word.end >= 14, isTrue);

    await tester.longPressAt(_at(state, 25));
    await tester.pumpAndSettle();
    expect(find.byType(AdaptiveTextSelectionToolbar), findsOneWidget);
  });

  testWidgets('the clear button still empties the input', (tester) async {
    final state = await _open(tester);
    await tester.tap(find.byKey(const ValueKey('clear-link-input')));
    await tester.pump();
    expect(state.textEditingValue.text, isEmpty);
  });
}
