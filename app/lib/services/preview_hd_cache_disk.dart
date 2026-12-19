part of 'preview_hd_cache.dart';

String _cacheName(FileSystemEntity entity) =>
    entity.path.split(Platform.pathSeparator).last.split('/').last;

final _cacheKeyPattern = RegExp(r'^[0-9a-f]{64}$');
final _generationPattern = RegExp(r'^g-[A-Za-z0-9_-]+$');
final _manifestPattern = RegExp(r'^([0-9]+)-(g-[A-Za-z0-9_-]+)\.json$');

class _CacheGeneration {
  const _CacheGeneration(this.keyDir, this.id, this.revision);

  final Directory keyDir;
  final String id;
  final int revision;

  String get key => _cacheName(keyDir);
  Directory get dir => Directory('${keyDir.path}/$id');
  File get payload => File('${dir.path}/payload.bin');
  File get access => File('${dir.path}/access');
  File get staging => File('${dir.path}/manifest.tmp');
  File get manifest => File('${keyDir.path}/$revision-$id.json');
  File get retired => File('${keyDir.path}/$id.retired');

  static _CacheGeneration? fromFile(Directory keyDir, File file) {
    final match = _manifestPattern.firstMatch(_cacheName(file));
    final revision = int.tryParse(match?.group(1) ?? '');
    if (revision == null || revision < 1) return null;
    return _CacheGeneration(keyDir, match!.group(2)!, revision);
  }
}

class _GenerationMeta {
  const _GenerationMeta({
    required this.bytes,
    required this.sha256Hex,
    required this.sourceDigest,
    required this.identityRule,
    required this.createdAt,
    required this.payloadModified,
    required this.payloadChanged,
    this.width,
    this.height,
    this.platform,
    this.postId,
    this.itemIndex,
    this.candidateHash,
  });

  final int bytes;
  final String sha256Hex;
  final String sourceDigest;
  final String identityRule;

  bool matches(_HdIdentity identity, String key) {
    // Low-level callers may supply a precomputed key without source metadata.
    if (identityRule == 'key') {
      return candidateHash == null && sourceDigest == key;
    }
    return identityRule == identity.rule &&
        sourceDigest == identity.sourceDigest;
  }

  final int createdAt;
  final int payloadModified;
  final int payloadChanged;
  final int? width;
  final int? height;
  final String? platform;
  final String? postId;
  final int? itemIndex;
  final String? candidateHash;

  String get previewFields =>
      'platform=${platform ?? '-'} postId=${postId == null ? '-' : DevLog.shortHash(postId!)} '
      'itemIndex=${itemIndex ?? -1} cand=${candidateHash ?? '-'}';

  PreviewHdEntry entry(_CacheGeneration generation) => PreviewHdEntry(
    key: generation.key,
    file: generation.payload,
    bytes: bytes,
    width: width,
    height: height,
  );

  Uint8List encode(_CacheGeneration generation) => utf8.encode(
    jsonEncode({
      'schema': 3,
      'sourceDigest': sourceDigest,
      'identityRule': identityRule,
      'key': generation.key,
      'payload': '${generation.id}/payload.bin',
      'bytes': bytes,
      'sha256': sha256Hex,
      'createdAt': createdAt,
      // Compact tuples keep the new identity fields within the disk budget.
      'stamp': [payloadModified, payloadChanged],
      'size': [width, height],
      if (candidateHash != null)
        'origin': [platform, postId, itemIndex, candidateHash],
    }),
  );

  static Future<_GenerationMeta?> read(_CacheGeneration generation) async {
    // Let transient I/O errors propagate without retiring an otherwise valid entry.
    final raw = await generation.manifest.readAsString();
    try {
      final json = jsonDecode(raw) as Map<String, dynamic>;
      final bytes = json['bytes'] as int;
      final digest = json['sha256'] as String;
      if (json['schema'] != 3) return null;
      final stamp = json['stamp'] as List;
      final size = json['size'] as List;
      final origin = json['origin'] as List?;
      if (stamp.length != 2 ||
          size.length != 2 ||
          (origin != null && origin.length != 4)) {
        return null;
      }
      final width = size[0] as int?;
      final height = size[1] as int?;
      if (json['key'] != generation.key ||
          json['payload'] != '${generation.id}/payload.bin' ||
          bytes <= 0 ||
          !_cacheKeyPattern.hasMatch(digest) ||
          ((width == null) != (height == null)) ||
          (width != null && (width <= 0 || height! <= 0))) {
        return null;
      }
      return _GenerationMeta(
        bytes: bytes,
        sha256Hex: digest,
        sourceDigest: json['sourceDigest'] as String,
        identityRule: json['identityRule'] as String,
        createdAt: json['createdAt'] as int,
        payloadModified: stamp[0] as int,
        payloadChanged: stamp[1] as int,
        width: width,
        height: height,
        platform: origin?[0] as String?,
        postId: origin?[1] as String?,
        itemIndex: origin?[2] as int?,
        candidateHash: origin?[3] as String?,
      );
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }
}

typedef _ValidatedPayload = ({
  int bytes,
  DateTime modified,
  DateTime changed,
  String digest,
});

class _PreviewHdDisk {
  _PreviewHdDisk(this.cache);

  static const _oldGenerationLimit = 2;
  static const _retirementGrace = Duration(minutes: 2);
  static const _validationMemoLimit = 128;

  final PreviewHdCache cache;
  final _validated = <String, _ValidatedPayload>{};
  final _lastAccessWrite = <String, DateTime>{};
  Future<Directory>? _rootFuture;
  Timer? _maintenance;
  DateTime? _maintenanceDue;

  DateTime get _now => cache.clockForTesting();

  void reset() {
    _rootFuture = null;
    _maintenance?.cancel();
    _maintenance = null;
    _maintenanceDue = null;
    _validated.clear();
    _lastAccessWrite.clear();
  }

  Future<Directory> _root() async {
    final future = _rootFuture ??= _init();
    try {
      return await future;
    } catch (_) {
      if (identical(_rootFuture, future)) _rootFuture = null;
      rethrow;
    }
  }

  Future<Directory> _init() async {
    final base =
        await (cache.cacheDirForTesting?.call() ?? getTemporaryDirectory());
    final root = Directory('${base.path}/preview_hd_v2');
    // Only the first migration needs immediate legacy cleanup. A second
    // engine opening v2 must not scan unrelated files before a hit.
    if (!await root.exists()) {
      await root.create(recursive: true);
      await _cleanLegacy(root.parent);
    }
    _scheduleMaintenance(const Duration(seconds: 1));
    return root;
  }

  void _scheduleMaintenance(Duration delay) {
    if (cache.cacheDirForTesting != null) return;
    final due = DateTime.now().add(delay);
    final pending = _maintenanceDue;
    if (pending != null && !due.isBefore(pending)) return;
    _maintenance?.cancel();
    _maintenanceDue = due;
    _maintenance = Timer(delay, () async {
      _maintenance = null;
      _maintenanceDue = null;
      try {
        await maintain();
      } on FileSystemException {
        _scheduleMaintenance(_retirementGrace);
      }
    });
  }

  Future<void> _cleanLegacy(Directory base) async {
    final legacy = Directory('${base.path}/preview_hd');
    if (await FileSystemEntity.type(legacy.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return;
    }
    final now = _now;
    try {
      await for (final entity in legacy.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = _cacheName(entity);
        if (name == 'index.json' ||
            name.startsWith('index.json.') ||
            name.endsWith('.img')) {
          await _deleteFile(entity);
        } else if (name.contains('.tmp.') ||
            RegExp(r'^[0-9a-f]{64}\.(bin|json)$').hasMatch(name)) {
          final age = now.difference((await entity.stat()).modified);
          final limit = name.contains('.tmp.')
              ? cache.tempMaxAgeForTesting
              : cache.maxAgeForTesting;
          if (age >= limit) {
            await _deleteFile(entity);
            if (await entity.exists()) _scheduleMaintenance(_retirementGrace);
          } else {
            _scheduleMaintenance(limit - age);
          }
        }
      }
    } on FileSystemException {
      // Legacy data is dispensable and is never consulted for v2 lookups.
    }
  }

  Future<List<_CacheGeneration>> _generations(Directory keyDir) async {
    final generations = <_CacheGeneration>[];
    try {
      await for (final file in keyDir.list(followLinks: false)) {
        if (file is! File) continue;
        final generation = _CacheGeneration.fromFile(keyDir, file);
        if (generation != null) generations.add(generation);
      }
    } on PathNotFoundException {
      return const [];
    }
    generations.sort((a, b) {
      final revision = b.revision.compareTo(a.revision);
      return revision != 0 ? revision : b.id.compareTo(a.id);
    });
    return generations;
  }

  Stream<Directory> _keys(Directory root) => root
      .list(followLinks: false)
      .where(
        (entity) =>
            entity is Directory &&
            _cacheKeyPattern.hasMatch(_cacheName(entity)),
      )
      .cast<Directory>();

  Future<PreviewHdLookupResult> lookup({
    required String platform,
    required String postId,
    required int itemIndex,
    required String candidateUrl,
  }) async {
    final candidate = PreviewHdCache.shortUrlHash(candidateUrl);
    final saveFields =
        'platform=$platform postId=${DevLog.shortHash(postId)} itemIndex=$itemIndex cand=$candidate';
    final identity = _HdIdentity.of(platform, candidateUrl);
    final key = identity.key(platform, postId, itemIndex);
    final miss = PreviewHdLookupResult(
      missReason: 'no_entry',
      saveFields: saveFields,
    );
    PreviewHdLookupResult result(String reason, [_GenerationMeta? meta]) =>
        PreviewHdLookupResult(
          missReason: reason,
          previewFields: meta?.previewFields ?? '-',
          saveFields: saveFields,
        );

    try {
      final root = await _root();
      final keyDir = Directory('${root.path}/$key');
      final generation = (await _generations(keyDir)).firstOrNull;
      if (generation == null) {
        return await _candidateMismatch(
              root,
              platform,
              postId,
              itemIndex,
              saveFields,
            ) ??
            miss;
      }
      if (await generation.retired.exists()) return miss;

      final meta = await _GenerationMeta.read(generation);
      await cache.onDiskStageForTesting?.call(
        PreviewHdCacheStage.beforeValidate,
        key,
      );
      final expired =
          meta != null &&
          _now.millisecondsSinceEpoch - meta.createdAt >=
              cache.maxAgeForTesting.inMilliseconds;
      final stat = await generation.payload.stat();
      final String? invalid;
      if (meta == null) {
        invalid = 'validate_failed';
      } else if (!meta.matches(identity, key)) {
        invalid = 'identity_mismatch';
      } else if (expired) {
        invalid = 'expired';
      } else if (stat.type != FileSystemEntityType.file ||
          stat.size != meta.bytes) {
        invalid = 'size_mismatch';
      } else if (!await _validate(generation, meta, stat)) {
        invalid = 'validate_failed';
      } else {
        invalid = null;
      }
      if (invalid != null) {
        await _withCacheLock(root, () => _retire(generation));
        return result(invalid, meta);
      }

      if (await generation.retired.exists() ||
          !await generation.manifest.exists()) {
        return miss;
      }
      await _touch(generation);
      return PreviewHdLookupResult(
        entry: meta!.entry(generation),
        previewFields: meta.previewFields,
        saveFields: saveFields,
      );
    } on PathNotFoundException {
      // An eviction or external cache cleanup raced the read.
      return miss;
    } catch (_) {
      // The cache is optional even when the path provider or its engine is
      // unavailable. Preview and download callers can continue without it.
      return result('lookup_error');
    }
  }

  Future<PreviewHdLookupResult?> _candidateMismatch(
    Directory root,
    String platform,
    String postId,
    int itemIndex,
    String saveFields,
  ) async {
    await for (final dir in _keys(root)) {
      final head = (await _generations(dir)).firstOrNull;
      if (head == null || await head.retired.exists()) continue;
      try {
        final meta = await _GenerationMeta.read(head);
        if (meta?.platform == platform &&
            meta?.postId == postId &&
            meta?.itemIndex == itemIndex) {
          return PreviewHdLookupResult(
            missReason: 'candidate_mismatch',
            previewFields: meta!.previewFields,
            saveFields: saveFields,
          );
        }
      } on FileSystemException {
        // Another key changing does not make this requested key unreadable.
      }
    }
    return null;
  }

  Future<bool> _validate(
    _CacheGeneration generation,
    _GenerationMeta meta,
    FileStat stat, {
    bool force = false,
  }) async {
    // At publication the digest and dimensions were read from this exact
    // flushed file. Rehash only if its filesystem fingerprint has changed.
    if (!force &&
        stat.modified.microsecondsSinceEpoch == meta.payloadModified &&
        stat.changed.microsecondsSinceEpoch == meta.payloadChanged) {
      return true;
    }
    final path = generation.payload.path;
    final stamp = (
      bytes: stat.size,
      modified: stat.modified,
      changed: stat.changed,
      digest: meta.sha256Hex,
    );
    if (!force && _validated.remove(path) == stamp) {
      _validated[path] = stamp;
      return true;
    }

    await cache.onDiskStageForTesting?.call(
      PreviewHdCacheStage.fullValidation,
      generation.key,
    );
    final file = generation.payload;
    final handle = await file.open();
    try {
      if (detectMediaContentType(await handle.read(32))?.isImage != true) {
        return false;
      }
    } finally {
      await handle.close();
    }
    if ((await sha256.bind(file.openRead()).first).toString() !=
        meta.sha256Hex) {
      return false;
    }
    if (meta.width != null) {
      final size = await readImageSize(file.path);
      if (size?.width != meta.width || size?.height != meta.height) {
        return false;
      }
    }
    final after = await file.stat();
    if (after.size != stat.size ||
        after.modified != stat.modified ||
        after.changed != stat.changed) {
      return false;
    }
    if (_validated.length >= _validationMemoLimit) {
      _validated.remove(_validated.keys.first);
    }
    _validated[path] = stamp;
    return true;
  }

  Future<void> _touch(_CacheGeneration generation) async {
    final path = generation.access.path;
    final now = _now;
    final last = _lastAccessWrite[path];
    if (last != null && now.difference(last) < const Duration(seconds: 1)) {
      return;
    }
    try {
      await generation.access.setLastModified(now);
      if (_lastAccessWrite.length >= _validationMemoLimit) {
        _lastAccessWrite.remove(_lastAccessWrite.keys.first);
      }
      _lastAccessWrite[path] = now;
    } on FileSystemException {
      // An access update is best effort and must never mutate a manifest or payload.
    }
  }

  Future<PreviewHdEntry?> store({
    required String key,
    required Uint8List bytes,
    String? platform,
    String? postId,
    int? itemIndex,
    String? candidateUrl,
  }) async {
    if (!_cacheKeyPattern.hasMatch(key) ||
        bytes.isEmpty ||
        bytes.length > cache.maxBytesForTesting ||
        detectMediaContentType(bytes)?.isImage != true) {
      return null;
    }

    final identity = candidateUrl == null
        ? null
        : _HdIdentity.of(platform ?? '', candidateUrl);
    if (identity != null &&
        platform != null &&
        postId != null &&
        itemIndex != null &&
        identity.key(platform, postId, itemIndex) != key) {
      return null;
    }
    final data = Uint8List.fromList(bytes);
    final root = await _root();
    final keyDir = Directory('${root.path}/$key');
    _CacheGeneration? stage;
    var published = false;
    try {
      final meta = await _withCacheLock(root, () async {
        await _sweep(root);
        await keyDir.create(recursive: true);
        final children = await keyDir.list(followLinks: false).toList();
        if (children
                .whereType<Directory>()
                .where((d) => _generationPattern.hasMatch(_cacheName(d)))
                .length >=
            _oldGenerationLimit + 1) {
          return null;
        }
        final dir = await keyDir.createTemp('g-');
        final generation = _CacheGeneration(keyDir, _cacheName(dir), 0);
        stage = generation;
        final created = _now;
        _GenerationMeta metadata(
          int? width,
          int? height,
          String digest,
          int modified,
          int changed,
        ) => _GenerationMeta(
          bytes: data.length,
          sha256Hex: digest,
          sourceDigest: identity?.sourceDigest ?? key,
          identityRule: identity?.rule ?? 'key',
          createdAt: created.millisecondsSinceEpoch,
          payloadModified: modified,
          payloadChanged: changed,
          width: width,
          height: height,
          platform: platform,
          postId: postId,
          itemIndex: itemIndex,
          candidateHash: candidateUrl == null
              ? null
              : PreviewHdCache.shortUrlHash(candidateUrl),
        );
        // Reserve the largest encoded fields before putting any bytes on disk.
        const maxDimension = 0xffffffff;
        const minTimestamp = -8640000000000000000;
        final overhead = metadata(
          maxDimension,
          maxDimension,
          '0' * 64,
          minTimestamp,
          minTimestamp,
        ).encode(generation).length;
        if (!await _makeRoom(root, key, data.length + overhead)) return null;
        await generation.payload.writeAsBytes(data, flush: true);
        final stat = await generation.payload.stat();
        if (stat.type != FileSystemEntityType.file ||
            stat.size != data.length) {
          return null;
        }
        final size = await readImageSize(generation.payload.path);
        final digest = (await sha256.bind(generation.payload.openRead()).first)
            .toString();
        final after = await generation.payload.stat();
        if (after.size != stat.size ||
            after.modified != stat.modified ||
            after.changed != stat.changed) {
          return null;
        }
        final hasSize = size != null && size.width > 0 && size.height > 0;
        final meta = metadata(
          hasSize ? size.width : null,
          hasSize ? size.height : null,
          digest,
          stat.modified.microsecondsSinceEpoch,
          stat.changed.microsecondsSinceEpoch,
        );
        final encoded = meta.encode(generation);
        await generation.staging.writeAsBytes(encoded, flush: true);
        await generation.access.create();
        await generation.access.setLastModified(created);
        return meta;
      });
      if (meta == null) return null;
      await cache.onDiskStageForTesting?.call(
        PreviewHdCacheStage.payloadStaged,
        key,
      );
      await cache.onDiskStageForTesting?.call(
        PreviewHdCacheStage.beforePublish,
        key,
      );
      return await _withCacheLock(root, () async {
        final existing = await _generations(keyDir);
        final generation = _CacheGeneration(
          keyDir,
          stage!.id,
          (existing.firstOrNull?.revision ?? 0) + 1,
        );
        await generation.staging.setLastModified(_now);
        await generation.staging.rename(generation.manifest.path);
        published = true;
        if (existing.isNotEmpty) _scheduleMaintenance(_retirementGrace);
        return meta.entry(generation);
      });
    } on FileSystemException {
      return null;
    } finally {
      final unfinished = stage;
      if (!published && unfinished != null) {
        try {
          await _withCacheLock(root, () => _removeData(unfinished));
        } on FileSystemException {
          _scheduleMaintenance(cache.tempMaxAgeForTesting);
        }
      }
    }
  }

  Future<int> _diskBytes(Directory root) async {
    var bytes = 0;
    await for (final entity in root.list(recursive: true, followLinks: false)) {
      if (entity is File) bytes += await entity.length();
    }
    return bytes;
  }

  Future<bool> _makeRoom(Directory root, String keepKey, int incoming) async {
    var total = await _diskBytes(root);
    final limit = cache.maxBytesForTesting;
    if (total + incoming <= limit) return true;
    final victims = <(_CacheGeneration, DateTime, int)>[];
    await for (final keyDir in _keys(root)) {
      if (_cacheName(keyDir) == keepKey) continue;
      final generations = await _generations(keyDir);
      final head = generations.firstOrNull;
      if (head == null || await head.retired.exists()) continue;
      final reclaimable =
          (await head.payload.stat()).size +
          (generations.length == 1 ? (await head.manifest.stat()).size : 0);
      victims.add((head, (await head.access.stat()).modified, reclaimable));
    }
    victims.sort((a, b) => a.$2.compareTo(b.$2));
    final reclaimable = victims.fold<int>(0, (sum, victim) => sum + victim.$3);
    if (total - reclaimable + incoming > limit) return false;
    for (final (victim, _, _) in victims) {
      await _retire(victim);
      total = await _diskBytes(root);
      if (total + incoming <= limit) return true;
    }
    return false;
  }

  Future<void> discardUndecodable(PreviewHdEntry entry) async {
    if (!_cacheKeyPattern.hasMatch(entry.key)) return;
    var check = 'missing';
    var retired = false;
    try {
      final root = await _root();
      final dir = Directory('${root.path}/${entry.key}');
      final candidates = await _generations(dir);
      final generation = candidates
          .where((g) => g.payload.path == entry.file.path)
          .firstOrNull;
      if (generation == null || await generation.retired.exists()) return;

      // Hash outside the capacity lock. A decoder error overrides both the
      // published fingerprint and any validation memo for this immutable file.
      try {
        final meta = await _GenerationMeta.read(generation);
        final stat = await generation.payload.stat();
        final valid =
            meta != null &&
            stat.type == FileSystemEntityType.file &&
            stat.size == meta.bytes &&
            await _validate(generation, meta, stat, force: true);
        check = valid ? 'valid' : 'invalid';
      } on FileSystemException {
        check = 'io_error';
      }
      // Valid bytes can still be unsupported by the platform decoder. Never
      // substitute the latest generation for the one the decoder observed.
      await _withCacheLock(root, () async {
        if (!await generation.manifest.exists() ||
            await generation.retired.exists()) {
          return;
        }
        await _retire(generation);
        retired = true;
      });
    } on FileSystemException {
      check = 'io_error';
    } finally {
      unawaited(
        DevLog.write(
          'PREVIEW',
          'hd_decode_failed key=${PreviewHdCache.shortHash(entry.key)} check=$check retired=$retired',
        ),
      );
    }
  }

  Future<void> _retire(_CacheGeneration generation) async {
    if (!await generation.manifest.exists()) return;
    await generation.retired.create();
    await _removeData(generation);
    final generations = await _generations(generation.keyDir);
    // Keep an unreadable head as a barrier until all its predecessors are gone.
    if (!await generation.dir.exists() &&
        (generations.firstOrNull?.id != generation.id ||
            generations.length == 1)) {
      await _deleteFile(generation.manifest);
      if (!await generation.manifest.exists()) {
        await _deleteFile(generation.retired);
      }
    }
    if (await generation.manifest.exists()) {
      _scheduleMaintenance(_retirementGrace);
    }
  }

  Future<void> _removeData(_CacheGeneration generation) async {
    _validated.remove(generation.payload.path);
    _lastAccessWrite.remove(generation.access.path);
    for (final file in [
      generation.payload,
      generation.staging,
      generation.access,
    ]) {
      await _deleteFile(file);
    }
    try {
      await generation.dir.delete();
    } on FileSystemException {
      // A file can still be open on Windows. The next sweep retries the same generation.
    }
  }

  Future<void> _deleteFile(File file) async {
    try {
      await file.delete();
    } on FileSystemException {
      // Missing entries and in-use files are safe to retry.
    }
  }

  Future<void> maintain() async {
    final root = await _root();
    final observed = <String>{};
    await for (final keyDir in _keys(root)) {
      for (final generation in await _generations(keyDir)) {
        observed.add(generation.manifest.path);
      }
    }
    await cache.onDiskStageForTesting?.call(
      PreviewHdCacheStage.maintenanceSnapshot,
      '',
    );
    await _withCacheLock(root, () => _sweep(root, observed: observed));
    await _cleanLegacy(root.parent);
  }

  Future<void> _sweep(Directory root, {Set<String>? observed}) async {
    final now = _now;
    await for (final keyDir in _keys(root)) {
      final generations = await _generations(keyDir);
      final committed = generations.map((g) => g.id).toSet();
      final children = await keyDir.list(followLinks: false).toList();
      for (final child in children.whereType<Directory>()) {
        final id = _cacheName(child);
        if (!_generationPattern.hasMatch(id) || committed.contains(id)) {
          continue;
        }
        final stage = _CacheGeneration(keyDir, id, 0);
        final access = await stage.access.stat();
        final created = access.type == FileSystemEntityType.file
            ? access.modified
            : (await child.stat()).modified;
        final age = now.difference(created);
        if (age >= cache.tempMaxAgeForTesting) {
          await _removeData(stage);
        } else {
          _scheduleMaintenance(cache.tempMaxAgeForTesting - age);
        }
      }
      for (var index = generations.length - 1; index >= 0; index--) {
        final generation = generations[index];
        if (observed != null && !observed.contains(generation.manifest.path)) {
          continue;
        }
        try {
          final retired = await generation.retired.exists();
          final reference = index == 0 ? generation : generations[index - 1];
          final age = now.difference(
            (await reference.manifest.stat()).modified,
          );
          final grace = index == 0 ? cache.maxAgeForTesting : _retirementGrace;
          if (retired || age >= grace) {
            await _retire(generation);
          } else if (index > 0) {
            _scheduleMaintenance(grace - age);
          }
        } on FileSystemException {
          _scheduleMaintenance(_retirementGrace);
        }
      }
      try {
        await keyDir.delete();
      } on FileSystemException {
        // Keep directories containing live, staged or still-in-use files.
      }
    }
  }
}

// POSIX record locks are process-wide; flock is tied to the open file
// description and therefore also serializes distinct Dart isolates. Windows
// byte-range locks already have that behavior. Closing the handle releases
// either lock even when a writer faults. The lock file is never unlinked.
final _posix = Platform.isAndroid
    ? DynamicLibrary.open('libc.so')
    : DynamicLibrary.process();
final _posixOpen = _posix
    .lookupFunction<
      Int Function(Pointer<Utf8>, Int),
      int Function(Pointer<Utf8>, int)
    >('open');
final _posixFlock = _posix
    .lookupFunction<Int Function(Int, Int), int Function(int, int)>('flock');
final _posixClose = _posix.lookupFunction<Int Function(Int), int Function(int)>(
  'close',
);

Future<T> _withCacheLock<T>(Directory root, Future<T> Function() action) async {
  if (!await root.exists()) await root.create(recursive: true);
  final lockFile = File('${root.path}/budget.lock');
  final watch = Stopwatch()..start();
  const interval = Duration(milliseconds: 4);
  const timeout = Duration(seconds: 15);
  if (Platform.isWindows) {
    final handle = await lockFile.open(mode: FileMode.append);
    try {
      while (true) {
        try {
          await handle.lock(FileLock.exclusive, 0, 1);
          break;
        } on FileSystemException catch (error) {
          if (error.osError?.errorCode != 33 || watch.elapsed >= timeout) {
            rethrow;
          }
          await Future<void>.delayed(interval);
        }
      }
      return await action();
    } finally {
      await handle.close();
    }
  }

  await lockFile.create();
  final nativePath = lockFile.path.toNativeUtf8();
  final fd = _posixOpen(nativePath, 0); // O_RDONLY
  malloc.free(nativePath);
  if (fd < 0) {
    throw FileSystemException('Cannot open cache budget lock', lockFile.path);
  }
  try {
    while (_posixFlock(fd, 6) != 0) {
      // LOCK_EX | LOCK_NB
      if (watch.elapsed >= timeout) {
        throw FileSystemException(
          'Cannot acquire cache budget lock',
          lockFile.path,
        );
      }
      await Future<void>.delayed(interval);
    }
    return await action();
  } finally {
    _posixClose(fd);
  }
}
