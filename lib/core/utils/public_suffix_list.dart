/// Public Suffix List lookups. Pure Dart: the native host compiles it too.
library;

import 'public_suffix_list_data.dart';

/// The registrable domain (public suffix plus one label) of [asciiHost], a
/// canonical lower-case or punycode host without a trailing dot.
///
/// Null when there is none, which callers must treat as "shares nothing": the
/// host is itself a public suffix, has a single label or an empty one, is an IP
/// literal, or ends in a top-level name the list does not know.
String? registrableDomain(String asciiHost) {
  final labels = asciiHost.split('.');
  if (labels.length < 2 ||
      labels.any((label) => label.isEmpty) ||
      !_rules.topLevels.contains(labels.last)) {
    return null;
  }
  for (var i = 0; i < labels.length; i++) {
    final suffix = labels.sublist(i).join('.');
    if (_rules.exceptions.contains(suffix)) {
      return suffix;
    }
    if (_rules.exact.contains(suffix) ||
        _rules.wildcards.contains(labels.sublist(i + 1).join('.')) ||
        i == labels.length - 1) {
      return i == 0 ? null : labels.sublist(i - 1).join('.');
    }
  }
  return null;
}

/// Parsed on first use: top-level finals are lazy.
final _rules = _parse(publicSuffixListData);

({
  Set<String> exact,
  Set<String> wildcards,
  Set<String> exceptions,
  Set<String> topLevels,
})
_parse(String data) {
  final exact = <String>{};
  final wildcards = <String>{};
  final exceptions = <String>{};
  final topLevels = <String>{};
  for (final rule in data.split('\n')) {
    if (rule.isEmpty) {
      continue;
    }
    if (rule.startsWith('!')) {
      exceptions.add(rule.substring(1));
    } else if (rule.startsWith('*.')) {
      wildcards.add(rule.substring(2));
    } else {
      exact.add(rule);
    }
    topLevels.add(rule.substring(rule.lastIndexOf('.') + 1));
  }
  return (
    exact: exact,
    wildcards: wildcards,
    exceptions: exceptions,
    topLevels: topLevels,
  );
}
