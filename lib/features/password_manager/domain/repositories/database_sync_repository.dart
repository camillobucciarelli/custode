import '../models/database_sync_mapping.dart';
import '../models/remote_file.dart';
import '../models/storage_account_summary.dart';
import '../models/sync_conflict.dart';

import 'dart:typed_data';

sealed class SyncNowResult {
  const SyncNowResult();
}

class SyncNowSuccess extends SyncNowResult {
  const SyncNowSuccess();
}

class SyncNowConflict extends SyncNowResult {
  const SyncNowConflict(this.conflict);

  final SyncConflict conflict;
}

/// Methods without a mapping to read the provider from take its `providerId`;
/// every other one uses the provider of the database's mapping. A provider this
/// build does not support fails with `CloudStorageErrorCode.unsupportedProvider`
/// before any sign-in, remote call or write.
abstract class DatabaseSyncRepository {
  /// The providers this build supports.
  Set<String> get availableProviderIds;

  Future<bool> isConnected({required String providerId});
  Future<void> connect({required String providerId});

  /// Ends a pending [connect] with `CloudStorageErrorCode.cancelled`. Google's
  /// cannot be ended from here: this does nothing for it.
  Future<void> cancelConnect({required String providerId});
  Future<void> disconnect({required String providerId});
  Future<void> removeMapping(String databasePath);
  Future<DatabaseSyncMappingPathMove> moveMappingPath({
    required String fromDatabasePath,
    required String toDatabasePath,
  });
  Future<void> restoreMappingPathMove(DatabaseSyncMappingPathMove move);

  Future<DatabaseSyncMapping?> getMapping(String databasePath);

  /// spec-005 AC4: every local database's Drive mapping, used by the remote
  /// file picker to warn when a file is already linked elsewhere.
  Future<List<DatabaseSyncMapping>> getAllMappings();
  Future<void> setAutoSync(String databasePath, bool enabled);
  Future<List<RemoteFile>> listRemoteFiles({
    required String providerId,
    String? query,
  });

  /// Remote identity is `(providerId, fileId)`.
  Future<Uint8List> downloadRemoteFile(
    String fileId, {
    required String providerId,
  });

  /// Makes [bytes], just installed at [databasePath] from its linked remote
  /// file, the version the next sync compares both sides against.
  Future<void> setDownloadedBaseline(String databasePath, Uint8List bytes);

  /// C-2: the connected Google account's display label/email, or the
  /// desktop fallback when identity cannot be determined without expanding
  /// OAuth scopes.
  Future<StorageAccountSummary> getConnectedAccount({
    required String providerId,
  });
  Future<DatabaseSyncMapping> linkDatabaseToRemote({
    required String databasePath,
    required String providerId,
    String? remoteFileId,
    String? remoteFileName,
  });

  /// [shownConflict] is the conflict the user decided on. `keepLocal` uploads
  /// only while the remote still matches it; otherwise, or when it is missing,
  /// the current conflict is returned and nothing is written.
  Future<SyncNowResult> syncNow(
    String databasePath, {
    SyncConflictResolution? resolution,
    SyncConflict? shownConflict,
  });
}
