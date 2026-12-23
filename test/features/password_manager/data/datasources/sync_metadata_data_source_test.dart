import 'dart:convert';
import 'dart:io';

import 'in_memory_secure_data_source.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:password_manager/core/utils/managed_storage_root.dart';
import 'package:password_manager/features/password_manager/data/datasources/metadata_cipher.dart';
import 'package:password_manager/features/password_manager/data/datasources/sync_metadata_data_source.dart';
import 'package:password_manager/features/password_manager/data/services/cloud_storage_provider_lookup.dart';
import 'package:password_manager/features/password_manager/data/services/database_sync_orchestrator.dart';
import 'package:password_manager/features/password_manager/data/services/drive_auth_service.dart';
import 'package:password_manager/features/password_manager/data/services/google_drive_api_service.dart';
import 'package:password_manager/features/password_manager/data/services/google_drive_storage_provider.dart';
import 'package:path/path.dart' as p;
import 'package:password_manager/features/password_manager/domain/models/cloud_storage_error.dart';
import 'package:password_manager/features/password_manager/domain/models/database_sync_mapping.dart';
import 'package:password_manager/features/password_manager/domain/repositories/database_sync_repository.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _FakePathProvider extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  final String basePath;
  _FakePathProvider(this.basePath);

  @override
  Future<String?> getApplicationDocumentsPath() async => basePath;

  @override
  Future<String?> getApplicationSupportPath() async => basePath;
}

class _TokenOnlyAuth implements DriveAuthService {
  @override
  Future<String> getValidAccessToken({bool forceRefresh = false}) async =>
      'token';

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName} not needed here');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('sync_metadata_test_');
    PathProviderPlatform.instance = _FakePathProvider(tempDir.path);
  });

  tearDown(() async {
    await tempDir.delete(recursive: true);
  });

  group('SyncMetadataDataSource', () {
    test('moveMappingPath updates the path payload; the id key is stable '
        '(spec 014 FR-6)', () async {
      final dataSource = SyncMetadataDataSourceImpl(
        secureDataSource: InMemorySecureDataSource(),
      );

      const oldPath = '/tmp/old.kdbx';
      const newPath = '/tmp/new.kdbx';
      await dataSource.upsertMapping(
        'db-1',
        const DatabaseSyncMapping(
          databasePath: oldPath,
          providerId: 'google_drive',
          remoteFileId: 'drive-id',
          remoteFileName: 'vault.kdbx',
        ),
      );

      await dataSource.moveMappingPath(
        fromDatabasePath: oldPath,
        toDatabasePath: newPath,
      );

      final mapping = await dataSource.getMapping('db-1');
      expect(mapping, isNotNull);
      expect(mapping!.databasePath, newPath);
      expect(mapping.remoteFileId, 'drive-id');
    });
  });

  group('spec 010 mapping migration (T103/T104)', () {
    late InMemorySecureDataSource secure;
    late EncryptedMetadataStore store;
    late File mappingsFile;

    setUp(() async {
      secure = InMemorySecureDataSource();
      store = EncryptedMetadataStore(secureDataSource: secure);
      final root = await ManagedStorageRoot.resolveDirectory();
      final dir = Directory(p.join(root.path, 'metadata'));
      await dir.create(recursive: true);
      mappingsFile = File(p.join(dir.path, 'sync_mappings.json'));
    });

    const v1 = <String, dynamic>{
      'databaseId': 'db-1',
      'databasePath': '/tmp/legacy.kdbx',
      'driveFileId': 'legacy-remote-id',
      'driveFileName': 'legacy.kdbx',
      'lastSyncedLocalChecksum': 'local-sum',
      'lastSyncedRemoteChecksum': 'remote-sum',
      'lastSyncedRemoteModifiedTime': '2026-01-02T03:04:05.000Z',
      'lastSyncAt': '2026-01-03T00:00:00.000Z',
      'autoSyncEnabled': false,
      'lastError': 'old error',
    };

    test(
      'a v1 file decodes as google_drive and reading rewrites nothing',
      () async {
        await store.writeString(mappingsFile, jsonEncode([v1]));
        final rawBefore = await store.readString(mappingsFile);
        final dataSource = SyncMetadataDataSourceImpl(secureDataSource: secure);

        final mapping = (await dataSource.getMapping('db-1'))!;
        await dataSource.getAllMappings();

        expect(mapping.providerId, 'google_drive');
        expect(mapping.remoteFileId, 'legacy-remote-id');
        expect(mapping.remoteFileName, 'legacy.kdbx');
        expect(mapping.lastSyncedLocalChecksum, 'local-sum');
        expect(mapping.lastSyncedRemoteChecksum, 'remote-sum');
        expect(mapping.autoSyncEnabled, isFalse);
        expect(mapping.lastError, 'old error');
        expect(
          await store.readString(mappingsFile),
          rawBefore,
          reason: 'reads are side-effect free',
        );
      },
    );

    test(
      'the next successful save writes every mapping forward as v2',
      () async {
        await store.writeString(mappingsFile, jsonEncode([v1]));
        final dataSource = SyncMetadataDataSourceImpl(secureDataSource: secure);
        final mapping = (await dataSource.getMapping('db-1'))!;

        await dataSource.upsertMapping(
          'db-1',
          mapping.copyWith(autoSyncEnabled: true),
        );

        final raw = jsonDecode((await store.readString(mappingsFile))!) as List;
        final entry = raw.single as Map<String, dynamic>;
        expect(entry['schemaVersion'], 2);
        expect(entry['providerId'], 'google_drive');
        expect(entry['remoteFileId'], 'legacy-remote-id');
        expect(entry['remoteFileName'], 'legacy.kdbx');
        expect(entry.containsKey('driveFileId'), isFalse);
        expect(entry.containsKey('driveFileName'), isFalse);
        expect(entry['lastSyncedLocalChecksum'], 'local-sum');
        expect(entry['lastSyncedRemoteChecksum'], 'remote-sum');
        expect(
          entry['lastSyncedRemoteModifiedTime'],
          '2026-01-02T03:04:05.000Z',
        );
        expect(entry['lastSyncAt'], '2026-01-03T00:00:00.000Z');
        expect(entry['autoSyncEnabled'], isTrue);
        expect(entry['lastError'], 'old error');

        final again = (await dataSource.getMapping('db-1'))!;
        expect(again.remoteFileId, 'legacy-remote-id');
        expect(again.autoSyncEnabled, isTrue);
      },
    );

    // Issue #296 T012: files written by released versions, through the real
    // store, lookup, orchestrator and Google adapter. Checksums are literals so
    // that a change of algorithm cannot go unnoticed.
    for (final version in [1, 2]) {
      test('a v$version Google mapping loads, syncs and saves with identity, '
          'baselines and settings intact', () async {
        const baseline = 'e10adc3949ba59abbe56e057f20f883e'; // 123456
        const edited = 'c33367701511b4f6020ec61ded352059'; // 654321
        // Outside the documents root, so that the path is stored as it is.
        final vaultDir = await Directory.systemTemp.createTemp('sync_vault_');
        addTearDown(() => vaultDir.delete(recursive: true));
        final vault = File(p.join(vaultDir.path, 'legacy.kdbx'));
        await vault.writeAsString('123456');
        final stored = {
          ...v1,
          'databasePath': vault.path,
          'lastSyncedLocalChecksum': baseline,
          'lastSyncedRemoteChecksum': baseline,
        };
        if (version == 2) {
          stored
            ..remove('driveFileId')
            ..remove('driveFileName')
            ..addAll({
              'schemaVersion': 2,
              'providerId': 'google_drive',
              'remoteFileId': 'legacy-remote-id',
              'remoteFileName': 'legacy.kdbx',
            });
        }
        await store.writeString(mappingsFile, jsonEncode([stored]));
        final rawBefore = await store.readString(mappingsFile);

        var remote = '123456';
        var online = false;
        final requests = <String>[];
        final auth = _TokenOnlyAuth();
        final orchestrator = DatabaseSyncOrchestrator(
          syncMetadataDataSource: SyncMetadataDataSourceImpl(
            secureDataSource: secure,
          ),
          cloudStorageProviders: CloudStorageProviderLookup(
            googleDrive: GoogleDriveStorageProvider(
              authService: auth,
              apiService: GoogleDriveApiService(
                driveAuthService: auth,
                httpClient: MockClient((request) async {
                  requests.add('${request.method} ${request.url.path}');
                  if (!online) return http.Response('', 503);
                  if (request.method == 'PATCH') remote = request.body;
                  return http.Response(
                    jsonEncode({
                      'id': 'legacy-remote-id',
                      'name': 'legacy.kdbx',
                      'md5Checksum': remote == '123456' ? baseline : edited,
                      'modifiedTime': '2026-02-03T04:05:06.000Z',
                    }),
                    200,
                  );
                }),
              ),
            ),
          ),
          resolveDatabaseId: (_) async => 'db-1',
        );
        Future<Map<String, dynamic>> saved() async =>
            (jsonDecode((await store.readString(mappingsFile))!) as List).single
                as Map<String, dynamic>;

        // Load, and a sync that fails: the file is not touched.
        final loaded = (await orchestrator.getMapping(vault.path))!;
        expect(loaded.providerId, 'google_drive');
        expect(loaded.remoteFileId, 'legacy-remote-id');
        expect(loaded.lastSyncedLocalChecksum, baseline);
        expect(loaded.lastSyncedRemoteChecksum, baseline);
        expect(loaded.autoSyncEnabled, isFalse);
        expect(loaded.lastError, 'old error');
        await expectLater(
          orchestrator.syncNow(vault.path),
          throwsA(isA<CloudStorageException>()),
        );
        expect(await store.readString(mappingsFile), rawBefore);

        // Nothing changed on either side: the old baseline still matches, so
        // there is no conflict and no transfer. A success clears the error.
        online = true;
        requests.clear();
        expect(await orchestrator.syncNow(vault.path), isA<SyncNowSuccess>());
        const file = '/drive/v3/files/legacy-remote-id';
        expect(requests, ['GET $file']);
        final unchanged = await saved();
        final expected = {
          'schemaVersion': 2,
          'databaseId': 'db-1',
          'databasePath': vault.path,
          'providerId': 'google_drive',
          'remoteFileId': 'legacy-remote-id',
          'remoteFileName': 'legacy.kdbx',
          'lastSyncedLocalChecksum': baseline,
          'lastSyncedRemoteChecksum': baseline,
          'lastSyncedRemoteModifiedTime': '2026-01-02T03:04:05.000Z',
          'lastSyncAt': unchanged['lastSyncAt'],
          'autoSyncEnabled': false,
          'lastError': null,
        };
        expect(unchanged, expected);

        // A local edit is uploaded over the same file, with MD5 baselines.
        requests.clear();
        await vault.writeAsString('654321');
        expect(await orchestrator.syncNow(vault.path), isA<SyncNowSuccess>());
        expect(requests, ['GET $file', 'PATCH /upload$file', 'GET $file']);
        expect(remote, '654321');
        final uploaded = await saved();
        expect(uploaded, {
          ...expected,
          'lastSyncedLocalChecksum': edited,
          'lastSyncedRemoteChecksum': edited,
          'lastSyncedRemoteModifiedTime': '2026-02-03T04:05:06.000Z',
          'lastSyncAt': uploaded['lastSyncAt'],
        });
      });
    }

    test(
      'a malformed mapping fails closed: nothing dropped, nothing rewritten',
      () async {
        final malformed = {...v1}..remove('driveFileId');
        await store.writeString(mappingsFile, jsonEncode([v1, malformed]));
        final rawBefore = await store.readString(mappingsFile);
        final dataSource = SyncMetadataDataSourceImpl(secureDataSource: secure);

        await expectLater(
          dataSource.getAllMappings(),
          throwsA(isA<SyncMappingDecodeException>()),
        );
        await expectLater(
          dataSource.upsertMapping(
            'db-2',
            const DatabaseSyncMapping(
              databasePath: '/tmp/new.kdbx',
              providerId: 'google_drive',
              remoteFileId: 'x',
              remoteFileName: 'x.kdbx',
            ),
          ),
          throwsA(isA<SyncMappingDecodeException>()),
        );
        expect(await store.readString(mappingsFile), rawBefore);
      },
    );
  });
}
