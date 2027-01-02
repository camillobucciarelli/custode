// A login saved from the browser against the session and settings changes
// around it: re-keys, locks and closes, on real vault files.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kdbx/kdbx.dart';
import 'package:password_manager/features/password_manager/data/datasources/local_data_source.dart';
import 'package:password_manager/features/password_manager/data/datasources/secure_data_source.dart';
import 'package:password_manager/features/password_manager/data/services/database_path_mutex.dart';
import 'package:password_manager/features/password_manager/data/services/database_rename_transaction.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_autofill_cache.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_autofill_reveal_bridge_service.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_save_service.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_passkey_approval_service.dart';
import 'package:password_manager/features/password_manager/data/services/vault_kdbx_service.dart';
import 'package:password_manager/features/password_manager/domain/entities/database_record.dart';
import 'package:password_manager/features/password_manager/domain/entities/database_security_profile.dart';
import 'package:password_manager/features/password_manager/domain/models/apple_autofill_v2_models.dart';
import 'package:password_manager/features/password_manager/domain/models/sync_merge_models.dart'
    show MergeDatabaseId;
import 'package:password_manager/features/password_manager/domain/models/vault_entry.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/apple_autofill_v2_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/desktop_browser_autofill_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/passkey_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/session_secret_holder.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/sync_merge_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/vault_session_coordinator.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_database_ports.dart';

const _old = 'old';
const _new = 'new';
const _origin = 'https://example.com';

/// Runs a hook around the re-key of the file.
class _Vault extends VaultKdbxService {
  _Vault({required super.mutex});
  Future<void> Function()? beforeLoad;
  Future<void> Function()? beforeRekey;
  Future<void> Function()? afterRekey;

  @override
  Future<List<VaultEntry>> loadAllEntries({
    required String databasePath,
    required String password,
    String? keyFilePath,
  }) async {
    final hook = beforeLoad;
    beforeLoad = null;
    await hook?.call();
    return super.loadAllEntries(
      databasePath: databasePath,
      password: password,
      keyFilePath: keyFilePath,
    );
  }

  @override
  Future<KdbxCredentialChange> beginCredentialChange({
    required String databasePath,
    required String currentPassword,
    String? currentKeyFilePath,
    required String newPassword,
    String? newKeyFilePath,
  }) async {
    await beforeRekey?.call();
    final change = await super.beginCredentialChange(
      databasePath: databasePath,
      currentPassword: currentPassword,
      currentKeyFilePath: currentKeyFilePath,
      newPassword: newPassword,
      newKeyFilePath: newKeyFilePath,
    );
    await afterRekey?.call();
    return change;
  }
}

class _Security extends FakeDatabaseSecurityRepository {
  Future<void> Function()? onNextSave;

  @override
  Future<void> saveProfile(DatabaseSecurityProfile profile) async {
    final hook = onNextSave;
    onNextSave = null;
    await hook?.call();
    await super.saveProfile(profile);
  }
}

class _Store extends DesktopBrowserAutofillCacheStore {
  _Store({super.directory});
  Completer<void>? writeGate;
  Completer<void>? readGate;

  @override
  Future<void> writeMetadataCache(
    DesktopBrowserAutofillMetadataCache cache,
  ) async {
    final gate = writeGate;
    writeGate = null;
    await super.writeMetadataCache(cache);
    await gate?.future;
  }

  @override
  Future<DesktopBrowserAutofillMetadataCache?> readMetadataCache() async {
    final gate = readGate;
    readGate = null;
    final cache = await super.readMetadataCache();
    await gate?.future;
    return cache;
  }
}

class _Local implements LocalDataSource {
  @override
  dynamic noSuchMethod(Invocation i) => Future<void>.value();
}

class _Secure implements SecureDataSource {
  @override
  dynamic noSuchMethod(Invocation i) => i.memberName == #getMasterPassword
      ? Future<String?>.value()
      : Future<void>.value();
}

class _Merge implements SyncMergeCoordinator {
  Completer<void>? gate;

  @override
  Future<void> invalidate(MergeDatabaseId databaseId) async => gate?.future;

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// The Apple half of AutoFill, with a publish that can hang.
class _SlowPublisher implements AppleAutofillV2CoordinatorContract {
  Completer<void>? gate;

  @override
  Future<void> publishVault({
    required String databasePath,
    required List<VaultEntry> entries,
  }) async {
    final held = gate;
    gate = null;
    await held?.future;
  }

  @override
  Future<void> clearCredentials({String? databasePath}) async {}

  @override
  Future<void> clearPendingAssociations({List<String>? ids}) async {}

  @override
  Future<List<AppleAutofillV2PendingAssociation>> readPendingAssociations({
    String? databasePath,
  }) async => const [];
}

void main() {
  late Directory directory;
  late String path;
  late _Store store;
  late _Vault vault;
  late _Security security;
  late SessionSecretHolder session;
  late _Merge merge;
  late _SlowPublisher apple;
  late DesktopBrowserSaveService saves;
  late DesktopBrowserAutofillRevealBridgeService bridge;
  late DesktopBrowserAutofillCoordinator desktop;
  late CompositeAutofillV2Coordinator autofill;
  late VaultSessionCoordinator settings;
  late Duration wait;
  late DesktopPasskeyApprovalService approvals;

  void build() {
    const mapper = DesktopBrowserAutofillMetadataMapper();
    desktop = DesktopBrowserAutofillCoordinator(
      store: store,
      mapper: mapper,
      revealBridge: bridge,
      saveService: saves,
      vaultKdbxService: vault,
      sessionSecretHolder: session,
      passkeyApprovals: approvals,
      passkeyCoordinator: PasskeyCoordinator(
        vaultKdbxService: vault,
        sessionSecretHolder: session,
        databaseFileRepository: FakeDatabaseFileRepository(),
      ),
      openDatabase: () => settings.getSelectedDatabase(),
      currentKeyFilePath: () => settings.getSelectedKeyFilePath(),
      settingsChange: () => settings.settingsChange,
      settingsWait: wait,
    );
    autofill = CompositeAutofillV2Coordinator([apple, desktop]);
  }

  Future<String> create(String name) async {
    final created = '${directory.path}/$name.kdbx';
    await File(created).writeAsBytes(
      await KdbxFormat()
          .create(Credentials(ProtectedValue.fromString(_old)), name)
          .save(),
    );
    return created;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    directory = await Directory.systemTemp.createTemp('kv-save-session-');
    addTearDown(() => directory.delete(recursive: true));
    path = await create('v');
    final mutex = DatabasePathMutex();
    vault = _Vault(mutex: mutex);
    security = _Security();
    session = SessionSecretHolder()..set(_old);
    merge = _Merge();
    apple = _SlowPublisher();
    wait = const Duration(seconds: 10);
    approvals = DesktopPasskeyApprovalService();
    addTearDown(approvals.dispose);
    store = _Store(directory: Directory('${directory.path}/store'));
    const mapper = DesktopBrowserAutofillMetadataMapper();
    saves = DesktopBrowserSaveService(
      mapper: mapper,
      sharedPreferences: await SharedPreferences.getInstance(),
      endedSessions: () => session.endedSessions,
    );
    bridge = DesktopBrowserAutofillRevealBridgeService(
      store: store,
      mapper: mapper,
      saveService: saves,
    );
    build();
    final registry = FakeDatabaseRegistryRepository();
    await registry.upsert(
      DatabaseRecord(
        databaseId: 'db',
        canonicalPath: path,
        displayName: 'v.kdbx',
        sourceType: DatabaseSourceType.local,
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      ),
    );
    await registry.setActive('db');
    final sync = FakeDatabaseSyncRepository();
    settings = VaultSessionCoordinator(
      databaseFileRepository: FakeDatabaseFileRepository(),
      databaseRenameTransaction: DatabaseRenameTransaction(
        mutex: mutex,
        syncRepository: sync,
      ),
      localDataSource: _Local(),
      databaseRegistryRepository: registry,
      databaseSecurityRepository: security,
      secureDataSource: _Secure(),
      databaseSyncRepository: sync,
      vaultKdbxService: vault,
      sessionSecretHolder: session,
      appleAutofillV2Coordinator: autofill,
      syncMergeCoordinator: merge,
    );
    addTearDown(() => bridge.stop());
    addTearDown(saves.unbind);
  });

  Future<List<VaultEntry>> entries(
    String password, {
    String? at,
    String? keyFilePath,
  }) => vault.loadAllEntries(
    databasePath: at ?? path,
    password: password,
    keyFilePath: keyFilePath,
  );

  Future<void> publish([String? at]) async => autofill.publishVault(
    databasePath: at ?? path,
    entries: await entries(_old, at: at),
  );

  String capture([String username = 'alice']) => saves.capture(
    origin: _origin,
    username: username,
    password: 'typed',
    isNewPassword: false,
  )!;

  Future<BrowserSaveResult> accept(
    String id, [
    BrowserSaveKind kind = BrowserSaveKind.save,
  ]) => saves.accept(id, origin: _origin, kind: kind);

  Future<void> rekey({String? keyFilePath}) => settings.updateDatabaseSettings(
    DatabaseSettingsUpdateRequest(
      currentDatabasePath: path,
      fileName: 'v.kdbx',
      keyFilePath: keyFilePath,
      biometricProtectionEnabled: false,
      changePassword: keyFilePath == null,
      inactivityLockTimeoutSeconds: null,
      currentPassword: _old,
      newPassword: _new,
    ),
  );

  /// [answer] is started, and gets as far as it can before the re-key goes on.
  Future<void> Function() during(void Function() answer) => () async {
    answer();
    await Future<void>.delayed(const Duration(milliseconds: 300));
  };

  group('a login accepted during a re-key is saved', () {
    for (final after in [false, true]) {
      final when = after ? 'after' : 'before';
      for (final known in [false, true]) {
        test('$when the file takes the new password, '
            '${known ? 'as an update' : 'as a new entry'}', () async {
          if (known) {
            await vault.createEntry(
              databasePath: path,
              password: _old,
              groupId: (await vault.loadVault(
                databasePath: path,
                password: _old,
              )).rootGroupId,
              title: 'Example',
              username: 'alice',
              entryPassword: 'before',
              url: _origin,
              notes: '',
            );
          }
          await publish();
          final id = capture();
          late Future<BrowserSaveResult> saved;
          final hook = during(
            () => saved = accept(
              id,
              known ? BrowserSaveKind.update : BrowserSaveKind.save,
            ),
          );
          after ? vault.afterRekey = hook : vault.beforeRekey = hook;

          await rekey();

          expect(
            await saved,
            known ? BrowserSaveResult.updated : BrowserSaveResult.saved,
          );
          expect((await entries(_new)).single.password, 'typed');
          await expectLater(entries(_old), throwsA(anything));
        });
      }
    }

    test('with a new key file', () async {
      final keyFile = '${directory.path}/k.key';
      await File(keyFile).writeAsBytes(List.generate(64, (i) => i));
      await publish();
      final id = capture();
      late Future<BrowserSaveResult> saved;
      vault.afterRekey = during(() => saved = accept(id));

      await rekey(keyFilePath: keyFile);

      expect(await saved, BrowserSaveResult.saved);
      expect(
        (await entries(_old, keyFilePath: keyFile)).single.password,
        'typed',
      );
    });

    test('that is rolled back', () async {
      await publish();
      final id = capture();
      late Future<BrowserSaveResult> saved;
      vault.afterRekey = during(() => saved = accept(id));
      security.onNextSave = () async => throw Exception('disk full');

      await expectLater(rekey(), throwsException);

      expect(await saved, BrowserSaveResult.saved);
      expect((await entries(_old)).single.password, 'typed');
      expect(session.read(), _old);
    });
  });

  Future<void> rename() => settings.updateDatabaseSettings(
    DatabaseSettingsUpdateRequest(
      currentDatabasePath: path,
      fileName: 'renamed.kdbx',
      keyFilePath: null,
      biometricProtectionEnabled: false,
      changePassword: false,
      inactivityLockTimeoutSeconds: null,
    ),
  );

  for (final republished in [false, true]) {
    test('a login accepted during a rename is saved in the renamed file'
        '${republished ? ', also once the app has republished it' : ''}', () async {
      await publish();
      final id = capture();
      final renamed = '${directory.path}/renamed.kdbx';
      late Future<BrowserSaveResult> saved;
      security.onNextSave = during(() {
        saved = accept(id);
        if (republished) {
          // As the shell the rename opens does, while the save reads the file.
          vault.beforeLoad = () =>
              desktop.publishVault(databasePath: renamed, entries: const []);
        }
      });

      await rename();

      expect(await saved, BrowserSaveResult.saved);
      expect((await entries(_old, at: renamed)).single.password, 'typed');
      expect(await File(path).exists(), isFalse);
    });
  }

  test('a passkey created during a re-key waits for it', () async {
    await publish();
    late Future<PasskeyCreationOutcome> created;
    vault.afterRekey = during(
      () => created = bridge.writePasskey!(
        entryId: null,
        relyingPartyId: 'example.com',
        username: 'ada',
        userHandle: null,
        replaceExisting: false,
        userVerified: false,
      ),
    );

    await rekey();

    expect((await created).reason, isNull);
    expect((await entries(_new)).single.username, 'ada');
  });

  test('a login saved just before a re-key is in the re-keyed file', () async {
    await publish();
    final saved = accept(capture());
    await rekey();
    expect(await saved, BrowserSaveResult.saved);
    expect((await entries(_new)).single.password, 'typed');
  });

  test('a login that stopped waiting and was written into the re-keyed file '
      'is not rolled back with it', () async {
    wait = Duration.zero;
    build();
    await desktop.publishVault(databasePath: path, entries: const []);
    final id = capture();
    security.onNextSave = () async {
      expect(await accept(id), BrowserSaveResult.saved);
      throw Exception('disk full');
    };

    await expectLater(rekey(), throwsA(isA<CredentialKeptException>()));

    expect((await entries(_new)).single.password, 'typed');
    expect(session.read(), _new);
  });

  for (final close in [false, true]) {
    final name = close ? 'close' : 'lock';
    Future<void> end() => close
        ? settings.changeDatabase(currentDatabasePath: path)
        : settings.lockVault(currentDatabasePath: path);

    test('$name with a login waiting, then an unlock at once: the login is '
        'gone and a new one is safe from what ends late', () async {
      await publish();
      final before = capture();
      merge.gate = Completer<void>();
      final ending = end();
      // Nothing was awaited yet.
      expect(saves.pendingCount, 0);
      expect(saves.isBound, isFalse);

      session.set(_old);
      await publish();
      final after = capture('bob');
      merge.gate!.complete();
      await ending;

      expect(await accept(before), BrowserSaveResult.gone);
      expect(await accept(after), BrowserSaveResult.saved);
      expect((await entries(_old)).single.username, 'bob');
    });

    test('$name while an accepted login waits for a re-key: nothing is '
        'written, also after an unlock', () async {
      await publish();
      final id = capture();
      late Future<BrowserSaveResult> saved;
      late Future<void> ending;
      vault.afterRekey = during(() {
        saved = accept(id);
        ending = end();
        session.set(_new);
      });

      await rekey();
      await ending;

      expect(await saved, BrowserSaveResult.gone);
      expect(await entries(_new), isEmpty);
    });
  }

  for (final (name, hold, isHeld)
      in <(String, void Function(Completer<void>), bool Function())>[
        ('AutoFill', (gate) => apple.gate = gate, () => apple.gate == null),
        (
          'the browser cache',
          (gate) => store.writeGate = gate,
          () => store.writeGate == null,
        ),
        (
          'the bridge',
          (gate) => store.readGate = gate,
          () => store.readGate == null,
        ),
      ]) {
    test('a publish of the old vault held by $name does not reach the session '
        'opened since', () async {
      final other = await create('other');
      final gate = Completer<void>();
      hold(gate);
      final stale = publish();
      while (!isHeld()) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await settings.lockVault(currentDatabasePath: path);

      session.set(_old);
      await publish(other);
      final id = capture();
      final descriptor = await store.readBridgeDescriptor();
      gate.complete();
      await stale;

      expect(
        (await store.readBridgeDescriptor())?.bridgeGeneration,
        descriptor!.bridgeGeneration,
      );
      expect(saves.isBound, isTrue);
      expect(await accept(id), BrowserSaveResult.saved);
      expect((await entries(_old, at: other)).single.password, 'typed');
      expect(await entries(_old), isEmpty);
    });
  }
}
