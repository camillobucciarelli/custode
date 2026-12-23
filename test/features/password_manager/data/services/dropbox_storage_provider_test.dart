import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:loggy/loggy.dart';
import 'package:password_manager/features/password_manager/data/services/dropbox_api_service.dart';
import 'package:password_manager/features/password_manager/data/services/dropbox_auth_service.dart';
import 'package:password_manager/features/password_manager/data/services/dropbox_content_hash.dart';
import 'package:password_manager/features/password_manager/data/services/dropbox_storage_provider.dart';
import 'package:password_manager/features/password_manager/domain/models/cloud_storage_error.dart';

// Issue #296 T016 — the Dropbox adapter against a mock HTTP client: the exact
// requests, and one failure per row of the error table. Every raw failure
// carries [_sentinel], which must reach neither the exception nor a log.

const _sentinel = 'SENTINEL-sl.secret-token';
const _id = 'id:AbC_1';
final _bytes = Uint8List.fromList([1, 2, 3]);

const _api = 'https://api.dropboxapi.com/2';
const _upload = 'https://content.dropboxapi.com/2/files/upload';
const _metadata = '$_api/files/get_metadata';

Map<String, Object?> _file({
  String id = _id,
  String name = 'vault.kdbx',
  String rev = 'rev2',
  String at = '2026-01-02T03:04:05Z',
}) => {
  '.tag': 'file',
  'id': id,
  'name': name,
  'rev': rev,
  'size': 3,
  'server_modified': at,
  'content_hash': dropboxContentHash(_bytes),
};

http.Response _json(Object? body, [int status = 200]) =>
    http.Response.bytes(utf8.encode(jsonEncode(body)), status);

/// A 409 whose nested tags are [tags], as Dropbox nests them on [upload].
http.Response _error(List<String> tags, {bool upload = false}) {
  Map<String, Object?>? node;
  for (final (i, tag) in tags.indexed.toList().reversed) {
    node = {'.tag': tag, upload && i == 0 ? 'reason' : tag: ?node};
  }
  return _json({'error_summary': _sentinel, 'error': node}, 409);
}

http.Response _uploadError(List<String> tags) => _error(tags, upload: true);

void main() {
  late _FakeAuth auth;
  late List<http.Request> requests;
  late _LogSink logs;

  setUp(() {
    auth = _FakeAuth();
    requests = [];
    logs = _LogSink();
    Loggy.initLoggy(logPrinter: logs);
  });

  /// Answers the requests in order with [replies]: a response, or an error to
  /// throw. One request too many fails the test.
  DropboxStorageProvider provider(List<Object> replies) =>
      DropboxStorageProvider(
        authService: auth,
        apiService: DropboxApiService(
          authService: auth,
          httpClient: MockClient((request) async {
            requests.add(request);
            final reply = replies[requests.length - 1];
            return reply is http.Response ? reply : throw reply;
          }),
        ),
      );

  Future<CloudStorageErrorCode> failure(Future<Object?> Function() call) async {
    try {
      await call();
    } on CloudStorageException catch (e) {
      for (final text in [e.toString(), e.safeMessage, ...logs.messages]) {
        for (final secret in ['SENTINEL', 'token-', _id, 'vault.kdbx']) {
          expect(text, isNot(contains(secret)));
        }
      }
      return e.code;
    } catch (e) {
      fail('escaped the adapter as ${e.runtimeType}');
    }
    fail('expected a CloudStorageException');
  }

  List<String> urls() => [for (final r in requests) '${r.url}'];
  Object? argOf(http.Request r) => jsonDecode(r.headers['Dropbox-API-Arg']!);

  Future<Object?> update(DropboxStorageProvider p, {String? rev = 'rev1'}) =>
      p.updateFile(remoteFileId: _id, bytes: _bytes, expectedRevision: rev);

  group('requests', () {
    test('update carries the revision and never renames; the result is a '
        'second read', () async {
      final p = provider([_json(_file()), _json(_file(rev: 'rev3'))]);

      final file = await p.updateFile(
        remoteFileId: _id,
        bytes: _bytes,
        expectedRevision: 'rev1',
      );

      expect(urls(), [_upload, _metadata]);
      final request = requests.first;
      expect(request.method, 'POST');
      expect(request.headers['Authorization'], 'Bearer token-1');
      expect(request.headers['Content-Type'], 'application/octet-stream');
      expect(request.bodyBytes, _bytes);
      expect(argOf(request), {
        'path': _id,
        'mode': {'.tag': 'update', 'update': 'rev1'},
        'autorename': false,
        'strict_conflict': true,
        'content_hash': dropboxContentHash(_bytes),
      });
      expect(file.revision, 'rev3');
    });

    test('create adds by name in the app folder, header ASCII only', () async {
      const name = 'caffè 🔐\u007f.kdbx';
      final file = await provider([_json(_file(name: name))])
          .createFile(name: name, bytes: _bytes);

      expect(urls(), [_upload]);
      final header = requests.single.headers['Dropbox-API-Arg']!;
      expect(header, contains(r'/caff\u00e8 \ud83d\udd10\u007f.kdbx'));
      expect(header.codeUnits.every((c) => c >= 0x20 && c < 0x7f), isTrue);
      expect(argOf(requests.single), {
        'path': '/$name',
        'mode': 'add',
        'autorename': false,
        'strict_conflict': true,
        'content_hash': dropboxContentHash(_bytes),
      });
      expect(file.name, name);
    });

    test('metadata by id maps to a RemoteFile', () async {
      final file = await provider([_json(_file())]).getFileMetadata(_id);

      expect(urls(), [_metadata]);
      expect(requests.single.headers['Content-Type'], 'application/json');
      expect(requests.single.body, '{"path":"$_id"}');
      expect(file.providerId, 'dropbox');
      expect(file.id, _id);
      expect(file.name, 'vault.kdbx');
      expect(file.modifiedTime, DateTime.utc(2026, 1, 2, 3, 4, 5).toLocal());
      expect(file.contentChecksum, provider([]).checksumOf(_bytes));
      expect(file.size, 3);
      expect(file.revision, 'rev2');
    });

    test('download posts no body and returns the bytes', () async {
      final bytes = await provider([http.Response.bytes(_bytes, 200)])
          .downloadFile(_id);

      expect(urls(), ['https://content.dropboxapi.com/2/files/download']);
      expect(argOf(requests.single), {'path': _id});
      expect(requests.single.headers, isNot(contains('Content-Type')));
      expect(requests.single.bodyBytes, isEmpty);
      expect(bytes, _bytes);
    });

    test('account is the email; the call has no argument', () async {
      final account = await provider([
        _json({'email': 'a@b.c'}),
      ]).getConnectedAccount();

      expect(urls(), ['$_api/users/get_current_account']);
      expect(requests.single.headers, isNot(contains('Content-Type')));
      expect(requests.single.bodyBytes, isEmpty);
      expect(account.email, 'a@b.c');
    });

    test('list follows the cursor and keeps only .kdbx files', () async {
      List<Object> pages() => [
        _json({
          'entries': [
            _file(id: 'id:old', name: 'old.kdbx', at: '2025-01-01T00:00:00Z'),
            {'.tag': 'folder', 'id': 'id:dir', 'name': 'dir.kdbx'},
            {'.tag': 'deleted', 'name': 'gone.kdbx'},
            _file(id: 'id:txt', name: 'notes.txt'),
          ],
          'cursor': 'c1',
          'has_more': true,
        }),
        _json({'entries': <Object>[], 'cursor': 'c2', 'has_more': true}),
        _json({
          'entries': [
            _file(id: 'id:new', name: 'Casa Mia.KDBX'),
            // Changed while paging: listed twice, still one file.
            _file(
              id: 'id:old',
              name: 'old.kdbx',
              rev: 'rev9',
              at: '2025-01-01T00:00:00Z',
            ),
          ],
          'cursor': 'c3',
          'has_more': false,
        }),
      ];
      final files = await provider(pages()).listKdbxFiles();

      const more = '$_api/files/list_folder/continue';
      expect(urls(), ['$_api/files/list_folder', more, more]);
      expect(requests.map((r) => jsonDecode(r.body)), [
        {'path': '', 'recursive': true},
        {'cursor': 'c1'},
        {'cursor': 'c2'},
      ]);
      expect(files.map((f) => (f.id, f.revision)), [
        ('id:new', 'rev2'),
        ('id:old', 'rev9'),
      ]);

      requests.clear();
      final found = await provider(pages()).listKdbxFiles(query: ' mia  CASA ');
      expect(found.map((f) => f.id), ['id:new']);
    });
  });

  group('refused before any request', () {
    test('an update without a revision', () async {
      expect(
        await failure(() => update(provider([]), rev: null)),
        CloudStorageErrorCode.unknown,
      );
      expect(requests, isEmpty);
      expect(auth.refreshes, isEmpty);
    });

    test('a vault over 150 MiB; exactly 150 MiB is sent', () async {
      const limit = 150 * 1024 * 1024;
      final p = provider([_json(_file())]);
      final tooLarge = Uint8List(limit + 1);
      for (final call in [
        () => p.createFile(name: 'v.kdbx', bytes: tooLarge),
        () => p.updateFile(
          remoteFileId: _id,
          bytes: tooLarge,
          expectedRevision: 'rev1',
        ),
      ]) {
        expect(await failure(call), CloudStorageErrorCode.fileTooLarge);
      }
      expect(requests, isEmpty);
      expect(auth.refreshes, isEmpty);

      await p.createFile(
        name: 'v.kdbx',
        bytes: Uint8List.sublistView(tooLarge, 0, limit),
      );
      expect(requests.single.contentLength, limit);
    });
  });

  group('a refused update (409 path/conflict/file)', () {
    final refused = _uploadError(['path', 'conflict', 'file']);
    final rows = <String, (Object, CloudStorageErrorCode)>{
      'file still there -> conflict': (
        _json(_file(rev: 'rev9')),
        CloudStorageErrorCode.conflict,
      ),
      'file deleted -> notFound': (
        _error(['path', 'not_found']),
        CloudStorageErrorCode.notFound,
      ),
      // The refusal is certain whatever happens to the read after it.
      'read fails offline -> conflict': (
        http.ClientException(_sentinel),
        CloudStorageErrorCode.conflict,
      ),
      'read fails with 500 -> conflict': (
        http.Response(_sentinel, 500),
        CloudStorageErrorCode.conflict,
      ),
    };
    rows.forEach((name, row) {
      test(name, () async {
        expect(
          await failure(() => update(provider([refused, row.$1]))),
          row.$2,
        );
        expect(urls(), [_upload, _metadata]);
      });
    });

    test('create on an existing name -> conflict, no second request', () async {
      final p = provider([refused]);
      expect(
        await failure(() => p.createFile(name: 'vault.kdbx', bytes: _bytes)),
        CloudStorageErrorCode.conflict,
      );
      expect(urls(), [_upload]);
    });
  });

  group('an upload is sent once and stays ambiguous', () {
    final rows = <String, (Object, CloudStorageErrorCode)>{
      'timeout': (TimeoutException(_sentinel), CloudStorageErrorCode.timeout),
      'dropped connection': (
        http.ClientException(_sentinel),
        CloudStorageErrorCode.networkUnavailable,
      ),
      '500': (
        http.Response(_sentinel, 500),
        CloudStorageErrorCode.serverFailure,
      ),
      '503': (
        http.Response(_sentinel, 503),
        CloudStorageErrorCode.serverFailure,
      ),
      '429 with Retry-After 0': (
        http.Response(_sentinel, 429, headers: {'retry-after': '0'}),
        CloudStorageErrorCode.rateLimited,
      ),
    };
    rows.forEach((name, row) {
      test(name, () async {
        expect(await failure(() => update(provider([row.$1]))), row.$2);
        expect(
          await failure(
            () =>
                provider([row.$1, row.$1])
                    .createFile(name: 'v.kdbx', bytes: _bytes),
          ),
          row.$2,
        );
        expect(urls(), [_upload, _upload], reason: 'one per call');
      });
    });

    test(
      'a failed read after an accepted update is never a conflict',
      () async {
        expect(
          await failure(
            () => update(provider([_json(_file()), http.Response('', 500)])),
          ),
          CloudStorageErrorCode.serverFailure,
        );
      },
    );
  });

  group('401', () {
    final expired = _json({
      'error_summary': _sentinel,
      'error': {'.tag': 'expired_access_token'},
    }, 401);

    test('refreshes once and repeats the same request', () async {
      await update(provider([expired, _json(_file()), _json(_file())]));

      expect(auth.refreshes, [false, true, false]);
      expect(urls(), [_upload, _upload, _metadata]);
      expect(requests[1].headers['Authorization'], 'Bearer token-2');
      expect(argOf(requests[1]), argOf(requests[0]));
      expect(requests[1].bodyBytes, _bytes);
    });

    test('twice -> authorizationRequired', () async {
      expect(
        await failure(() => update(provider([expired, expired]))),
        CloudStorageErrorCode.authorizationRequired,
      );
    });
  });

  group('error table', () {
    final rows = <String, (Object, CloudStorageErrorCode)>{
      '400': (http.Response(_sentinel, 400), CloudStorageErrorCode.unknown),
      '403': (http.Response(_sentinel, 403), CloudStorageErrorCode.forbidden),
      '422': (http.Response(_sentinel, 422), CloudStorageErrorCode.unknown),
      '409 unreadable': (
        http.Response(_sentinel, 409),
        CloudStorageErrorCode.unknown,
      ),
      '409 too_many_write_operations': (
        _uploadError(['path', 'too_many_write_operations']),
        CloudStorageErrorCode.rateLimited,
      ),
      '409 payload_too_large': (
        _uploadError(['payload_too_large']),
        CloudStorageErrorCode.fileTooLarge,
      ),
      '409 insufficient_space': (
        _uploadError(['path', 'insufficient_space']),
        CloudStorageErrorCode.storageFull,
      ),
      '409 content_hash_mismatch': (
        _uploadError(['content_hash_mismatch']),
        CloudStorageErrorCode.unknown,
      ),
      'SocketException': (
        const SocketException(_sentinel),
        CloudStorageErrorCode.networkUnavailable,
      ),
      'any other error': (StateError(_sentinel), CloudStorageErrorCode.unknown),
    };
    rows.forEach((name, row) {
      test('$name -> ${row.$2.name}', () async {
        final p = provider([row.$1]);
        expect(
          await failure(() => p.createFile(name: 'v.kdbx', bytes: _bytes)),
          row.$2,
        );
      });
    });

    test('409 not_found -> notFound on metadata and download', () async {
      final p = provider([
        _error(['path', 'not_found']),
        _error(['path', 'not_found']),
      ]);
      for (final call in [p.getFileMetadata, p.downloadFile]) {
        expect(await failure(() => call(_id)), CloudStorageErrorCode.notFound);
      }
    });

    for (final (name, body) in [
      ('not JSON', _sentinel),
      ('no revision', jsonEncode(_file()..remove('rev'))),
      ('a folder', jsonEncode({'.tag': 'folder', 'id': _id, 'name': 'x'})),
    ]) {
      test('200 with $name -> malformedResponse', () async {
        final p = provider([http.Response(body, 200)]);
        expect(
          await failure(() => p.getFileMetadata(_id)),
          CloudStorageErrorCode.malformedResponse,
        );
      });
    }
  });

  test('connection calls go to the auth service, failures sanitized', () async {
    final p = provider([]);
    await p.connect();
    expect(await p.isConnected(), isTrue);
    await p.cancelConnect();
    expect(auth.cancels, 1);
    await p.disconnect();
    expect(await p.isConnected(), isFalse);

    auth.error = StateError(_sentinel);
    for (final call in [p.connect, p.disconnect, p.isConnected]) {
      expect(await failure(call), CloudStorageErrorCode.unknown);
    }
    auth.error = const CloudStorageException(
      CloudStorageErrorCode.authorizationRequired,
    );
    expect(
      await failure(() => p.getFileMetadata(_id)),
      CloudStorageErrorCode.authorizationRequired,
    );
    expect(requests, isEmpty);
  });
}

class _FakeAuth implements DropboxAuthService {
  final refreshes = <bool>[];
  bool connected = false;
  int cancels = 0;
  Object? error;

  void _maybeThrow() {
    if (error != null) throw error!;
  }

  @override
  Future<void> connect() async {
    _maybeThrow();
    connected = true;
  }

  @override
  Future<void> cancelSignIn() async => cancels += 1;

  @override
  Future<void> disconnect() async {
    _maybeThrow();
    connected = false;
  }

  @override
  Future<bool> isConnected() async {
    _maybeThrow();
    return connected;
  }

  @override
  Future<String> getValidAccessToken({bool forceRefresh = false}) async {
    _maybeThrow();
    refreshes.add(forceRefresh);
    return 'token-${refreshes.length}';
  }
}

class _LogSink extends LoggyPrinter {
  final messages = <String>[];

  @override
  void onLog(LogRecord record) => messages.add('$record ${record.error}');
}
