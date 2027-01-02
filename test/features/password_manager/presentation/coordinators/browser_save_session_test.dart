// A login saved from the browser against the session and settings changes
// around it: re-keys, locks and closes, on real vault files.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kdbx/kdbx.dart';
import 'package:path/path.dart' as p;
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
import 'package:password_manager/features/password_manager/domain/models/vault_passkey.dart';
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

  /// Completes when the write of a passkey has ended, written or refused.
  final passkeyWritten = Completer<void>();

  /// Runs once, before the next passkey or login is written.
  Future<void> Function()? beforeWrite;

  Future<void> _writing() async {
    final hook = beforeWrite;
    beforeWrite = null;
    await hook?.call();
  }

  @override
  Future<String> createEntryWithPasskey({
    required String databasePath,
    required String password,
    String? keyFilePath,
    required String groupId,
    required String title,
    required String username,
    required String url,
    required VaultPasskey passkey,
    bool Function()? isOpen,
  }) async {
    try {
      await _writing();
      return await super.createEntryWithPasskey(
        databasePath: databasePath,
        password: password,
        keyFilePath: keyFilePath,
        groupId: groupId,
        title: title,
        username: username,
        url: url,
        passkey: passkey,
        isOpen: isOpen,
      );
    } finally {
      passkeyWritten.complete();
    }
  }

  @override
  Future<bool> createEntryIf({
    required String databasePath,
    required String password,
    String? keyFilePath,
    required String title,
    required String username,
    required String entryPassword,
    required String url,
    required bool Function(List<VaultEntry> current) onlyIf,
    bool Function()? isOpen,
  }) async {
    await _writing();
    return super.createEntryIf(
      databasePath: databasePath,
      password: password,
      keyFilePath: keyFilePath,
      title: title,
      username: username,
      entryPassword: entryPassword,
      url: url,
      onlyIf: onlyIf,
      isOpen: isOpen,
    );
  }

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
      // Spelled as the rename spells it, as the app has it: on Windows a '/'
      // here would name the same file with another string.
      final renamed = p.join(p.dirname(path), 'renamed.kdbx');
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

  /// Republishes the open vault and returns once the bridge has been asked to
  /// restart: its new cache is on disk, and what is left before the restart
  /// takes no real time.
  Future<({Future<void> done})> restartAsked() async {
    final before = (await store.readMetadataCache())!.cacheGeneration;
    final done = desktop.publishVault(databasePath: path, entries: const []);
    while ((await store.readMetadataCache())?.cacheGeneration == before) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    await Future<void>.delayed(const Duration(milliseconds: 300));
    return (done: done);
  }

  /// What the native host gets back over the real bridge; null for a
  /// connection cut before an answer.
  Future<Map<String, Object?>?> post(
    String route,
    Map<String, Object?> body,
  ) async {
    final descriptor = (await store.readBridgeDescriptor())!;
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    try {
      final request = await client.post('127.0.0.1', descriptor.port, route);
      request.headers.contentType = ContentType.json;
      request.headers.set('authorization', 'Bearer ${descriptor.token}');
      request.write(
        jsonEncode({
          'databaseId': descriptor.databaseId,
          'origin': _origin,
          ...body,
        }),
      );
      final response = await request.close();
      return jsonDecode(await utf8.decodeStream(response))
          as Map<String, Object?>;
    } on HttpException {
      return null;
    } on SocketException {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  Future<Map<String, Object?>?> createPasskeyOverHttp() {
    bridge.confirmPasskeyCreation = (_) async =>
        const PasskeyCreationDecision(entryId: null);
    return post('/passkey-create', {
      'rpId': 'example.com',
      'challenge': 'Y2hhbGxlbmdl',
      'username': 'ada',
      'userHandle': 'dTE',
      'topOrigin': _origin,
      'crossOrigin': false,
    });
  }

  for (final passkey in [true, false]) {
    final what = passkey ? 'passkey' : 'login';
    test(
      'a republish while a $what is written lets the site hear of it',
      () async {
        await publish();
        final id = passkey ? '' : capture();
        late Future<void> republished;
        vault.beforeWrite = () async {
          republished = (await restartAsked()).done;
        };

        final answer = await (passkey
            ? createPasskeyOverHttp()
            : post('/save-answer', {'proposalId': id, 'answer': 'save'}));
        await republished;

        expect(answer?['ok'], isTrue);
        expect(await entries(_old), hasLength(1));
        // The restart only waited: the new bridge is up.
        expect(await post('/status', const {}), isNotNull);
      },
    );
  }

  test(
    'a lock does not wait for a passkey being written, and stops it',
    () async {
      await publish();
      vault.beforeWrite = () => settings.lockVault(currentDatabasePath: path);

      expect(await createPasskeyOverHttp(), isNull);

      session.set(_old);
      await vault.passkeyWritten.future;
      expect(await entries(_old), isEmpty);
    },
  );

  /// A passkey asked over the bridge, its write held until [release].
  Future<({Future<Map<String, Object?>?> answer, Completer<void> release})>
  heldPasskey() async {
    await publish();
    final writing = Completer<void>();
    final release = Completer<void>();
    vault.beforeWrite = () {
      writing.complete();
      return release.future;
    };
    final answer = createPasskeyOverHttp();
    await writing.future;
    return (answer: answer, release: release);
  }

  test('a lock releases a republish waiting for a passkey write, and leaves '
      'nothing published', () async {
    final held = await heldPasskey();
    var published = false;
    final publishing = (await restartAsked()).done.then(
      (_) => published = true,
    );
    expect(published, isFalse);

    await settings.lockVault(currentDatabasePath: path);
    await publishing.timeout(const Duration(seconds: 20));

    held.release.complete();
    expect(await held.answer, isNull);
    await vault.passkeyWritten.future;
    expect(await store.readBridgeDescriptor(), isNull);
    expect(await store.readMetadataCache(), isNull);
    session.set(_old);
    expect(await entries(_old), isEmpty);
  });

  test('after a lock and an unlock the new bridge does not wait for a write of '
      'the old session', () async {
    final held = await heldPasskey();
    await settings.lockVault(currentDatabasePath: path);
    session.set(_old);

    await desktop
        .publishVault(databasePath: path, entries: const [])
        .timeout(const Duration(seconds: 20));

    expect(await store.readBridgeDescriptor(), isNotNull);
    held.release.complete();
    expect(await held.answer, isNull);
    await vault.passkeyWritten.future;
    expect(await entries(_old), isEmpty);
  });

  test('a passkey is not written once its bridge has stopped', () async {
    await publish();
    // No lock and no session end: only the bridge is gone.
    vault.beforeWrite = () => bridge.stop();

    expect(await createPasskeyOverHttp(), isNull);

    await vault.passkeyWritten.future;
    expect(await entries(_old), isEmpty);
  });

  test(
    'a passkey that took longer than the site waits is not written',
    () async {
      bridge = DesktopBrowserAutofillRevealBridgeService(
        store: store,
        mapper: const DesktopBrowserAutofillMetadataMapper(),
        saveService: saves,
        passkeyRequestBudget: const Duration(milliseconds: 500),
      );
      build();
      await publish();
      vault.beforeWrite = () =>
          Future<void>.delayed(const Duration(milliseconds: 600));

      final answer = await createPasskeyOverHttp();

      expect(answer?['ok'], isFalse);
      await vault.passkeyWritten.future;
      expect(await entries(_old), isEmpty);
    },
  );

  test('a passkey still waiting when its session ends is not written into the '
      'next one', () async {
    await publish();
    late Future<PasskeyCreationOutcome> created;
    vault.afterRekey = during(() {
      created = bridge.writePasskey!(
        entryId: null,
        relyingPartyId: 'example.com',
        username: 'ada',
        userHandle: null,
        replaceExisting: false,
        userVerified: false,
      );
      // No bridge stop: the session alone has to end it.
      session
        ..clear()
        ..set(_new);
    });

    await rekey();

    expect((await created).reason, 'vault_locked');
    expect(await entries(_new), isEmpty);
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
