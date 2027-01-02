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

/// Whether another KeePass app would replace part of [value] when the field is
/// copied or typed.
///
/// For a password, which cannot be rewritten like [siteFieldText] does: a brace
/// alone is fine, and so is a name no app knows. The names are those KeePass and
/// KeePassXC document, in any case, as KeePass reads them.
bool hasFieldPlaceholder(String value) => _placeholder.hasMatch(value);

final _placeholder = RegExp(
  r'\{(?:'
  r'TITLE|USERNAME|PASSWORD|PASSWORD_ENC|NOTES|UUID|TOTP|HMACOTP|TIMEOTP'
  r'|URL(?::(?:RMVSCM|WITHOUTSCHEME|SCM|SCHEME|HOST|PORT|PATH|QUERY'
  r'|FRAGMENT|USERINFO|USERNAME|PASSWORD))?'
  r'|DT_(?:UTC_)?(?:SIMPLE|YEAR|MONTH|DAY|HOUR|MINUTE|SECOND)'
  r'|DB_(?:PATH|DIR|NAME|BASENAME|EXT)'
  r'|GROUP(?:_SEL)?(?:_PATH|_NOTES)?'
  r'|APPDIR|ENV_DIRSEP|ENV_PROGRAMFILES_X86'
  r'|EDGE|FIREFOX|GOOGLECHROME|INTERNETEXPLORER|OPERA|SAFARI'
  r'|PICKFIELD|CLIPBOARD|(?:PICKCHARS|NEWPASSWORD)(?::[^}]*)?'
  r'|REF:[TUPANI]@[TUPANIO]:[^}]+'
  r'|(?:S|C|CMD|CLIPBOARD-SET|T-CONV|T-REPLACE-RX):[^}]+'
  r')\}'
  // KeePassXC takes the backslashes out of a field that is one escaped group.
  r'|^\\\{[^]*\\\}$',
  caseSensitive: false,
);
