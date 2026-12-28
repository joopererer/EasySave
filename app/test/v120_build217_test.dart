// v1.20 build 217: a site that cannot be reached is a network error. It used to
// be reported as a missing login, or as a short link nobody can resolve.

import 'dart:async';
import 'dart:io';

import 'package:easysave/background/background_entry.dart' as bg;
import 'package:easysave/core/dev_log.dart';
import 'package:easysave/core/error_copy.dart';
import 'package:easysave/core/models.dart';
import 'package:easysave/pages/parse_page.dart';
import 'package:easysave/services/history_db.dart';
import 'package:easysave/services/history_post_lookup.dart';
import 'package:easysave/services/network_status.dart';
import 'package:easysave/services/parse_service.dart';
import 'package:easysave/services/site_registry.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pump_until_ui.dart';

const _link =
    'https://www.xiaohongshu.com/explore/670f1a2b000000001e028b12?xsec_token=t';
const _offlineText = '网络不可用，请检查网络连接';
const _task = MethodChannel('easysave/bgtask');
const _connectivity = MethodChannel('easysave/connectivity');

TestDefaultBinaryMessenger get _messenger =>
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

/// A browser whose main frame either fails with [error] or loads a page that
/// asks for a login.
class _Browser extends InAppWebViewPlatform {
  WebResourceError? error;
  int created = 0;
  final hooks = <String>[];

  @override
  PlatformHeadlessInAppWebView createPlatformHeadlessInAppWebView(
    PlatformHeadlessInAppWebViewCreationParams params,
  ) {
    created++;
    return _View(params, this);
  }

  @override
  PlatformCookieManager createPlatformCookieManager(
    PlatformCookieManagerCreationParams params,
  ) => _Cookies(params);
}

class _Cookies extends PlatformCookieManager {
  _Cookies(super.params) : super.implementation();

  @override
  Future<List<Cookie>> getCookies({
    required WebUri url,
    @Deprecated('') PlatformInAppWebViewController? iosBelow11WebViewController,
    PlatformInAppWebViewController? webViewController,
  }) async => [];
}

class _View extends PlatformHeadlessInAppWebView {
  _View(super.params, this.browser) : super.implementation();

  final _Browser browser;

  @override
  Future<void> run() async {
    final controller = params.controllerFromPlatform!(_Controller(browser));
    final error = browser.error;
    if (error == null) {
      params.onLoadStop!(controller, WebUri(_link));
    } else {
      params.onReceivedError!(
        controller,
        WebResourceRequest(url: WebUri(_link), isForMainFrame: true),
        error,
      );
    }
  }

  @override
  Future<void> dispose() async {}
}

class _Controller extends PlatformInAppWebViewController {
  _Controller(this.browser)
    : super.implementation(
        const PlatformInAppWebViewControllerCreationParams(id: 'test'),
      );

  final _Browser browser;

  @override
  Future<WebUri?> getUrl() async => WebUri(_link);

  @override
  Future<dynamic> evaluateJavascript({
    required String source,
    ContentWorld? contentWorld,
  }) async {
    final hook = RegExp(
      r'moduleCall\("[^"]+","(\w+)"',
    ).firstMatch(source)?.group(1);
    if (hook != null) browser.hooks.add(hook);
    const login = {'code': 'LOGIN_REQUIRED', 'message': ''};
    return switch (hook) {
      'ready' => {'value': true},
      'account' => {
        'value': {'state': 'guest'},
      },
      'parsePage' => {
        'value': {'ok': false, 'error': login},
      },
      'classify' => {'value': login},
      _ => null,
    };
  }
}

/// What the system says about the network.
void _system({required bool connected, bool? online}) =>
    _messenger.setMockMethodCallHandler(
      _connectivity,
      (call) async => call.method == 'active'
          ? {'connected': connected, 'online': online ?? connected}
          : null,
    );

WebResourceError _error(WebResourceErrorType type, [String text = '']) =>
    WebResourceError(type: type, description: text);

Future<String> _codeOf(Future<Object?> parse) async {
  try {
    await parse;
  } on ParseFailure catch (failure) {
    return failure.code;
  }
  return 'OK';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late _Browser browser;

  setUp(() {
    SiteRegistry.useBuiltin();
    SharedPreferences.setMockInitialValues({});
    NetworkStatus.instance.resetForTesting();
    DevLog.resetRecentForTesting();
    InAppWebViewPlatform.instance = browser = _Browser();
    _system(connected: true);
  });
  tearDown(() {
    _messenger.setMockMethodCallHandler(_connectivity, null);
    NetworkStatus.instance.resetForTesting();
  });

  group('parsing', () {
    for (final type in [
      WebResourceErrorType.HOST_LOOKUP,
      WebResourceErrorType.CANNOT_CONNECT_TO_HOST,
      WebResourceErrorType.TIMEOUT,
      WebResourceErrorType.IO,
      WebResourceErrorType.FAILED_SSL_HANDSHAKE,
    ]) {
      test('a page that fails with $type is a network error', () async {
        browser.error = _error(type);
        final code = await _codeOf(
          parsePostOutcome(_link, source: 'share', forceRefresh: true),
        );
        expect(code, ParseErrorCode.network);
        expect(browser.created, 1);
        expect(browser.hooks, isEmpty, reason: 'the error page is not parsed');
        final log = DevLog.recentLines(100).join('\n');
        expect(log, contains('type=$type'));
        expect(log, contains('code=NETWORK'));
        expect(log, isNot(contains('LOGIN_REQUIRED')));
      });
    }

    test('errors without a type are told apart by their name', () {
      final unknown = WebResourceErrorType.UNKNOWN;
      expect(
        isNetworkPageError(_error(unknown, 'net::ERR_NETWORK_CHANGED')),
        isTrue,
      );
      for (final text in ['net::ERR_ABORTED', 'net::ERR_BLOCKED_BY_CLIENT']) {
        expect(isNetworkPageError(_error(unknown, text)), isFalse);
      }
      expect(
        isNetworkPageError(_error(WebResourceErrorType.TOO_MANY_REDIRECTS)),
        isFalse,
      );
    });

    test('a page that asks for a login still says so', () async {
      final code = await _codeOf(parsePostOutcome(_link, forceRefresh: true));
      expect(code, ParseErrorCode.loginRequired);
      expect(browser.hooks, contains('parsePage'));
    });

    test('a network the system has not validated is still tried', () async {
      _system(connected: true, online: false);
      final code = await _codeOf(parsePostOutcome(_link, forceRefresh: true));
      expect(code, ParseErrorCode.loginRequired);
      expect(browser.created, 1);
    });

    test('without a network no page is opened', () async {
      _system(connected: false);
      final watch = Stopwatch()..start();
      final code = await _codeOf(parsePostOutcome(_link, forceRefresh: true));
      expect(code, ParseErrorCode.network);
      expect(browser.created, 0);
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('request errors count as network errors, others do not', () {
      for (final error in <Object>[
        const SocketException('Failed host lookup'),
        const HttpException('Connection closed'),
        const HandshakeException('bad'),
        http.ClientException('reset'),
      ]) {
        expect(isNetworkError(error), isTrue, reason: '$error');
      }
      expect(isNetworkError(const FormatException()), isFalse);
      expect(isNetworkError(TimeoutException('slow')), isFalse);
    });
  });

  group('the background entries', () {
    late List<MethodCall> calls;

    setUp(() {
      calls = [];
      _messenger.setMockMethodCallHandler(_task, (call) async {
        calls.add(call);
        return null;
      });
      bg.backgroundParserInitForTesting = () async {};
      bg.backgroundDownloadsInitForTesting = () async {};
    });
    tearDown(() {
      bg.backgroundParserInitForTesting = null;
      bg.backgroundDownloadsInitForTesting = null;
      _messenger.setMockMethodCallHandler(_task, null);
    });

    Future<Map<Object?, Object?>> errorOf(String mode, String source) async {
      bg.backgroundEntry();
      await waitFor(
        () => calls.any((call) => call.method == 'ready'),
        description: 'the engine is ready',
      );
      unawaited(
        _messenger.handlePlatformMessage(
          _task.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('submit', {
              'mode': mode,
              'urls': [_link],
              'source': source,
            }),
          ),
          (_) {},
        ),
      );
      await waitFor(
        () => calls.any((call) => call.method == 'error'),
        description: 'the failure is reported',
      );
      return calls.firstWhere((call) => call.method == 'error').arguments
          as Map<Object?, Object?>;
    }

    for (final (name, mode, source) in [
      ('bubble', 'select', 'bubble'),
      ('share', 'select', 'share_choose'),
      ('tile', 'all', 'tile'),
    ]) {
      for (final connected in [false, true]) {
        test('$name reports a network error, connected=$connected', () async {
          _system(connected: connected);
          browser.error = _error(WebResourceErrorType.HOST_LOOKUP);
          final error = await errorOf(mode, source);
          expect(error['code'], ParseErrorCode.network);
          expect(error['message'], _offlineText);
          expect(browser.created, connected ? 1 : 0);
          expect('$calls', isNot(contains('登录')));
          expect('$calls', isNot(contains('LOGIN_REQUIRED')));
        });
      }

      test('$name still asks for a login that is needed', () async {
        final error = await errorOf(mode, source);
        expect(error['code'], ParseErrorCode.loginRequired);
      });
    }
  });

  group('the error card', () {
    Future<ParsePageState> open(WidgetTester tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: ParsePage(initializeServices: false)),
        ),
      );
      return tester.state<ParsePageState>(find.byType(ParsePage));
    }

    testWidgets('a parse without a network can be retried', (tester) async {
      _system(connected: false);
      await open(tester);
      await tester.enterText(find.byType(TextField), _link);
      await tester.tap(find.text('解析'));
      await pumpUntilUi(
        tester,
        description: 'the network error',
        ready: () => find.text(_offlineText).evaluate().isNotEmpty,
      );
      expect(find.text('重试'), findsOneWidget);
      expect(find.text('去登录'), findsNothing);
      expect(browser.created, 0);
    });

    testWidgets('the error of a background entry looks the same', (
      tester,
    ) async {
      final state = await open(tester);
      state.showExternalError(_link, ParseErrorCode.network, _offlineText);
      await tester.pump();
      expect(find.text(_offlineText), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(find.text('去登录'), findsNothing);

      state.showExternalError(_link, ParseErrorCode.loginRequired, null);
      await tester.pump();
      expect(find.text('去登录'), findsOneWidget);
      expect(errorCopyFor(ParseErrorCode.network).message, _offlineText);
    });
  });

  group('searching for a short link', () {
    const short = 'https://xhslink.com/a/217';
    late HistoryDb db;

    setUp(() async {
      HistoryDb.resetInstanceForTesting();
      db = await HistoryDb.instance(dbPath: ':memory:');
    });
    tearDown(HistoryDb.resetInstanceForTesting);

    Future<HistoryLookupIssue?> issueOf(Object error) async =>
        (await lookupHistoryPost(
          short,
          db,
          resolve: (_) async => throw error,
        )).issue;

    test('a site that cannot be reached needs a network', () async {
      for (final error in <Object>[
        const SocketException('Failed host lookup'),
        const HttpException('Connection closed'),
        const HandshakeException('bad'),
      ]) {
        expect(await issueOf(error), HistoryLookupIssue.offline);
      }
    });

    test('the system is asked, not the last known state', () async {
      _system(connected: false);
      expect(NetworkStatus.instance.online, isTrue);
      final lookup = await lookupHistoryPost(
        short,
        db,
        resolve: (_) async => fail('nothing may be opened'),
      );
      expect(lookup.issue, HistoryLookupIssue.offline);
    });

    test('a timeout depends on the network', () async {
      for (final error in <Object>[
        TimeoutException('slow'),
        const SocketException('HTTP connection timed out after 0:00:03'),
      ]) {
        _system(connected: true);
        expect(await issueOf(error), HistoryLookupIssue.unresolved);
        _system(connected: true, online: false);
        expect(await issueOf(error), HistoryLookupIssue.offline);
      }
    });

    test('an answer without a post is not a network error', () async {
      expect(
        await issueOf(const FormatException('短链跳转目标不受支持')),
        HistoryLookupIssue.unresolved,
      );
      final lookup = await lookupHistoryPost(
        short,
        db,
        resolve: (link) async => link,
      );
      expect(lookup.issue, HistoryLookupIssue.unresolved);
    });
  });
}
