import '../../domain/models/database_sync_mapping.dart';
import '../../domain/models/remote_file.dart';
import '../../domain/models/storage_account_summary.dart';
import '../../domain/models/sync_conflict.dart';
import '../../domain/repositories/database_sync_repository.dart';

import 'dart:typed_data';

import '../services/cloud_storage_provider_lookup.dart';
import '../services/database_sync_orchestrator.dart';

class DatabaseSyncRepositoryImpl implements DatabaseSyncRepository {
  DatabaseSyncRepositoryImpl({
    required this._cloudStorageProviders,
    required this._databaseSyncOrchestrator,
  });

  final CloudStorageProviderLookup _cloudStorageProviders;
  final DatabaseSyncOrchestrator _databaseSyncOrchestrator;

  @override
  Set<String> get availableProviderIds => _cloudStorageProviders.providerIds;

  @override
  Future<void> cancelConnect({required String providerId}) async {
    return _cloudStorageProviders.byId(providerId).cancelConnect();
  }

  @override
  Future<void> connect({required String providerId}) async {
    return _cloudStorageProviders.byId(providerId).connect();
  }

  @override
  Future<void> disconnect({required String providerId}) async {
    return _cloudStorageProviders.byId(providerId).disconnect();
  }

  @override
  Future<void> removeMapping(String databasePath) {
    return _databaseSyncOrchestrator.removeMapping(databasePath);
  }

  @override
  Future<DatabaseSyncMappingPathMove> moveMappingPath({
    required String fromDatabasePath,
    required String toDatabasePath,
  }) {
    return _databaseSyncOrchestrator.moveMappingPath(
      fromDatabasePath: fromDatabasePath,
      toDatabasePath: toDatabasePath,
    );
  }

  @override
  Future<void> restoreMappingPathMove(DatabaseSyncMappingPathMove move) {
    return _databaseSyncOrchestrator.restoreMappingPathMove(move);
  }

  @override
  Future<DatabaseSyncMapping?> getMapping(String databasePath) {
    return _databaseSyncOrchestrator.getMapping(databasePath);
  }

  @override
  Future<List<DatabaseSyncMapping>> getAllMappings() {
    return _databaseSyncOrchestrator.getAllMappings();
  }

  @override
  Future<bool> isConnected({required String providerId}) async {
    return _cloudStorageProviders.byId(providerId).isConnected();
  }

  @override
  Future<StorageAccountSummary> getConnectedAccount({
    required String providerId,
  }) async {
    return _cloudStorageProviders.byId(providerId).getConnectedAccount();
  }

  @override
  Future<DatabaseSyncMapping> linkDatabaseToRemote({
    required String databasePath,
    required String providerId,
    String? remoteFileId,
    String? remoteFileName,
  }) {
    return _databaseSyncOrchestrator.linkDatabaseToRemote(
      databasePath: databasePath,
      providerId: providerId,
      remoteFileId: remoteFileId,
      remoteFileName: remoteFileName,
    );
  }

  @override
  Future<List<RemoteFile>> listRemoteFiles({
    required String providerId,
    String? query,
  }) {
    return _databaseSyncOrchestrator.listRemoteFiles(
      providerId: providerId,
      query: query,
    );
  }

  @override
  Future<Uint8List> downloadRemoteFile(
    String fileId, {
    required String providerId,
  }) {
    return _databaseSyncOrchestrator.downloadRemoteFile(
      fileId,
      providerId: providerId,
    );
  }

  @override
  Future<void> setDownloadedBaseline(String databasePath, Uint8List bytes) {
    return _databaseSyncOrchestrator.setDownloadedBaseline(databasePath, bytes);
  }

  @override
  Future<void> setAutoSync(String databasePath, bool enabled) {
    return _databaseSyncOrchestrator.setAutoSync(databasePath, enabled);
  }

  @override
  Future<SyncNowResult> syncNow(
    String databasePath, {
    SyncConflictResolution? resolution,
    SyncConflict? shownConflict,
  }) {
    return _databaseSyncOrchestrator.syncNow(
      databasePath,
      resolution: resolution,
      shownConflict: shownConflict,
    );
  }
}
