import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/apple_autofill_v2_coordinator.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_passkey_approval_service.dart';
import 'package:password_manager/features/password_manager/data/services/vault_kdbx_service.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_passkey.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/passkey_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/session_secret_holder.dart';

import 'fake_database_ports.dart';

import 'package:password_manager/features/password_manager/data/services/desktop_browser_autofill_cache.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_autofill_reveal_bridge_service.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_pending_generation_service.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_entry.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/desktop_browser_autofill_coordinator.dart';

void main() {
  test('a publish overtaken by a clear ends cleared', () async {
    final slow = _SlowPublisher();
    final composite = CompositeAutofillV2Coordinator([slow]);
    final publish = composite.publishVault(
      databasePath: '/vault.kdbx',
      entries: const [],
    );

    // The lock does not wait for it.
    await composite.clearCredentials();
    slow.gate.complete();
    await publish;

    expect(slow.published, isFalse);
  });

  test(
    'an old publish that lands late leaves the newer session published',
    () async {
      final native = _HeldPublisher();
      final composite = CompositeAutofillV2Coordinator([native]);
      final gate = native.gate = Completer<void>();
      final stale = composite.publishVault(
        databasePath: '/old.kdbx',
        entries: const [],
      );

      await composite.clearCredentials();
      await composite.publishVault(
        databasePath: '/new.kdbx',
        entries: const [],
      );
      gate.complete();
      await stale;

      expect(native.published, '/new.kdbx');
    },
  );

  test(
    'a registry that cannot be read does not turn browser AutoFill off',
    () async {
      final directory = await Directory.systemTemp.createTemp('kv-noreg-');
      addTearDown(() => directory.delete(recursive: true));
      final store = DesktopBrowserAutofillCacheStore(directory: directory);
      const mapper = DesktopBrowserAutofillMetadataMapper();
      final coordinator = DesktopBrowserAutofillCoordinator(
        store: store,
        mapper: mapper,
        revealBridge: DesktopBrowserAutofillRevealBridgeService(
          store: store,
          mapper: mapper,
        ),
        openDatabase: () async => throw const FileSystemException('locked'),
      );
      addTearDown(coordinator.clearCredentials);

      await coordinator.publishVault(
        databasePath: '/vault.kdbx',
        entries: const [],
      );

      expect(await store.readBridgeDescriptor(), isNotNull);
    },
  );

  test('the native host is refreshed once, at the first unlock', () async {
    final directory = await Directory.systemTemp.createTemp('kv-refresh-');
    addTearDown(() => directory.delete(recursive: true));
    final store = DesktopBrowserAutofillCacheStore(directory: directory);
    const mapper = DesktopBrowserAutofillMetadataMapper();
    var refreshes = 0;
    final coordinator = DesktopBrowserAutofillCoordinator(
      store: store,
      mapper: mapper,
      revealBridge: DesktopBrowserAutofillRevealBridgeService(
        store: store,
        mapper: mapper,
      ),
      refreshNativeHost: () async {
        refreshes++;
        return true;
      },
    );
    addTearDown(coordinator.clearCredentials);

    for (var i = 0; i < 2; i++) {
      await coordinator.publishVault(
        databasePath: '/vault.kdbx',
        entries: const [],
      );
    }

    expect(refreshes, 1);
  });

  test('a failing child does not keep the others from being cleared, and '
      'the failure surfaces', () async {
    final failing = _SlowPublisher()..clearFails = true;
    final other = _SlowPublisher()..published = true;

    await expectLater(
      CompositeAutofillV2Coordinator([failing, other]).clearCredentials(),
      throwsA(isA<AutofillClearException>()),
    );

    expect(other.published, isFalse);
  });

  test('a clear stalled on the bridge does not delete what is published '
      'meanwhile', () async {
    final directory = await Directory.systemTemp.createTemp('kv-stalled-');
    addTearDown(() => directory.delete(recursive: true));
    final store = DesktopBrowserAutofillCacheStore(directory: directory);
    const mapper = DesktopBrowserAutofillMetadataMapper();
    final bridge = _StalledBridge(store: store, mapper: mapper);
    final coordinator = DesktopBrowserAutofillCoordinator(
      store: store,
      mapper: mapper,
      revealBridge: bridge,
    );

    final clear = coordinator.clearCredentials();
    await pumpEventQueue();
    await store.writeMetadataCache(
      mapper.mapVault(databasePath: '/new.kdbx', entries: const []),
    );
    bridge.release.complete();
    await clear;

    expect(await store.readMetadataCache(), isNotNull);
  });

  test('a hanging clear does not delay the others', () async {
    final slow = _SlowPublisher()..clearGate = Completer<void>();
    final other = _SlowPublisher()..published = true;

    final clear = CompositeAutofillV2Coordinator([slow, other])
        .clearCredentials();

    await pumpEventQueue();

    expect(other.published, isFalse);
    slow.clearGate!.complete();
    await clear;
  });

  test('a failed re-clear does not escape an overtaken publish', () async {
    final slow = _SlowPublisher()..clearFails = true;
    final other = _SlowPublisher()..published = true;
    final composite = CompositeAutofillV2Coordinator([slow, other]);
    final publish = composite.publishVault(
      databasePath: '/vault.kdbx',
      entries: const [],
    );
    await expectLater(
      composite.clearCredentials(),
      throwsA(isA<AutofillClearException>()),
    );
    other.published = true;
    slow.gate.complete();

    await publish;

    expect(slow.clears, 2);
    expect(other.published, isFalse);
  });

  test('a store that cannot be deleted surfaces from a clear, not from a '
      'publish', () async {
    final directory = await Directory.systemTemp.createTemp('kv-undeletable-');
    addTearDown(() => directory.delete(recursive: true));
    final store = _UndeletableMetadataStore(directory: directory);
    const mapper = DesktopBrowserAutofillMetadataMapper();
    final coordinator = DesktopBrowserAutofillCoordinator(
      store: store,
      mapper: mapper,
      revealBridge: DesktopBrowserAutofillRevealBridgeService(
        store: store,
        mapper: mapper,
      ),
    );
    await store.bridgeDescriptorFile!.writeAsString('{}');

    await expectLater(
      coordinator.clearCredentials(),
      throwsA(isA<AutofillClearException>()),
    );
    // The metadata cannot be written either, so this publish cleans up.
    await coordinator.publishVault(
      databasePath: '/vaults/a.kdbx',
      entries: const [],
    );

    expect(await store.bridgeDescriptorFile!.exists(), isFalse);
  });

  _passkeyWriteTests();

  group('DesktopBrowserAutofillCoordinator', () {
    test(
      'publish starts bridge and clear removes all desktop artifacts',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'kv-desktop-coordinator-',
        );
        final store = DesktopBrowserAutofillCacheStore(directory: directory);
        final mapper = const DesktopBrowserAutofillMetadataMapper();
        final revealBridge = DesktopBrowserAutofillRevealBridgeService(
          store: store,
          mapper: mapper,
        );
        addTearDown(revealBridge.stop);

        final coordinator = DesktopBrowserAutofillCoordinator(
          store: store,
          mapper: mapper,
          revealBridge: revealBridge,
        );

        await coordinator.publishVault(
          databasePath: '/vaults/example.kdbx',
          entries: const [
            VaultEntry(
              id: 'entry-1',
              groupId: 'root',
              title: 'Example',
              username: 'alice',
              password: 'super-secret',
              url: 'https://example.com',
              notes: 'hidden',
            ),
          ],
        );

        expect(await store.readMetadataCache(), isNotNull);
        expect(await store.readBridgeDescriptor(), isNotNull);
        expect(await store.metadataFile!.exists(), isTrue);
        expect(await store.bridgeDescriptorFile!.exists(), isTrue);

        await coordinator.clearCredentials(
          databasePath: '/vaults/example.kdbx',
        );

        expect(await store.readMetadataCache(), isNull);
        expect(await store.readBridgeDescriptor(), isNull);
        expect(await store.metadataFile!.exists(), isFalse);
        expect(await store.bridgeDescriptorFile!.exists(), isFalse);
      },
    );

    test('failed metadata publish stops previous reveal bridge', () async {
      final directory = await Directory.systemTemp.createTemp(
        'kv-desktop-coordinator-',
      );
      final store = _FailingWriteStore(directory: directory);
      final mapper = const DesktopBrowserAutofillMetadataMapper();
      final revealBridge = DesktopBrowserAutofillRevealBridgeService(
        store: store,
        mapper: mapper,
      );
      addTearDown(revealBridge.stop);

      final coordinator = DesktopBrowserAutofillCoordinator(
        store: store,
        mapper: mapper,
        revealBridge: revealBridge,
      );

      await coordinator.publishVault(
        databasePath: '/vaults/example.kdbx',
        entries: const [
          VaultEntry(
            id: 'entry-1',
            groupId: 'root',
            title: 'Example',
            username: 'alice',
            password: 'old-secret',
            url: 'https://example.com',
            notes: 'hidden',
          ),
        ],
      );
      expect(await store.readBridgeDescriptor(), isNotNull);
      expect(await store.metadataFile!.exists(), isTrue);

      store.failWrites = true;
      await coordinator.publishVault(
        databasePath: '/vaults/example.kdbx',
        entries: const [
          VaultEntry(
            id: 'entry-1',
            groupId: 'root',
            title: 'Example',
            username: 'alice',
            password: 'new-secret',
            url: 'https://example.com',
            notes: 'hidden',
          ),
        ],
      );

      expect(await store.readBridgeDescriptor(), isNull);
      expect(await store.metadataFile!.exists(), isFalse);
    });

    // 009 / B009 — the order is the property, not a comment: lock, database
    // switch, and vault close all route through clearCredentials, and by the
    // time the durable descriptor removal *completes*, the pending generated
    // secrets must already be gone and the generate endpoint already dead.
    // Otherwise a native host holding the old descriptor could still reach a
    // live endpoint (or a live pending record) during the teardown window.
    test('a republish of the same vault keeps generated passwords; another '
        'vault and a clear drop them', () async {
      final directory = await Directory.systemTemp.createTemp(
        'kv-desktop-coordinator-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final store = DesktopBrowserAutofillCacheStore(directory: directory);
      const mapper = DesktopBrowserAutofillMetadataMapper();
      final pending = DesktopBrowserPendingGenerationService();
      final coordinator = DesktopBrowserAutofillCoordinator(
        store: store,
        mapper: mapper,
        revealBridge: DesktopBrowserAutofillRevealBridgeService(
          store: store,
          mapper: mapper,
        ),
        pendingGeneration: pending,
      );
      addTearDown(coordinator.clearCredentials);
      Future<void> publish(String path) =>
          coordinator.publishVault(databasePath: path, entries: const []);
      String generate() => pending
          .create(
            databaseId: 'db',
            cacheGeneration: 'c',
            bridgeGeneration: 'b',
            settingsRevision: 1,
            origin: 'https://example.com',
            password: ['kv', 'test', 'value'].join('-'),
          )
          .id;

      await publish('/vaults/a.kdbx');
      final first = generate();
      generate();
      // Saving one reloads the vault, which republishes.
      pending.consume(first, origin: 'https://example.com');
      await publish('/vaults/a.kdbx');
      expect(pending.pendingCount, 1);

      await publish('/vaults/b.kdbx');
      expect(pending.pendingCount, 0);

      generate();
      await coordinator.clearCredentials();
      expect(pending.pendingCount, 0);
    });

    test('clear paths drop pending secrets and stop the endpoint before the '
        'descriptor removal completes', () async {
      final directory = await Directory.systemTemp.createTemp(
        'kv-desktop-coordinator-',
      );
      final store = _OrderPinningStore(directory: directory);
      final mapper = const DesktopBrowserAutofillMetadataMapper();
      final pendingGeneration = DesktopBrowserPendingGenerationService();
      final revealBridge = DesktopBrowserAutofillRevealBridgeService(
        store: store,
        mapper: mapper,
      );
      addTearDown(revealBridge.stop);
      final coordinator = DesktopBrowserAutofillCoordinator(
        store: store,
        mapper: mapper,
        revealBridge: revealBridge,
        pendingGeneration: pendingGeneration,
      );

      await coordinator.publishVault(
        databasePath: '/vaults/example.kdbx',
        entries: const [
          VaultEntry(
            id: 'entry-1',
            groupId: 'root',
            title: 'Example',
            username: 'alice',
            password: 'super-secret',
            url: 'https://example.com',
            notes: 'hidden',
          ),
        ],
      );
      final descriptor = (await store.readBridgeDescriptor())!;
      pendingGeneration.create(
        databaseId: descriptor.databaseId,
        cacheGeneration: descriptor.cacheGeneration,
        bridgeGeneration: descriptor.bridgeGeneration,
        settingsRevision: 1,
        origin: 'https://example.com',
        password: ['kv', 'order', 'test', 'value'].join('-'),
      );
      expect(pendingGeneration.pendingCount, 1);

      // Arm the probe: it runs inside clearBridgeDescriptor, i.e. strictly
      // before the descriptor removal completes.
      store.probe = () async {
        store.pendingAtDescriptorRemoval = pendingGeneration.pendingCount;
        try {
          final socket = await Socket.connect(
            InternetAddress.loopbackIPv4,
            descriptor.port,
            timeout: const Duration(seconds: 2),
          );
          socket.destroy();
          store.endpointAliveAtDescriptorRemoval = true;
        } on SocketException {
          store.endpointAliveAtDescriptorRemoval = false;
        }
      };

      await coordinator.clearCredentials(databasePath: '/vaults/example.kdbx');

      expect(store.probeRan, isTrue);
      expect(store.pendingAtDescriptorRemoval, 0);
      expect(store.endpointAliveAtDescriptorRemoval, isFalse);
      expect(await store.readBridgeDescriptor(), isNull);
    });
  });
}

/// Observes the exact moment the durable descriptor is removed and records
/// what is still alive at that point.
class _StalledBridge extends DesktopBrowserAutofillRevealBridgeService {
  _StalledBridge({required super.store, required super.mapper});

  final release = Completer<void>();

  @override
  Future<void> stop() => release.future;
}

class _SlowPublisher implements AppleAutofillV2CoordinatorContract {
  final gate = Completer<void>();
  bool published = false;
  bool clearFails = false;
  int clears = 0;
  Completer<void>? clearGate;

  @override
  Future<void> publishVault({
    required String databasePath,
    required List<VaultEntry> entries,
  }) async {
    await gate.future;
    published = true;
  }

  @override
  Future<void> clearCredentials({String? databasePath}) async {
    clears++;
    await clearGate?.future;
    if (clearFails) throw const AutofillClearException();
    published = false;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A native cache that keeps the last vault written; one write can hang.
class _HeldPublisher implements AppleAutofillV2CoordinatorContract {
  Completer<void>? gate;
  String? published;

  @override
  Future<void> publishVault({
    required String databasePath,
    required List<VaultEntry> entries,
  }) async {
    final held = gate;
    gate = null;
    await held?.future;
    published = databasePath;
  }

  @override
  Future<void> clearCredentials({String? databasePath}) async =>
      published = null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _OrderPinningStore extends DesktopBrowserAutofillCacheStore {
  _OrderPinningStore({required Directory directory})
    : super(directory: directory);

  Future<void> Function()? probe;
  bool probeRan = false;
  int? pendingAtDescriptorRemoval;
  bool? endpointAliveAtDescriptorRemoval;

  @override
  Future<void> clearBridgeDescriptor() async {
    final probe = this.probe;
    if (probe != null) {
      probeRan = true;
      await probe();
    }
    await super.clearBridgeDescriptor();
  }
}

/// Records what the vault write was actually asked to do. The two fields this
/// covers were both dropped on the way in: a key-file vault could not be
/// opened at all, and the relying party's own account identifier was replaced
/// by one of ours.
class _RecordingKdbxService implements VaultKdbxService {
  String? lastKeyFilePath;
  VaultPasskey? lastPasskey;
  Object? error;

  @override
  Future<void> createPasskey({
    required String databasePath,
    required String password,
    String? keyFilePath,
    required String entryId,
    required VaultPasskey passkey,
    bool replaceExisting = false,
    bool Function()? isOpen,
  }) async {
    lastKeyFilePath = keyFilePath;
    lastPasskey = passkey;
    if (error != null) throw error!;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void _passkeyWriteTests() {
  group('spec 023 US3 — the bound passkey writer', () {
    late Directory directory;
    late DesktopBrowserAutofillCacheStore store;
    late DesktopBrowserAutofillRevealBridgeService revealBridge;
    late _RecordingKdbxService kdbx;
    late DesktopPasskeyApprovalService approvals;
    late String databasePath;

    Future<void> publish({Future<String?> Function()? keyFilePath}) async {
      final holder = SessionSecretHolder()..set('secret');
      final coordinator = DesktopBrowserAutofillCoordinator(
        store: store,
        mapper: const DesktopBrowserAutofillMetadataMapper(),
        revealBridge: revealBridge,
        passkeyApprovals: approvals,
        passkeyCoordinator: PasskeyCoordinator(
          vaultKdbxService: kdbx,
          sessionSecretHolder: holder,
          databaseFileRepository: FakeDatabaseFileRepository(),
        ),
        currentKeyFilePath: keyFilePath,
      );
      await coordinator.publishVault(
        databasePath: databasePath,
        entries: const [
          VaultEntry(
            id: 'entry-1',
            groupId: 'root',
            title: 'Example',
            username: 'alice',
            password: 'pw',
            url: 'https://example.com',
            notes: '',
          ),
        ],
      );
    }

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('kv-pk-write-');
      databasePath = '${directory.path}/vault.kdbx';
      await File(databasePath).writeAsBytes(const [1, 2, 3], flush: true);
      store = DesktopBrowserAutofillCacheStore(directory: directory);
      revealBridge = DesktopBrowserAutofillRevealBridgeService(
        store: store,
        mapper: const DesktopBrowserAutofillMetadataMapper(),
      );
      kdbx = _RecordingKdbxService();
      approvals = DesktopPasskeyApprovalService();
      addTearDown(revealBridge.stop);
      addTearDown(approvals.dispose);
      addTearDown(() => directory.delete(recursive: true));
    });

    test('forwards the key file path of the open database', () async {
      await publish(keyFilePath: () async => '/keys/example.key');

      final outcome = await revealBridge.writePasskey!(
        entryId: 'entry-1',
        relyingPartyId: 'example.com',
        username: 'ada',
        userHandle: null,
        replaceExisting: false,
        userVerified: false,
      );

      expect(outcome.ok, isTrue);
      // Without this a key-file-protected vault cannot be opened, and the
      // write fails after the user has already confirmed.
      expect(kdbx.lastKeyFilePath, '/keys/example.key');
    });

    test('a vault with no key file forwards null, not an empty path', () async {
      await publish(keyFilePath: () async => null);

      await revealBridge.writePasskey!(
        entryId: 'entry-1',
        relyingPartyId: 'example.com',
        username: 'ada',
        userHandle: null,
        replaceExisting: false,
        userVerified: false,
      );

      expect(kdbx.lastKeyFilePath, isNull);
    });

    test("stores the relying party's own user handle", () async {
      await publish();
      final handle = Uint8List.fromList([7, 7, 7]);

      await revealBridge.writePasskey!(
        entryId: 'entry-1',
        relyingPartyId: 'example.com',
        username: 'ada',
        userHandle: handle,
        replaceExisting: false,
        userVerified: false,
      );

      // Not the credential id: a handle we minted ourselves is one the site
      // cannot resolve back to an account, and it never matches on a
      // replacement either.
      expect(kdbx.lastPasskey!.userHandle, handle);
      expect(
        kdbx.lastPasskey!.userHandle,
        isNot(kdbx.lastPasskey!.credentialId),
      );
    });

    test('a write with no handle falls back to one of our own', () async {
      await publish();

      await revealBridge.writePasskey!(
        entryId: 'entry-1',
        relyingPartyId: 'example.com',
        username: 'ada',
        userHandle: null,
        replaceExisting: false,
        userVerified: false,
      );

      expect(kdbx.lastPasskey!.userHandle, kdbx.lastPasskey!.credentialId);
    });

    test(
      'a successful write announces itself, a failed one does not',
      () async {
        await publish();
        var announcements = 0;
        approvals.writtenListenable.addListener(() => announcements++);

        await revealBridge.writePasskey!(
          entryId: 'entry-1',
          relyingPartyId: 'example.com',
          username: 'ada',
          userHandle: null,
          replaceExisting: false,
          userVerified: false,
        );
        expect(
          announcements,
          1,
          reason: 'the app window has to reload: the vault is ahead of it',
        );

        kdbx.error = StateError('write failed');
        final failed = await revealBridge.writePasskey!(
          entryId: 'entry-1',
          relyingPartyId: 'example.com',
          username: 'ada',
          userHandle: null,
          replaceExisting: false,
          userVerified: false,
        );
        expect(failed.ok, isFalse);
        expect(announcements, 1);
      },
    );
  });
}

class _UndeletableMetadataStore extends DesktopBrowserAutofillCacheStore {
  _UndeletableMetadataStore({required Directory directory})
    : super(directory: directory);

  @override
  File? get metadataFile => _UndeletableFile();
}

class _UndeletableFile implements File {
  @override
  Future<bool> exists() async => true;

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async =>
      throw const FileSystemException('locked');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FailingWriteStore extends DesktopBrowserAutofillCacheStore {
  _FailingWriteStore({required Directory directory})
    : super(directory: directory);

  bool failWrites = false;

  @override
  Future<void> writeMetadataCache(
    DesktopBrowserAutofillMetadataCache cache,
  ) async {
    if (failWrites) {
      throw StateError('metadata write failed');
    }
    await super.writeMetadataCache(cache);
  }
}
