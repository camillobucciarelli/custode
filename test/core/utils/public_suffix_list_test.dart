import 'package:flutter_test/flutter_test.dart';
import 'package:password_manager/core/utils/public_suffix_list.dart';

void main() {
  test('ICANN and private suffixes', () {
    expect(registrableDomain('login.hp.de'), 'hp.de');
    expect(registrableDomain('hp.de'), 'hp.de');
    expect(registrableDomain('a.example.co.uk'), 'example.co.uk');
    expect(registrableDomain('co.uk'), isNull);
    expect(registrableDomain('github.io'), isNull);
    expect(registrableDomain('me.github.io'), 'me.github.io');
    expect(registrableDomain('s3.amazonaws.com'), isNull);
  });

  test('wildcard and exception rules', () {
    expect(registrableDomain('foo.ck'), isNull);
    expect(registrableDomain('a.foo.ck'), 'a.foo.ck');
    expect(registrableDomain('www.ck'), 'www.ck');
    expect(registrableDomain('a.www.ck'), 'www.ck');
    expect(registrableDomain('city.kobe.jp'), 'city.kobe.jp');
    expect(registrableDomain('foo.kobe.jp'), isNull);
  });

  test('internationalised suffixes in their punycode spelling', () {
    // The Chinese top-level and a suffix under a Norwegian one.
    expect(registrableDomain('xn--fiqs8s'), isNull);
    expect(registrableDomain('example.xn--fiqs8s'), 'example.xn--fiqs8s');
    expect(registrableDomain('xn--vler-qoa.xn--stfold-9xa.no'), isNull);
  });

  test('fails closed', () {
    for (final host in [
      '',
      'com',
      'localhost',
      'app.localhost',
      '192.168.1.1',
      '[::1]',
      'example.com.',
      'a..com',
      'host.internal',
    ]) {
      expect(registrableDomain(host), isNull, reason: host);
    }
  });
}
