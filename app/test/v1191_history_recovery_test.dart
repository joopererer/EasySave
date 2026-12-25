import 'package:easysave/services/gallery_locator_service.dart';
import 'package:easysave/services/history_db.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _postId = 'cac3c324000000000000aaaa';

HistoryFile _file(
  int index, {
  String? mediaId,
  bool isImage = true,
  FileStatus status = FileStatus.found,
}) => HistoryFile(
  filename: '${_postId}_$index.${isImage ? 'jpg' : 'mp4'}',
  savedAt: 1700000000000,
  mediaId: mediaId ?? '${100 + index}',
  itemIndex: index,
  isImage: isImage,
  status: status,
  rowVer: 'download',
);

HistoryRecord _record(List<HistoryFile> files, {String? downloadError}) =>
    HistoryRecord(
      platform: 'xhs',
      postId: _postId,
      title: 'Post',
      postUrl: 'https://www.xiaohongshu.com/explore/$_postId',
      fileCount: files.length,
      createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
      files: files,
      downloadError: downloadError,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HistoryDb db;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    HistoryDb.resetInstanceForTesting();
    GalleryLocatorService.instance.resetForTesting();
    db = await HistoryDb.instance();
    await db.clear();
  });

  tearDown(() {
    HistoryDb.resetInstanceForTesting();
    GalleryLocatorService.instance.resetForTesting();
  });

  Future<List<HistoryFile>> recover(
    List<HistoryFile> incoming, {
    Future<bool> Function(String)? probe,
    String? downloadError,
  }) async {
    await db.upsert(
      _record(incoming, downloadError: downloadError),
      source: 'download-recovery',
      isMediaPresent: probe,
    );
    final stored = await db.getByPostId(_postId, platform: 'xhs');
    expect(stored!.fileCount, stored.files.where(isSavedHistoryFile).length);
    return stored.files;
  }

  group('a repeated recovery write never shrinks the stored file rows', () {
    final probes = <String, Future<bool> Function(String)?>{
      'album not readable': null,
      'files present': (_) async => true,
      'files not found': (_) async => false,
    };
    for (final MapEntry(key: name, value: probe) in probes.entries) {
      test('same media ids, $name', () async {
        final rows = [for (var i = 1; i <= 5; i++) _file(i)];
        await db.upsert(_record(rows), source: 'download');

        final files = await recover(rows, probe: probe);

        expect(files.map((f) => f.mediaId), ['101', '102', '103', '104', '105']);
        expect(files.every(isSavedHistoryFile), isTrue);
      });
    }

    test('a shorter list keeps the rows it does not mention', () async {
      await db.upsert(
        _record([for (var i = 1; i <= 5; i++) _file(i)]),
        source: 'download',
      );
      final files = await recover([_file(2), _file(4)]);
      expect(files.map((f) => f.mediaId), ['101', '102', '103', '104', '105']);
    });

    test('an empty list keeps every row and adds no download error', () async {
      await db.upsert(_record([_file(1), _file(2)]), source: 'download');
      final files = await recover(const [], downloadError: '下载失败');
      expect(files, hasLength(2));
      final stored = await db.getByPostId(_postId, platform: 'xhs');
      expect(stored!.downloadError, isNull);
    });

    test('a Live photo keeps both halves', () async {
      final rows = [_file(1, mediaId: '1'), _file(1, mediaId: '2', isImage: false)];
      await db.upsert(_record(rows), source: 'download');
      final files = await recover(rows, probe: (_) async => true);
      expect(files.map((f) => f.mediaId), ['1', '2']);
    });

    test('freed and deleted rows with the same media id stay', () async {
      await db.upsert(
        _record([
          _file(1, status: FileStatus.cloudOnly),
          _file(2, status: FileStatus.deleted),
        ]),
        source: 'download',
      );
      final files = await recover([_file(1), _file(2)], probe: (_) async => true);
      expect(files.map((f) => f.status), [
        FileStatus.cloudOnly,
        FileStatus.deleted,
      ]);
    });
  });

  test('recovery still replaces a missing row with a confirmed file', () async {
    await db.upsert(
      _record([_file(1, mediaId: 'old', status: FileStatus.notFound)]),
      source: 'download',
    );
    final files = await recover(
      [_file(1, mediaId: 'new')],
      probe: (id) async => id == 'new',
    );
    expect(files.single.mediaId, 'new');
    expect(files.single.status, FileStatus.found);
  });

  test('one media id is never stored under two items', () async {
    await db.upsert(_record([_file(1, mediaId: '7')]), source: 'download');
    final files = await recover([_file(2, mediaId: '7')], probe: (_) async => true);
    expect(files, hasLength(1));
    expect(files.single.mediaId, '7');
  });
}
