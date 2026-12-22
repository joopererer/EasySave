import 'dart:convert';
import 'dart:io';

import 'package:easysave/services/signed_parser_manifest.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('dev App versions satisfy the same minimum release core', () {
    expect(compareAppVersions('1.19.0-dev', '1.19.0'), 0);
    expect(compareAppVersions('1.19.0-dev', '1.19.1'), lessThan(0));
    expect(compareAppVersions('1.19.0-dev+192', '1.19.0'), 0);
    expect(compareAppVersions('1.19.0-rc.2+192', '1.18.9'), greaterThan(0));
  });

  test(
    'the verified manifest evaluates development App capability correctly',
    () {
      final schema =
          jsonDecode(
                File(
                  'assets/parser/sites-manifest.schema.json',
                ).readAsStringSync(),
              )
              as Map<String, dynamic>;
      final payload =
          jsonDecode(
                File('assets/parser/builtin-manifest.json').readAsStringSync(),
              )
              as Map<String, dynamic>;
      final parser = File('assets/parser/parser.js').readAsBytesSync();
      payload['minAppVersion'] = '1.19.0';
      final compatible = SignedParserManifest.fromBuiltin(
        jsonEncode(payload),
        parser,
        schema,
      );
      expect(compatible.supportsApp('1.19.0-dev'), isTrue);
      expect(compatible.supportsApp('1.19.0-dev+192'), isTrue);
      payload['minAppVersion'] = '1.19.1';
      final newer = SignedParserManifest.fromBuiltin(
        jsonEncode(payload),
        parser,
        schema,
      );
      expect(newer.supportsApp('1.19.0-dev'), isFalse);
    },
  );

  test('malformed versions remain rejected', () {
    for (final version in [
      '1.19.bad',
      '1.19',
      '01.19.0',
      '1.19.0-',
      '1.19.0-dev..1',
      '1.19.0-dev+',
      '1.19.0-01',
      '1.19.0-dev+192!',
      '1.19.0-dev\n',
    ]) {
      expect(
        () => compareAppVersions(version, '1.19.0'),
        throwsFormatException,
        reason: version,
      );
    }
  });
}
