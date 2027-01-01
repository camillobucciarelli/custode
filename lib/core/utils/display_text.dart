/// [value] made safe to show inside a sentence or a row that asks a question.
///
/// For text a web page chose, such as a passkey's user name. Line breaks,
/// control characters and blank look-alikes become one space, and invisible
/// formatting characters (bidi overrides above all) go, so the text cannot
/// draw outside its place. At most [maxLength] characters are kept.
///
/// Display only: never store or sign the result.
String displayText(String value, {int maxLength = 64}) {
  final clean = value.replaceAll(_invisible, '').replaceAll(_blank, ' ').trim();
  final runes = clean.runes;
  return runes.length <= maxLength
      ? clean
      : '${String.fromCharCodes(runes.take(maxLength - 1)).trimRight()}…';
}

final _invisible = RegExp(r'[\p{Cf}\p{Cs}\p{Co}]', unicode: true);

/// The code points at the end are letters or symbols that draw nothing.
final _blank = RegExp(
  r'[\p{Cc}\p{Z}\u115F\u1160\u2800\u3164\uFFA0]+',
  unicode: true,
);
