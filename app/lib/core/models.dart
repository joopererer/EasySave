import 'media_request.dart';

// Unified parsing models shared by the XHS and Instagram parsers.
// Mirrors extension/src/*.ts; serialized forms match spec/fixtures expected
// JSON exactly (absent optional fields are omitted, like TS `undefined`).

/// Error codes from the spec error model.
abstract final class ParseErrorCode {
  static const loginRequired = 'LOGIN_REQUIRED';
  static const ageNotSet = 'AGE_NOT_SET';
  static const ageRestricted = 'AGE_RESTRICTED';
  static const protectedAccount = 'PROTECTED';
  static const privateOrUnavailable = 'PRIVATE_OR_UNAVAILABLE';
  /// The post exists but the media itself could not be extracted (e.g. only an
  /// OpenGraph cover was on a login-gated page); the user should re-login.
  static const mediaUnavailable = 'MEDIA_UNAVAILABLE';
  static const blocked = 'BLOCKED';
  static const invalidPage = 'INVALID_PAGE';
  static const postNotFound = 'POST_NOT_FOUND';
  /// The address carried no access token (`xsec_token`), so a 404 says nothing
  /// about whether the post exists.
  static const tokenRequired = 'TOKEN_REQUIRED';
  static const unsupportedUrl = 'UNSUPPORTED_URL';
  static const timeout = 'TIMEOUT';
  /// The site could not be reached. Reported by the App, never by a parser.
  static const network = 'NETWORK';
  static const regionRestricted = 'REGION_RESTRICTED';
}

class PostAuthor {
  PostAuthor({this.name, this.id});

  factory PostAuthor.fromJson(Map<String, dynamic> json) =>
      PostAuthor(name: json['name'] as String?, id: json['id'] as String?);

  final String? name;
  final String? id;

  Map<String, Object?> toJson() {
    final map = <String, Object?>{};
    if (name != null) map['name'] = name;
    if (id != null) map['id'] = id;
    return map;
  }
}

class MediaItem {
  MediaItem({
    required this.type,
    required this.url,
    this.isGif,
    this.videoUrl,
    this.posterUrl,
    this.thumbnailUrl,
    this.width,
    this.height,
    this.duration,
    this.fallbacks = const [],
    this.downloadOrder = const [],
    this.requestResources,
    this.localFilename,
    this.localVideoFilename,
  });

  factory MediaItem.fromJson(Map<String, dynamic> json) => MediaItem(
    requestResources: json['resources'] == null
        ? null
        : (json['resources'] as List)
              .map(
                (r) => MediaRequestResource.fromJson(
                  (r as Map).cast<String, dynamic>(),
                ),
              )
              .toList(),
    type: json['type'] as String? ?? 'image',
    url: json['url'] as String? ?? '',
    isGif: json['isGif'] as bool?,
    videoUrl: json['videoUrl'] as String?,
    posterUrl: json['posterUrl'] as String?,
    thumbnailUrl: json['thumbnailUrl'] as String?,
    width: json['width'] as num?,
    height: json['height'] as num?,
    duration: json['duration'] as num?,
    fallbacks:
        (json['fallbacks'] as List?)?.whereType<String>().toList() ?? const [],
    downloadOrder:
        (json['downloadOrder'] as List?)?.whereType<String>().toList() ??
        const [],
  );

  final String type;
  final String url;
  final bool? isGif;
  final String? videoUrl;

  /// Local history identifiers, never used as network request URLs.
  final String? localFilename;
  final String? localVideoFilename;

  /// Still-image cover for a video item (XHS `imageList[0]`). IG video
  /// items already carry the preview in `url`, so this stays null there.
  final String? posterUrl;
  final String? thumbnailUrl;
  final num? width;
  final num? height;

  /// Video length in seconds, from `video.capa.duration` (XHS) or
  /// `video_duration` (IG). Absent when the source provides none; the UI
  /// then shows a bare play badge.
  final num? duration;

  /// Alternate URLs for the same bytes (e.g. the pre-transform original).
  /// Never serialized: toJson must keep matching the spec fixtures exactly.
  final List<String> fallbacks;

  /// URLs to download, best first, when the parser ranks them (XHS images:
  /// original resolution first, preview variants never). Empty means the
  /// site's url/fallbacks order applies.
  final List<String> downloadOrder;

  /// v2 request declarations. Deliberately excluded from legacy/history/backup
  /// JSON; step 2 will persist task requirements separately, never Cookie values.
  final List<MediaRequestResource>? requestResources;

  /// Runtime-only stable thumbnail identity. Never part of parser/backup JSON.
  String? cachePostId;
  int? cacheItemIndex;

  Map<String, Object?> toJson() {
    final map = <String, Object?>{'type': type};
    if (isGif == true) map['isGif'] = true;
    map['url'] = url;
    if (videoUrl != null) map['videoUrl'] = videoUrl;
    if (posterUrl != null) map['posterUrl'] = posterUrl;
    if (thumbnailUrl != null) map['thumbnailUrl'] = thumbnailUrl;
    if (width != null) map['width'] = width;
    if (height != null) map['height'] = height;
    if (duration != null) map['duration'] = duration;
    // Fallbacks must survive the history round-trip: posts reopened from
    // history rebuild their items from this JSON, and without the backup
    // URLs a single slow CDN host hangs every cell.
    if (fallbacks.isNotEmpty) {
      map['fallbacks'] = fallbacks;
    }
    if (downloadOrder.isNotEmpty) map['downloadOrder'] = downloadOrder;
    return map;
  }
}

/// Unified output: { platform, id, url, author, title?, caption?,
/// publishedAt?, items }.
class AiLabel {
  const AiLabel({required this.text, required this.source});
  final String text;
  final String source;

  static AiLabel? fromJson(Object? value) {
    if (value is! Map) return null;
    final text = value['text'];
    final source = value['source'];
    if (text is! String ||
        text.trim().isEmpty ||
        (source != 'platform' && source != 'author'))
      return null;
    return AiLabel(text: text, source: source as String);
  }

  Map<String, Object?> toJson() => {'text': text, 'source': source};
}

class ParsedPost {
  ParsedPost({
    required this.platform,
    this.platformDisplayName,
    required this.id,
    required this.url,
    required this.author,
    required this.items,
    this.title,
    this.caption,
    this.publishedAt,
    this.aiLabel,
  }) {
    for (var index = 0; index < items.length; index++) {
      items[index].cachePostId = id;
      items[index].cacheItemIndex ??= index;
    }
  }

  factory ParsedPost.fromJson(Map<String, dynamic> json) => ParsedPost(
    platform: json['platform'] as String,
    id: json['id'] as String,
    url: json['url'] as String,
    author: json['author'] is Map
        ? PostAuthor.fromJson((json['author'] as Map).cast<String, dynamic>())
        : PostAuthor(),
    items: [
      if (json['items'] is List)
        for (final item in json['items'] as List)
          if (item is Map) MediaItem.fromJson(item.cast<String, dynamic>()),
    ],
    title: json['title'] as String?,
    caption: json['caption'] as String?,
    publishedAt: json['publishedAt'] as String?,
    aiLabel: AiLabel.fromJson(json['aiLabel']),
  );

  final String platform;

  /// Local display snapshot; excluded from parser/backup JSON.
  final String? platformDisplayName;
  final String id;
  final String url;
  final PostAuthor author;
  final List<MediaItem> items;
  final String? title;
  final String? caption;
  final String? publishedAt;
  final AiLabel? aiLabel;

  Map<String, Object?> toJson() {
    final map = <String, Object?>{
      'platform': platform,
      'id': id,
      'url': url,
      'author': author.toJson(),
    };
    if (title != null) map['title'] = title;
    if (caption != null) map['caption'] = caption;
    if (publishedAt != null) map['publishedAt'] = publishedAt;
    if (aiLabel != null) map['aiLabel'] = aiLabel!.toJson();
    map['items'] = [for (final item in items) item.toJson()];
    return map;
  }
}

class ParseError {
  ParseError({required this.code, required this.message});

  factory ParseError.fromJson(Map<String, dynamic> json) => ParseError(
    code: json['code'] as String? ?? ParseErrorCode.invalidPage,
    message: json['message'] as String? ?? '解析失败',
  );

  final String code;
  final String message;

  Map<String, Object?> toJson() => {'code': code, 'message': message};
}

class ResolvedVideo {
  ResolvedVideo({required this.url, this.width, this.height});

  final String url;
  final num? width;
  final num? height;
}

/// Mirrors the TS `{ ok, data? , error? }` result shape. `rawImages`
/// carries the untouched image entries for diagnostics only.
class ParseResult {
  ParseResult.ok(this.data, [List<RawImageEntry>? rawImages])
    : ok = true,
      error = null,
      rawImages = rawImages ?? const [];
  ParseResult.err(this.error) : ok = false, data = null, rawImages = const [];

  factory ParseResult.fromJson(Map<String, dynamic> json) {
    final ok = json['ok'] == true;
    if (ok) {
      final data = json['data'] is Map
          ? ParsedPost.fromJson((json['data'] as Map).cast<String, dynamic>())
          : null;
      return ParseResult.ok(data);
    } else {
      final error = json['error'] is Map
          ? ParseError.fromJson((json['error'] as Map).cast<String, dynamic>())
          : ParseError(code: ParseErrorCode.invalidPage, message: '解析失败');
      return ParseResult.err(error);
    }
  }

  final bool ok;
  final ParsedPost? data;
  final ParseError? error;
  final List<RawImageEntry> rawImages;
}

/// One raw image entry per note image, for diagnostics: the entry's own
/// keys plus every infoList rendition (scene + URL), so a "still
/// watermarked" report shows exactly what the server offered.
/// Never serialized into ParsedPost; only the diagnostics button reads it.
class RawImageEntry {
  RawImageEntry({required this.keys, required this.scenes});

  final List<String> keys;
  final List<RawScene> scenes;
}

class RawScene {
  RawScene({required this.scene, required this.url});

  final String scene;
  final String url;
}
