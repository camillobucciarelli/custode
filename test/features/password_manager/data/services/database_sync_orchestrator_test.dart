import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:loggy/loggy.dart';
import 'package:password_manager/features/password_manager/data/datasources/sync_metadata_data_source.dart';
import 'package:password_manager/features/password_manager/data/repositories/database_sync_repository_impl.dart';
import 'package:password_manager/features/password_manager/data/services/cloud_storage_provider_lookup.dart';
import 'package:password_manager/features/password_manager/data/services/database_file_hash_recorder.dart';
import 'package:password_manager/features/password_manager/data/services/database_path_mutex.dart';
import 'package:password_manager/features/password_manager/data/services/database_sync_orchestrator.dart';
import 'package:password_manager/features/password_manager/data/services/safe_vault_file_writer.dart';
import 'package:password_manager/features/password_manager/domain/entities/database_record.dart';
import 'package:password_manager/features/password_manager/domain/models/cloud_storage_error.dart';
import 'package:password_manager/features/password_manager/domain/models/database_import_transaction.dart';
import 'package:password_manager/features/password_manager/domain/models/database_sync_mapping.dart';
import 'package:password_manager/features/password_manager/domain/models/remote_file.dart';
import 'package:password_manager/features/password_manager/domain/models/storage_account_summary.dart';
import 'package:password_manager/features/password_manager/domain/models/sync_conflict.dart';
import 'package:password_manager/features/password_manager/domain/repositories/cloud_storage_provider.dart';
import 'package:password_manager/features/password_manager/domain/repositories/database_registry_repository.dart';
import 'package:password_manager/features/password_manager/domain/repositories/database_sync_repository.dart';
import 'package:password_manager/features/password_manager/domain/usecases/create_database_usecase.dart';
import 'package:password_manager/features/password_manager/domain/usecases/get_active_database_usecase.dart';
import 'package:password_manager/features/password_manager/domain/usecases/link_database_to_remote_usecase.dart';
import 'package:password_manager/features/password_manager/domain/usecases/resolve_database_duplicate_usecase.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/database_session_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/session_secret_holder.dart';

import '../../presentation/coordinators/fake_database_ports.dart';
import '../provider_shape.dart';

/// The provider the running test talks to. Also set while the groups are
/// declared, because some compute checksums there.
var _shape = ProviderShape.google;

void main() {
  for (final shape in ProviderShape.values) {
    group('${shape.name} shape:', () {
      _shape = shape;
      setUp(() => _shape = shape);
      _suite();
    });
  }
}

void _suite() {
  late _InMemorySyncMetadataDataSource metadata;
  late _FakeCloudStorageProvider provider;
  late DatabaseSyncOrchestrator orchestrator;

  setUp(() {
    metadata = _InMemorySyncMetadataDataSource();
    provider = _FakeCloudStorageProvider();
    orchestrator = DatabaseSyncOrchestrator(
      syncMetadataDataSource: metadata,
      cloudStorageProviders: CloudStorageProviderLookup(googleDrive: provider),
      // Identity resolver: tests address mappings by path.
      resolveDatabaseId: (databasePath) async => databasePath,
    );
  });

  test(
    'first sync without baseline succeeds when local and remote match',
    () async {
      final localBytes = Uint8List.fromList([1, 2, 3, 4, 5]);
      final localFile = await _createTempDatabase(localBytes);
      addTearDown(() => localFile.parent.delete(recursive: true));

      const remoteFileId = 'remote-file-1';
      final checksum = _hash(localBytes);

      await metadata.upsertMapping(
        localFile.path,
        DatabaseSyncMapping(
          databasePath: localFile.path,
          providerId: 'google_drive',
          remoteFileId: remoteFileId,
          remoteFileName: 'vault.kdbx',
          lastSyncedLocalChecksum: null,
          lastSyncedRemoteChecksum: null,
          lastSyncedRemoteModifiedTime: null,
          lastSyncAt: null,
        ),
      );

      provider.setFile(
        id: remoteFileId,
        name: 'vault.kdbx',
        bytes: localBytes,
        md5Checksum: checksum,
      );

      final result = await orchestrator.syncNow(localFile.path);

      expect(result, isA<SyncNowSuccess>());
      final updated = await metadata.getMapping(localFile.path);
      expect(updated, isNotNull);
      expect(updated!.lastSyncedLocalChecksum, checksum);
      expect(updated.lastSyncedRemoteChecksum, checksum);
      expect(updated.lastSyncAt, isNotNull);
    },
  );

  test(
    'first sync without baseline returns conflict when checksums differ',
    () async {
      final localBytes = Uint8List.fromList([1, 2, 3]);
      final remoteBytes = Uint8List.fromList([9, 8, 7]);
      final localFile = await _createTempDatabase(localBytes);
      addTearDown(() => localFile.parent.delete(recursive: true));

      const remoteFileId = 'remote-file-2';

      await metadata.upsertMapping(
        localFile.path,
        DatabaseSyncMapping(
          databasePath: localFile.path,
          providerId: 'google_drive',
          remoteFileId: remoteFileId,
          remoteFileName: 'vault.kdbx',
        ),
      );

      provider.setFile(
        id: remoteFileId,
        name: 'vault.kdbx',
        bytes: remoteBytes,
        md5Checksum: _hash(remoteBytes),
      );

      final result = await orchestrator.syncNow(localFile.path);

      expect(result, isA<SyncNowConflict>());
      final conflict = (result as SyncNowConflict).conflict;
      expect(conflict.firstSyncWithoutBaseline, isTrue);
      expect(conflict.localChanged, isTrue);
      expect(conflict.remoteChanged, isTrue);
      expect(conflict.localChecksum, _hash(localBytes));
      expect(conflict.remoteChecksum, _hash(remoteBytes));
    },
  );

  for (final baseline in [null, 'old-checksum']) {
    test('a conflict log identifies nothing, baseline: $baseline', () async {
      final logs = _LogSink();
      Loggy.initLoggy(logPrinter: logs);
      final localBytes = Uint8List.fromList([1, 2, 3]);
      final remoteBytes = Uint8List.fromList([9, 8, 7]);
      final localFile = await _createTempDatabase(localBytes);
      addTearDown(() => localFile.parent.delete(recursive: true));
      await metadata.upsertMapping(
        localFile.path,
        DatabaseSyncMapping(
          databasePath: localFile.path,
          providerId: 'google_drive',
          remoteFileId: 'remote-file-log',
          remoteFileName: 'private-name.kdbx',
          lastSyncedLocalChecksum: baseline,
          lastSyncedRemoteChecksum: baseline,
        ),
      );
      provider.setFile(
        id: 'remote-file-log',
        name: 'private-name.kdbx',
        bytes: remoteBytes,
        md5Checksum: _hash(remoteBytes),
      );

      expect(
        await orchestrator.syncNow(localFile.path),
        isA<SyncNowConflict>(),
      );

      final log = logs.messages.single;
      for (final private in [
        localFile.parent.path,
        '.kdbx',
        'remote-file-log',
        'old-checksum',
        _hash(localBytes),
        _hash(remoteBytes),
      ]) {
        expect(log, isNot(contains(private)));
      }
      expect(log, contains('provider: google_drive'));
    });
  }

  test('remote checksum fallback via download avoids false conflict', () async {
    final localBytes = Uint8List.fromList([11, 12, 13, 14]);
    final localFile = await _createTempDatabase(localBytes);
    addTearDown(() => localFile.parent.delete(recursive: true));

    const remoteFileId = 'remote-file-3';
    final checksum = _hash(localBytes);

    await metadata.upsertMapping(
      localFile.path,
      DatabaseSyncMapping(
        databasePath: localFile.path,
        providerId: 'google_drive',
        remoteFileId: remoteFileId,
        remoteFileName: 'vault.kdbx',
      ),
    );

    provider.setFile(
      id: remoteFileId,
      name: 'vault.kdbx',
      bytes: localBytes,
      md5Checksum: null,
    );

    final result = await orchestrator.syncNow(localFile.path);

    expect(result, isA<SyncNowSuccess>());
    final updated = await metadata.getMapping(localFile.path);
    expect(updated, isNotNull);
    expect(updated!.lastSyncedLocalChecksum, checksum);
    expect(updated.lastSyncedRemoteChecksum, checksum);
  });

  // ---------------------------------------------------------------------------
  // spec 010 T002 — sync algorithm characterization. These pin the decision
  // branches of `syncNow` against the unmodified production code so the
  // provider-port refactor can prove it changed no branch.
  // ---------------------------------------------------------------------------

  Future<({File localFile, String remoteFileId})> seedBaseline({
    required Uint8List localBytes,
    required Uint8List remoteBytes,
    required String previousLocalChecksum,
    required String previousRemoteChecksum,
  }) async {
    final localFile = await _createTempDatabase(localBytes);
    addTearDown(() => localFile.parent.delete(recursive: true));
    const remoteFileId = 'remote-baseline';
    await metadata.upsertMapping(
      localFile.path,
      DatabaseSyncMapping(
        databasePath: localFile.path,
        providerId: 'google_drive',
        remoteFileId: remoteFileId,
        remoteFileName: 'vault.kdbx',
        lastSyncedLocalChecksum: previousLocalChecksum,
        lastSyncedRemoteChecksum: previousRemoteChecksum,
        lastSyncAt: DateTime(2026),
        lastError: 'stale error',
      ),
    );
    provider.setFile(
      id: remoteFileId,
      name: 'vault.kdbx',
      bytes: remoteBytes,
      md5Checksum: provider.hash(remoteBytes),
    );
    return (localFile: localFile, remoteFileId: remoteFileId);
  }

  test(
    'T002 no-change: neither side moved -> no transfer, stamp only',
    () async {
      final bytes = Uint8List.fromList([1, 2, 3]);
      final sum = _hash(bytes);
      final seed = await seedBaseline(
        localBytes: bytes,
        remoteBytes: bytes,
        previousLocalChecksum: sum,
        previousRemoteChecksum: sum,
      );

      final result = await orchestrator.syncNow(seed.localFile.path);

      expect(result, isA<SyncNowSuccess>());
      expect(provider.updateCalls, 0);
      expect(provider.downloadCalls, 0);
      final updated = (await metadata.getMapping(seed.localFile.path))!;
      expect(updated.lastSyncedLocalChecksum, sum);
      expect(updated.lastSyncedRemoteChecksum, sum);
      expect(updated.lastError, isNull, reason: 'success clears lastError');
      expect(updated.lastSyncAt!.isAfter(DateTime(2026)), isTrue);
    },
  );

  test('T002 local-only: upload, remote baseline follows upload', () async {
    final oldBytes = Uint8List.fromList([1, 2, 3]);
    final newLocal = Uint8List.fromList([4, 5, 6]);
    final oldSum = _hash(oldBytes);
    final seed = await seedBaseline(
      localBytes: newLocal,
      remoteBytes: oldBytes,
      previousLocalChecksum: oldSum,
      previousRemoteChecksum: oldSum,
    );

    final result = await orchestrator.syncNow(seed.localFile.path);

    expect(result, isA<SyncNowSuccess>());
    expect(provider.updateCalls, 1);
    expect(provider.downloadCalls, 0);
    expect(await provider.downloadFile(seed.remoteFileId), newLocal);
    final updated = (await metadata.getMapping(seed.localFile.path))!;
    final newSum = _hash(newLocal);
    expect(updated.lastSyncedLocalChecksum, newSum);
    expect(updated.lastSyncedRemoteChecksum, newSum);
    expect(await seed.localFile.readAsBytes(), newLocal);
  });

  test(
    'T002 remote-only: download replaces local, local baseline follows',
    () async {
      final oldBytes = Uint8List.fromList([1, 2, 3]);
      final newRemote = Uint8List.fromList([7, 8, 9]);
      final oldSum = _hash(oldBytes);
      final seed = await seedBaseline(
        localBytes: oldBytes,
        remoteBytes: newRemote,
        previousLocalChecksum: oldSum,
        previousRemoteChecksum: oldSum,
      );

      final result = await orchestrator.syncNow(seed.localFile.path);

      expect(result, isA<SyncNowSuccess>());
      expect(provider.updateCalls, 0);
      expect(provider.downloadCalls, 1);
      expect(await seed.localFile.readAsBytes(), newRemote);
      final updated = (await metadata.getMapping(seed.localFile.path))!;
      final newSum = _hash(newRemote);
      expect(updated.lastSyncedLocalChecksum, newSum);
      expect(updated.lastSyncedRemoteChecksum, newSum);
    },
  );

  group('T002 conflict with baseline (both sides moved)', () {
    final oldBytes = Uint8List.fromList([1, 2, 3]);
    final newLocal = Uint8List.fromList([4, 5, 6]);
    final newRemote = Uint8List.fromList([7, 8, 9]);
    final oldSum = _hash(oldBytes);

    Future<({File localFile, String remoteFileId})> seedConflict() =>
        seedBaseline(
          localBytes: newLocal,
          remoteBytes: newRemote,
          previousLocalChecksum: oldSum,
          previousRemoteChecksum: oldSum,
        );

    for (final resolution in [null, SyncConflictResolution.cancel]) {
      test(
        'resolution=$resolution -> conflict returned, nothing written',
        () async {
          final seed = await seedConflict();
          final before = await metadata.getMapping(seed.localFile.path);

          final result = await orchestrator.syncNow(
            seed.localFile.path,
            resolution: resolution,
          );

          expect(result, isA<SyncNowConflict>());
          final conflict = (result as SyncNowConflict).conflict;
          expect(conflict.firstSyncWithoutBaseline, isFalse);
          expect(conflict.localChanged, isTrue);
          expect(conflict.remoteChanged, isTrue);
          expect(conflict.previousLocalChecksum, oldSum);
          expect(conflict.previousRemoteChecksum, oldSum);
          expect(conflict.remoteChecksumComputedFromDownload, isFalse);
          expect(provider.updateCalls, 0);
          expect(provider.downloadCalls, 0);
          expect(await seed.localFile.readAsBytes(), newLocal);
          expect(await metadata.getMapping(seed.localFile.path), before);
        },
      );
    }

    test('keepLocal -> upload local, remote baseline follows upload', () async {
      final seed = await seedConflict();
      final shown = await orchestrator.syncNow(seed.localFile.path);

      final result = await orchestrator.syncNow(
        seed.localFile.path,
        resolution: SyncConflictResolution.keepLocal,
        shownConflict: (shown as SyncNowConflict).conflict,
      );

      expect(result, isA<SyncNowSuccess>());
      expect(provider.updateCalls, 1);
      expect(provider.downloadCalls, 0);
      expect(await provider.downloadFile(seed.remoteFileId), newLocal);
      expect(await seed.localFile.readAsBytes(), newLocal);
      final updated = (await metadata.getMapping(seed.localFile.path))!;
      final newSum = _hash(newLocal);
      expect(updated.lastSyncedLocalChecksum, newSum);
      expect(updated.lastSyncedRemoteChecksum, newSum);
      expect(updated.lastError, isNull);
    });

    test(
      'useRemote -> download replaces local, local baseline follows',
      () async {
        final seed = await seedConflict();

        final result = await orchestrator.syncNow(
          seed.localFile.path,
          resolution: SyncConflictResolution.useRemote,
        );

        expect(result, isA<SyncNowSuccess>());
        expect(provider.updateCalls, 0);
        expect(provider.downloadCalls, 1);
        expect(await seed.localFile.readAsBytes(), newRemote);
        final updated = (await metadata.getMapping(seed.localFile.path))!;
        final newSum = _hash(newRemote);
        expect(updated.lastSyncedLocalChecksum, newSum);
        expect(updated.lastSyncedRemoteChecksum, newSum);
        expect(updated.lastError, isNull);
      },
    );
  });

  // The user decides on the remote version the conflict sheet showed. If the
  // remote moved on since, keeping local would overwrite an unseen version.
  group('keepLocal only replaces the remote version the user was shown', () {
    final localBytes = Uint8List.fromList([4, 5, 6]);
    final shownRemote = Uint8List.fromList([7, 8, 9]);
    final unseenRemote = Uint8List.fromList([10, 11, 12]);
    const remoteFileId = 'remote-race';

    Future<File> seed({required String? baseline}) async {
      final localFile = await _createTempDatabase(localBytes);
      addTearDown(() => localFile.parent.delete(recursive: true));
      await metadata.upsertMapping(
        localFile.path,
        DatabaseSyncMapping(
          databasePath: localFile.path,
          providerId: 'google_drive',
          remoteFileId: remoteFileId,
          remoteFileName: 'vault.kdbx',
          lastSyncedLocalChecksum: baseline,
          lastSyncedRemoteChecksum: baseline,
        ),
      );
      return localFile;
    }

    void setRemote(Uint8List bytes) => provider.setFile(
      id: remoteFileId,
      name: 'vault.kdbx',
      bytes: bytes,
      md5Checksum: _hash(bytes),
    );

    for (final (branch, baseline) in [
      ('first sync without baseline', null),
      ('both sides changed', 'old-checksum'),
    ]) {
      test('$branch: remote changed after the conflict -> new conflict, '
          'nothing written; keeping local on that one uploads', () async {
        final localFile = await seed(baseline: baseline);
        setRemote(shownRemote);
        final before = await metadata.getMapping(localFile.path);
        final shown = await orchestrator.syncNow(localFile.path);
        expect(shown, isA<SyncNowConflict>());

        setRemote(unseenRemote);
        final result = await orchestrator.syncNow(
          localFile.path,
          resolution: SyncConflictResolution.keepLocal,
          shownConflict: (shown as SyncNowConflict).conflict,
        );

        expect(provider.updateCalls, 0, reason: 'unseen remote overwritten');
        expect(result, isA<SyncNowConflict>());
        expect(
          (result as SyncNowConflict).conflict.remoteChecksum,
          _hash(unseenRemote),
        );
        expect(await provider.downloadFile(remoteFileId), unseenRemote);
        expect(await localFile.readAsBytes(), localBytes);
        expect(await metadata.getMapping(localFile.path), before);

        final second = await orchestrator.syncNow(
          localFile.path,
          resolution: SyncConflictResolution.keepLocal,
          shownConflict: result.conflict,
        );
        expect(second, isA<SyncNowSuccess>());
        expect(provider.updateCalls, 1);
        expect(await provider.downloadFile(remoteFileId), localBytes);
        final updated = (await metadata.getMapping(localFile.path))!;
        final localSum = _hash(localBytes);
        expect(updated.lastSyncedLocalChecksum, localSum);
        expect(updated.lastSyncedRemoteChecksum, localSum);
      });

      test('$branch: no shown conflict, or one about another remote file -> '
          'conflict, no upload', () async {
        final localFile = await seed(baseline: baseline);
        setRemote(shownRemote);
        final before = await metadata.getMapping(localFile.path);
        final shownSum = _hash(shownRemote);

        for (final shownConflict in [
          null,
          SyncConflict(
            databasePath: localFile.path,
            remoteFileId: 'another-remote',
            remoteFileName: 'vault.kdbx',
            localChecksum: _hash(localBytes),
            remoteChecksum: shownSum,
          ),
        ]) {
          final result = await orchestrator.syncNow(
            localFile.path,
            resolution: SyncConflictResolution.keepLocal,
            shownConflict: shownConflict,
          );

          expect(result, isA<SyncNowConflict>());
          expect((result as SyncNowConflict).conflict.remoteChecksum, shownSum);
        }
        expect(provider.updateCalls, 0);
        expect(await provider.downloadFile(remoteFileId), shownRemote);
        expect(await localFile.readAsBytes(), localBytes);
        expect(await metadata.getMapping(localFile.path), before);
      });
    }
  });

  // Another device can write between our upload and its read-back. That
  // version was never shown to the user, so it must neither become the
  // baseline nor be overwritten by the next local edit.
  group('another device writes right after our upload', () {
    final baseBytes = Uint8List.fromList([1, 2, 3]);
    final localBytes = Uint8List.fromList([4, 5, 6]);
    final shownRemote = Uint8List.fromList([7, 8, 9]);
    final otherDevice = Uint8List.fromList([10, 11, 12]);
    final nextEdit = Uint8List.fromList([13, 14, 15]);
    final localSum = _hash(localBytes);
    const remoteFileId = 'remote-readback';

    void setRemote(Uint8List bytes) => provider.setFile(
      id: remoteFileId,
      name: 'vault.kdbx',
      bytes: bytes,
      md5Checksum: provider.reportChecksum(bytes),
    );

    Future<File> createLocal() async {
      final localFile = await _createTempDatabase(localBytes);
      addTearDown(() => localFile.parent.delete(recursive: true));
      return localFile;
    }

    Future<File> seedSynced({required Uint8List remote}) async {
      final localFile = await createLocal();
      setRemote(remote);
      await metadata.upsertMapping(
        localFile.path,
        DatabaseSyncMapping(
          databasePath: localFile.path,
          providerId: 'google_drive',
          remoteFileId: remoteFileId,
          remoteFileName: 'vault.kdbx',
          lastSyncedLocalChecksum: _hash(baseBytes),
          lastSyncedRemoteChecksum: _hash(baseBytes),
        ),
      );
      return localFile;
    }

    Future<SyncNowResult> keepLocal(File localFile) async {
      final shown = await orchestrator.syncNow(localFile.path);
      return orchestrator.syncNow(
        localFile.path,
        resolution: SyncConflictResolution.keepLocal,
        shownConflict: (shown as SyncNowConflict).conflict,
      );
    }

    void expectConflictOn(SyncNowResult result, Uint8List remote) {
      expect(result, isA<SyncNowConflict>());
      expect(
        (result as SyncNowConflict).conflict.remoteChecksum,
        _hash(remote),
      );
    }

    // Every way `syncNow` uploads: how to get there, and the upload itself.
    final uploads =
        <
          (
            String,
            Future<File> Function(),
            Future<SyncNowResult> Function(File localFile),
          )
        >[
          (
            'first link, keep local',
            () async {
              final localFile = await createLocal();
              setRemote(shownRemote);
              await orchestrator.linkDatabaseToRemote(
                databasePath: localFile.path,
                providerId: 'google_drive',
                remoteFileId: remoteFileId,
              );
              return localFile;
            },
            keepLocal,
          ),
          (
            'conflict, keep local',
            () => seedSynced(remote: shownRemote),
            keepLocal,
          ),
          (
            'local edit only',
            () => seedSynced(remote: baseBytes),
            (localFile) => orchestrator.syncNow(localFile.path),
          ),
        ];

    for (final (label, report) in <(String, String? Function(Uint8List))>[
      ('checksum present', _hash),
      ('checksum null', (_) => null),
      ('checksum blank', (_) => ' '),
    ]) {
      for (final (path, seed, upload) in uploads) {
        test('$path, $label: conflict on the unseen version, which also '
            'survives the next local edit', () async {
          provider.reportChecksum = report;
          final localFile = await seed();
          final before = await metadata.getMapping(localFile.path);
          provider.onUpdate = (_) => otherDevice;

          final result = await upload(localFile);

          expectConflictOn(result, otherDevice);
          expect(provider.updateCalls, 1);
          expect(await localFile.readAsBytes(), localBytes);
          expect(await metadata.getMapping(localFile.path), before);

          provider.onUpdate = null;
          await localFile.writeAsBytes(nextEdit);
          final next = await orchestrator.syncNow(localFile.path);

          expectConflictOn(next, otherDevice);
          expect(provider.updateCalls, 1);
          expect(await provider.downloadFile(remoteFileId), otherDevice);
          expect(await localFile.readAsBytes(), nextEdit);

          // Once shown, the user can still decide to replace it.
          expect(await keepLocal(localFile), isA<SyncNowSuccess>());
          expect(await provider.downloadFile(remoteFileId), nextEdit);
        });

        test('$path, $label: no race, no false conflict', () async {
          provider.reportChecksum = report;
          final localFile = await seed();

          expect(await upload(localFile), isA<SyncNowSuccess>());

          final mapping = (await metadata.getMapping(localFile.path))!;
          expect(mapping.lastSyncedLocalChecksum, localSum);
          expect(mapping.lastSyncedRemoteChecksum, localSum);
          expect(
            await orchestrator.syncNow(localFile.path),
            isA<SyncNowSuccess>(),
          );
          expect(provider.updateCalls, 1);

          await localFile.writeAsBytes(nextEdit);
          expect(
            await orchestrator.syncNow(localFile.path),
            isA<SyncNowSuccess>(),
          );
          expect(provider.updateCalls, 2);
          expect(await provider.downloadFile(remoteFileId), nextEdit);
        });
      }

      test('new remote file, $label: the other version is not the baseline, '
          'so the next local edit conflicts', () async {
        provider.reportChecksum = report;
        final localFile = await createLocal();
        provider.onCreate = (_) => otherDevice;

        final mapping = await orchestrator.linkDatabaseToRemote(
          databasePath: localFile.path,
          providerId: 'google_drive',
        );
        expect(mapping.lastSyncedLocalChecksum, localSum);
        expect(mapping.lastSyncedRemoteChecksum, localSum);

        await localFile.writeAsBytes(nextEdit);
        expectConflictOn(
          await orchestrator.syncNow(localFile.path),
          otherDevice,
        );
        expect(provider.updateCalls, 0);
        expect(await provider.downloadFile(mapping.remoteFileId), otherDevice);
      });

      test('new remote file, $label: no race, no false conflict', () async {
        provider.reportChecksum = report;
        final localFile = await createLocal();
        await orchestrator.linkDatabaseToRemote(
          databasePath: localFile.path,
          providerId: 'google_drive',
        );

        await localFile.writeAsBytes(nextEdit);
        expect(
          await orchestrator.syncNow(localFile.path),
          isA<SyncNowSuccess>(),
        );
        expect(provider.updateCalls, 1);
      });
    }

    // Issue #296 T009. Drive has no conditional write, so there the first of
    // these races stays open (see the read-back tests above).
    if (_shape.conditionalWrites) {
      for (final (path, seed, upload) in uploads) {
        test('$path: a remote that changes after the metadata read is not '
            'overwritten, and the user decides on it', () async {
          final localFile = await seed();
          final before = await metadata.getMapping(localFile.path);
          provider.beforeUpdate = () => setRemote(otherDevice);

          final result = await upload(localFile);

          expectConflictOn(result, otherDevice);
          expect(provider.updateCalls, 1);
          expect(await provider.downloadFile(remoteFileId), otherDevice);
          expect(await localFile.readAsBytes(), localBytes);
          expect(await metadata.getMapping(localFile.path), before);

          provider.beforeUpdate = null;
          final shown = (result as SyncNowConflict).conflict;
          expect(
            await orchestrator.syncNow(
              localFile.path,
              resolution: SyncConflictResolution.keepLocal,
              shownConflict: shown,
            ),
            isA<SyncNowSuccess>(),
          );
          expect(provider.expectedRevisions.last, shown.remoteRevision);
          expect(await provider.downloadFile(remoteFileId), localBytes);
        });

        test('$path: a remote deleted after the metadata read is not '
            'recreated, and the baseline stays', () async {
          final localFile = await seed();
          final before = await metadata.getMapping(localFile.path);
          provider.beforeUpdate = () => provider.deleteFile(remoteFileId);

          await expectLater(upload(localFile), throwsException);

          expect(provider.updateCalls, 1);
          expect(await provider.listKdbxFiles(), isEmpty);
          expect(await localFile.readAsBytes(), localBytes);
          expect(await metadata.getMapping(localFile.path), before);
        });
      }

      test('one sync reads the metadata once, also to upload', () async {
        final localFile = await seedSynced(remote: baseBytes);

        await orchestrator.syncNow(localFile.path);

        expect(provider.updateCalls, 1);
        expect(provider.getFileMetadataCalls, 1);
      });

      test('a remote that changes while its bytes are downloaded for hashing '
          'is not overwritten', () async {
        provider.reportChecksum = (_) => null;
        final localFile = await seedSynced(remote: baseBytes);
        provider
          ..downloadQueue.add(baseBytes)
          ..onDownload = () {
            provider.onDownload = null;
            setRemote(otherDevice);
          };

        expectConflictOn(
          await orchestrator.syncNow(localFile.path),
          otherDevice,
        );
        expect(provider.updateCalls, 1);
        expect(await provider.downloadFile(remoteFileId), otherDevice);
      });

      for (final (label, now) in [
        ('changed and changed back', shownRemote),
        ('went back to the baseline', baseBytes),
      ]) {
        test('keep local is bound to the revision shown: a remote that $label '
            'meanwhile is a new conflict', () async {
          final localFile = await seedSynced(remote: shownRemote);
          final shown = (await orchestrator.syncNow(
            localFile.path,
          ) as SyncNowConflict).conflict;
          setRemote(otherDevice);
          setRemote(now);

          final result = await orchestrator.syncNow(
            localFile.path,
            resolution: SyncConflictResolution.keepLocal,
            shownConflict: shown,
          );

          expectConflictOn(result, now);
          expect(provider.expectedRevisions, [shown.remoteRevision]);
          expect(await provider.downloadFile(remoteFileId), now);
          expect(
            await orchestrator.syncNow(
              localFile.path,
              resolution: SyncConflictResolution.keepLocal,
              shownConflict: (result as SyncNowConflict).conflict,
            ),
            isA<SyncNowSuccess>(),
          );
        });
      }
    } else {
      test('a conflict error without a revision proves nothing: it surfaces '
          'as before', () async {
        final localFile = await seedSynced(remote: baseBytes);
        provider.updateError = const CloudStorageException(
          CloudStorageErrorCode.conflict,
        );

        await expectLater(
          orchestrator.syncNow(localFile.path),
          throwsA(isA<CloudStorageException>()),
        );
        expect(provider.expectedRevisions, [null]);
      });
    }

    // Against the old baseline this looks like a plain local edit, so without
    // a bound the re-run would upload, race and re-run again, forever.
    test('the remote goes back to the old baseline after every upload: one '
        'upload, then the user decides', () async {
      final localFile = await seedSynced(remote: baseBytes);
      final before = await metadata.getMapping(localFile.path);
      provider.onUpdate = (_) => provider.updateCalls > 5
          ? throw StateError('endless upload loop')
          : baseBytes;

      final result = await orchestrator.syncNow(localFile.path);

      expectConflictOn(result, baseBytes);
      expect(provider.updateCalls, 1);
      expect(await metadata.getMapping(localFile.path), before);
    });

    Future<(File, SyncConflict)> conflictOnOldBaseline() async {
      final localFile = await seedSynced(remote: baseBytes);
      provider.onUpdate = (_) => baseBytes;
      final result = await orchestrator.syncNow(localFile.path);
      provider.onUpdate = null;
      return (localFile, (result as SyncNowConflict).conflict);
    }

    test('old-baseline conflict, use remote: the remote replaces local, '
        'nothing is uploaded', () async {
      final (localFile, shown) = await conflictOnOldBaseline();

      final result = await orchestrator.syncNow(
        localFile.path,
        resolution: SyncConflictResolution.useRemote,
        shownConflict: shown,
      );

      expect(result, isA<SyncNowSuccess>());
      expect(provider.updateCalls, 1);
      expect(await localFile.readAsBytes(), baseBytes);
      final mapping = (await metadata.getMapping(localFile.path))!;
      expect(mapping.lastSyncedLocalChecksum, _hash(baseBytes));
      expect(mapping.lastSyncedRemoteChecksum, _hash(baseBytes));

      final downloads = provider.downloadCalls;
      expect(await orchestrator.syncNow(localFile.path), isA<SyncNowSuccess>());
      expect(provider.updateCalls, 1);
      expect(provider.downloadCalls, downloads);
    });

    test('old-baseline conflict, keep local: local is uploaded', () async {
      final (localFile, shown) = await conflictOnOldBaseline();

      final result = await orchestrator.syncNow(
        localFile.path,
        resolution: SyncConflictResolution.keepLocal,
        shownConflict: shown,
      );

      expect(result, isA<SyncNowSuccess>());
      expect(provider.updateCalls, 2);
      expect(await provider.downloadFile(remoteFileId), localBytes);
    });

    test('the remote changes again before the re-run: the conflict shows the '
        'newest version, and keep local is bound to that one', () async {
      final newest = Uint8List.fromList([16, 17]);
      final localFile = await seedSynced(remote: shownRemote);
      final shown = await orchestrator.syncNow(localFile.path);
      provider.onUpdate = (_) {
        provider.onGetFileMetadata = () => setRemote(newest);
        return otherDevice;
      };

      final result = await orchestrator.syncNow(
        localFile.path,
        resolution: SyncConflictResolution.keepLocal,
        shownConflict: (shown as SyncNowConflict).conflict,
      );
      expectConflictOn(result, newest);

      provider
        ..onUpdate = null
        ..onGetFileMetadata = null;
      expectConflictOn(
        await orchestrator.syncNow(
          localFile.path,
          resolution: SyncConflictResolution.keepLocal,
          shownConflict: shown.conflict,
        ),
        newest,
      );
      expect(provider.updateCalls, 1);
    });

    test('the re-run stays inside the same lock acquisition', () async {
      final mutex = DatabasePathMutex();
      orchestrator = DatabaseSyncOrchestrator(
        syncMetadataDataSource: metadata,
        cloudStorageProviders: CloudStorageProviderLookup(
          googleDrive: provider,
        ),
        resolveDatabaseId: (databasePath) async => databasePath,
        mutex: mutex,
      );
      final localFile = await seedSynced(remote: baseBytes);
      late final Future<int> metadataReadsBeforeNextWriter;
      provider.onUpdate = (_) {
        metadataReadsBeforeNextWriter = mutex.withDatabaseLock([
          localFile.path,
        ], () async => provider.getFileMetadataCalls);
        return otherDevice;
      };

      expectConflictOn(await orchestrator.syncNow(localFile.path), otherDevice);
      expect(await metadataReadsBeforeNextWriter, 2);
    });

    for (final raced in [false, true]) {
      test('the read-back download fails (raced: $raced): the error surfaces, '
          'the baseline stays, the next sync asks the user', () async {
        provider.reportChecksum = (_) => null;
        final localFile = await seedSynced(remote: baseBytes);
        final before = await metadata.getMapping(localFile.path);
        const error = CloudStorageException(
          CloudStorageErrorCode.networkUnavailable,
        );
        provider.onUpdate = (uploaded) {
          provider.downloadError = error;
          return raced ? otherDevice : uploaded;
        };

        await expectLater(
          orchestrator.syncNow(localFile.path),
          throwsA(same(error)),
        );
        expect(provider.updateCalls, 1);
        expect(await metadata.getMapping(localFile.path), before);

        provider.downloadError = null;
        expectConflictOn(
          await orchestrator.syncNow(localFile.path),
          raced ? otherDevice : localBytes,
        );
        expect(provider.updateCalls, 1);
        expect(await localFile.readAsBytes(), localBytes);
      });
    }
  });

  group('the download does not match the metadata checksum', () {
    final local = Uint8List.fromList([1, 2, 3]);
    final base = Uint8List.fromList([4, 4, 4]);
    final remote = Uint8List.fromList([7, 7, 7]);
    final stale = Uint8List.fromList([8, 8, 8]);
    final edited = Uint8List.fromList([5, 5, 5]);

    // Each path that replaces local with the remote: the local bytes and the
    // baseline that lead into it, and the resolution that takes it.
    final paths = {
      'first sync, use remote': (
        local: local,
        baseline: null,
        resolution: SyncConflictResolution.useRemote,
      ),
      'conflict, use remote': (
        local: local,
        baseline: base,
        resolution: SyncConflictResolution.useRemote,
      ),
      'remote-only change': (local: base, baseline: base, resolution: null),
    };

    Future<File> pull(String path, {required bool blank}) async {
      final setup = paths[path]!;
      final file = await _createTempDatabase(setup.local);
      addTearDown(() => file.parent.delete(recursive: true));
      final baseline = setup.baseline == null
          ? null
          : provider.hash(setup.baseline!);
      await metadata.upsertMapping(
        file.path,
        DatabaseSyncMapping(
          databasePath: file.path,
          providerId: 'google_drive',
          remoteFileId: 'r',
          remoteFileName: 'vault.kdbx',
          lastSyncedLocalChecksum: baseline,
          lastSyncedRemoteChecksum: baseline,
        ),
      );
      provider.setFile(
        id: 'r',
        name: 'vault.kdbx',
        bytes: remote,
        md5Checksum: blank ? ' ' : provider.hash(remote),
      );
      final result = await orchestrator.syncNow(
        file.path,
        resolution: setup.resolution,
      );
      expect(result, isA<SyncNowSuccess>());
      return file;
    }

    for (final path in paths.keys) {
      for (final blank in [false, true]) {
        final label = '$path, ${blank ? 'blank' : 'reported'} checksum';

        test('$label: a later edit does not overwrite the unseen remote', () async {
          // With a blank checksum the first download is the one that is hashed.
          provider.downloadQueue.addAll([if (blank) null, stale]);
          final file = await pull(path, blank: blank);
          expect(await file.readAsBytes(), stale);
          await file.writeAsBytes(edited);

          final result = await orchestrator.syncNow(file.path);

          expect(provider.updateCalls, 0, reason: 'unseen remote overwritten');
          expect(result, isA<SyncNowConflict>());
          expect(
            (result as SyncNowConflict).conflict.remoteChecksum,
            provider.hash(remote),
          );
        });

        test(
          '$label, not MD5, no race: no conflict and no new download',
          () async {
            provider.hash = (bytes) => sha256.convert(bytes).toString();
            final file = await pull(path, blank: blank);
            var downloads = provider.downloadCalls;

            expect(
              await orchestrator.syncNow(file.path),
              isA<SyncNowSuccess>(),
            );
            // A blank checksum costs the one download that computes it.
            expect(provider.downloadCalls, downloads += blank ? 1 : 0);
            expect(provider.updateCalls, 0);

            await file.writeAsBytes(edited);
            expect(
              await orchestrator.syncNow(file.path),
              isA<SyncNowSuccess>(),
            );
            expect(provider.updateCalls, 1);
          },
        );
      }
    }
  });

  group('a missing database is downloaded again', () {
    final base = Uint8List.fromList([4, 4, 4]);
    final moved = Uint8List.fromList([7, 7, 7]);
    final stale = Uint8List.fromList([8, 8, 8]);
    final edited = Uint8List.fromList([5, 5, 5]);
    late File file;

    /// The registered database was last synced at [base], its file is gone,
    /// the remote holds [remote] and the download answers [downloaded].
    Future<void> redownload({
      required Uint8List remote,
      required Uint8List downloaded,
      required String? Function(Uint8List bytes) report,
    }) async {
      provider.hash = (bytes) => sha256.convert(bytes).toString();
      file = await _createTempDatabase(base);
      addTearDown(() => file.parent.delete(recursive: true));
      await file.delete();
      await metadata.upsertMapping(
        'db-1',
        DatabaseSyncMapping(
          databasePath: file.path,
          providerId: 'google_drive',
          remoteFileId: 'r',
          remoteFileName: 'vault.kdbx',
          lastSyncedLocalChecksum: provider.hash(base),
          lastSyncedRemoteChecksum: provider.hash(base),
          autoSyncEnabled: false,
        ),
      );
      provider
        ..reportChecksum = report
        ..setFile(
          id: 'r',
          name: 'vault.kdbx',
          bytes: remote,
          md5Checksum: report(remote),
        )
        ..downloadQueue.add(downloaded);
      orchestrator = DatabaseSyncOrchestrator(
        syncMetadataDataSource: metadata,
        cloudStorageProviders: CloudStorageProviderLookup(
          googleDrive: provider,
        ),
        resolveDatabaseId: (path) async => path == file.path ? 'db-1' : null,
      );

      final files = _WritingFileRepository(downloaded);
      final registry = FakeDatabaseRegistryRepository()
        ..records = [
          DatabaseRecord(
            databaseId: 'db-1',
            canonicalPath: file.path,
            displayName: 'vault.kdbx',
            sourceType: DatabaseSourceType.drive,
            createdAt: DateTime(2026),
            updatedAt: DateTime(2026),
          ),
        ];
      final sync = DatabaseSyncRepositoryImpl(
        cloudStorageProviders: CloudStorageProviderLookup(
          googleDrive: provider,
        ),
        databaseSyncOrchestrator: orchestrator,
      );
      final result = await DatabaseSessionCoordinator(
        sessionSecretHolder: SessionSecretHolder(),
        databaseFileRepository: files,
        databaseSessionRepository: FakeDatabaseSessionRepository(),
        databaseRegistryRepository: registry,
        databaseSecurityRepository: FakeDatabaseSecurityRepository(),
        databaseSyncRepository: sync,
        linkDatabaseToRemote: LinkDatabaseToRemoteUseCase(sync),
        getActiveDatabaseUseCase: GetActiveDatabaseUseCase(registry),
        resolveDatabaseDuplicateUseCase: ResolveDatabaseDuplicateUseCase(
          registry,
          sync,
        ),
        unlockDatabaseUseCase: FakeUnlockDatabaseUseCase(),
        createDatabaseUseCase: CreateDatabaseUseCase(
          databaseFileRepository: files,
        ),
      ).redownloadMissingDatabase('db-1');
      expect(result.status, DatabaseSessionStatus.success);
      expect(await file.readAsBytes(), downloaded);
    }

    final reports = <String, String? Function(Uint8List bytes)>{
      'reported': (bytes) => sha256.convert(bytes).toString(),
      'missing': (_) => null,
      'blank': (_) => ' ',
    };
    for (final MapEntry(key: label, value: report) in reports.entries) {
      test('$label checksum: a stale copy is never uploaded, the next sync '
          'fetches the current one', () async {
        await redownload(remote: base, downloaded: stale, report: report);

        final result = await orchestrator.syncNow(file.path);

        expect(provider.updateCalls, 0, reason: 'remote overwritten');
        expect(result, isA<SyncNowSuccess>());
        expect(await file.readAsBytes(), base);
        final mapping = (await metadata.getMapping('db-1'))!;
        expect(mapping.lastSyncedRemoteChecksum, provider.hash(base));
        expect(mapping.autoSyncEnabled, isFalse);
      });

      test('$label checksum: an edit on a stale copy asks the user', () async {
        await redownload(remote: base, downloaded: stale, report: report);
        await file.writeAsBytes(edited);

        final result = await orchestrator.syncNow(file.path);

        expect(provider.updateCalls, 0, reason: 'remote overwritten');
        expect(result, isA<SyncNowConflict>());
      });

      test('$label checksum: a remote that moved on is in sync, and a later '
          'edit uploads without a false conflict', () async {
        await redownload(remote: moved, downloaded: moved, report: report);

        expect(await orchestrator.syncNow(file.path), isA<SyncNowSuccess>());
        expect(provider.updateCalls, 0);
        expect(await file.readAsBytes(), moved);

        await file.writeAsBytes(edited);
        expect(await orchestrator.syncNow(file.path), isA<SyncNowSuccess>());
        expect(provider.updateCalls, 1);
      });
    }
  });

  group('spec 026 T005 upload outcomes', () {
    final oldBytes = Uint8List.fromList([1, 2, 3]);
    final newLocal = Uint8List.fromList([4, 5, 6]);
    final oldSum = _hash(oldBytes);
    final localSum = _hash(newLocal);

    Future<({File localFile, String remoteFileId})> seedLocalEdit() =>
        seedBaseline(
          localBytes: newLocal,
          remoteBytes: oldBytes,
          previousLocalChecksum: oldSum,
          previousRemoteChecksum: oldSum,
        );

    test('an upload that failed and did not land leaves everything as it was, '
        'and the next sync uploads', () async {
      final seed = await seedLocalEdit();
      final before = await metadata.getMapping(seed.localFile.path);
      const error = CloudStorageException(CloudStorageErrorCode.timeout);
      provider.updateError = error;

      await expectLater(
        orchestrator.syncNow(seed.localFile.path),
        throwsA(same(error)),
      );

      expect(provider.updateCalls, 1, reason: 'no blind retry');
      expect(await metadata.getMapping(seed.localFile.path), before);
      expect(await seed.localFile.readAsBytes(), newLocal);
      expect(await provider.downloadFile(seed.remoteFileId), oldBytes);

      provider.updateError = null;
      final retried = await orchestrator.syncNow(seed.localFile.path);
      expect(retried, isA<SyncNowSuccess>());
      expect(await provider.downloadFile(seed.remoteFileId), newLocal);
    });

    test('an upload that landed but reported a failure leaves the baseline, '
        'and the next sync asks the user', () async {
      final seed = await seedLocalEdit();
      final before = await metadata.getMapping(seed.localFile.path);
      provider.onUpdate = (_) =>
          throw const CloudStorageException(CloudStorageErrorCode.timeout);

      await expectLater(
        orchestrator.syncNow(seed.localFile.path),
        throwsA(isA<CloudStorageException>()),
      );
      expect(await metadata.getMapping(seed.localFile.path), before);

      provider.onUpdate = null;
      final next = await orchestrator.syncNow(seed.localFile.path);
      expect(next, isA<SyncNowConflict>());
      final conflict = (next as SyncNowConflict).conflict;
      expect(conflict.localChecksum, localSum);
      expect(conflict.remoteChecksum, localSum);
      expect(provider.updateCalls, 1);
    });

    test('a newly created remote file starts with both baselines', () async {
      final localFile = await _createTempDatabase(newLocal);
      addTearDown(() => localFile.parent.delete(recursive: true));

      final mapping = await orchestrator.linkDatabaseToRemote(
        databasePath: localFile.path,
        providerId: 'google_drive',
      );

      expect(mapping.lastSyncedLocalChecksum, localSum);
      expect(mapping.lastSyncedRemoteChecksum, localSum);
    });
  });

  test('spec 026 T007: an upload response without a checksum is verified with '
      'the hash of the provider, not MD5', () async {
    String sha(List<int> bytes) => sha256.convert(bytes).toString();
    provider
      ..hash = sha
      ..reportChecksum = (_) => null;
    final base = Uint8List.fromList([1, 2, 3]);
    final localEdit = Uint8List.fromList([4, 5, 6]);
    final seed = await seedBaseline(
      localBytes: localEdit,
      remoteBytes: base,
      previousLocalChecksum: sha(base),
      previousRemoteChecksum: sha(base),
    );
    final downloadsBefore = provider.downloadCalls;

    final result = await orchestrator.syncNow(seed.localFile.path);

    expect(result, isA<SyncNowSuccess>());
    expect(provider.updateCalls, 1);
    // The upload's read-back is the only download.
    expect(provider.downloadCalls - downloadsBefore, 1);
    final mapping = (await metadata.getMapping(seed.localFile.path))!;
    expect(mapping.lastSyncedLocalChecksum, sha(localEdit));
    expect(mapping.lastSyncedRemoteChecksum, sha(localEdit));
  });

  test('spec 026 T007: a provider whose checksum is not MD5 links, uploads, '
      'downloads and falls back to hashing without a false conflict', () async {
    String sha(List<int> bytes) => sha256.convert(bytes).toString();
    provider.hash = sha;
    final first = Uint8List.fromList([1, 2, 3]);
    final localEdit = Uint8List.fromList([4, 5, 6]);
    final remoteEdit = Uint8List.fromList([7, 8, 9]);
    final localFile = await _createTempDatabase(first);
    addTearDown(() => localFile.parent.delete(recursive: true));
    Future<void> expectBaseline(Uint8List bytes) async {
      final mapping = (await metadata.getMapping(localFile.path))!;
      expect(mapping.lastSyncedLocalChecksum, sha(bytes));
      expect(mapping.lastSyncedRemoteChecksum, sha(bytes));
    }

    final created = await orchestrator.linkDatabaseToRemote(
      databasePath: localFile.path,
      providerId: 'google_drive',
    );
    await expectBaseline(first);

    // Linked to an existing file with the same bytes: no baseline yet.
    await orchestrator.linkDatabaseToRemote(
      databasePath: localFile.path,
      providerId: 'google_drive',
      remoteFileId: created.remoteFileId,
    );
    expect(await orchestrator.syncNow(localFile.path), isA<SyncNowSuccess>());
    await expectBaseline(first);

    await localFile.writeAsBytes(localEdit);
    expect(await orchestrator.syncNow(localFile.path), isA<SyncNowSuccess>());
    await expectBaseline(localEdit);

    for (final checksum in [sha(remoteEdit), null]) {
      provider.setFile(
        id: created.remoteFileId,
        name: 'vault.kdbx',
        bytes: remoteEdit,
        md5Checksum: checksum,
      );
      expect(await orchestrator.syncNow(localFile.path), isA<SyncNowSuccess>());
      expect(await localFile.readAsBytes(), remoteEdit);
      await expectBaseline(remoteEdit);
    }
  });

  test(
    'T002 syncNow on an unlinked database throws before any remote call',
    () async {
      final localFile = await _createTempDatabase(Uint8List.fromList([1]));
      addTearDown(() => localFile.parent.delete(recursive: true));

      await expectLater(orchestrator.syncNow(localFile.path), throwsException);
      expect(provider.updateCalls, 0);
      expect(provider.downloadCalls, 0);
    },
  );

  // ---------------------------------------------------------------------------
  // spec 010 T302 — a persisted mapping is executable only by the injected
  // provider. Mismatch must fail closed before auth, remote I/O, backup,
  // metadata mutation or local write, and never leak the stored id.
  // ---------------------------------------------------------------------------
  group('T302 provider identity guard', () {
    const sentinel = 'sentinel_provider_9f3a7c1e';

    Future<({File localFile, DatabaseSyncMapping before})> seedForeign() async {
      final localBytes = Uint8List.fromList([1, 2, 3]);
      final localFile = await _createTempDatabase(localBytes);
      addTearDown(() => localFile.parent.delete(recursive: true));
      await metadata.upsertMapping(
        localFile.path,
        DatabaseSyncMapping(
          databasePath: localFile.path,
          providerId: sentinel,
          remoteFileId: 'remote-foreign',
          remoteFileName: 'vault.kdbx',
          lastSyncedLocalChecksum: 'stale',
          lastSyncedRemoteChecksum: 'stale',
        ),
      );
      provider.setFile(
        id: 'remote-foreign',
        name: 'vault.kdbx',
        bytes: Uint8List.fromList([9, 9, 9]),
        md5Checksum: 'remote',
      );
      final before = (await metadata.getMapping(localFile.path))!;
      return (localFile: localFile, before: before);
    }

    for (final resolution in [null, SyncConflictResolution.keepLocal]) {
      test('syncNow(resolution=$resolution) fails closed with the exact '
          'safe error and touches nothing', () async {
        final seed = await seedForeign();
        final bytesBefore = await seed.localFile.readAsBytes();
        final mtimeBefore = await seed.localFile.lastModified();

        Object? thrown;
        try {
          await orchestrator.syncNow(
            seed.localFile.path,
            resolution: resolution,
          );
        } catch (e) {
          thrown = e;
        }

        expect(thrown, isA<CloudStorageException>());
        final error = thrown! as CloudStorageException;
        expect(error.code, CloudStorageErrorCode.unsupportedProvider);
        expect(error.safeCode, 'cloud_storage.unsupported_provider');
        expect(
          error.safeMessage,
          'Cloud storage provider is not supported by this build.',
        );
        expect(error.toString(), error.safeCode);
        expect(error.toString(), isNot(contains(sentinel)));

        expect(provider.totalCalls, 0, reason: 'no auth or remote I/O');
        expect(await seed.localFile.readAsBytes(), bytesBefore);
        expect(await seed.localFile.lastModified(), mtimeBefore);
        expect(
          seed.localFile.parent.listSync().map(
            (e) => e.path.split(RegExp(r'[/\\]')).last,
          ),
          [seed.localFile.path.split(RegExp(r'[/\\]')).last],
          reason: 'no backup file created',
        );
        final after = (await metadata.getMapping(seed.localFile.path))!;
        expect(after, seed.before, reason: 'metadata untouched');
        expect(after.lastError, isNull);
        expect(await metadata.getAllMappings(), hasLength(1));
      });

      test(
        'T302 setAutoSync refuses an unsupported provider mapping too',
        () async {
          final localFile = await _createTempDatabase(
            Uint8List.fromList([1, 2]),
          );
          addTearDown(() => localFile.parent.delete(recursive: true));
          const stored = DatabaseSyncMapping(
            databasePath: 'placeholder',
            providerId: 'SENTINEL-provider-id',
            remoteFileId: 'remote-1',
            remoteFileName: 'vault.kdbx',
            autoSyncEnabled: true,
          );
          await metadata.upsertMapping(
            localFile.path,
            stored.copyWith(databasePath: localFile.path),
          );
          final before = await metadata.getMapping(localFile.path);

          await expectLater(
            orchestrator.setAutoSync(localFile.path, false),
            throwsA(
              isA<CloudStorageException>()
                  .having(
                    (e) => e.code,
                    'code',
                    CloudStorageErrorCode.unsupportedProvider,
                  )
                  .having(
                    (e) => e.toString(),
                    'toString',
                    isNot(contains('SENTINEL')),
                  ),
            ),
          );

          expect(
            await metadata.getMapping(localFile.path),
            before,
            reason: 'the mapping must not be rewritten',
          );
        },
      );
    }

    test('downloadRemoteFile refuses an unsupported provider before any '
        'remote call', () async {
      provider.setFile(
        id: 'remote-foreign',
        name: 'vault.kdbx',
        bytes: Uint8List.fromList([9]),
        md5Checksum: null,
      );

      await expectLater(
        orchestrator.downloadRemoteFile('remote-foreign', providerId: sentinel),
        throwsA(
          isA<CloudStorageException>()
              .having(
                (e) => e.code,
                'code',
                CloudStorageErrorCode.unsupportedProvider,
              )
              .having(
                (e) => e.toString(),
                'toString',
                isNot(contains(sentinel)),
              ),
        ),
      );
      expect(provider.totalCalls, 0, reason: 'no auth or remote I/O');
    });

    test('a linked database is synced by its mapped provider alone', () async {
      final dropbox = _FakeCloudStorageProvider(providerId: 'dropbox')
        ..hash = ((bytes) => 'dropbox-${bytes.join('.')}');
      final both = DatabaseSyncOrchestrator(
        syncMetadataDataSource: metadata,
        cloudStorageProviders: CloudStorageProviderLookup(
          googleDrive: provider,
          dropbox: dropbox,
        ),
        resolveDatabaseId: (path) async => path,
      );
      final localFile = await _createTempDatabase(Uint8List.fromList([1]));
      addTearDown(() => localFile.parent.delete(recursive: true));
      final linked = await both.linkDatabaseToRemote(
        databasePath: localFile.path,
        providerId: 'dropbox',
      );
      Future<List<String?>> baselines() async {
        final mapping = (await metadata.getMapping(localFile.path))!;
        expect(mapping.providerId, 'dropbox');
        return [
          mapping.lastSyncedLocalChecksum,
          mapping.lastSyncedRemoteChecksum,
        ];
      }

      // Upload, then download.
      await localFile.writeAsBytes([2]);
      expect(await both.syncNow(localFile.path), isA<SyncNowSuccess>());
      expect(await baselines(), ['dropbox-2', 'dropbox-2']);
      dropbox.setFile(
        id: linked.remoteFileId,
        name: 'vault.kdbx',
        bytes: Uint8List.fromList([3]),
        md5Checksum: 'dropbox-3',
      );
      expect(await both.syncNow(localFile.path), isA<SyncNowSuccess>());
      expect(await localFile.readAsBytes(), [3]);
      expect(await baselines(), ['dropbox-3', 'dropbox-3']);
      await both.setDownloadedBaseline(localFile.path, Uint8List.fromList([4]));
      expect(await baselines(), ['dropbox-4', 'dropbox-4']);
      await both.setAutoSync(localFile.path, false);
      expect(
        (await metadata.getMapping(localFile.path))!.autoSyncEnabled,
        isFalse,
      );

      expect(provider.totalCalls, 0);
    });

    test('new links store the injected provider id', () async {
      final localFile = await _createTempDatabase(Uint8List.fromList([1]));
      addTearDown(() => localFile.parent.delete(recursive: true));
      provider.setFile(
        id: 'existing-remote',
        name: 'existing.kdbx',
        bytes: Uint8List.fromList([1]),
        md5Checksum: null,
      );

      final linkedExisting = await orchestrator.linkDatabaseToRemote(
        databasePath: localFile.path,
        providerId: 'google_drive',
        remoteFileId: 'existing-remote',
      );
      final created = await orchestrator.linkDatabaseToRemote(
        databasePath: localFile.path,
        providerId: 'google_drive',
        remoteFileName: 'fresh',
      );

      expect(linkedExisting.providerId, provider.providerId);
      expect(created.providerId, provider.providerId);
      expect(
        (await metadata.getMapping(localFile.path))!.providerId,
        provider.providerId,
      );
    });
  });

  test('a Drive-linked mapping moves exactly, restorable on failure', () async {
    final destination = DatabaseSyncMapping(
      databasePath: '/tmp/dest.kdbx',
      providerId: 'google_drive',
      remoteFileId: 'destination-remote-id',
      remoteFileName: 'destination.kdbx',
    );
    final source = DatabaseSyncMapping(
      databasePath: '/tmp/source.kdbx',
      providerId: 'google_drive',
      remoteFileId: 'source-remote-id',
      remoteFileName: 'source.kdbx',
    );
    await metadata.upsertMapping(source.databasePath, source);
    await metadata.upsertMapping(destination.databasePath, destination);

    final move = await metadata.moveMappingPath(
      fromDatabasePath: source.databasePath,
      toDatabasePath: destination.databasePath,
    );

    // spec 014 FR-6: the id key is stable — the move updates the source
    // mapping's PATH payload and drops the mapping that occupied the
    // destination path.
    final moved = await metadata.getMapping(source.databasePath);
    expect(moved?.remoteFileId, 'source-remote-id');
    expect(moved?.databasePath, destination.databasePath);
    expect(await metadata.getMapping(destination.databasePath), isNull);

    await metadata.restoreMappingPathMove(move);

    // Restore is byte-for-byte: both original mappings are back under their
    // own ids, with their original paths.
    expect(
      (await metadata.getMapping(source.databasePath))?.databasePath,
      source.databasePath,
    );
    expect(
      (await metadata.getMapping(destination.databasePath))?.remoteFileId,
      'destination-remote-id',
    );
  });
  test('sync invalidation failure blocks remote replacement', () async {
    final harness = await _createHashSyncHarness(failUpsertOnCall: 1);
    addTearDown(() => harness.localFile.parent.delete(recursive: true));

    await expectLater(
      harness.orchestrator.syncNow(harness.localFile.path),
      throwsStateError,
    );

    expect(await harness.localFile.readAsBytes(), harness.localBytes);
    expect(harness.registry.record.fileHash, harness.localHash);
  });

  test('sync writer failure restores the previous hash', () async {
    final harness = await _createHashSyncHarness(
      safeWriter: _FailingSafeVaultFileWriter(),
    );
    addTearDown(() => harness.localFile.parent.delete(recursive: true));

    await expectLater(
      harness.orchestrator.syncNow(harness.localFile.path),
      throwsException,
    );

    expect(await harness.localFile.readAsBytes(), harness.localBytes);
    expect(harness.registry.record.fileHash, harness.localHash);
  });

  test('sync hash refresh failure leaves the hash absent, not stale', () async {
    final harness = await _createHashSyncHarness(failUpsertOnCall: 2);
    addTearDown(() => harness.localFile.parent.delete(recursive: true));

    final result = await harness.orchestrator.syncNow(harness.localFile.path);

    expect(result, isA<SyncNowSuccess>());
    expect(await harness.localFile.readAsBytes(), harness.remoteBytes);
    expect(harness.registry.record.fileHash, isNull);
  });

  test('remote replacement refreshes the registry file hash', () async {
    final harness = await _createHashSyncHarness();
    addTearDown(() => harness.localFile.parent.delete(recursive: true));

    final result = await harness.orchestrator.syncNow(harness.localFile.path);

    expect(result, isA<SyncNowSuccess>());
    // The registry hash is for duplicate detection: MD5 for every provider.
    expect(
      harness.registry.record.fileHash,
      md5.convert(harness.remoteBytes).toString(),
    );
    expect(await harness.localFile.readAsBytes(), harness.remoteBytes);
  });
}

class _HashSyncHarness {
  const _HashSyncHarness({
    required this.localFile,
    required this.localBytes,
    required this.remoteBytes,
    required this.localHash,
    required this.remoteHash,
    required this.registry,
    required this.orchestrator,
  });

  final File localFile;
  final Uint8List localBytes;
  final Uint8List remoteBytes;
  final String localHash;
  final String remoteHash;
  final _FakeRegistryRepository registry;
  final DatabaseSyncOrchestrator orchestrator;
}

Future<_HashSyncHarness> _createHashSyncHarness({
  int? failUpsertOnCall,
  SafeVaultFileWriter? safeWriter,
}) async {
  final localBytes = Uint8List.fromList([1, 2, 3]);
  final remoteBytes = Uint8List.fromList([9, 8, 7]);
  final localFile = await _createTempDatabase(localBytes);
  final localHash = _hash(localBytes);
  final remoteHash = _hash(remoteBytes);
  const remoteFileId = 'remote-file-hash-refresh';
  final registry = _FakeRegistryRepository(
    DatabaseRecord(
      databaseId: 'db-1',
      canonicalPath: localFile.path,
      displayName: 'vault.kdbx',
      sourceType: DatabaseSourceType.drive,
      fileHash: localHash,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    ),
  )..failUpsertOnCall = failUpsertOnCall;
  final localMetadata = _InMemorySyncMetadataDataSource();
  final driveService = _FakeCloudStorageProvider();
  await localMetadata.upsertMapping(
    localFile.path,
    DatabaseSyncMapping(
      databasePath: localFile.path,
      providerId: 'google_drive',
      remoteFileId: remoteFileId,
      remoteFileName: 'vault.kdbx',
      lastSyncedLocalChecksum: localHash,
      lastSyncedRemoteChecksum: localHash,
    ),
  );
  driveService.setFile(
    id: remoteFileId,
    name: 'vault.kdbx',
    bytes: remoteBytes,
    md5Checksum: remoteHash,
  );
  return _HashSyncHarness(
    localFile: localFile,
    localBytes: localBytes,
    remoteBytes: remoteBytes,
    localHash: localHash,
    remoteHash: remoteHash,
    registry: registry,
    orchestrator: DatabaseSyncOrchestrator(
      resolveDatabaseId: (databasePath) async => databasePath,
      syncMetadataDataSource: localMetadata,
      cloudStorageProviders: CloudStorageProviderLookup(
        googleDrive: driveService,
      ),
      safeWriter: safeWriter,
      fileHashRecorder: DatabaseFileHashRecorder(registryRepository: registry),
    ),
  );
}

class _FakeRegistryRepository implements DatabaseRegistryRepository {
  _FakeRegistryRepository(this.record);

  DatabaseRecord record;
  int? failUpsertOnCall;
  int upsertCalls = 0;

  @override
  Future<DatabaseRecord?> findByHash(String fileHash) async => null;

  @override
  Future<DatabaseRecord?> findBySource({
    required DatabaseSourceType sourceType,
    required String sourceRef,
  }) async => null;

  @override
  Future<String?> getActive() async => record.databaseId;

  @override
  Future<DatabaseRecord?> getById(String databaseId) async => record;

  @override
  Future<List<DatabaseRecord>> list() async => [record];

  @override
  Future<void> remove(String databaseId) async {}

  @override
  Future<void> setActive(String? databaseId) async {}

  @override
  Future<void> upsert(DatabaseRecord value) async {
    upsertCalls += 1;
    if (failUpsertOnCall == upsertCalls) {
      throw StateError('registry write failed');
    }
    record = value;
  }
}

/// Installs [bytes] at the commit target, as the real commit does.
class _WritingFileRepository extends FakeDatabaseFileRepository {
  _WritingFileRepository(this.bytes);

  final Uint8List bytes;

  @override
  Future<DatabaseFileCommit> commitStagedDatabase(
    StagedDatabaseImport staged, {
    String? targetPath,
  }) async {
    await File(targetPath!).writeAsBytes(bytes, flush: true);
    return DatabaseFileCommit(databasePath: targetPath);
  }
}

class _FailingSafeVaultFileWriter extends SafeVaultFileWriter {
  @override
  Future<SafeVaultFileWriteResult> write({
    required String targetPath,
    required Uint8List bytes,
    bool backupExistingTarget = false,
    String? operation,
  }) async {
    throw Exception('writer unavailable');
  }
}

Future<File> _createTempDatabase(Uint8List bytes) async {
  final dir = await Directory.systemTemp.createTemp(
    'db_sync_orchestrator_test_',
  );
  final file = File('${dir.path}/vault.kdbx');
  await file.writeAsBytes(bytes, flush: true);
  return file;
}

String _hash(List<int> bytes) => _shape.checksumOf(bytes);

class _InMemorySyncMetadataDataSource implements SyncMetadataDataSource {
  /// Keyed by database identifier (spec 014 FR-6). The orchestrator under
  /// test is wired with an identity resolver (id := path), so tests keep
  /// addressing mappings by path.
  final Map<String, DatabaseSyncMapping> _mappings = {};
  final Map<String, PendingMergeUpload> _pendingUploads = {};

  @override
  Future<PendingMergeUpload?> getPendingUpload(String databasePath) async {
    return _pendingUploads[databasePath];
  }

  @override
  Future<void> upsertPendingUpload(PendingMergeUpload record) async {
    _pendingUploads[record.databasePath] = record;
  }

  @override
  Future<void> clearPendingUpload(String databasePath) async {
    _pendingUploads.remove(databasePath);
  }

  @override
  Future<List<DatabaseSyncMapping>> getAllMappings() async {
    return _mappings.values.toList(growable: false);
  }

  @override
  Future<DatabaseSyncMapping?> getMapping(String databaseId) async {
    return _mappings[databaseId];
  }

  @override
  Future<void> removeMapping(String databaseId) async {
    _mappings.remove(databaseId);
  }

  @override
  Future<DatabaseSyncMappingPathMove> moveMappingPath({
    required String fromDatabasePath,
    required String toDatabasePath,
  }) async {
    DatabaseSyncMapping? at(String path) {
      for (final mapping in _mappings.values) {
        if (mapping.databasePath == path) return mapping;
      }
      return null;
    }

    final move = DatabaseSyncMappingPathMove(
      fromDatabasePath: fromDatabasePath,
      toDatabasePath: toDatabasePath,
      sourceBefore: at(fromDatabasePath),
      destinationBefore: at(toDatabasePath),
    );
    if (fromDatabasePath == toDatabasePath || move.sourceBefore == null) {
      return move;
    }
    // The id key is stable; only the path payload moves. A mapping that
    // occupied the destination path is dropped, as in the real impl.
    _mappings.removeWhere(
      (_, mapping) => mapping.databasePath == toDatabasePath,
    );
    for (final entry in _mappings.entries.toList()) {
      if (entry.value.databasePath == fromDatabasePath) {
        _mappings[entry.key] = entry.value.copyWith(
          databasePath: toDatabasePath,
        );
      }
    }
    return move;
  }

  @override
  Future<void> restoreMappingPathMove(DatabaseSyncMappingPathMove move) async {
    _mappings.removeWhere(
      (_, mapping) =>
          mapping.databasePath == move.fromDatabasePath ||
          mapping.databasePath == move.toDatabasePath,
    );
    for (final before in [move.sourceBefore, move.destinationBefore]) {
      if (before != null) {
        _mappings[before.databaseId ?? before.databasePath] = before;
      }
    }
  }

  @override
  Future<void> upsertMapping(
    String databaseId,
    DatabaseSyncMapping mapping,
  ) async {
    _mappings[databaseId] = mapping.copyWith(databaseId: databaseId);
  }
}

class _FakeCloudStorageProvider implements CloudStorageProvider {
  _FakeCloudStorageProvider({this.providerId = 'google_drive'});

  final Map<String, _RemoteFileState> _files = {};

  /// Checksum algorithm of this provider: the one of [_shape] by default.
  String Function(Uint8List bytes) hash = _hash;

  /// Checksum the metadata carries for uploaded bytes; null or blank when the
  /// provider cannot supply one.
  late String? Function(Uint8List bytes) reportChecksum = (bytes) =>
      hash(bytes);

  Object? updateError;

  /// Runs when an upload arrives, before the provider looks at the file: what
  /// another device does after the metadata read.
  void Function()? beforeUpdate;
  void Function()? onDownload;
  final List<String?> expectedRevisions = [];
  int _revisions = 0;

  /// Runs once the uploaded bytes are stored, before the read-back: returns
  /// what the remote holds by then, or throws to lose the response of an
  /// upload that landed.
  Uint8List Function(Uint8List uploaded)? onUpdate;
  Uint8List Function(Uint8List uploaded)? onCreate;
  void Function()? onGetFileMetadata;
  Object? downloadError;

  /// Answers for the next downloads, in order: stale bytes the metadata does
  /// not describe, or null for what the file currently holds.
  final List<Uint8List?> downloadQueue = [];

  int isConnectedCalls = 0;
  int connectCalls = 0;
  int disconnectCalls = 0;
  int getConnectedAccountCalls = 0;
  int listCalls = 0;
  int getFileMetadataCalls = 0;
  int createCalls = 0;
  int updateCalls = 0;
  int downloadCalls = 0;

  int get totalCalls =>
      isConnectedCalls +
      connectCalls +
      disconnectCalls +
      getConnectedAccountCalls +
      listCalls +
      getFileMetadataCalls +
      createCalls +
      updateCalls +
      downloadCalls;

  void deleteFile(String id) => _files.remove(id);

  void setFile({
    required String id,
    required String name,
    required Uint8List bytes,
    required String? md5Checksum,
  }) {
    _files[id] = _RemoteFileState(
      id: id,
      name: name,
      bytes: bytes,
      md5Checksum: md5Checksum,
      modifiedTime: DateTime.now(),
      revision: _shape.conditionalWrites ? 'rev-${_revisions += 1}' : null,
    );
  }

  RemoteFile _toRemote(_RemoteFileState file) => RemoteFile(
    providerId: providerId,
    id: file.id,
    name: file.name,
    modifiedTime: file.modifiedTime,
    contentChecksum: file.md5Checksum,
    revision: file.revision,
  );

  _RemoteFileState _require(String remoteFileId) {
    final file = _files[remoteFileId];
    if (file == null) {
      throw Exception('Missing file state for $remoteFileId');
    }
    return file;
  }

  @override
  final String providerId;

  @override
  String checksumOf(Uint8List bytes) => hash(bytes);

  @override
  Future<bool> isConnected() async {
    isConnectedCalls += 1;
    return true;
  }

  @override
  Future<void> connect() async {
    connectCalls += 1;
  }

  @override
  Future<void> cancelConnect() async {}

  @override
  Future<void> disconnect() async {
    disconnectCalls += 1;
  }

  @override
  Future<StorageAccountSummary> getConnectedAccount() async {
    getConnectedAccountCalls += 1;
    return const StorageAccountSummary(displayLabel: 'fake');
  }

  @override
  Future<List<RemoteFile>> listKdbxFiles({String? query}) async {
    listCalls += 1;
    return _files.values.map(_toRemote).toList(growable: false);
  }

  @override
  Future<RemoteFile> getFileMetadata(String remoteFileId) async {
    getFileMetadataCalls += 1;
    onGetFileMetadata?.call();
    return _toRemote(_require(remoteFileId));
  }

  @override
  Future<RemoteFile> createFile({
    required String name,
    required Uint8List bytes,
  }) async {
    createCalls += 1;
    const id = 'created-file-id';
    final stored = onCreate?.call(bytes) ?? bytes;
    setFile(
      id: id,
      name: name,
      bytes: stored,
      md5Checksum: reportChecksum(stored),
    );
    return _toRemote(_require(id));
  }

  @override
  Future<RemoteFile> updateFile({
    required String remoteFileId,
    required Uint8List bytes,
    String? expectedRevision,
  }) async {
    updateCalls += 1;
    expectedRevisions.add(expectedRevision);
    if (updateError != null) throw updateError!;
    beforeUpdate?.call();
    if (_shape.conditionalWrites) {
      if (expectedRevision == null) throw StateError('unconditional write');
      // A deleted file is refused with the same error as a stale revision.
      if (_files[remoteFileId]?.revision != expectedRevision) {
        throw const CloudStorageException(CloudStorageErrorCode.conflict);
      }
    }
    final current = _require(remoteFileId);
    void store(Uint8List content) => setFile(
      id: current.id,
      name: current.name,
      bytes: content,
      md5Checksum: reportChecksum(content),
    );
    store(bytes);
    final race = onUpdate;
    if (race != null) store(race(bytes));
    return _toRemote(_require(remoteFileId));
  }

  @override
  Future<Uint8List> downloadFile(String remoteFileId) async {
    downloadCalls += 1;
    onDownload?.call();
    if (downloadError != null) throw downloadError!;
    final stale = downloadQueue.isEmpty ? null : downloadQueue.removeAt(0);
    return stale ?? _require(remoteFileId).bytes;
  }
}

class _RemoteFileState {
  const _RemoteFileState({
    required this.id,
    required this.name,
    required this.bytes,
    required this.md5Checksum,
    required this.modifiedTime,
    required this.revision,
  });

  final String id;
  final String name;
  final Uint8List bytes;
  final String? md5Checksum;
  final DateTime modifiedTime;
  final String? revision;
}

class _LogSink extends LoggyPrinter {
  final messages = <String>[];

  @override
  void onLog(LogRecord record) => messages.add('$record ${record.error}');
}
