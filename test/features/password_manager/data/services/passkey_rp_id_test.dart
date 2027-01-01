import 'package:flutter_test/flutter_test.dart';
import 'package:password_manager/features/password_manager/data/services/passkey_rp_id.dart';

void main() {
  test('public suffixes and ordinary domains, as Chrome sees them', () {
    const expected = {
      '': true,
      'com': true,
      'com.': true,
      'localhost': true,
      'co.uk': true,
      'com.au': true,
      'github.io': true,
      'pages.dev': true,
      'altervista.org': true,
      'example.com': false,
      'example.co.uk': false,
      'someone.github.io': false,
      'someone.altervista.org': false,
      'web.de': false,
      'id.me': false,
      't.co': false,
      // Wildcard rule `*.ck` with the exception `!www.ck`.
      'ck': true,
      'foo.ck': true,
      'a.foo.ck': false,
      'www.ck': false,
      'foo.kobe.jp': true,
      'city.kobe.jp': false,
      // Not on the list: a suffix of one label.
      'lan': true,
      'home.lan': false,
    };
    expect({
      for (final domain in expected.keys) domain: isPublicSuffixRpId(domain),
    }, expected);
  });
}
