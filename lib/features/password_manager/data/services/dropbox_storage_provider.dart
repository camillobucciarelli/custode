import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:loggy/loggy.dart';

import '../../domain/models/cloud_storage_error.dart';
import '../../domain/models/database_sync_mapping.dart';
import '../../domain/models/remote_file.dart';
import '../../domain/models/storage_account_summary.dart';
import '../../domain/repositories/cloud_storage_provider.dart';
import 'dropbox_api_service.dart';
import 'dropbox_auth_service.dart';
import 'dropbox_content_hash.dart';

/// Issue #296: Dropbox behind the storage port. As in
/// `GoogleDriveStorageProvider`, every call runs inside [_guard], so nothing
/// but a `CloudStorageException` leaves this class.
class DropboxStorageProvider implements CloudStorageProvider {
  DropboxStorageProvider({
    required DropboxAuthService authService,
    required DropboxApiService apiService,
  }) : _auth = authService,
       _api = apiService;

  final DropboxAuthService _auth;
  final DropboxApiService _api;

  @override
  String get providerId => dropboxProviderId;

  @override
  String checksumOf(Uint8List bytes) => dropboxContentHash(bytes);

  @override
  Future<bool> isConnected() => _guard(_auth.isConnected);

  @override
  Future<void> connect() => _guard(_auth.connect);

  @override
  Future<void> cancelConnect() => _guard(_auth.cancelSignIn);

  @override
  Future<void> disconnect() => _guard(_auth.disconnect);

  @override
  Future<StorageAccountSummary> getConnectedAccount() =>
      _guard(_api.getAccount);

  @override
  Future<List<RemoteFile>> listKdbxFiles({String? query}) =>
      _guard(() => _api.listKdbxFiles(query: query));

  @override
  Future<RemoteFile> getFileMetadata(String remoteFileId) =>
      _guard(() => _api.getFileMetadata(remoteFileId));

  @override
  Future<RemoteFile> createFile({
    required String name,
    required Uint8List bytes,
  }) => _guard(() => _api.createFile(name: name, bytes: bytes));

  /// Every [RemoteFile] this provider returns has a revision, so a missing
  /// [expectedRevision] is a caller's bug. It is refused as `unknown`, never
  /// as `conflict`: nothing is known about the remote version.
  @override
  Future<RemoteFile> updateFile({
    required String remoteFileId,
    required Uint8List bytes,
    String? expectedRevision,
  }) => _guard(() {
    if (expectedRevision == null) {
      throw const CloudStorageException(CloudStorageErrorCode.unknown);
    }
    return _api.updateFile(
      fileId: remoteFileId,
      revision: expectedRevision,
      bytes: bytes,
    );
  });

  @override
  Future<Uint8List> downloadFile(String remoteFileId) =>
      _guard(() => _api.downloadFile(remoteFileId));

  /// Only the runtime type is logged: a message may carry a path or a token.
  Future<T> _guard<T>(Future<T> Function() call) async {
    try {
      return await call();
    } on CloudStorageException {
      rethrow;
    } catch (error) {
      final code = switch (error) {
        TimeoutException() => CloudStorageErrorCode.timeout,
        SocketException() ||
        http.ClientException() => CloudStorageErrorCode.networkUnavailable,
        FormatException() ||
        TypeError() => CloudStorageErrorCode.malformedResponse,
        _ => CloudStorageErrorCode.unknown,
      };
      logWarning('Dropbox call failed: ${error.runtimeType} -> ${code.name}');
      throw CloudStorageException(code);
    }
  }
}
