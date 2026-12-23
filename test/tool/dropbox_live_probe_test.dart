// Offline checks for tool/dropbox_live_probe.dart against a loopback fake of
// the few Dropbox routes it calls. Nothing here contacts Dropbox.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../tool/dropbox_live_probe.dart';

const _token = 'fake-access-token';

enum _Fault {
  none,
  uploadFails,
  listFails,
  refusesFileId,
  ignoresRevision,
  keepsPartialUpload,
}

class _FakeDropbox {
  _FakeDropbox(this._server, this.fault) {
    _server.listen(_handle);
  }
  static Future<_FakeDropbox> start(_Fault fault) async => _FakeDropbox(
    await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    fault,
  );

  final HttpServer _server;
  final _Fault fault;
  final folders = <String>{};
  final files = <String, ({String id, String rev, Uint8List bytes})>{};
  final cutUploads = <int>[];
  Map<String, String> tokenRequest = {};
  var revoked = 0;
  var _serial = 0;

  Uri get uri => Uri.parse('http://127.0.0.1:${_server.port}');
  Future<void> stop() => _server.close(force: true);

  String? _path(String target) => target.startsWith('id:')
      ? files.keys.where((p) => files[p]!.id == target).firstOrNull
      : target;

  Map<String, Object?> _meta(String path) => {
    '.tag': 'file',
    'name': path.split('/').last,
    'id': files[path]!.id,
    'rev': files[path]!.rev,
    'size': files[path]!.bytes.length,
    'content_hash': contentHash(files[path]!.bytes),
  };

  Future<void> _handle(HttpRequest request) async {
    final body = BytesBuilder();
    var cut = false;
    try {
      await request.forEach(body.add);
    } catch (_) {
      cut = true;
    }
    final bytes = body.takeBytes();
    final route = request.uri.path.replaceFirst('/2/', '');
    final header = request.headers.value('Dropbox-API-Arg');
    if (cut) {
      cutUploads.add(bytes.length);
      if (fault == _Fault.keepsPartialUpload) {
        _store((jsonDecode(header!) as Map)['path'] as String, bytes);
      }
      return;
    }
    if (route == '/oauth2/token') {
      tokenRequest = Uri.splitQueryString(utf8.decode(bytes));
      return _reply(request, 200, {
        'access_token': _token,
        'refresh_token': 'fake-refresh-token',
        'scope':
            'account_info.read files.content.read files.content.write '
            'files.metadata.read',
      });
    }
    expect(request.headers.value('authorization'), 'Bearer $_token');
    if (route == 'auth/token/revoke') {
      revoked++;
      return _reply(request, 200, null);
    }
    final arg =
        jsonDecode(header ?? utf8.decode(bytes)) as Map<String, dynamic>;
    final path = _path(arg['path'] as String);
    switch (route) {
      case 'files/create_folder_v2':
        folders.add(path!);
        return _reply(request, 200, {'metadata': <String, Object?>{}});
      case 'files/list_folder':
        if (fault == _Fault.listFails) return _reply(request, 500, null);
        return _reply(request, 200, {
          'entries': [
            for (final p in files.keys)
              if (p.startsWith('$path/')) _meta(p),
          ],
          'has_more': false,
        });
      case 'files/delete_v2':
        folders.remove(path);
        files.removeWhere((p, _) => p == path || p.startsWith('$path/'));
        return _reply(request, 200, {'metadata': <String, Object?>{}});
      case 'files/get_metadata' when files.containsKey(path):
        return _reply(request, 200, _meta(path!));
      case 'files/download' when files.containsKey(path):
        request.response.headers.contentType = ContentType.binary;
        request.response.add(files[path]!.bytes);
        return request.response.close();
      case 'files/upload':
        return _upload(request, arg, path, bytes);
    }
    return _reply(request, 409, {
      'error': {
        '.tag': 'path',
        'path': {'.tag': 'not_found'},
      },
    });
  }

  Future<void> _upload(
    HttpRequest request,
    Map<String, dynamic> arg,
    String? path,
    Uint8List bytes,
  ) {
    if (fault == _Fault.uploadFails) return _reply(request, 500, null);
    if (fault == _Fault.refusesFileId &&
        (arg['path'] as String).startsWith('id:')) {
      return _reply(request, 400, null);
    }
    expect(arg['autorename'], isFalse);
    expect(arg['strict_conflict'], isTrue);
    expect(arg['content_hash'], contentHash(bytes));
    final mode = arg['mode'];
    final accepted = mode == 'add'
        ? !files.containsKey(path)
        : files.containsKey(path) &&
              (fault == _Fault.ignoresRevision ||
                  files[path]!.rev == (mode as Map)['update']);
    if (!accepted) {
      return _reply(request, 409, {
        'error_summary': 'path/conflict/file/..',
        'error': {
          '.tag': 'path',
          'reason': {
            '.tag': 'conflict',
            'conflict': {'.tag': 'file'},
          },
          'upload_session_id': 'fake-upload-session',
        },
      });
    }
    _store(path!, bytes);
    return _reply(request, 200, _meta(path));
  }

  void _store(String path, Uint8List bytes) {
    _serial++;
    files[path] = (
      id: files[path]?.id ?? 'id:FakeFile$_serial',
      rev: 'fa0fa0fa0$_serial',
      bytes: bytes,
    );
  }

  Future<void> _reply(HttpRequest request, int status, Object? json) {
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(json));
    return request.response.close();
  }
}

void main() {
  test('content_hash: empty, exactly 4 MiB, multi-block', () {
    const block = 4 * 1024 * 1024;
    Uint8List zeros(int n) => Uint8List(n);
    List<int> sha(List<int> b) => sha256.convert(b).bytes;
    String hex(List<int> b) => sha256.convert(b).toString();

    // SHA-256 of the empty string: an empty file has no block.
    expect(
      contentHash(zeros(0)),
      'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
    );
    expect(contentHash(zeros(block)), hex(sha(zeros(block))));
    final multi = zeros(2 * block + 5)..fillRange(block, 2 * block, 7);
    expect(
      contentHash(multi),
      hex([
        ...sha(zeros(block)),
        ...sha(zeros(block)..fillRange(0, block, 7)),
        ...sha(zeros(5)),
      ]),
    );
  });

  test('evidence refuses unsanitized text and known private values', () {
    final at = DateTime.utc(2026, 12, 22, 10);
    Evidence evidence(String text) =>
        Evidence('single_file', 'Intro.')..check(true, text, counter: true);

    final json = jsonDecode(evidence('plain').toJson(at, {'other'})) as Map;
    expect(json, {
      'schemaVersion': 1,
      'providerId': 'dropbox',
      'subject': 'single_file',
      'observedAtUtc': '2026-12-22T10:00:00Z',
      'result': 'present',
      'probeSummary': isA<String>(),
      'counterProbes': ['plain: pass'],
      'sanitized': true,
    });
    for (final leak in [
      '/folder/probe.kdbx',
      'id:a4ayc_80_OEA',
      'a@example.com',
      'https://x',
      'sl.u.AbX9y6',
      '015a01044acb9990',
      'someprivatevalue',
    ]) {
      expect(
        () => evidence(leak).toJson(at, {'someprivatevalue'}),
        throwsA(isA<ProbeError>()),
        reason: leak,
      );
    }
    expect(
      () => Evidence('single_file', 'No counter-probe.').toJson(at, {}),
      throwsA(isA<ProbeError>()),
    );
  });

  test('app key: missing, malformed and secret-bearing files are refused', () {
    final dir = Directory.systemTemp.createTempSync('dropbox_key');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/defines.json');
    void refused() =>
        expect(() => readAppKey(file), throwsA(isA<ProbeError>()));
    refused();
    for (final content in [
      'not json',
      '{}',
      '{"DROPBOX_APP_KEY": "your-key"}',
      '{"DROPBOX_APP_KEY": "abc123", "DROPBOX_APP_SECRET": "x"}',
    ]) {
      file.writeAsStringSync(content);
      refused();
    }
    file.writeAsStringSync('{"DROPBOX_APP_KEY": "abc123"}');
    expect(readAppKey(file), 'abc123');
  });

  Future<(_FakeDropbox, Directory, Object?)> runProbe(_Fault fault) async {
    final server = await _FakeDropbox.start(fault);
    addTearDown(server.stop);
    final dir = Directory.systemTemp.createTempSync('dropbox_probe');
    addTearDown(() => dir.deleteSync(recursive: true));
    final probe = DropboxProbe(
      appKey: 'abc123',
      evidenceDir: dir,
      api: server.uri,
      content: server.uri.replace(host: 'localhost'),
      hold: const Duration(milliseconds: 200),
      settle: const [Duration(milliseconds: 200)],
    );
    addTearDown(probe.close);
    Object? outcome;
    try {
      outcome = await probe.run((url) async {
        final query = url.queryParameters;
        expect(query['code_challenge_method'], 'S256');
        expect(query['token_access_type'], 'offline');
        expect(query.containsKey('redirect_uri'), isFalse);
        return 'fake-code';
      });
    } on ProbeError catch (error) {
      outcome = error;
    }
    expect(server.tokenRequest['code_verifier'], hasLength(64));
    expect(server.tokenRequest.containsKey('client_secret'), isFalse);
    // Every path revokes once, even when removing the folder fails.
    expect(server.revoked, 1);
    if (fault == _Fault.listFails) return (server, dir, outcome);
    expect(server.folders, isEmpty);
    expect(server.files, isEmpty);
    return (server, dir, outcome);
  }

  Map<String, Object?> results(Directory dir) => {
    for (final file in dir.listSync().whereType<File>())
      file.uri.pathSegments.last.substring(11):
          (jsonDecode(file.readAsStringSync()) as Map)['result'],
  };

  test('full run writes three passing artifacts', () async {
    final (server, dir, outcome) = await runProbe(_Fault.none);
    expect(outcome, isTrue);
    expect(server.cutUploads, hasLength(3));
    expect(server.cutUploads.every((n) => n > 1024 * 1024), isTrue);
    expect(results(dir), {
      'base_operations.json': 'present',
      'conditionalWrite.json': 'present',
      'single_file.json': 'present',
    });
  });

  test('a failure mid-run still revokes and writes no evidence', () async {
    final (_, dir, outcome) = await runProbe(_Fault.uploadFails);
    expect(outcome, isA<ProbeError>());
    expect(dir.listSync(), isEmpty);
  });

  test('falls back to the path when upload refuses a file id', () async {
    final (_, dir, outcome) = await runProbe(_Fault.refusesFileId);
    expect(outcome, isTrue);
    final base = dir.listSync().whereType<File>().singleWhere(
      (f) => f.path.endsWith('base_operations.json'),
    );
    expect(base.readAsStringSync(), contains('by file id is refused'));
  });

  test('a failed folder cleanup does not skip revocation', () async {
    final (server, dir, outcome) = await runProbe(_Fault.listFails);
    expect(outcome, isA<ProbeError>());
    expect(server.folders, hasLength(1));
    expect(dir.listSync(), isEmpty);
  });

  test('a server that ignores the revision is recorded as absent', () async {
    final (_, dir, outcome) = await runProbe(_Fault.ignoresRevision);
    expect(outcome, isFalse);
    expect(results(dir)['conditionalWrite.json'], 'absent');
  });

  test('a server that keeps a partial upload fails single_file', () async {
    final (_, dir, outcome) = await runProbe(_Fault.keepsPartialUpload);
    expect(outcome, isFalse);
    expect(results(dir)['single_file.json'], 'absent');
  });
}
