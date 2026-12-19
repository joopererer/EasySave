import 'package:easysave/core/dev_log.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('DevLog.scrub', () {
    test('keeps only the host of a url', () {
      final out = DevLog.scrub(
        'parse https://www.xiaohongshu.com/explore/abc123?xsec_token=SECRET',
      );
      expect(out, 'parse www.xiaohongshu.com');
      expect(out, isNot(contains('abc123')));
      expect(out, isNot(contains('xsec_token')));
      expect(out, isNot(contains('SECRET')));
    });

    test('redacts cookie values', () {
      final out = DevLog.scrub('Cookie: web_session=abc123; other=1');
      expect(out, isNot(contains('abc123')));
      expect(out, contains('<redacted>'));
    });

    test('redacts multi-value cookie and set-cookie headers entirely', () {
      final cookie = DevLog.scrub(
        'Cookie: a1=SECRET1; web_session=SECRET2; other=SECRET3',
      );
      expect(cookie, 'Cookie: <redacted>');
      expect(cookie, isNot(contains('SECRET1')));
      expect(cookie, isNot(contains('SECRET2')));
      expect(cookie, isNot(contains('SECRET3')));

      final setCookie = DevLog.scrub(
        'Set-Cookie: session=TOKEN; Path=/; HttpOnly; Secure',
      );
      expect(setCookie, 'Set-Cookie: <redacted>');
      expect(setCookie, isNot(contains('TOKEN')));
      expect(setCookie, isNot(contains('Path')));
    });

    test('redacts authorization headers and bearer tokens', () {
      final out = DevLog.scrub('authorization: Bearer eyJhbGciOi.J9.sig');
      expect(out, isNot(contains('eyJhbGciOi')));
      expect(out, contains('<redacted>'));
    });

    test('redacts token-ish key=value pairs', () {
      // Only the names on the sensitive-key pattern are scrubbed. `share_id`
      // is intentionally NOT on the list — when it appears inside log messages
      // as a diagnostic id, callers want to see it. The URL-scrubbing pass
      // strips it from logged *URLs*; that's the privacy guarantee for
      // share_id, not a blanket replacement in free text.
      final out = DevLog.scrub('xsec_token=abc share_id=def');
      expect(out, isNot(contains('abc')));
      expect(out, contains('<redacted>'));
      expect(out, contains('share_id=def'));
    });

    test('hashes the post and preserves batch diagnostics', () {
      const msg = 'batch start id=background-123 source=background post=abc123';
      final clean = DevLog.scrub(msg);
      expect(clean, 'batch start id=background-123 source=background post=${DevLog.shortHash('abc123')}');
      expect(clean, isNot(contains('abc123')));
    });

    test('redacts a url inside an exception message', () {
      final out = DevLog.scrub(
        'failed: java.io.IOException: https://cdn.example.com/a.jpg?token=zzz',
      );
      expect(out, contains('cdn.example.com'));
      expect(out, isNot(contains('/a.jpg')));
      expect(out, isNot(contains('token=zzz')));
    });
  });
}
