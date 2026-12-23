// The release scripts must build with the Flutter pinned in `.fvmrc`, even when
// another one comes first in PATH, as on the self-hosted runner.
@TestOn('!windows')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;

  void fakeFlutter(String version) {
    final file = File(p.join(root.path, 'fvm/versions/$version/bin/flutter'))
      ..createSync(recursive: true)
      ..writeAsStringSync('#!/bin/sh\necho "Flutter $version"\n');
    Process.runSync('chmod', ['+x', file.path]);
  }

  ProcessResult resolve() => Process.runSync(
    'bash',
    [
      '-c',
      r'set -euo pipefail; ROOT_DIR="$1"; source "$2"; command -v flutter',
      'bash',
      root.path,
      p.absolute('tool/pinned_flutter.sh'),
    ],
    environment: {
      'HOME': root.path,
      'PATH': '${root.path}/fvm/versions/9.9.9/bin:/usr/bin:/bin',
    },
  );

  setUp(() {
    root = Directory.systemTemp.createTempSync('pinned_flutter');
    File(p.join(root.path, '.fvmrc')).writeAsStringSync('{"flutter": "1.2.3"}');
    fakeFlutter('9.9.9');
  });
  tearDown(() => root.deleteSync(recursive: true));

  test('the pinned SDK wins over another Flutter first in PATH', () {
    fakeFlutter('1.2.3');
    final result = resolve();
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    expect(
      '${result.stdout}'.trim(),
      '${root.path}/fvm/versions/1.2.3/bin/flutter',
    );
  });

  test('a missing pinned SDK stops the build and names both versions', () {
    final result = resolve();
    expect(result.exitCode, 1);
    expect(result.stdout, allOf(contains('pins 1.2.3'), contains('9.9.9')));
  });
}
