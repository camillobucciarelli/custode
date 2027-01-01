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

  test('cuts long text without splitting a character', () {
    expect(displayText('x' * 64), 'x' * 64);
    final cut = displayText('😀' * 100);
    expect(cut.runes, hasLength(64));
    expect(cut, endsWith('😀…'));
  });
}
