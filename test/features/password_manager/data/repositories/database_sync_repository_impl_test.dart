import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:password_manager/features/password_manager/data/datasources/sync_metadata_data_source.dart';
import 'package:password_manager/features/password_manager/data/repositories/database_sync_repository_impl.dart';
import 'package:password_manager/features/password_manager/data/services/cloud_storage_provider_lookup.dart';
import 'package:password_manager/features/password_manager/data/services/database_sync_orchestrator.dart';
import 'package:password_manager/features/password_manager/domain/models/cloud_storage_error.dart';
import 'package:password_manager/features/password_manager/domain/models/database_sync_mapping.dart';
import 'package:password_manager/features/password_manager/domain/models/remote_file.dart';
import 'package:password_manager/features/password_manager/domain/models/storage_account_summary.dart';
import 'package:password_manager/features/password_manager/domain/repositories/cloud_storage_provider.dart';

// spec 010 T303 — the application repository delegates connection/account to
// the provider port and every workflow operation to the orchestrator (which
// reaches the same provider only for remote bytes/metadata).
void main() {
  late _CountingProvider provider;
  late _CountingProvider dropbox;
  late _InMemoryMetadata metadata;
  late DatabaseSyncRepositoryImpl repository;

  setUp(() {
    provider = _CountingProvider('google_drive');
    dropbox = _CountingProvider('dropbox');
    final providers = CloudStorageProviderLookup(
      googleDrive: provider,
      dropbox: dropbox,
    );
    metadata = _InMemoryMetadata();
    repository = DatabaseSyncRepositoryImpl(
      cloudStorageProviders: providers,
      databaseSyncOrchestrator: DatabaseSyncOrchestrator(
        syncMetadataDataSource: metadata,
        cloudStorageProviders: providers,
        resolveDatabaseId: (path) async => path,
      ),
    );
  });

  // Each provider is asked about itself only.
  for (final id in ['google_drive', 'dropbox']) {
    test('$id: connection, account, list and download reach that provider '
        'alone', () async {
      final (chosen, other) = id == 'dropbox'
          ? (dropbox, provider)
          : (provider, dropbox);

      await repository.connect(providerId: id);
      await repository.cancelConnect(providerId: id);
      await repository.disconnect(providerId: id);
      expect(await repository.isConnected(providerId: id), isTrue);
      expect(
        await repository.getConnectedAccount(providerId: id),
        StorageAccountSummary(displayLabel: id),
      );
      expect(await repository.listRemoteFiles(providerId: id, query: 'q'), [
        chosen.file,
      ]);
      expect(
        await repository.downloadRemoteFile('r1', providerId: id),
        Uint8List.fromList([7]),
      );

      expect(chosen.calls, [
        'connect',
        'cancelConnect',
        'disconnect',
        'isConnected',
        'account',
        'list:q',
        'download:r1',
      ]);
      expect(other.calls, isEmpty);
    });
  }

  test('the available providers are the ones of the build', () {
    expect(repository.availableProviderIds, {'google_drive', 'dropbox'});
    expect(CloudStorageProviderLookup(googleDrive: provider).providerIds, {
      'google_drive',
    });
  });

  test('an unknown provider id is refused before any provider is asked or '
      'anything is written', () async {
    final dir = await Directory.systemTemp.createTemp('sync_repo_impl_');
    addTearDown(() => dir.delete(recursive: true));
    final db = File('${dir.path}/vault.kdbx')..writeAsBytesSync([1, 2, 3]);
    const id = 'unknown_provider';

    for (final call in <Future<void> Function()>[
      () => repository.connect(providerId: id),
      () => repository.cancelConnect(providerId: id),
      () => repository.disconnect(providerId: id),
      () => repository.isConnected(providerId: id),
      () => repository.getConnectedAccount(providerId: id),
      () => repository.listRemoteFiles(providerId: id),
      () => repository.downloadRemoteFile('r1', providerId: id),
      () => repository.linkDatabaseToRemote(
        databasePath: db.path,
        providerId: id,
        remoteFileId: 'r1',
      ),
      () => repository.linkDatabaseToRemote(
        databasePath: db.path,
        providerId: id,
      ),
    ]) {
      await expectLater(
        call(),
        throwsA(
          isA<CloudStorageException>().having(
            (e) => e.code,
            'code',
            CloudStorageErrorCode.unsupportedProvider,
          ),
        ),
      );
    }

    expect([...provider.calls, ...dropbox.calls], isEmpty);
    expect(await metadata.getMapping(db.path), isNull);
    expect(dir.listSync(), hasLength(1));
  });

  test('link persists a mapping carrying the chosen provider id', () async {
    final dir = await Directory.systemTemp.createTemp('sync_repo_impl_');
    addTearDown(() => dir.delete(recursive: true));
    final db = File('${dir.path}/vault.kdbx')
      ..writeAsBytesSync([1, 2, 3], flush: true);

    final mapping = await repository.linkDatabaseToRemote(
      databasePath: db.path,
      providerId: 'dropbox',
      remoteFileId: 'r1',
    );

    expect(mapping.providerId, 'dropbox');
    expect(mapping.remoteFileId, 'r1');
    expect(await metadata.getMapping(db.path), isNotNull);
    expect(dropbox.calls, ['metadata:r1']);
    expect(provider.calls, isEmpty);
  });

  test('syncNow on an unlinked path fails in the orchestrator', () async {
    await expectLater(repository.syncNow('/nowhere.kdbx'), throwsException);
    expect(provider.calls, isEmpty);
  });
}

class _CountingProvider implements CloudStorageProvider {
  _CountingProvider(this.providerId);

  final calls = <String>[];
  late final file = RemoteFile(
    providerId: providerId,
    id: 'r1',
    name: 'vault.kdbx',
  );

  @override
  final String providerId;

  @override
  String checksumOf(Uint8List bytes) => md5.convert(bytes).toString();

  @override
  Future<bool> isConnected() async {
    calls.add('isConnected');
    return true;
  }

  @override
  Future<void> connect() async => calls.add('connect');

  @override
  Future<void> cancelConnect() async => calls.add('cancelConnect');

  @override
  Future<void> disconnect() async => calls.add('disconnect');

  @override
  Future<StorageAccountSummary> getConnectedAccount() async {
    calls.add('account');
    return StorageAccountSummary(displayLabel: providerId);
  }

  @override
  Future<List<RemoteFile>> listKdbxFiles({String? query}) async {
    calls.add('list:$query');
    return [file];
  }

  @override
  Future<RemoteFile> getFileMetadata(String remoteFileId) async {
    calls.add('metadata:$remoteFileId');
    return file;
  }

  @override
  Future<RemoteFile> createFile({
    required String name,
    required Uint8List bytes,
  }) async {
    calls.add('create:$name');
    return file;
  }

  @override
  Future<RemoteFile> updateFile({
    required String remoteFileId,
    required Uint8List bytes,
    String? expectedRevision,
  }) async {
    calls.add('update:$remoteFileId');
    return file;
  }

  @override
  Future<Uint8List> downloadFile(String remoteFileId) async {
    calls.add('download:$remoteFileId');
    return Uint8List.fromList([7]);
  }
}

class _InMemoryMetadata implements SyncMetadataDataSource {
  final Map<String, DatabaseSyncMapping> _mappings = {};

  @override
  Future<DatabaseSyncMapping?> getMapping(String databaseId) async =>
      _mappings[databaseId];

  @override
  Future<void> upsertMapping(
    String databaseId,
    DatabaseSyncMapping mapping,
  ) async {
    _mappings[databaseId] = mapping;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName} not needed here');
}
