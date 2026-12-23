import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:loggy/loggy.dart';

import '../../domain/models/cloud_storage_error.dart';
import '../../domain/models/database_sync_mapping.dart';
import '../../domain/models/remote_file.dart';
import '../../domain/models/storage_account_summary.dart';
import 'dropbox_auth_service.dart';
import 'dropbox_content_hash.dart';

/// The Dropbox HTTP API v2 calls behind `DropboxStorageProvider` (issue #296).
/// Paths are relative to the app folder; a file is addressed by its id.
///
/// No call is ever repeated after a timeout, a dropped connection, a 429 or a
/// 5xx: an upload may have landed, and a second one would be refused because of
/// the first and reported as a conflict, which callers read as "nothing was
/// written". Only a 401 is retried, because it is refused before any work.
class DropboxApiService {
  DropboxApiService({required this._authService, required this._httpClient});

  static const _rpcHost = 'api.dropboxapi.com';
  static const _contentHost = 'content.dropboxapi.com';

  /// The documented limit of one `files/upload` (issue #296 D3).
  static const maxUploadBytes = 150 * 1024 * 1024;

  final DropboxAuthService _authService;
  final http.Client _httpClient;

  /// Every `.kdbx` in the app folder, newest first, optionally only those
  /// whose name contains each word of [query].
  Future<List<RemoteFile>> listKdbxFiles({String? query}) async {
    final terms = (query ?? '').toLowerCase().split(RegExp(r'\s+'));
    // By id: a file changed while paging is listed again, and the last wins.
    final files = <String, RemoteFile>{};
    var page = _json(
      await _send(_rpcHost, 'files/list_folder', {
        'path': '',
        'recursive': true,
      }),
    );
    while (true) {
      for (final entry in page['entries'] as List) {
        final map = entry as Map<String, dynamic>;
        if (map['.tag'] != 'file') continue;
        final name = (map['name'] as String).toLowerCase();
        if (name.endsWith('.kdbx') && terms.every(name.contains)) {
          final file = _remoteFile(map);
          files[file.id] = file;
        }
      }
      if (!(page['has_more'] as bool)) break;
      page = _json(
        await _send(_rpcHost, 'files/list_folder/continue', {
          'cursor': page['cursor'] as String,
        }),
      );
    }
    return List.unmodifiable(
      files.values.toList()
        ..sort((a, b) => b.modifiedTime!.compareTo(a.modifiedTime!)),
    );
  }

  Future<RemoteFile> getFileMetadata(String fileId) async => _remoteFile(
    _json(await _send(_rpcHost, 'files/get_metadata', {'path': fileId})),
  );

  /// Throws `conflict` when the app folder already has a file called [name].
  Future<RemoteFile> createFile({
    required String name,
    required Uint8List bytes,
  }) async => _remoteFile(_json(await _upload('/$name', 'add', bytes)));

  /// Replaces [fileId] only while it is still at [revision]. Throws `conflict`
  /// when it is not, or `notFound` when it was deleted: nothing was written in
  /// either case.
  Future<RemoteFile> updateFile({
    required String fileId,
    required String revision,
    required Uint8List bytes,
  }) async {
    try {
      await _upload(fileId, {'.tag': 'update', 'update': revision}, bytes);
    } on CloudStorageException catch (error) {
      if (error.code == CloudStorageErrorCode.conflict &&
          await _isDeleted(fileId)) {
        throw const CloudStorageException(CloudStorageErrorCode.notFound);
      }
      rethrow;
    }
    // A second read, not the upload's own reply: the merge relies on it to see
    // what the remote holds after the write.
    return getFileMetadata(fileId);
  }

  Future<Uint8List> downloadFile(String fileId) async =>
      (await _send(_contentHost, 'files/download', {'path': fileId})).bodyBytes;

  Future<StorageAccountSummary> getAccount() async {
    final account = _json(await _send(_rpcHost, 'users/get_current_account'));
    final email = account['email'] as String;
    return StorageAccountSummary(displayLabel: email, email: email);
  }

  /// Dropbox refuses a stale revision and a deleted file with the same error
  /// (T003). A failed read must not hide that refusal, which is certain.
  Future<bool> _isDeleted(String fileId) async {
    try {
      await getFileMetadata(fileId);
      return false;
    } on CloudStorageException catch (error) {
      return error.code == CloudStorageErrorCode.notFound;
    } catch (_) {
      return false;
    }
  }

  Future<http.Response> _upload(String path, Object mode, Uint8List bytes) {
    if (bytes.length > maxUploadBytes) {
      throw const CloudStorageException(CloudStorageErrorCode.fileTooLarge);
    }
    return _send(_contentHost, 'files/upload', {
      'path': path,
      'mode': mode,
      // Never a renamed second copy, never a write over an unexpected version.
      'autorename': false,
      'strict_conflict': true,
      'content_hash': dropboxContentHash(bytes),
    }, bytes);
  }

  /// Content routes take [arg] in a header, the others as the JSON body.
  Future<http.Response> _send(
    String host,
    String route, [
    Map<String, Object?>? arg,
    Uint8List? content,
  ]) async {
    final isContent = host == _contentHost;
    Future<http.Response> attempt({required bool forceRefresh}) async {
      final token = await _authService.getValidAccessToken(
        forceRefresh: forceRefresh,
      );
      return _httpClient.post(
        Uri.https(host, '/2/$route'),
        headers: {
          'Authorization': 'Bearer $token',
          if (isContent) 'Dropbox-API-Arg': _headerJson(arg),
          if (content != null) 'Content-Type': 'application/octet-stream',
          if (!isContent && arg != null) 'Content-Type': 'application/json',
        },
        // Bytes, because a String body makes `http` add a charset.
        body:
            content ??
            (isContent || arg == null ? null : utf8.encode(jsonEncode(arg))),
      );
    }

    var response = await attempt(forceRefresh: false);
    if (response.statusCode == 401) {
      response = await attempt(forceRefresh: true);
    }
    if (response.statusCode == 200) return response;
    final code = _errorCode(response);
    logWarning('Dropbox $route: HTTP ${response.statusCode} -> ${code.name}');
    throw CloudStorageException(code);
  }

  /// HTTP headers are ASCII: 0x7F and every UTF-16 unit above it is escaped.
  static String _headerJson(Object? arg) => jsonEncode(arg).replaceAllMapped(
    RegExp('[\u007f-\uffff]'),
    (m) => '\\u${m[0]!.codeUnitAt(0).toRadixString(16).padLeft(4, '0')}',
  );

  static Map<String, dynamic> _json(http.Response response) =>
      jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;

  static RemoteFile _remoteFile(Map<String, dynamic> map) => RemoteFile(
    providerId: dropboxProviderId,
    id: map['id'] as String,
    name: map['name'] as String,
    modifiedTime: DateTime.parse(map['server_modified'] as String).toLocal(),
    contentChecksum: map['content_hash'] as String?,
    size: map['size'] as int,
    revision: map['rev'] as String,
  );

  /// The body is read only for the error tags of a 409, then dropped.
  static CloudStorageErrorCode _errorCode(http.Response response) =>
      switch (response.statusCode) {
        401 => CloudStorageErrorCode.authorizationRequired,
        403 => CloudStorageErrorCode.forbidden,
        409 => switch (_errorTags(response)) {
          ['path', 'conflict', ...] => CloudStorageErrorCode.conflict,
          ['path', 'not_found', ...] => CloudStorageErrorCode.notFound,
          ['path', 'insufficient_space', ...] =>
            CloudStorageErrorCode.storageFull,
          ['path', 'too_many_write_operations', ...] =>
            CloudStorageErrorCode.rateLimited,
          ['payload_too_large', ...] => CloudStorageErrorCode.fileTooLarge,
          _ => CloudStorageErrorCode.unknown,
        },
        429 => CloudStorageErrorCode.rateLimited,
        >= 500 && < 600 => CloudStorageErrorCode.serverFailure,
        _ => CloudStorageErrorCode.unknown,
      };

  /// The nested union tags of a 409, such as `path`, `conflict`, `file`. An
  /// upload error nests under `reason`, the others under the tag's own name.
  static List<String> _errorTags(http.Response response) {
    final tags = <String>[];
    try {
      Object? node = _json(response)['error'];
      while (node is Map) {
        final tag = node['.tag'] as String;
        tags.add(tag);
        node = node['reason'] ?? node[tag];
      }
    } catch (_) {
      // An unreadable body is an unknown error.
    }
    return tags;
  }
}
