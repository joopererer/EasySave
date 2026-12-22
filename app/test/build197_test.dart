import 'dart:io';

import 'package:easysave/pages/auto_free_preview_page.dart';
import 'package:easysave/pages/mine_page.dart';
import 'package:easysave/services/auto_free_checker.dart';
import 'package:easysave/services/auto_free_service.dart';
import 'package:easysave/services/drive_prototype_service.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/free_space_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/widgets/auto_free_settings.dart';
import 'package:easysave/widgets/auto_free_summary_tile.dart';
import 'package:easysave/core/dev_log.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'v119_auto_free_candidates_test.dart' show day, job;

const hour = Duration.millisecondsPerHour;
const gb = 1000000000;

/// Plenty of space, no charger, mobile data.
AutoFreeConditions phone({
  String source = 'periodic',
  int free = 60 * gb,
  bool wifi = false,
  bool charging = false,
  bool batteryLow = false,
  bool notifications = true,
}) => AutoFreeConditions(
  source: source,
  freeBytes: free,
  totalBytes: 100 * gb,
  unmetered: wifi,
  wifi: wifi,
  charging: charging,
  batteryLow: batteryLow,
  notifications: notifications,
);

HistoryRecord post(String id, int savedAt, {String? title, String? author}) =>
    HistoryRecord(
      platform: 'xhs',
      postId: id,
      postUrl: 'https://example.com/$id',
      title: title,
      authorName: author,
      fileCount: 1,
      createdAt: DateTime.fromMillisecondsSinceEpoch(savedAt),
      files: [
        HistoryFile(
          filename: 'secret-$id.jpg',
          savedAt: savedAt,
          mediaId: 'media-$id',
          itemIndex: 1,
          status: FileStatus.found,
          size: 10,
        ),
      ],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('low space starts below the limit and ends above limit plus margin', () {
    bool low(AutoFreeRule rule, num free, num total, bool was) => autoFreeIsLow(
      rule,
      freeBytes: (free * gb).round(),
      totalBytes: (total * gb).round(),
      wasLow: was,
    );
    const percent = AutoFreeRule();
    expect(low(percent, 9.9, 100, false), isTrue);
    expect(low(percent, 10, 100, false), isFalse);
    // Two points of 100 GB are more than 1 GB.
    expect(low(percent, 11.9, 100, true), isTrue);
    expect(low(percent, 12, 100, true), isFalse);
    // 1 GB is more than two points of 20 GB.
    expect(low(percent, 2.9, 20, true), isTrue);
    expect(low(percent, 3, 20, true), isFalse);
    const fixed = AutoFreeRule(thresholdUnit: 'gb', thresholdValue: 5);
    expect(low(fixed, 4.9, 100, false), isTrue);
    expect(low(fixed, 6.9, 100, true), isTrue);
    expect(low(fixed, 7, 100, true), isFalse);
    // Unreadable volume, or a limit larger than the volume.
    expect(low(percent, 0, 0, false), isFalse);
    expect(low(fixed, 1, 4, false), isFalse);
  });

  group('check', () {
    late Directory dir;
    late HistoryDb db;
    late int now, savedAt, metadataReads, md5Reads, dismissed;
    late bool backup, connected, deliver;
    late List<DriveUploadJobStatus> jobs;
    late List<AutoFreeNotice> sent;
    late AutoFreeService service;
    late AutoFreeChecker checker;

    Future<void> add(String id, {bool receipt = true}) async {
      await db.upsert(post(id, savedAt));
      DriveUploadJobStatus one(String asset, String role, String media) {
        final base = job(
          asset: asset,
          role: role,
          media: media,
          drive: 'drive-$asset',
          kind: role == 'post' ? 'post' : 'media',
          receiptAt: receipt ? savedAt : null,
        );
        return DriveUploadJobStatus(
          assetId: base.assetId,
          mediaId: base.mediaId,
          platform: 'xhs',
          postId: id,
          itemIndex: 1,
          role: role,
          fileName: 'file',
          mimeType: 'image/jpeg',
          downloadedAt: 1,
          expectedSize: 10,
          uploadedBytes: 10,
          state: base.state,
          driveFileId: base.driveFileId,
          kind: base.kind,
          md5: 'abc',
          uploadSuccessAt: base.uploadSuccessAt,
          uploadSuccessAccount: base.uploadSuccessAccount,
          uploadSuccessFileId: base.uploadSuccessFileId,
          uploadSuccessMd5: base.uploadSuccessMd5,
          uploadSuccessSize: base.uploadSuccessSize,
        );
      }

      jobs = [
        ...jobs,
        one('xhs:$id#1:main', 'main', 'media-$id'),
        one('post:xhs:$id', 'post', ''),
      ];
    }

    Future<void> rule(AutoFreeRule value) =>
        db.saveAutoFreeRule('account-a', value.toRow());

    Future<List<Map<String, Object?>>> rows(String table) async {
      final raw = await databaseFactoryFfi.openDatabase(
        '${dir.path}/history.db',
        options: OpenDatabaseOptions(singleInstance: false),
      );
      try {
        return await raw.query(table);
      } finally {
        await raw.close();
      }
    }

    setUp(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      await HistoryDb.resetInstanceForTesting();
      dir = await Directory.systemTemp.createTemp('b197_');
      db = await HistoryDb.instance(dbPath: '${dir.path}/history.db');
      now = DateTime.utc(2026, 12, 22).millisecondsSinceEpoch;
      savedAt = now - 100 * day;
      metadataReads = md5Reads = dismissed = 0;
      backup = connected = deliver = true;
      jobs = [];
      sent = [];
      service = AutoFreeService(
        authLoader: () async => DriveAuthState(
          signedIn: connected,
          hasDriveScope: true,
          accountKey: 'account-a',
        ),
        backupEnabled: () async => backup,
        snapshotLoader: () async => jobs,
        activePostLoader: () async => {},
        presenceProbe: (_) async => true,
        restoringProbe: (_) => false,
        metadataLoader: (ids) async {
          metadataReads++;
          return [
            for (final id in ids)
              DriveFileMetadata(
                fileId: id,
                ok: true,
                status: 'ok',
                size: 10,
                md5Checksum: 'abc',
              ),
          ];
        },
        md5Loader: (_) async {
          md5Reads++;
          return MediaMd5Result(
            ok: true,
            size: 10,
            md5: 'abc',
            sidecarRequired: false,
          );
        },
        clock: () => now,
      );
      checker = AutoFreeChecker(
        service: service,
        db: db,
        notify: (notice) async {
          if (deliver) sent.add(notice);
          return deliver;
        },
        dismiss: () async => dismissed++,
        clock: () => now,
      );
      await rule(const AutoFreeRule(enabled: true));
    });
    tearDown(() async {
      await HistoryDb.resetInstanceForTesting();
      await dir.delete(recursive: true);
    });

    test('each missing condition pauses, and the next check resumes', () async {
      await add('p');
      connected = false;
      expect(await checker.run(phone(source: 'dev')), 'drive_disconnected');
      connected = true;
      backup = false;
      expect(await checker.run(phone(source: 'dev')), 'auto_backup_off');
      backup = true;
      await rule(const AutoFreeRule());
      expect(await checker.run(phone(source: 'dev')), 'reminder_off');
      expect(sent, isEmpty);
      expect(dismissed, 3);
      expect(await rows('auto_free_run'), isEmpty);
      await rule(const AutoFreeRule(enabled: true));
      expect(await checker.run(phone()), 'sent');
    });

    test('weekly check, 72 h cooldown, and silence without changes', () async {
      await add('p');
      expect(await checker.run(phone()), 'sent');
      expect(
        sent.single.body,
        '有 1 篇帖子（1 个文件，不到 1 MB）已备份超过 7 天，可以释放空间',
      );
      now += 6 * hour;
      expect(await checker.run(phone()), 'not_due');
      // Charging on Wi-Fi is due at once, then once per 24 hours.
      final charger = phone(wifi: true, charging: true);
      expect(await checker.run(charger), 'cooldown');
      now += 23 * hour;
      expect(await checker.run(charger), 'not_due');
      now += 43 * hour;
      expect(await checker.run(charger), 'unchanged');
      await add('q');
      now += 24 * hour;
      expect(await checker.run(charger), 'sent');
      expect(sent.last.body, contains('有 2 篇帖子（2 个文件'));
    });

    test('low space: 24 h cooldown, own wording, quiet if unchanged', () async {
      await rule(
        const AutoFreeRule(enabled: true, weekly: false, chargingWifi: false),
      );
      await add('p');
      expect(await checker.run(phone()), 'not_due');
      expect(await checker.run(phone(free: 9 * gb)), 'sent');
      expect(sent.single.title, '手机空间不足');
      expect(sent.single.body, startsWith('手机空间不足，有 1 篇帖子'));
      await add('q');
      now += 12 * hour;
      expect(await checker.run(phone(free: 9 * gb)), 'not_due');
      now += 12 * hour;
      expect(await checker.run(phone(free: 9 * gb)), 'sent');
      now += 24 * hour;
      expect(await checker.run(phone(free: 9 * gb)), 'unchanged');
      // Recovered, then low again: due at once.
      expect(await checker.run(phone(free: 12 * gb)), 'not_due');
      now += hour;
      expect(await checker.run(phone(free: 9 * gb)), 'unchanged');
    });

    test('each trigger can be switched off', () async {
      await add('p');
      await rule(
        const AutoFreeRule(
          enabled: true,
          weekly: false,
          lowSpace: false,
          chargingWifi: false,
        ),
      );
      final all = phone(free: gb, wifi: true, charging: true);
      expect(await checker.run(all), 'not_due');
    });

    test('old posts are verified only on free networks with battery', () async {
      await rule(const AutoFreeRule(enabled: true, backupDays: 0));
      await add('known');
      await add('old', receipt: false);
      expect(await checker.run(phone(source: 'dev')), 'sent');
      expect((metadataReads, md5Reads), (0, 0));
      expect(sent.last.body, contains('有 1 篇帖子（1 个文件'));
      expect(sent.last.body, contains('）已备份，可以'));
      final low = phone(source: 'dev', wifi: true, batteryLow: true);
      await checker.run(low);
      expect((metadataReads, md5Reads), (0, 0));
      await checker.run(phone(source: 'dev', wifi: true));
      expect((metadataReads, md5Reads), (1, 1));
      expect(sent.last.body, contains('有 2 篇帖子'));
      // Verified once: counted on mobile data from now on.
      await checker.run(phone(source: 'dev'));
      expect((metadataReads, md5Reads), (1, 1));
      expect(sent.last.body, contains('有 2 篇帖子'));
    });

    test('verification stops when the phone leaves the free network', () async {
      await rule(const AutoFreeRule(enabled: true, backupDays: 0));
      for (final id in ['a', 'b', 'c']) {
        await add(id, receipt: false);
      }
      var asked = 0;
      final result = await service.check(
        historyDb: db,
        mayVerify: () async => ++asked == 1,
      );
      expect(result.newlyVerified, 1);
      expect(result.unverified, 2);
      expect(result.posts, 1);
    });

    test('developer runs skip schedule and cooldown, and leave both', () async {
      await add('p');
      for (var i = 0; i < 2; i++) {
        expect(await checker.run(phone(source: 'dev')), 'sent');
      }
      expect(await checker.run(phone(source: 'dev_low')), 'sent');
      expect(sent.last.title, '手机空间不足');
      expect(await checker.run(phone(source: 'dev_low')), 'cooldown');
      now += 24 * hour;
      expect(await checker.run(phone(source: 'dev_low')), 'unchanged');
      final schedule = (await rows('auto_free_schedule')).single;
      expect(schedule['last_low_check_at'], isNull);
      expect(schedule['low_latched'], 0);
    });

    test('no permission or a failed delivery starts no cooldown', () async {
      await add('p');
      expect(
        await checker.run(phone(source: 'dev_low', notifications: false)),
        'no_permission',
      );
      deliver = false;
      expect(await checker.run(phone(source: 'dev_low')), 'failed');
      deliver = true;
      expect(await checker.run(phone(source: 'dev_low')), 'sent');
    });

    test('nothing to release takes the old reminder back', () async {
      expect(await checker.run(phone()), 'no_candidates');
      expect(dismissed, 1);
    });

    test('a rule changed during the check sends nothing', () async {
      await add('p');
      final racing = AutoFreeChecker(
        service: service,
        db: db,
        notify: (notice) async {
          sent.add(notice);
          return true;
        },
        dismiss: () async {},
        clock: () => now,
      );
      final run = racing.run(phone(source: 'dev'), cancelled: () => true);
      expect(await run, 'changed');
      expect(sent, isEmpty);
    });

    test('a check never touches media records or files', () async {
      await add('p');
      final before = await rows('history_records');
      await checker.run(phone(source: 'dev', wifi: true));
      expect(await rows('history_records'), before);
      expect(await rows('free_space_journal'), isEmpty);
    });

    test('stored counts drop what has left the phone', () async {
      await add('p');
      await add('q');
      await service.check(historyDb: db);
      expect((await db.autoFreeCandidates('account-a'))?.posts, 2);
      final gone = (await db.getAllActiveForBackup()).firstWhere(
        (record) => record.postId == 'q',
      );
      await db.markFilesFreed(gone.id!, driveFileIdsByFileKey: {'1_true': 'd'});
      expect((await db.autoFreeCandidates('account-a'))?.posts, 1);
      expect(await db.autoFreeCandidates('account-b'), isNull);
    });

    test('the log has counts and short hashes only', () async {
      await add('p');
      final from = DevLog.totalLines;
      await checker.run(phone(source: 'dev', wifi: true));
      final lines = DevLog.linesInRange(from, DevLog.totalLines);
      final check = lines.lastWhere((l) => l.contains('check source='));
      expect(check, contains('[FREE]'));
      expect(check, contains('trigger=manual+weekly '));
      expect(check, contains('posts=1 files=1 bytes=10'));
      expect(check, endsWith('notify=sent'));
      for (final text in ['account-a', 'secret', 'media-p', 'drive-']) {
        expect(lines.join('\n'), isNot(contains(text)));
      }
    });
  });

  group('pages', () {
    AutoFreeScanResult result(List<HistoryRecord> posts) => AutoFreeScanResult(
      posts.length,
      posts.length,
      1234567890,
      0,
      items: [
        for (final record in posts)
          (
            record: record,
            item: FreeSpaceCandidateItem(
              itemIndex: 1,
              isLive: false,
              isVideo: false,
              files: record.files,
              totalBytes: 10,
              coverFile: record.files.first,
            ),
          ),
      ],
    );

    testWidgets('preview: author and platform stand in for a title', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: AutoFreePreviewPage(
            initial: result([
              post('a', 1, title: '标题'),
              post('b', 1, title: ' ', author: '小林'),
            ]),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('2 篇帖子 / 2 个文件'), findsOneWidget);
      expect(find.textContaining('约 1.2 GB'), findsOneWidget);
      expect(find.text('标题'), findsOneWidget);
      expect(find.text('小林 · 小红书'), findsOneWidget);
      // Releasing is possible since 198, but nothing is selected at first.
      expect(
        tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull,
      );
      expect(
        tester.widgetList<Checkbox>(find.byType(Checkbox)).map((c) => c.value),
        [false, false],
      );
    });

    testWidgets('summary row: state, last check and candidates', (
      tester,
    ) async {
      Future<void> show(AutoFreeStatus status) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Material(
              child: AutoFreeSummaryTile(
                key: UniqueKey(),
                service: _StatusService(status),
              ),
            ),
          ),
        );
        await tester.pump();
      }

      await show(const AutoFreeStatus());
      expect(find.text('请先连接 Google Drive'), findsOneWidget);
      await show(const AutoFreeStatus(connected: true));
      expect(find.text('未开启'), findsOneWidget);
      const on = AutoFreeRule(enabled: true);
      await show(const AutoFreeStatus(connected: true, rule: on));
      expect(find.text('已暂停：请开启自动备份'), findsOneWidget);
      await show(
        AutoFreeStatus(
          connected: true,
          autoBackup: true,
          rule: on,
          lastScanAt: DateTime(2026, 12, 22, 9, 5).millisecondsSinceEpoch,
          posts: 23,
          files: 58,
          bytes: 1200000000,
        ),
      );
      expect(
        find.text('已开启 · 上次检查 12-22 09:05\n可释放 23 篇帖子 / 58 个文件，约 1.2 GB'),
        findsOneWidget,
      );
    });

    testWidgets('settings: hint without a permission dialog', (tester) async {
      const channel = MethodChannel('easysave/auto_free');
      final calls = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return call.method != 'notificationsEnabled';
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tester.pumpWidget(
        MaterialApp(
          home: Material(
            child: SingleChildScrollView(
              child: AutoFreeSettings(
                accountKey: 'a',
                connected: true,
                autoBackup: true,
                service: _StatusService(const AutoFreeStatus()),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('开启通知后才能收到释放提醒'), findsOneWidget);
      expect(find.text('立即检查'), findsOneWidget);
      expect(find.text('扫描候选'), findsNothing);
      expect(calls, ['notificationsEnabled']);
      await tester.tap(find.text('去开启'));
      expect(calls.last, 'openNotificationSettings');
    });

    test('developer tools show in debug and -dev packages only', () {
      expect(showParserCheckEntry('1.19.0-dev+197', debug: false), isTrue);
      expect(showParserCheckEntry('1.19.0+197', debug: false), isFalse);
    });
  });
}

class _StatusService extends Fake implements AutoFreeService {
  _StatusService(this.value);
  final AutoFreeStatus value;
  @override
  Future<AutoFreeStatus> status() async => value;
  @override
  Future<AutoFreeRule> loadRule(String account) async =>
      const AutoFreeRule(enabled: true);
  @override
  Future<int?> lastScanAt(String account) async => null;
}
