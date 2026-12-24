import 'dart:io';

import 'package:easysave/services/auto_free_service.dart';
import 'package:easysave/services/drive_prototype_service.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const day = Duration.millisecondsPerDay;

DriveUploadJobStatus job({
  String asset = 'xhs:p#1:main',
  String role = 'main',
  String media = 'local',
  String drive = 'remote',
  String kind = 'media',
  DriveBackupState state = DriveBackupState.done,
  int? receiptAt,
  String account = 'account-a',
}) => DriveUploadJobStatus(
  assetId: asset,
  mediaId: media,
  platform: 'xhs',
  postId: 'p',
  itemIndex: 1,
  role: role,
  fileName: 'file',
  mimeType: 'image/jpeg',
  downloadedAt: 1,
  expectedSize: 10,
  uploadedBytes: 10,
  state: state,
  driveFileId: drive,
  kind: kind,
  md5: 'abc',
  completedAt: 1, // Legacy DONE must not use this value.
  uploadSuccessAt: receiptAt,
  uploadSuccessAccount: receiptAt == null ? null : account,
  uploadSuccessFileId: receiptAt == null ? null : drive,
  uploadSuccessMd5: receiptAt == null ? null : 'abc',
  uploadSuccessSize: receiptAt == null ? null : 10,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  late Directory dir;
  late HistoryDb db;
  late int now;
  late int reads;
  late bool backupEnabled;
  late bool mismatch;
  late String? badDrive;
  late bool? sidecarRequired;
  late Set<String> activePosts;
  late List<DriveUploadJobStatus> jobs;
  late AutoFreeService service;

  setUp(() async {
    await HistoryDb.resetInstanceForTesting();
    dir = await Directory.systemTemp.createTemp('v119_candidates_');
    db = await HistoryDb.instance(dbPath: '${dir.path}/history.db');
    now = DateTime.utc(2026, 12, 21).millisecondsSinceEpoch;
    reads = 0;
    backupEnabled = true;
    mismatch = false;
    badDrive = null;
    sidecarRequired = false;
    activePosts = {};
    jobs = [
      job(),
      job(
        asset: 'post:xhs:p',
        role: 'post',
        media: '',
        drive: 'json',
        kind: 'post',
      ),
    ];
    await db.upsert(
      HistoryRecord(
        platform: 'xhs',
        postId: 'p',
        postUrl: 'https://example.com/p',
        fileCount: 1,
        createdAt: DateTime.fromMillisecondsSinceEpoch(now - 100 * day),
        files: [
          HistoryFile(
            filename: 'file',
            savedAt: now - 100 * day,
            mediaId: 'local',
            itemIndex: 1,
            status: FileStatus.found,
            size: 10,
          ),
        ],
      ),
    );
    await db.saveAutoFreeRule(
      'account-a',
      const AutoFreeRule(enabled: true).toRow(),
    );
    service = AutoFreeService(
      authLoader: () async => DriveAuthState(
        signedIn: true,
        hasDriveScope: true,
        accountKey: 'account-a',
      ),
      backupEnabled: () async => backupEnabled,
      snapshotLoader: () async => jobs,
      activePostLoader: () async => activePosts,
      presenceProbe: (_) async => true,
      restoringProbe: (_) => false,
      metadataLoader: (ids) async {
        reads++;
        return [
          for (final id in ids)
            DriveFileMetadata(
              fileId: id,
              ok: true,
              status: 'ok',
              size: 10,
              md5Checksum: mismatch || id == badDrive ? 'bad' : 'abc',
            ),
        ];
      },
      md5Loader: (_) async => MediaMd5Result(
        ok: true,
        size: 10,
        md5: 'abc',
        sidecarRequired: sidecarRequired,
      ),
      clock: () => now,
    );
  });

  tearDown(() async {
    await HistoryDb.resetInstanceForTesting();
    await dir.delete(recursive: true);
  });

  test(
    'legacy verification starts the waiting period and does not reset on scans',
    () async {
      final first = await service.scan(historyDb: db);
      expect(first.groups, 0);
      expect(first.newlyVerified, 1);
      final proof = (await db.autoFreeEvidence(
        'account-a',
        'xhs:p#1:main',
      )).single;
      expect(proof['source'], 'legacy_verified');
      expect(proof['verified_success_at'], now);
      expect(
        (await service.scan(historyDb: db, nowMs: now + 7 * day - 1)).groups,
        0,
      );
      final due = await service.scan(historyDb: db, nowMs: now + 7 * day);
      expect(due.groups, 1);
      expect(due.files, 1);
      expect(due.bytes, 10);
      expect(reads, 1);
    },
  );

  test('legacy mismatch commits no partial proof and later retries', () async {
    mismatch = true;
    expect((await service.scan(historyDb: db)).newlyVerified, 0);
    expect(await db.autoFreeEvidence('account-a', 'xhs:p#1:main'), isEmpty);
    expect(await db.autoFreeEvidence('account-a', 'post:xhs:p'), isEmpty);
    mismatch = false;
    now += day;
    expect((await service.scan(historyDb: db)).newlyVerified, 1);
    expect(
      (await db.autoFreeEvidence(
        'account-a',
        'xhs:p#1:main',
      )).single['verified_success_at'],
      now,
    );
  });

  test(
    'live pair and required sidecar are verified as a single group',
    () async {
      await db.clear();
      await db.upsert(
        HistoryRecord(
          platform: 'xhs',
          postId: 'p',
          postUrl: 'https://example.com/p',
          fileCount: 2,
          createdAt: DateTime.fromMillisecondsSinceEpoch(now - 100 * day),
          files: [
            HistoryFile(
              filename: 'pair.jpg',
              savedAt: now - 100 * day,
              mediaId: 'local',
              itemIndex: 1,
              pairId: 'pair',
              relativePath: 'Download/EasySave/',
              status: FileStatus.found,
              size: 10,
            ),
            HistoryFile(
              filename: 'pair.mp4',
              savedAt: now - 100 * day,
              mediaId: 'video-local',
              itemIndex: 1,
              pairId: 'pair',
              isImage: false,
              status: FileStatus.found,
              size: 10,
            ),
          ],
        ),
      );
      jobs.insert(
        1,
        job(
          asset: 'xhs:p#1:live_video',
          role: 'live_video',
          media: 'video-local',
          drive: 'video-remote',
        ),
      );
      // The signed image requires an XMP dependency.
      expect((await service.scan(historyDb: db)).groups, 0);
      jobs.insert(
        2,
        job(
          asset: 'xhs:p#1:xmp',
          role: 'xmp',
          media: 'xmp-local',
          drive: 'xmp-remote',
        ),
      );
      badDrive = 'video-remote';
      expect((await service.scan(historyDb: db)).newlyVerified, 0);
      expect(await db.autoFreeEvidence('account-a', 'xhs:p#1:main'), isEmpty);
      badDrive = null;
      expect((await service.scan(historyDb: db)).newlyVerified, 1);
      final due = await service.scan(historyDb: db, nowMs: now + 7 * day);
      expect(due.groups, 1);
      expect(due.files, 2);
    },
  );

  test(
    'unknown sidecar requirement cannot establish legacy live evidence',
    () async {
      await db.clear();
      await db.upsert(
        HistoryRecord(
          platform: 'xhs',
          postId: 'p',
          postUrl: 'https://example.com/p',
          fileCount: 2,
          createdAt: DateTime.fromMillisecondsSinceEpoch(now - 100 * day),
          files: [
            HistoryFile(
              filename: 'pair.jpg',
              savedAt: now - 100 * day,
              mediaId: 'local',
              itemIndex: 1,
              pairId: 'pair',
              status: FileStatus.found,
              size: 10,
            ),
            HistoryFile(
              filename: 'pair.mp4',
              savedAt: now - 100 * day,
              mediaId: 'video-local',
              itemIndex: 1,
              pairId: 'pair',
              isImage: false,
              status: FileStatus.found,
              size: 10,
            ),
          ],
        ),
      );
      jobs.insert(
        1,
        job(
          asset: 'xhs:p#1:live_video',
          role: 'live_video',
          media: 'video-local',
          drive: 'video-remote',
        ),
      );
      sidecarRequired = null;
      expect((await service.scan(historyDb: db)).newlyVerified, 0);
      expect(await db.autoFreeEvidence('account-a', 'xhs:p#1:main'), isEmpty);
      sidecarRequired = false;
      expect((await service.scan(historyDb: db)).newlyVerified, 1);
    },
  );

  test(
    'real receipt uses last dependency completion and avoids legacy verification',
    () async {
      jobs = [
        job(receiptAt: now - 8 * day),
        job(
          asset: 'post:xhs:p',
          role: 'post',
          media: '',
          drive: 'json',
          kind: 'post',
          receiptAt: now - 6 * day,
        ),
      ];
      expect((await service.scan(historyDb: db)).groups, 0);
      expect((await service.scan(historyDb: db, nowMs: now + day)).groups, 1);
      expect(reads, 0);
      expect(
        (await db.autoFreeEvidence(
          'account-a',
          'xhs:p#1:main',
        )).single['source'],
        'upload_success',
      );
    },
  );

  test(
    'disabled backup, active download, failed upload and wrong-account receipt exclude',
    () async {
      backupEnabled = false;
      expect((await service.scan(historyDb: db)).groups, 0);
      backupEnabled = true;
      activePosts = {'xhs:p'};
      expect((await service.scan(historyDb: db)).groups, 0);
      activePosts = {};
      jobs[0] = job(state: DriveBackupState.failed);
      expect((await service.scan(historyDb: db)).groups, 0);
      jobs[0] = job(receiptAt: now - 10 * day, account: 'account-b');
      expect((await service.scan(historyDb: db)).groups, 0);
      expect(reads, 0);
    },
  );
}
