import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Spec 010, "Deferred adapter eligibility and evidence": no adapter ships
// without sanitized live evidence. Activated by the second provider (issue
// #296 T017).

const _evidenceRoot = 'specs/010-multi-cloud-storage/evidence';

/// Spec 010 gates the Google adapter, a refactor of the already shipped
/// backend, on characterization and QA instead of artifacts. It declares no
/// capability.
const _grandfathered = 'GoogleDriveStorageProvider';

/// Every other adapter in `lib`, with its provider id and the capabilities it
/// relies on. Dropbox enforces `expectedRevision`: `conditionalWrite`.
const _adapters = {
  'DropboxStorageProvider': (
    providerId: 'dropbox',
    capabilities: [
      VerifiedCapability(
        'conditionalWrite',
        '$_evidenceRoot/dropbox/2026-12-22-conditionalWrite.json',
        '2026-12-22T18:14:43Z',
      ),
    ],
  ),
};

/// The only form of a capability declaration spec 010 allows.
class VerifiedCapability {
  const VerifiedCapability(
    this.capability,
    this.artifactPath,
    this.observedAtUtc,
  );

  final String capability;
  final String artifactPath;
  final String observedAtUtc;
}

const _keys = {
  'schemaVersion',
  'providerId',
  'subject',
  'observedAtUtc',
  'result',
  'probeSummary',
  'counterProbes',
  'sanitized',
};

final _fileName = RegExp(
  r'^(\d{4}-\d{2}-\d{2})-(base_operations|single_file|conditionalWrite|'
  r'versionHistory|atomicCreateIfAbsent|changeNotification)\.json$',
);

/// What free text must never contain. A person's name cannot be recognized
/// here: that stays a matter of review.
final _forbidden = {
  'an email or handle': RegExp('@'),
  'a path or URL': RegExp(r'[/\\~]'),
  'a file name': RegExp(r'[^\s(]\.(kdbx|keyx?)\b', caseSensitive: false),
  'an account or object id': RegExp(
    r'\b(id|dbid|dbmid|ns|rev):[\w-]|\d{8,}',
    caseSensitive: false,
  ),
  'a credential': RegExp(
    r'\bsl\.[\w.-]{6,}|\bBearer\s|'
    'access_token|refresh_token|client_secret|app_secret|code_verifier',
    caseSensitive: false,
  ),
  // Tokens, keys, revisions, hashes and base64 bytes.
  'an opaque value': RegExp(
    r'[\w+=-]{32,}|'
    r'(?<![\w+=-])(?=[\w+=-]*\d)(?=[\w+=-]*[A-Za-z])[\w+=-]{9,}',
  ),
};

/// Why [files] (name to content, of one provider's evidence directory) do not
/// allow that provider to ship. Never quotes a value: CI logs are public.
List<String> evidenceProblems(
  String providerId,
  Map<String, String> files, [
  List<VerifiedCapability> capabilities = const [],
]) {
  final problems = <String>[];
  // The newest artifact of each subject is the one that counts.
  final latest = <String, ({String name, Map<String, Object?> json})>{};
  for (final name in files.keys.toList()..sort()) {
    final match = _fileName.firstMatch(name);
    if (match == null) {
      problems.add('$name: not <yyyy-mm-dd>-<subject>.json');
      continue;
    }
    final date = match.group(1)!;
    final subject = match.group(2)!;
    Object? json;
    try {
      json = jsonDecode(files[name]!);
    } on FormatException {
      json = null;
    }
    if (json is! Map<String, Object?> ||
        json.length != _keys.length ||
        !_keys.containsAll(json.keys)) {
      problems.add('$name: not an object with exactly the schema keys');
      latest.remove(subject);
      continue;
    }
    final summary = json['probeSummary'];
    final probes = json['counterProbes'];
    final texts = [summary, if (probes is List) ...probes];
    final textsValid =
        probes is List &&
        probes.isNotEmpty &&
        texts.every((t) => t is String && t.trim().isNotEmpty);
    final invalid = [
      if (json['schemaVersion'] != 1) 'schemaVersion',
      if (json['providerId'] != providerId) 'providerId',
      if (json['subject'] != subject) 'subject',
      if (!_isUtcOn(json['observedAtUtc'], date)) 'observedAtUtc',
      if (json['result'] != 'present' && json['result'] != 'absent') 'result',
      if (!textsValid) 'probeSummary or counterProbes',
      if (json['sanitized'] != true) 'sanitized',
    ];
    problems.addAll(invalid.map((field) => '$name: invalid $field'));
    for (final MapEntry(key: what, value: pattern) in _forbidden.entries) {
      if (texts.whereType<String>().any(pattern.hasMatch)) {
        problems.add('$name: contains $what');
      }
    }
    latest[subject] = (name: name, json: json);
  }

  for (final subject in [
    'base_operations',
    'single_file',
    for (final declared in capabilities) declared.capability,
  ]) {
    final artifact = latest[subject];
    if (artifact == null) {
      problems.add('$subject: missing');
    } else if (artifact.json['result'] != 'present') {
      problems.add('$subject: not present');
    }
  }
  for (final declared in capabilities) {
    final artifact = latest[declared.capability];
    if (artifact != null &&
        (declared.artifactPath !=
                '$_evidenceRoot/$providerId/${artifact.name}' ||
            declared.observedAtUtc != artifact.json['observedAtUtc'])) {
      problems.add('${declared.capability}: declaration does not match');
    }
  }
  return problems;
}

/// An ISO-8601 UTC instant that exists, on [date].
bool _isUtcOn(Object? value, String date) {
  if (value is! String ||
      !RegExp(r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?Z$').hasMatch(value)) {
    return false;
  }
  // `parse` rolls an impossible date over instead of refusing it.
  final parsed = DateTime.tryParse(value);
  return value.startsWith(date) &&
      parsed != null &&
      parsed.toIso8601String().startsWith(value.substring(0, 19));
}

Map<String, String> _read(String providerId) {
  final directory = Directory('$_evidenceRoot/$providerId');
  if (!directory.existsSync()) return {};
  return {
    for (final entry in directory.listSync())
      if (entry.uri.pathSegments.lastWhere((s) => s.isNotEmpty) case final name
          when name != '.DS_Store')
        name: entry is File ? entry.readAsStringSync() : '',
  };
}

void main() {
  test('every adapter in lib is listed for evidence', () {
    final pattern = RegExp(
      r'class (\w+)[^{]*\b(?:implements|extends|with)\b[^{]*'
      r'\bCloudStorageProvider\b',
    );
    final found = {
      for (final entry in Directory('lib').listSync(recursive: true))
        if (entry is File && entry.path.endsWith('.dart'))
          for (final match in pattern.allMatches(entry.readAsStringSync()))
            match.group(1)!,
    };
    expect(found, {_grandfathered, ..._adapters.keys});
  });

  for (final MapEntry(key: name, value: adapter) in _adapters.entries) {
    test('$name ships with sanitized, present evidence', () {
      expect(
        evidenceProblems(
          adapter.providerId,
          _read(adapter.providerId),
          adapter.capabilities,
        ),
        isEmpty,
      );
    });
  }

  group('the validator', () {
    const names = {
      'base': '2026-12-22-base_operations.json',
      'single': '2026-12-22-single_file.json',
      'conditional': '2026-12-22-conditionalWrite.json',
    };
    const declared = [
      VerifiedCapability(
        'conditionalWrite',
        '$_evidenceRoot/dropbox/2026-12-22-conditionalWrite.json',
        '2026-12-22T10:00:00Z',
      ),
    ];

    Map<String, Object?> artifact(String subject) => {
      'schemaVersion': 1,
      'providerId': 'dropbox',
      'subject': subject,
      'observedAtUtc': '2026-12-22T10:00:00Z',
      'result': 'present',
      'probeSummary': 'Update by file id is refused with HTTP 409: pass.',
      'counterProbes': ['the bytes are unchanged: pass'],
      'sanitized': true,
    };
    Map<String, String> evidence() => {
      names['base']!: jsonEncode(artifact('base_operations')),
      names['single']!: jsonEncode(artifact('single_file')),
      names['conditional']!: jsonEncode(artifact('conditionalWrite')),
    };
    List<String> problemsWith(String key, Object? value) => evidenceProblems(
      'dropbox',
      evidence()
        ..[names['single']!] = jsonEncode(
          artifact('single_file')..[key] = value,
        ),
      declared,
    );

    test('accepts complete sanitized evidence', () {
      expect(evidenceProblems('dropbox', evidence(), declared), isEmpty);
    });

    test('refuses a missing artifact', () {
      for (final name in names.values) {
        expect(
          evidenceProblems('dropbox', evidence()..remove(name), declared),
          isNotEmpty,
          reason: name,
        );
      }
      expect(evidenceProblems('dropbox', {}), hasLength(2));
    });

    test('refuses absent, also when newer than a present one', () {
      expect(problemsWith('result', 'absent'), ['single_file: not present']);
      final newer = artifact('single_file')
        ..['result'] = 'absent'
        ..['observedAtUtc'] = '2026-12-23T10:00:00Z';
      expect(
        evidenceProblems(
          'dropbox',
          evidence()..['2026-12-23-single_file.json'] = jsonEncode(newer),
        ),
        ['single_file: not present'],
      );
    });

    test('refuses a schema violation', () {
      for (final (key, value) in <(String, Object?)>[
        ('schemaVersion', 2),
        ('providerId', 'google_drive'),
        ('subject', 'base_operations'),
        ('observedAtUtc', '2026-12-22T10:00:00+01:00'),
        ('observedAtUtc', '2026-12-21T10:00:00Z'),
        ('observedAtUtc', '2026-12-22T25:00:00Z'),
        ('result', 'inconclusive'),
        ('probeSummary', ''),
        ('counterProbes', <String>[]),
        ('counterProbes', 'pass'),
        ('sanitized', false),
        ('accountId', 'x'),
      ]) {
        expect(problemsWith(key, value), isNotEmpty, reason: '$key $value');
      }
      for (final content in ['', '[]', '{}', 'not json']) {
        expect(
          evidenceProblems('dropbox', evidence()..[names['single']!] = content),
          isNotEmpty,
          reason: content,
        );
      }
      expect(
        evidenceProblems('dropbox', evidence()..['raw.log'] = ''),
        hasLength(1),
      );
    });

    test('refuses a declaration that does not match its artifact', () {
      for (final other in const [
        VerifiedCapability(
          'conditionalWrite',
          '$_evidenceRoot/dropbox/2026-12-21-conditionalWrite.json',
          '2026-12-22T10:00:00Z',
        ),
        VerifiedCapability(
          'conditionalWrite',
          '$_evidenceRoot/dropbox/2026-12-22-conditionalWrite.json',
          '2026-12-22T11:00:00Z',
        ),
      ]) {
        expect(evidenceProblems('dropbox', evidence(), [other]), [
          'conditionalWrite: declaration does not match',
        ]);
      }
    });

    test('refuses unsanitized text in any free field', () {
      // Split so that no secret scanner takes these for real ones.
      for (final leak in [
        'a@example.com',
        '/folder/vault',
        r'C:\Users\someone',
        'https:'
            '//example.com',
        'my-vault.kdbx',
        'id:a4ayc_80_OE',
        'dbid:AAH4f99T0taONIb',
        'account 123456789',
        'sl.'
            'u.AbX9y6fakevalue',
        'Bearer '
            'abc',
        'refresh_'
            'token',
        '015a01044acb9990',
        'a' * 64,
      ]) {
        expect(
          problemsWith('probeSummary', 'Seen $leak here.'),
          isNotEmpty,
          reason: leak,
        );
        expect(
          problemsWith('counterProbes', ['ok: pass', leak]),
          isNotEmpty,
          reason: leak,
        );
      }
    });
  });
}
