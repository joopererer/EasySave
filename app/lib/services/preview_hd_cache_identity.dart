part of 'preview_hd_cache.dart';

String _digest(String value) => sha256.convert(utf8.encode(value)).toString();

class _HdIdentity {
  _HdIdentity(this.rule, String source, String variant)
    : sourceDigest = _digest(source),
      variantDigest = _digest(variant);

  final String rule;
  final String sourceDigest;
  final String variantDigest;

  String key(String platform, String postId, int index) => _digest(
    jsonEncode([
      'hd-key-v3',
      platform,
      postId,
      index,
      rule,
      sourceDigest,
      variantDigest,
    ]),
  );

  String get logFields =>
      'rule=$rule source_id=${sourceDigest.substring(0, 8)} variant=${variantDigest.substring(0, 8)}';

  factory _HdIdentity.of(String platform, String url) {
    final uri = Uri.tryParse(url);
    if (uri != null && uri.scheme == 'https' && uri.pathSegments.isNotEmpty) {
      final host = uri.host;
      bool under(String domain) => host == domain || host.endsWith('.$domain');
      if (platform == 'instagram' &&
          (under('cdninstagram.com') || under('fbcdn.net'))) {
        final file = uri.pathSegments.last;
        if (file.isNotEmpty) {
          return _HdIdentity(
            'ig_file',
            file,
            jsonEncode(uri.queryParametersAll['stp'] ?? const []),
          );
        }
      }
      if ((platform == 'xhs' || platform == 'xiaohongshu') &&
          (host.endsWith('.xhscdn.com') || host.endsWith('.xiaohongshu.com'))) {
        // Mirror extension/src/xhs.ts imageTokenOf. Keep processing separate
        // so a preview or a JPEG transcode can never stand in for the original.
        final styleAt = uri.path.indexOf('!');
        final bare = styleAt < 0 ? uri.path : uri.path.substring(0, styleAt);
        final style = styleAt < 0 ? '' : uri.path.substring(styleAt);
        final parts = bare.split('/').where((p) => p.isNotEmpty).toList();
        final signed =
            parts.length > 2 && RegExp(r'^[0-9a-f]{32}$').hasMatch(parts[1]);
        final token = parts.skip(signed ? 2 : 0).join('/');
        if (token.isNotEmpty) {
          // Keep unknown transforms verbatim, including order and repeats.
          const ephemeral = {
            'sign',
            'signature',
            'expires',
            'expire',
            'timestamp',
            'token',
            'x-signature',
            'x-expires',
          };
          final transforms = uri.query
              .split('&')
              .where(
                (part) =>
                    part.isNotEmpty &&
                    !ephemeral.contains(part.split('=').first.toLowerCase()),
              );
          return _HdIdentity(
            'xhs_token',
            token,
            jsonEncode([style, transforms.toList()]),
          );
        }
      }
    }
    return _HdIdentity('exact', url, '');
  }
}

// Bounded, per-engine diagnostics. No URL or parameter value is retained.
class _HdUrlHistory {
  final _recent = <String, (String, Map<String, String>)>{};
  static final _name = RegExp(r'^[a-zA-Z0-9_.-]{1,64}$');

  void observe(
    String platform,
    String postId,
    int index,
    String url,
    String shortKey,
  ) {
    final slot = _digest(jsonEncode([platform, postId, index]));
    final hash = _digest(url);
    final previous = _recent.remove(slot);
    if (previous != null && previous.$1 == hash) {
      _recent[slot] = previous;
      return;
    }
    final params = <String, String>{};
    Uri.tryParse(url)?.queryParametersAll.forEach((name, values) {
      if (_name.hasMatch(name)) params[name] = _digest(jsonEncode(values));
    });
    if (_recent.length >= 512) _recent.remove(_recent.keys.first);
    _recent[slot] = (hash, params);
    if (previous == null) return;
    final changed = {
      ...previous.$2.keys,
      ...params.keys,
    }.where((name) => previous.$2[name] != params[name]).toList()..sort();
    unawaited(
      DevLog.write(
        'PREVIEW',
        'hd_url_change key=$shortKey changed_params=${changed.isEmpty ? "-" : changed.join(",")}',
      ),
    );
  }
}
