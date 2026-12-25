import 'dart:convert';

import 'package:easysave/metadata/metadata_service.dart';
import 'package:easysave/services/download_manager.dart';
import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/history_relink_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _post = 'f59df186000000000000aaaa';
const _other = '0b0b0b0b000000000000aaaa';

AssetEntity _asset(String id, {bool video = false}) => AssetEntity(
  id: id,
  typeInt: (video ? AssetType.video : AssetType.image).index,
  width: 100,
  height: 100,
  title: 'file_$id.${video ? 'mp4' : 'jpg'}',
  relativePath: 'Pictures/EasySave/',
);

XmpProvenance _prov(
  String postId,
  int? index, {
  String platform = 'xhs',
  int savedAt = 1700000000000,
}) => XmpProvenance(
  schema: 'easysave',
  assetId: 'asset-$postId-$index',
  sourceId: postId,
  platform: platform,
  itemIndex: index,
  itemCount: 5,
  capturedAt: DateTime.fromMillisecondsSinceEpoch(savedAt),
  metadataDate: DateTime.fromMillisecondsSinceEpoch(savedAt),
  capturedBy: 'EasySave/1.19.0',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HistoryDb db;
  final locator = GalleryLocatorService.instance;
  final service = HistoryRelinkService.instance;
  late Map<String, XmpProvenance?> album;
  late int reads;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  void setAlbum(Map<AssetEntity, XmpProvenance?> files) {
    album = {for (final e in files.entries) e.key.id: e.value};
    locator.setScannedForTesting(
      scanned: true,
      permission: PermissionState.authorized,
      assets: files.keys.toList(),
    );
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    HistoryDb.resetInstanceForTesting();
    locator.resetForTesting();
    DownloadManager.instance.clearBatchesForTesting();
    db = await HistoryDb.instance();
    await db.clear();
    reads = 0;
    locator.presenceProbeForTesting = (_) async => true;
    service.provenanceForTesting = (asset) async {
      reads++;
      return album[asset.id];
    };
  });

  tearDown(() {
    service.provenanceForTesting = null;
    DownloadManager.instance.clearBatchesForTesting();
    HistoryDb.resetInstanceForTesting();
    locator.resetForTesting();
  });

  Future<void> addPost(
    String postId, {
    List<HistoryFile> files = const [],
    List<String> types = const ['image', 'image', 'image', 'image', 'image'],
  }) => db.upsert(
    HistoryRecord(
      platform: 'xhs',
      postId: postId,
      title: 'Post',
      postUrl: 'https://www.xiaohongshu.com/explore/$postId',
      fileCount: files.length,
      createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
      itemsJson: jsonEncode([
        for (final t in types)
          {'type': t, 'url': 'https://x.test/a.jpg', 'videoUrl': 'https://x.test/a.mp4'},
      ]),
      files: files,
    ),
    source: 'download',
  );

  Future<HistoryRecord> read(String postId) async =>
      (await db.getByPostId(postId, platform: 'xhs'))!;

  HistoryFile row(FileStatus status, {String? mediaId}) => HistoryFile(
    filename: 'a.jpg',
    savedAt: 1,
    mediaId: mediaId,
    itemIndex: 1,
    isImage: true,
    status: status,
  );

  test('an affected post gets all of its files back', () async {
    await addPost(_post);
    setAlbum({
      for (var i = 5; i >= 1; i--) _asset('$i'): _prov(_post, i),
      _asset('90'): _prov(_other, 1),
      _asset('91'): null,
    });

    final result = await service.run(db: db);

    expect(result.checked, 1);
    expect(result.repaired, 1);
    expect(result.files, 5);
    final record = await read(_post);
    expect(record.fileCount, 5);
    expect(record.files.map((f) => f.mediaId), ['1', '2', '3', '4', '5']);
    expect(record.files.map((f) => f.itemIndex), [1, 2, 3, 4, 5]);
    expect(record.files.every(isSavedHistoryFile), isTrue);
    expect(record.createdAt.millisecondsSinceEpoch, 1700000000000);
    // Nothing is created for the other post found in the album.
    expect(await db.getByPostId(_other), isNull);
    expect((await service.run(db: db)).checked, 0);
  });

  test('a Live photo gets both halves', () async {
    await addPost(_post, types: ['live']);
    setAlbum({
      _asset('1'): _prov(_post, 1),
      _asset('2', video: true): _prov(_post, 1),
    });
    expect((await service.run(db: db)).files, 2);
    expect((await read(_post)).files.map((f) => f.isImage), [true, false]);
  });

  test('only a file proven to belong to the post is linked', () async {
    await addPost(_post);
    setAlbum({
      _asset('1'): null,
      _asset('2'): _prov(_other, 2),
      _asset('3'): _prov(_post, 3, platform: 'instagram'),
      _asset('4'): _prov(_post, null),
      _asset('5'): _prov(_post, 6),
      _asset('6', video: true): _prov(_post, 1),
      _asset('7'): _prov(_post, 2),
    });
    // The last file is right, but the album no longer holds it.
    locator.presenceProbeForTesting = (id) async => id != '7';

    final result = await service.run(db: db);

    expect(result.repaired, 0);
    expect(result.unmatched, 1);
    expect((await read(_post)).files, isEmpty);
  });

  test('a file another post links is left alone', () async {
    await addPost(_post);
    await addPost(_other, files: [row(FileStatus.found, mediaId: '1')]);
    setAlbum({_asset('1'): _prov(_post, 1)});
    expect((await service.run(db: db)).repaired, 0);
    expect((await read(_other)).files.single.mediaId, '1');
  });

  test('the first saved copy stands for an item', () async {
    await addPost(_post, types: ['image']);
    setAlbum({
      _asset('2'): _prov(_post, 1, savedAt: 1700000009000),
      _asset('1'): _prov(_post, 1),
    });
    await service.run(db: db);
    expect((await read(_post)).files.single.mediaId, '1');
  });

  for (final status in [
    FileStatus.cloudOnly,
    FileStatus.deleted,
    FileStatus.notFound,
  ]) {
    test('a post with a ${status.name} row is not affected', () async {
      await addPost(_post, files: [row(status)]);
      setAlbum({_asset('1'): _prov(_post, 1)});
      expect((await service.run(db: db)).checked, 0);
      expect((await read(_post)).files.single.status, status);
      expect(reads, 0);
    });
  }

  test('a running download is not touched', () async {
    await addPost(_post);
    setAlbum({_asset('1'): _prov(_post, 1)});
    DownloadManager.instance.setBatchForTesting(
      DownloadBatch(
        batchId: 'running',
        album: 'EasySave',
        postUrl: 'https://www.xiaohongshu.com/explore/$_post',
        platform: 'xhs',
        postId: _post,
        pipeline: DownloadBatch.pipelineTransfer,
        jobs: [
          DownloadJob(
            key: 'k',
            label: '1',
            filename: 'a.jpg',
            urls: const ['https://x.test/a.jpg'],
            isImage: true,
            itemIndex: 1,
          ),
        ],
      ),
    );
    expect((await service.run(db: db)).checked, 0);
    expect((await read(_post)).files, isEmpty);
  });

  test('a complete check without a match is not repeated', () async {
    await addPost(_post);
    setAlbum({_asset('1'): null});
    expect((await service.run(db: db)).unmatched, 1);
    expect(reads, 1);
    expect((await service.run(db: db)).checked, 0);
    expect(reads, 1);
  });

  test('an unreadable file or missing access is tried again later', () async {
    await addPost(_post);
    setAlbum({_asset('1'): _prov(_post, 1)});
    service.provenanceForTesting = (_) async => throw StateError('io');
    expect((await service.run(db: db)).readFailures, 1);

    locator.hasAccessForTesting = false;
    expect((await service.run(db: db)).unmatched, 1);
    locator.hasAccessForTesting = null;

    service.provenanceForTesting = (asset) async => album[asset.id];
    expect((await service.run(db: db)).repaired, 1);
  });

  test('a record that got files during the scan is not overwritten', () async {
    await addPost(_post);
    final id = (await read(_post)).id!;
    await addPost(_post, files: [row(FileStatus.found, mediaId: '55')]);
    expect(
      await db.relinkMissingFiles(id, [row(FileStatus.found, mediaId: '1')]),
      isFalse,
    );
    expect((await read(_post)).files.single.mediaId, '55');
  });
}
