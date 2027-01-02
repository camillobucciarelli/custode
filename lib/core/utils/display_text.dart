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

/// [value], chosen by a web page, made safe to store in a vault field.
///
/// Other KeePass apps expand `{PASSWORD}` or `{REF:P@I:…}` when a field is
/// copied or typed, custom fields included, so a page could have the user
/// paste another entry's password into it. Braces become parentheses, and no
/// placeholder can form. Characters XML cannot hold go: they would make the
/// file unreadable for those apps. Everything else is kept.
String siteFieldText(String value) =>
    value.replaceAll(_notXml, '').replaceAll('{', '(').replaceAll('}', ')');

/// An `otpauth://` URI with no placeholder in it, as [siteFieldText] does for
/// plain text. Percent-encoded braces mean the same in a URI, so the codes it
/// gives do not change.
String otpUriText(String uri) =>
    uri.replaceAll(_notXml, '').replaceAll('{', '%7B').replaceAll('}', '%7D');

final _notXml = RegExp(
  r'[\u0000-\u0008\u000B\u000C\u000E-\u001F\uD800-\uDFFF\uFFFE\uFFFF]',
  unicode: true,
);
