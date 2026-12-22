import 'package:easysave/core/dev_log.dart';
import 'package:easysave/core/models.dart';
import 'package:easysave/services/crash_report.dart';
import 'package:easysave/services/parse_service.dart';
import 'package:easysave/services/site_registry.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final site = SiteRegistry.builtinById('x')!;
  const url = 'https://x.com/i/status/1234567890123456789';
  Map<String, Object> failure(String message) => {
    'ok': false,
    'error': {'code': ParseErrorCode.privateOrUnavailable, 'message': message},
  };

  test('confirmed suspended account skips the logged-in retry', () {
    expect(sessionEntryUrl(site, url, failure('作者账号已被暂停')), isNull);
    expect(sessionEntryUrl(site, url, failure('帖子已删除或不可见')), url);
  });

  test(
    'structured business errors fail without reporting a parser mismatch',
    () {
      DevLog.resetRecentForTesting();
      expect(
        () => validateParserResult(failure('作者账号已被暂停'), site),
        throwsA(
          isA<ParseFailure>().having(
            (e) => e.code,
            'code',
            ParseErrorCode.privateOrUnavailable,
          ),
        ),
      );
      expect(
        DevLog.recentLines(20).join('\n'),
        isNot(contains('ParseMismatch')),
      );
      expect(
        () => validateParserResult({'ok': false, 'error': {}}, site),
        throwsA(isA<ParseFailure>()),
      );
      expect(DevLog.recentLines(20).join('\n'), contains('MODULE_ERROR'));
    },
  );

  test(
    'only the known framework image fallback is omitted from crash history',
    () {
      final stack = StackTrace.fromString(
        '#0      CdnImage._fetchBytes (package:easysave/widgets/shared.dart:454:5)',
      );
      FlutterErrorDetails details(
        Object error,
        String library,
        StackTrace frames,
      ) => FlutterErrorDetails(
        exception: error,
        library: library,
        stack: frames,
      );
      expect(
        CrashReport.isExpectedCdnImageFailure(
          details(
            StateError('all image urls failed'),
            'image resource service',
            stack,
          ),
        ),
        isTrue,
      );
      expect(
        CrashReport.isExpectedCdnImageFailure(
          details(
            StateError('all image urls failed'),
            'widgets library',
            stack,
          ),
        ),
        isFalse,
      );
      expect(
        CrashReport.isExpectedCdnImageFailure(
          details(StateError('other'), 'image resource service', stack),
        ),
        isFalse,
      );
      expect(
        CrashReport.isExpectedCdnImageFailure(
          details(
            StateError('all image urls failed'),
            'image resource service',
            StackTrace.fromString('#0      otherMethod (test.dart:1:1)'),
          ),
        ),
        isFalse,
      );
    },
  );
}
