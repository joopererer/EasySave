import 'package:easysave/models/history_selection_model.dart';
import 'package:easysave/pages/history_page.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('v1.16.1 HistorySelectionModel', () {
    test('empty selection offers nothing', () {
      final model = HistorySelectionModel.fromIndices(
        totalSelectedCount: 0,
        postMode: true,
        showDeleted: true,
        shareIndices: const [],
        backupIndices: const [],
        freeSpaceIndices: const [],
        downloadIndices: const [],
        redownloadIndices: const [],
        recoverDeletedIndices: const [],
      );
      expect(model.totalSelectedCount, 0);
      expect(model.allActions, isEmpty);
      expect(model.enabledActions, isEmpty);
    });

    test('allActions strictly follows global fixed order with delete last', () {
      final model = HistorySelectionModel.fromIndices(
        totalSelectedCount: 3,
        postMode: true,
        showDeleted: true,
        shareIndices: const [0, 1],
        backupIndices: const [0],
        freeSpaceIndices: const [1, 2],
        downloadIndices: const [2],
        redownloadIndices: const [0, 2],
        recoverDeletedIndices: const [1],
      );
      expect(
        model.allActions.map((a) => a.kind).toList(),
        HistorySelectionModel.globalOrder,
      );
      expect(model.allActions.map((a) => a.kind).toList(), const [
        HistorySelectionActionKind.share,
        HistorySelectionActionKind.backup,
        HistorySelectionActionKind.freeSpace,
        HistorySelectionActionKind.download,
        HistorySelectionActionKind.redownload,
        HistorySelectionActionKind.recoverDeleted,
        HistorySelectionActionKind.tag,
        HistorySelectionActionKind.delete,
      ]);
      expect(model.allActions.last.kind, HistorySelectionActionKind.delete);
    });

    test('computes enabled, partial badgeCount, >99 badgeCount, and none-applicable', () {
      final model = HistorySelectionModel.fromIndices(
        totalSelectedCount: 150,
        postMode: true,
        showDeleted: false,
        shareIndices: List<int>.generate(120, (i) => i),
        backupIndices: List<int>.generate(150, (i) => i),
        freeSpaceIndices: const [],
        downloadIndices: const [0, 1],
        redownloadIndices: const [3],
        recoverDeletedIndices: const [4],
      );

      final byKind = {for (final a in model.allActions) a.kind: a};
      expect(byKind[HistorySelectionActionKind.share]!.enabled, isTrue);
      expect(byKind[HistorySelectionActionKind.share]!.badgeCount, 120);

      expect(byKind[HistorySelectionActionKind.backup]!.enabled, isTrue);
      expect(byKind[HistorySelectionActionKind.backup]!.badgeCount, isNull);

      expect(byKind[HistorySelectionActionKind.freeSpace]!.enabled, isFalse);
      expect(byKind[HistorySelectionActionKind.freeSpace]!.badgeCount, isNull);

      expect(byKind[HistorySelectionActionKind.download]!.badgeCount, 2);
      expect(byKind[HistorySelectionActionKind.redownload]!.badgeCount, 1);

      // showDeleted=false disables recoverDeleted even if indices were passed.
      expect(byKind[HistorySelectionActionKind.recoverDeleted]!.enabled, isFalse);
      expect(byKind[HistorySelectionActionKind.recoverDeleted]!.badgeCount, isNull);

      // delete is always enabled in postMode and never has a badge.
      expect(byKind[HistorySelectionActionKind.delete]!.enabled, isTrue);
      expect(byKind[HistorySelectionActionKind.delete]!.applicableCount, 150);
      expect(byKind[HistorySelectionActionKind.delete]!.badgeCount, isNull);
    });

    test('availabilitySummary uses 个帖子可用 in postMode and 项可用 in media grid mode', () {
      final postModel = HistorySelectionModel.fromIndices(
        totalSelectedCount: 4,
        postMode: true,
        showDeleted: false,
        shareIndices: const [0, 1],
        backupIndices: const [],
        freeSpaceIndices: const [2],
        downloadIndices: const [],
        redownloadIndices: const [],
        recoverDeletedIndices: const [],
      );
      expect(postModel.allActions[0].availabilitySummary, '2 个帖子可用');
      expect(postModel.allActions[1].availabilitySummary, '0 个帖子可用');

      final mediaModel = HistorySelectionModel.fromIndices(
        totalSelectedCount: 4,
        postMode: false,
        showDeleted: true,
        shareIndices: const [0, 1, 2],
        backupIndices: const [0],
        freeSpaceIndices: const [1],
        downloadIndices: const [],
        redownloadIndices: const [],
        recoverDeletedIndices: const [0],
      );
      expect(mediaModel.allActions[0].availabilitySummary, '3 项可用');
      expect(mediaModel.allActions[1].enabled, isFalse); // backup disabled
      expect(mediaModel.allActions[5].enabled, isFalse); // recoverDeleted disabled
      expect(
        mediaModel.allActions
            .firstWhere(
              (action) => action.kind == HistorySelectionActionKind.delete,
            )
            .enabled,
        isFalse,
      ); // delete disabled
    });

    test('legacy adapter functions derive identically from HistorySelectionModel', () {
      final model = HistorySelectionModel.fromIndices(
        totalSelectedCount: 3,
        postMode: true,
        showDeleted: true,
        shareIndices: const [0, 2],
        backupIndices: const [0],
        freeSpaceIndices: const [],
        downloadIndices: const [1],
        redownloadIndices: const [0, 1, 2],
        recoverDeletedIndices: const [2],
      );

      final barFromModel = historySelectionActionsFromModel(model);
      final barLegacy = historySelectionActions(
        recoverable: const [true, false, true],
        cloudOnly: const [false, true, false],
        cloudOnlyFilter: false,
        postMode: true,
        shareable: const [true, false, true],
        backupable: const [true, false, false],
        freeableFileCounts: const [0, 0, 0],
      );
      expect(barFromModel.map((a) => a.kind), barLegacy.map((a) => a.kind));
      expect(barFromModel.map((a) => a.badgeCount), barLegacy.map((a) => a.badgeCount));
      expect(barFromModel.map((a) => a.enabled), barLegacy.map((a) => a.enabled));

      final moreFromModel = historySelectionMoreActionsFromModel(model);
      final moreLegacy = historySelectionMoreActions(
        recoverable: const [true, false, true],
        cloudOnly: const [false, true, false],
        showDeleted: true,
        deletedRecoverable: const [false, false, true],
      );
      expect(moreFromModel.map((a) => a.kind), moreLegacy.map((a) => a.kind));
      expect(moreFromModel.map((a) => a.badgeCount), moreLegacy.map((a) => a.badgeCount));
      expect(moreFromModel.map((a) => a.enabled), moreLegacy.map((a) => a.enabled));
    });
  });
}
