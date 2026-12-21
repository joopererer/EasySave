import 'dart:convert';
import 'dart:io';

import 'package:easysave/core/error_copy.dart';
import 'package:easysave/core/models.dart';
import 'package:easysave/services/parse_service.dart';
import 'package:easysave/services/signed_parser_manifest.dart';
import 'package:easysave/services/site_registry.dart';
import 'package:easysave/services/update_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

class _Client extends http.BaseClient {
  final requests = <http.BaseRequest>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request);
    return http.StreamedResponse(Stream.value(utf8.encode('{}')), 404);
  }
}

void main() {
  const host = 'cdn.syndication.twimg.com';
  const origin = 'https://platform.twitter.com';
  final x = SiteRegistry.builtinById('x')!;
  final signature =
      (jsonDecode(
                File(
                  '../spec/test-vectors/x-syndication-signature.json',
                ).readAsStringSync(),
              )
              as Map)['2135014788677976157']
          as Map;
  final signedUrl = Uri.https(host, '/tweet-result', {
    'id': '2135014788677976157',
    'lang': 'en',
    'token': '56bchf5jcqx',
    ...signature.cast<String, String>(),
  });
  Map<String, dynamic> request(Uri uri, [Map<String, String>? headers]) => {
    'url': uri.toString(),
    'headers': headers ?? {'Accept': 'application/json'},
  };

  test(
    'signed syndication GET adds the fixed Origin and never follows redirects',
    () async {
      expect(x.load['endpointTemplate'], contains('&{signature}'));
      expect(
        (x.load['headers'] as Map).keys.map((k) => '$k'.toLowerCase()),
        isNot(contains('origin')),
      );
      final client = _Client();
      final response = await fetchParserJson(
        x,
        request(signedUrl),
        client: client,
      );
      final sent = client.requests.single;
      expect(sent.url, signedUrl);
      expect(sent.url.queryParameters, containsPair('aky2p1', 'jo28vs3i9qko'));
      expect(sent.headers['origin'], origin);
      expect(sent.headers.containsKey('cookie'), isFalse);
      expect(sent.followRedirects, isFalse);
      expect(response.statusCode, 404);
    },
  );

  test('other paths, ports, hosts and sites never receive Origin', () async {
    final client = _Client();
    final cases = [
      (x, signedUrl.replace(path: '/tweet-result/')),
      (x, signedUrl.replace(path: '/other')),
      (x, signedUrl.replace(port: 8443)),
      (
        SiteDefinition({
          'id': 'x',
          'load': {'endpointTemplate': 'https://other.example/tweet-result'},
        }),
        Uri.https('other.example', '/tweet-result'),
      ),
      (
        SiteDefinition({
          'id': 'other',
          'load': {'endpointTemplate': signedUrl.toString()},
        }),
        signedUrl,
      ),
    ];
    for (final (site, uri) in cases) {
      await fetchParserJson(site, request(uri), client: client);
      expect(client.requests.last.headers.containsKey('origin'), isFalse);
      expect(client.requests.last.headers.containsKey('cookie'), isFalse);
    }
  });

  test(
    'module requests cannot override Origin or add session headers',
    () async {
      final client = _Client();
      for (final headers in [
        {'Origin': origin},
        {'oRiGiN': 'https://other.example'},
        {'Cookie': 'synthetic'},
      ]) {
        await expectLater(
          fetchParserJson(x, request(signedUrl, headers), client: client),
          throwsA(isA<ParseFailure>()),
        );
      }
      for (final uri in [
        signedUrl.replace(scheme: 'http'),
        signedUrl.replace(host: 'other.example'),
        signedUrl.replace(userInfo: 'synthetic'),
      ]) {
        await expectLater(
          fetchParserJson(x, request(uri), client: client),
          throwsA(isA<ParseFailure>()),
        );
      }
      expect(client.requests, isEmpty);
    },
  );

  test(
    'closed manifest schema accepts the signature template and rejects Origin on every site',
    () {
      final schema =
          jsonDecode(
                File(
                  'assets/parser/sites-manifest.schema.json',
                ).readAsStringSync(),
              )
              as Map;
      final payload =
          jsonDecode(
                File('assets/parser/builtin-manifest.json').readAsStringSync(),
              )
              as Map;
      final rule = (schema[r'$defs'] as Map)['payload'] as Map;
      validateManifestSchema(payload, rule, schema);
      for (final site in (payload['sites'] as List).cast<Map>()) {
        final load = site['load'] as Map;
        final original = load['headers'];
        load['headers'] = {...?original as Map?, 'Origin': origin};
        expect(
          () => validateManifestSchema(payload, rule, schema),
          throwsFormatException,
        );
        if (original == null) {
          load.remove('headers');
        } else {
          load['headers'] = original;
        }
      }
    },
  );

  test('exact parser error copy is preserved in the App', () {
    for (final (code, message) in [
      (ParseErrorCode.privateOrUnavailable, '帖子已删除或不可见'),
      (ParseErrorCode.privateOrUnavailable, '作者账号已被暂停'),
      (ParseErrorCode.postNotFound, '帖子不存在'),
      (ParseErrorCode.invalidPage, 'X 暂时无法返回帖子内容，请稍后重试'),
    ]) {
      expect(displayErrorMessage(code, message), message);
    }
  });

  test(
    'update diagnostics allow only known codes and never exception payloads',
    () {
      expect(
        parserUpdateErrorCode(
          'activate',
          const FormatException('parser_candidate'),
        ),
        'parser_candidate',
      );
      expect(
        parserUpdateErrorCode(
          'parser_download',
          const FormatException('parser_redirect_limit'),
        ),
        'parser_redirect_limit',
      );
      expect(
        parserUpdateErrorCode(
          'config',
          const FormatException('sites.xhs.load.terminalPages'),
        ),
        'sites.xhs.load.terminalPages',
      );
      expect(
        parserUpdateErrorCode(
          'state_read',
          const FormatException('synthetic private payload'),
        ),
        'parser_state',
      );
      expect(
        parserUpdateErrorCode(
          'manifest_verify',
          const FormatException('synthetic private payload'),
        ),
        'manifest_format',
      );
      expect(
        parserUpdateErrorCode(
          'activate',
          const FormatException('synthetic private payload'),
        ),
        'format',
      );
    },
  );
}
