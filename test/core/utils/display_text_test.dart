import 'package:flutter_test/flutter_test.dart';
import 'package:password_manager/core/utils/display_text.dart';

void main() {
  test('keeps ordinary names in any script', () {
    for (final name in ['ada@example.com', 'Zoë Müller', '山田 太郎', 'محمد']) {
      expect(displayText(name), name);
    }
  });

  test('line breaks, controls and blanks become one space', () {
    expect(displayText('a\r\n\n\u0000\u2028\u00a0\u3164b\n'), 'a b');
    expect(displayText('\n\u3164\u200b'), isEmpty);
  });

  test('bidi and zero-width characters go', () {
    for (final code in [
      0x202a,
      0x202e,
      0x2066,
      0x2069,
      0x200f,
      0x061c,
      0xfeff,
    ]) {
      expect(displayText('a${String.fromCharCode(code)}b'), 'ab');
    }
  });

  test('a stored name cannot form a placeholder', () {
    for (final name in [
      '{PASSWORD}',
      'ada {REF:P@I:46C9B1FFBD4ABC4BBB260C6190BAD20C}',
      '{PASS\u200bWORD}{{URL}}',
      '{S:KPEX_PASSKEY_PRIVATE_KEY_PEM}',
      '{\u0000TITLE\u0001}',
      '{T-CONV:/{PASSWORD}/Raw/}',
      'a{',
      '}{',
    ]) {
      expect(siteFieldText(name), isNot(matches(RegExp('[{}]'))), reason: name);
    }
    expect(siteFieldText('{PASSWORD}'), '(PASSWORD)');
  });

  test('a password another KeePass app would change is told apart', () {
    for (final password in [
      '{TITLE}',
      'a{password}b',
      '{{USERNAME}',
      'x{URL:host}',
      '{DT_UTC_YEAR}',
      '{REF:P@I:46C9B1FFBD4ABC4BBB260C6190BAD20C}',
      '{ref:p@t:{TITLE}}',
      '{S:KPEX_PASSKEY_PRIVATE_KEY_PEM}',
      '{T-CONV:/a/Upper/}',
      '{t-replace-rx:/a/b/c/}',
      '{CMD:/id/O=1/}',
      '{C:x}',
      '{PICKCHARS}',
      '{PICKCHARS:Password:C=1}',
      '{TOTP}',
      r'\{abc\}',
    ]) {
      expect(hasFieldPlaceholder(password), isTrue, reason: password);
    }
  });

  test('braces alone do not make a placeholder', () {
    for (final password in [
      '{}',
      '}TITLE{',
      '{TITLE',
      'TITLE}',
      '{ TITLE }',
      '{TITLES}',
      '{MYPASSWORD}',
      '{URL:}',
      '{abc:def}',
      '{S:}',
      '{REF:X@I:a}',
      '{DT_NOW}',
      r'x\{abc\}',
      '(TITLE)',
      'k{9v]!x}2',
    ]) {
      expect(hasFieldPlaceholder(password), isFalse, reason: password);
    }
  });

  test('a stored name is otherwise the name', () {
    for (final name in [
      'ada@example.com',
      'O’Brien (work) [1] 100%',
      'Zoë\u202e 😀 👩\u200d💻',
      'محمد\u200cعلی',
      'x' * 512,
    ]) {
      expect(siteFieldText(name), name);
    }
    expect(siteFieldText('a\u0000\uD800\uFFFEb'), 'ab');
  });

  test('cuts long text without splitting a character', () {
    expect(displayText('x' * 64), 'x' * 64);
    final cut = displayText('😀' * 100);
    expect(cut.runes, hasLength(64));
    expect(cut, endsWith('😀…'));
  });
}
