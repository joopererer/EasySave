import 'package:easysave/core/dev_log.dart';
import 'package:easysave/services/drive_backup_state.dart';
import 'package:easysave/services/drive_restore_request.dart';
import 'package:easysave/services/drive_upload_service.dart';
import 'package:easysave/services/free_space_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/widgets/free_space_sheet.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

HistoryRecord fixture({String? imagePair, String? videoPair, int savedAt = 101, String? path}) {
  return HistoryRecord(
    id: 1,
    platform: 'xhs',
    postId: 'sample',
    postUrl: '',
    createdAt: DateTime(2026),
    fileCount: 2,
    files: [
      for (final image in [true, false])
        HistoryFile(
          filename: image ? 'photo.jpg' : 'clip.mp4',
          itemIndex: 1,
          isImage: image,
          pairId: image ? imagePair : videoPair,
          relativePath: image ? path : 'Movies/EasySave/',
          savedAt: image ? 100 : savedAt,
          size: 12,
          mediaId: image ? '1' : '2',
          status: FileStatus.found,
        ),
    ],
  );
}

DriveUploadJobStatus job(String role, {String? id}) => DriveUploadJobStatus(
  assetId: 'xhs:sample#1:$role',
  mediaId: '1',
  platform: 'xhs',
  postId: 'sample',
  itemIndex: 1,
  role: role,
  fileName: 'saved.$role',
  mimeType: role == 'main' ? 'image/jpeg' : 'video/mp4',
  downloadedAt: 100,
  expectedSize: 12,
  uploadedBytes: 12,
  state: DriveBackupState.done,
  driveFileId: id ?? role,
);

void main() {
  test('only confirmed queue entries promise another backup', () {
    expect(
      freeSpaceSkipReasonLabel(FreeSpaceSkipReason.cloudTrashed, requeued: true),
      '云端备份已移入回收站，已保留本机文件并重新备份',
    );
    expect(
      freeSpaceSkipReasonLabel(FreeSpaceSkipReason.cloudNotFound, requeued: true),
      '暂时无法找到云端备份，已保留本机文件并重新备份',
    );
  });

  test('missing pair IDs from one save preserve both roles without an XMP prompt', () async {
    final record = fixture();
    final video = record.files.last;
    expect(DriveBackupCoordinator.assetIdForFile(record, video), 'xhs:sample#1:live_video');
    final ids = await enqueueRestoreGroups(
      [(record, record.files.first)],
      confirmMissingXmp: () async => fail('unexpected prompt'),
      enqueue: (rows) async {
        expect(rows.map((row) => row['role']), ['main', 'live_video']);
        expect(rows.every((row) => row['live'] == true && row['expectXmp'] != true), isTrue);
        return ['a', 'b'];
      },
    );
    expect(ids, ['a', 'b']);
  });

  test('conflicting IDs and unrelated downloads never degrade to a single restore', () async {
    for (final record in [
      fixture(imagePair: 'a', videoPair: 'b'),
      fixture(savedAt: 1000000),
      fixture(imagePair: 'a')..files.removeLast(),
    ]) {
      await expectLater(
        enqueueRestoreGroups(
          [(record, record.files.first)],
          confirmMissingXmp: () async => fail('unexpected prompt'),
          enqueue: (_) async => fail('ambiguous group entered queue'),
        ),
        throwsA(isA<PlatformException>().having((e) => e.code, 'reason', 'pair_ambiguous')),
      );
    }
  });

  for (final accept in [false, true]) {
    test('known unavailable XMP requires consent, accept=$accept', () async {
      final record = fixture(path: 'Download/EasySave/');
      var calls = 0;
      var prompts = 0;
      final ids = await enqueueRestoreGroups(
        [(record, record.files.last)],
        confirmMissingXmp: () async {
          prompts++;
          return accept;
        },
        enqueue: (rows) async {
          calls++;
          expect(rows.every((row) => row['expectXmp'] == true), isTrue);
          if (calls == 1) {
            expect(rows.first['allowMissingXmp'], isNull);
            throw PlatformException(code: 'xmp_unavailable', details: DevLog.shortHash('xhs:sample#1'));
          }
          expect(rows.every((row) => row['allowMissingXmp'] == true), isTrue);
          return ['a', 'b'];
        },
      );
      expect(prompts, 1);
      expect(calls, accept ? 2 : 1);
      expect(ids, accept ? ['a', 'b'] : null);
    });
  }

  test('release requires distinct complete bindings and all known sidecars', () {
    final jobs = <String, DriveUploadJobStatus>{};
    Map<String, String> blockers(HistoryRecord r) =>
        FreeSpaceService.recoveryBlockers(r, 1, (key) => jobs[key], (_) => false);
    final pair = fixture(path: 'Pictures/EasySave/');
    final signed = fixture(path: 'Download/EasySave/');
    jobs['xhs:sample#1:main'] = job('main');
    expect(blockers(pair), contains('xhs:sample#1:live_video'));
    jobs['xhs:sample#1:live_video'] = job('live_video', id: 'main');
    expect(blockers(pair), isNotEmpty);
    jobs['xhs:sample#1:live_video'] = job('live_video');
    expect(blockers(pair), isEmpty);
    expect(blockers(signed), contains('xhs:sample#1:xmp'));
    jobs['xhs:sample#1:xmp'] = job('xmp');
    expect(blockers(signed), isEmpty);
    expect(blockers(fixture(imagePair: 'a', videoPair: 'b')), isNotEmpty);
  });

  test('missing records or inaccessible files do not imply deletion', () {
    for (final code in ['binding_missing', 'cloud_missing', 'cloud_missing_state',
      'remote_unavailable', 'missing_md5', 'missing_size', 'live_video_missing']) {
      expect(restoreRejectionMessage(code), isNot(contains('已删除')));
    }
  });
}
