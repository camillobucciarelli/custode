import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:password_manager/features/password_manager/domain/models/cloud_storage_error.dart';
import 'package:password_manager/features/password_manager/domain/models/database_sync_mapping.dart';
import 'package:password_manager/features/password_manager/domain/models/database_sync_status.dart';
import 'package:password_manager/features/password_manager/domain/models/remote_file.dart';
import 'package:password_manager/features/password_manager/domain/models/sync_conflict.dart';
import 'package:password_manager/features/password_manager/domain/repositories/database_sync_repository.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/vault/vault_bloc.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/vault/vault_event.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/vault/vault_state.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/cloud_reconnect_coordinator.dart';

import '../bloc/vault/vault_bloc_harness.dart';
import 'fake_database_ports.dart';

// Issue #296 T018 — connection state, sign-in and remote files per provider,
// through the real coordinator and bloc.

const _google = googleDriveProviderId;
const _dropbox = 'dropbox';
const _authRequired = CloudStorageException(
  CloudStorageErrorCode.authorizationRequired,
);
const _cancelled = CloudStorageException(CloudStorageErrorCode.cancelled);

void main() {
  late _Repository repo;
  late CloudReconnectCoordinator coordinator;
  late VaultBloc bloc;

  setUp(() {
    repo = _Repository();
    coordinator = CloudReconnectCoordinator(databaseSyncRepository: repo);
    bloc = buildTestVaultBloc(
      snapshot: nestedSnapshot(),
      databaseSyncRepository: repo,
    );
    addTearDown(() => bloc.close());
  });

  void linkTo(String providerId) {
    repo.mappings[testDatabasePath] = DatabaseSyncMapping(
      databasePath: testDatabasePath,
      providerId: providerId,
      remoteFileId: 'r1',
      remoteFileName: 'vault.kdbx',
      autoSyncEnabled: false,
    );
  }

  Future<void> open() async {
    bloc.add(const InitializeVault());
    await _settle();
  }

  Future<void> reconnect(String providerId, {Object? owner}) =>
      coordinator.reconnect(
        owner: owner ?? 'owner',
        bloc: bloc,
        providerId: providerId,
        continuation: CloudReconnectContinuation.resumeSync,
        isOwnerActive: () => true,
      );

  for (final (mine, other) in [(_google, _dropbox), (_dropbox, _google)]) {
    group('a vault linked to $mine', () {
      setUp(() async {
        linkTo(mine);
        repo.connectedProviderIds.add(mine);
        await open();
        expect(bloc.state.syncProviderId, mine);
        expect(bloc.state.isDriveConnected, isTrue);
      });

      test(
        'does not change when $other is connected, or fails to be',
        () async {
          // Not at rest, so that a refresh would show too.
          repo.syncError = Exception('server failure');
          bloc.add(const SyncCurrentDatabaseNow());
          await _settle();
          expect(bloc.state.syncStatus, DatabaseSyncStatus.error);
          final before = bloc.state;
          await coordinator.connect(bloc: bloc, providerId: other);
          await _settle();
          expect(bloc.state, before);
          expect(repo.connects, [other]);
          expect(repo.connectedProviderIds, {mine, other});

          repo.connectError = Exception('refused');
          await coordinator.connect(bloc: bloc, providerId: other);
          await _settle();
          expect(bloc.state, before);
        },
      );

      test('does not change when $other is disconnected', () async {
        repo.connectedProviderIds.add(other);
        final before = bloc.state;

        bloc.add(DisconnectCloudAccount(providerId: other));
        await _settle();
        // Only the feedback.
        final name = other == _google ? 'Google Drive' : 'Dropbox';
        expect(bloc.state, before.copyWith(infoMessage: '$name disconnected.'));
        expect(repo.connectedProviderIds, {mine});

        bloc.add(DisconnectCloudAccount(providerId: mine));
        await _settle();
        expect(bloc.state.isDriveConnected, isFalse);
        expect(bloc.state.syncProviderId, mine);
        // The mapping stays, and the state says so.
        expect(bloc.state.isDriveLinked, isTrue);
        expect(repo.connectedProviderIds, isEmpty);
      });

      test('tells when $other cannot be disconnected', () async {
        repo.connectedProviderIds.add(other);
        repo.disconnectError = Exception('storage');
        final before = bloc.state;
        bloc.add(DisconnectCloudAccount(providerId: other));
        await _settle();
        final name = other == _google ? 'Google Drive' : 'Dropbox';
        expect(
          bloc.state,
          before.copyWith(errorMessage: 'Unable to disconnect $name.'),
        );
      });

      test('keeps its provider when $other is chosen', () async {
        repo.connectedProviderIds.add(other);
        await coordinator.choose(bloc: bloc, providerId: other);
        await _settle();
        expect(bloc.state.syncProviderId, mine);
        expect(bloc.state.isDriveLinked, isTrue);
        bloc.add(const CloudProviderSelected(null));
        await _settle();
        expect(bloc.state.syncProviderId, mine);
        expect(repo.connects, isEmpty);
      });

      test('does not change when a reconnect of $other ends', () async {
        final before = bloc.state;
        await reconnect(other);
        await _settle();
        expect(bloc.state, before);

        repo.connectError = _authRequired;
        await reconnect(other);
        await _settle();
        expect(bloc.state, before);
      });

      test('never lists the files of $other', () async {
        repo.connectedProviderIds.add(other);
        final before = bloc.state;
        bloc.add(LoadRemoteFiles(providerId: other));
        await _settle(500);
        expect(repo.lists, isEmpty);
        expect(bloc.state, before);
      });

      test('keeps its provider when it loses access, and reconnect opens '
          'that sign-in', () async {
        repo.syncError = _authRequired;
        bloc.add(const SyncCurrentDatabaseNow());
        await _settle();
        expect(bloc.state.driveReconnectRequired, isTrue);
        expect(bloc.state.isDriveLinked, isFalse);
        expect(bloc.state.activeProviderId, mine);

        repo.syncError = null;
        await reconnect(bloc.state.activeProviderId);
        await _settle();
        expect(repo.connects, [mine]);
        expect(bloc.state.driveReconnectRequired, isFalse);
        expect(bloc.state.isDriveConnected, isTrue);
        expect(bloc.state.isDriveLinked, isTrue);
      });
    });
  }

  group('unlinked while its own call is still running', () {
    // The user unlinks, then chooses the other provider; the old answer comes
    // last.
    Future<VaultState> unlinkAndChooseDropbox() async {
      bloc.add(const UnlinkCurrentDatabaseFromDrive());
      await _settle();
      await coordinator.connect(bloc: bloc, providerId: _dropbox);
      await _settle();
      expect(bloc.state.isDriveConnected, isTrue);
      bloc.add(const ClearVaultInfo());
      await _settle();
      return bloc.state;
    }

    test('a lost access of the old provider changes nothing', () async {
      linkTo(_google);
      repo.connected = true;
      await open();
      final sync = repo.syncGate = Completer<void>();
      bloc.add(const SyncCurrentDatabaseNow());
      await _settle();
      final chosen = await unlinkAndChooseDropbox();

      sync.completeError(_authRequired);
      await _settle();
      expect(bloc.state, chosen);
    });

    test('an old connection check changes nothing', () async {
      repo.connected = true;
      await open();
      final check = repo.connectedGates[_google] = Completer<void>();
      bloc.add(const BackgroundDriveSync());
      await _settle();
      final chosen = await unlinkAndChooseDropbox();

      repo.connected = false;
      check.complete();
      await _settle();
      expect(bloc.state, chosen);
    });
  });

  test('two reconnects at once each open and end their own sign-in', () async {
    linkTo(_dropbox);
    await open();
    final google = repo.gate(_google);
    final dropbox = repo.gate(_dropbox);

    var googleEnded = false;
    unawaited(reconnect(_google).then((_) => googleEnded = true));
    final second = reconnect(_dropbox);
    await _settle();
    expect(repo.connects, [_google, _dropbox]);

    dropbox.complete();
    await second;
    await _settle();
    expect(googleEnded, isFalse);
    expect(bloc.state.isDriveConnected, isTrue);

    google.complete();
    await _settle();
    expect(googleEnded, isTrue);
  });

  test('a second tap opens the Dropbox page again, never another Google '
      'sign-in', () async {
    await open();
    for (final (id, calls) in [(_google, 1), (_dropbox, 2)]) {
      repo.connects.clear();
      final gate = repo.gate(id);
      final first = coordinator.connect(bloc: bloc, providerId: id);
      await _settle();
      final second = coordinator.connect(bloc: bloc, providerId: id);
      await _settle();
      expect(repo.connects, List.filled(calls, id));
      gate.complete();
      await Future.wait([first, second]);
      await _settle();
      expect(bloc.state.syncStatus, DatabaseSyncStatus.success);
    }
  });

  for (final id in [_google, _dropbox]) {
    test('choosing $id signs in only when it is not connected, and links with '
        'it', () async {
      repo.availableProviderIds = {_google, _dropbox};
      await open();
      await coordinator.choose(bloc: bloc, providerId: id);
      await _settle();
      expect(repo.connects, [id]);
      expect(await coordinator.connectedProviderIds(), {id});

      bloc.add(const CloudProviderSelected(null));
      await _settle();
      expect(bloc.state.syncProviderId, isNull);
      expect(repo.connectedProviderIds, {id});

      repo.connects.clear();
      await coordinator.choose(bloc: bloc, providerId: id);
      await _settle();
      expect(repo.connects, isEmpty);
      expect(bloc.state.syncProviderId, id);
      expect(bloc.state.isDriveConnected, isTrue);

      bloc.add(
        LinkCurrentDatabaseToDrive(providerId: id, remoteFileName: 'v.kdbx'),
      );
      await _settle();
      expect(repo.mappings[testDatabasePath]!.providerId, id);
    });
  }

  test('pendingSignIns names the sign-ins that wait, and openAgain never '
      'starts one', () async {
    await open();
    coordinator.openAgain(_dropbox);
    expect(repo.connects, isEmpty);
    repo.gate(_dropbox);
    final done = coordinator.connect(bloc: bloc, providerId: _dropbox);
    await _settle();
    expect(coordinator.pendingSignIns.value, {_dropbox});
    coordinator.openAgain(_dropbox);
    expect(repo.connects, [_dropbox, _dropbox]);
    await coordinator.cancel(_dropbox);
    await done;
    expect(coordinator.pendingSignIns.value, isEmpty);
  });

  group('first sign-in', () {
    setUp(open);

    test('chooses the provider and shows its connection', () async {
      final gate = repo.gate(_dropbox);
      final done = coordinator.connect(bloc: bloc, providerId: _dropbox);
      await _settle();
      expect(bloc.state.syncProviderId, _dropbox);
      expect(bloc.state.syncStatus, DatabaseSyncStatus.syncing);
      expect(bloc.state.isDriveConnected, isFalse);

      gate.complete();
      await done;
      await _settle();
      expect(bloc.state.isDriveConnected, isTrue);
      expect(bloc.state.syncStatus, DatabaseSyncStatus.success);
    });

    test('cancelled from the app returns quietly to before the choice, and '
        'the other provider is still connected', () async {
      repo.connected = true;
      bloc.add(const BackgroundDriveSync());
      await _settle();
      final before = bloc.state;
      repo.gate(_dropbox);
      final states = <VaultState>[];
      final done = coordinator.connect(bloc: bloc, providerId: _dropbox);
      await _settle();
      final sub = bloc.stream.listen(states.add);

      await coordinator.cancel(_dropbox);
      await done;
      await _settle();

      expect(
        states.map((s) => s.syncError ?? s.infoMessage),
        everyElement(isNull),
      );
      expect(bloc.state.syncProviderId, isNull);
      expect(bloc.state.isDriveConnected, isTrue);
      expect(bloc.state, before.copyWith(syncStatus: DatabaseSyncStatus.idle));
      await sub.cancel();
    });

    test('cancelled by Google keeps its message', () async {
      repo.connectError = _cancelled;
      await coordinator.connect(bloc: bloc, providerId: _google);
      await _settle();
      expect(bloc.state.syncError, 'Google sign-in cancelled.');
    });

    test('a late result does not touch the provider chosen since', () async {
      repo.connected = true;
      final gate = repo.gate(_dropbox);
      final done = coordinator.connect(bloc: bloc, providerId: _dropbox);
      await _settle();
      bloc.add(const LoadRemoteFiles(providerId: _google));
      await _settle(500);
      expect(bloc.state.syncProviderId, _google);
      expect(bloc.state.syncStatus, isNot(DatabaseSyncStatus.syncing));
      final chosen = bloc.state;

      gate.complete();
      await done;
      await _settle();
      expect(bloc.state, chosen);
    });
  });

  test(
    'a cancelled reconnect leaves the reconnect request as it was',
    () async {
      linkTo(_dropbox);
      repo.connectedProviderIds.add(_dropbox);
      await open();
      repo.syncError = _authRequired;
      bloc.add(const SyncCurrentDatabaseNow());
      await _settle();
      final before = bloc.state;

      repo.connectError = _cancelled;
      await reconnect(_dropbox);
      await _settle();
      expect(bloc.state, before);
      expect(before.driveReconnectRequired, isTrue);
    },
  );

  group('lock while a sign-in is pending', () {
    for (final id in [_google, _dropbox]) {
      test(
        '$id: the session is dropped at once and the sign-in goes on',
        () async {
          await open();
          expect(bloc.state.allEntries, isNotEmpty);
          final gate = repo.gate(id);
          final done = coordinator.connect(bloc: bloc, providerId: id);
          await _settle();

          bloc.endSession();
          // `endSession` clears the password and the state together.
          final locked = VaultState.initial(databasePath: testDatabasePath);
          expect(bloc.state, locked);

          gate.complete();
          await done;
          await _settle();
          expect(bloc.state, locked);
          expect(repo.connectedProviderIds, {id});
          expect(repo.cancelledProviderIds, isEmpty);
        },
      );
    }

    test('the next session joins the pending sign-in', () async {
      await open();
      final gate = repo.gate(_dropbox);
      final first = coordinator.connect(bloc: bloc, providerId: _dropbox);
      await _settle();
      bloc.endSession();
      await bloc.close();

      bloc = buildTestVaultBloc(
        snapshot: nestedSnapshot(),
        databaseSyncRepository: repo,
      );
      await open();
      final second = coordinator.connect(bloc: bloc, providerId: _dropbox);
      await _settle();
      gate.complete();
      await Future.wait([first, second]);
      await _settle();
      expect(bloc.state.syncProviderId, _dropbox);
      expect(bloc.state.isDriveConnected, isTrue);
    });
  });

  group('remote files', () {
    setUp(() async {
      repo.connectedProviderIds.addAll([_google, _dropbox]);
      await open();
    });

    Future<void> load(String providerId, {String? query}) async {
      bloc.add(LoadRemoteFiles(providerId: providerId, query: query));
      await _settle(500);
    }

    List<String> listed() =>
        bloc.state.remoteFiles.map((file) => file.providerId).toList();

    test('the same query lists the provider that is asked for', () async {
      await load(_google);
      expect(listed(), [_google]);
      await load(_dropbox);
      expect(listed(), [_dropbox]);
      expect(bloc.state.syncProviderId, _dropbox);
      await load(_dropbox);
      expect(repo.lists, [_google, _dropbox]);
    });

    test('files cleared by the choice of another provider are listed again '
        'for the same query', () async {
      await load(_google);
      repo.connectError = Exception('refused');
      await coordinator.connect(bloc: bloc, providerId: _dropbox);
      await _settle();
      expect(listed(), isEmpty);
      await load(_google);
      expect(listed(), [_google]);
    });

    test('a late list of another provider is dropped', () async {
      final late = repo.listGates[_google] = Completer<void>();
      await load(_google);
      expect(repo.lists, [_google]);
      // Through a connect, which does not replace the pending load.
      await coordinator.connect(bloc: bloc, providerId: _dropbox);
      await _settle();
      late.complete();
      await _settle();
      expect(listed(), isEmpty);
      expect(bloc.state.syncProviderId, _dropbox);
      expect(bloc.state.isLoadingRemoteFiles, isFalse);
    });

    test('a link goes to the provider of the event, only while it is the '
        'one shown', () async {
      await load(_dropbox);
      bloc.add(
        const LinkCurrentDatabaseToDrive(
          providerId: _google,
          remoteFileId: 'r1',
        ),
      );
      await _settle();
      expect(repo.mappings, isEmpty);
      expect(bloc.state.syncStatus, DatabaseSyncStatus.error);

      bloc.add(
        const LinkCurrentDatabaseToDrive(
          providerId: _dropbox,
          remoteFileId: 'r1',
        ),
      );
      await _settle();
      expect(repo.mappings[testDatabasePath]!.providerId, _dropbox);
      expect(bloc.state.isDriveLinked, isTrue);
    });
  });
}

Future<void> _settle([int milliseconds = 20]) =>
    Future<void>.delayed(Duration(milliseconds: milliseconds));

class _Repository extends FakeDatabaseSyncRepository {
  final List<String> connects = [];
  final List<String> lists = [];
  final Map<String, Completer<void>> _gates = {};
  final Map<String, Completer<void>> listGates = {};
  Object? connectError;
  Object? disconnectError;
  Object? syncError;
  Completer<void>? syncGate;
  final Map<String, Completer<void>> connectedGates = {};

  @override
  Future<bool> isConnected({required String providerId}) async {
    await connectedGates[providerId]?.future;
    return super.isConnected(providerId: providerId);
  }

  Completer<void> gate(String providerId) =>
      _gates[providerId] = Completer<void>();

  @override
  Future<void> connect({required String providerId}) async {
    connects.add(providerId);
    await _gates[providerId]?.future;
    final error = connectError;
    if (error != null) throw error;
    await super.connect(providerId: providerId);
  }

  @override
  Future<void> disconnect({required String providerId}) async {
    if (disconnectError case final error?) throw error;
    await super.disconnect(providerId: providerId);
  }

  @override
  Future<void> cancelConnect({required String providerId}) async {
    await super.cancelConnect(providerId: providerId);
    _gates.remove(providerId)?.completeError(_cancelled);
  }

  @override
  Future<List<RemoteFile>> listRemoteFiles({
    required String providerId,
    String? query,
  }) async {
    lists.add(providerId);
    await listGates[providerId]?.future;
    // The same opaque id under both providers.
    return [RemoteFile(providerId: providerId, id: 'r1', name: 'v.kdbx')];
  }

  @override
  Future<SyncNowResult> syncNow(
    String databasePath, {
    SyncConflictResolution? resolution,
    SyncConflict? shownConflict,
  }) async {
    await syncGate?.future;
    final error = syncError;
    if (error != null) throw error;
    return const SyncNowSuccess();
  }
}
