import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:password_manager/features/password_manager/data/services/browser_exact_origin.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_autofill_cache.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_custom_field.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_entry.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_passkey.dart';

/// Same reason as the CSV fixtures: the entry under test has to carry a
/// password, because the property is that the published cache does NOT, but it
/// does not have to read as a credential to the secret scanners.
const _fixturePassword = 'KEYVAULT-FIXTURE-PASSWORD-VALUE';

void main() {
  _pendingAssociationsFileTests();

  group('DesktopBrowserAutofillCacheStore', () {
    test(
      'uses the dedicated Team-ID-prefixed macOS app group for browser cache',
      () {
        if (!Platform.isMacOS) return;

        final directory = DesktopBrowserAutofillCacheStore.defaultDirectory(
          environment: const {
            'HOME':
                '/Users/alice/Library/Containers/'
                'dev.camillobucciarelli.kdbxKeyVault/Data',
          },
        );

        expect(
          directory?.path,
          '/Users/alice/Library/Group Containers/'
          'A8QUU5F9G3.dev.camillobucciarelli.kdbxKeyVault.browser/browser_v2',
        );
      },
    );

    test('legacy macOS directory points at the old shared group store', () {
      if (!Platform.isMacOS) return;

      final directory = DesktopBrowserAutofillCacheStore.legacyMacosDirectory(
        environment: const {
          'HOME':
              '/Users/alice/Library/Containers/'
              'dev.camillobucciarelli.kdbxKeyVault/Data',
        },
      );

      expect(
        directory?.path,
        '/Users/alice/Library/Group Containers/'
        'group.dev.camillobucciarelli.kdbxKeyVault/browser_v2',
      );
    });

    Directory fakeLegacyStore(Directory root) {
      final legacy = Directory('${root.path}/legacy')
        ..createSync(recursive: true);
      File('${legacy.path}/bridge.json')
          .writeAsStringSync('{"token":"stale-bearer"}');
      File('${legacy.path}/metadata.json').writeAsStringSync('{}');
      return legacy;
    }

    test('cleanupLegacyStore deletes the old store, bearer included', () async {
      final root = await Directory.systemTemp.createTemp('kv-desktop-cache-');
      final legacyDirectory = fakeLegacyStore(root);
      // No injected directory: only a store on the default location cleans up.
      final store = DesktopBrowserAutofillCacheStore(
        legacyDirectoryOverride: legacyDirectory,
      );

      await store.cleanupLegacyStore();

      expect(legacyDirectory.existsSync(), isFalse);
    });

    test('cleanupLegacyStore is a no-op when the old store is gone', () async {
      final root = await Directory.systemTemp.createTemp('kv-desktop-cache-');
      final store = DesktopBrowserAutofillCacheStore(
        legacyDirectoryOverride: Directory('${root.path}/legacy-missing'),
      );

      await expectLater(store.cleanupLegacyStore(), completes);
    });

    test('cleanupLegacyStore never touches the legacy store when the directory '
        'is injected', () async {
      // Load-bearing guard pin: without the `_directory != null` early
      // return in cleanupLegacyStore, every test that starts a bridge
      // against a temp store would delete the developer's REAL legacy
      // container during `flutter test`. This test must fail if that guard
      // is removed — on every platform, which is why it pins the guard via
      // the override seam rather than the macOS-only path derivation.
      final root = await Directory.systemTemp.createTemp('kv-desktop-cache-');
      final legacyDirectory = fakeLegacyStore(root);
      final store = DesktopBrowserAutofillCacheStore(
        directory: Directory('${root.path}/new'),
        legacyDirectoryOverride: legacyDirectory,
      );

      await store.cleanupLegacyStore();

      expect(legacyDirectory.existsSync(), isTrue);
      expect(File('${legacyDirectory.path}/bridge.json').existsSync(), isTrue);
    });

    test(
      'cleanupLegacyStore on macOS derives the legacy path from the injected '
      'environment and removes it',
      () async {
        if (!Platform.isMacOS) return;

        final root = await Directory.systemTemp.createTemp('kv-desktop-cache-');
        final legacyDirectory = Directory(
          '${root.path}/Library/Group Containers/'
          'group.dev.camillobucciarelli.kdbxKeyVault/browser_v2',
        )..createSync(recursive: true);
        File('${legacyDirectory.path}/bridge.json')
            .writeAsStringSync('{"token":"stale-bearer"}');
        final store = DesktopBrowserAutofillCacheStore();

        await store.cleanupLegacyStore(environment: {'HOME': root.path});

        expect(legacyDirectory.existsSync(), isFalse);
      },
    );

    test('cleanupLegacyStore on macOS leaves the environment-derived legacy '
        'store alone when the directory is injected', () async {
      if (!Platform.isMacOS) return;

      final root = await Directory.systemTemp.createTemp('kv-desktop-cache-');
      final legacyDirectory = Directory(
        '${root.path}/Library/Group Containers/'
        'group.dev.camillobucciarelli.kdbxKeyVault/browser_v2',
      )..createSync(recursive: true);
      File('${legacyDirectory.path}/bridge.json')
          .writeAsStringSync('{"token":"stale-bearer"}');
      final store = DesktopBrowserAutofillCacheStore(
        directory: Directory('${root.path}/new'),
      );

      await store.cleanupLegacyStore(environment: {'HOME': root.path});

      expect(legacyDirectory.existsSync(), isTrue);
    });

    test('writes store directory 0700 and files 0600 on POSIX', () async {
      if (Platform.isWindows) return;

      final root = await Directory.systemTemp.createTemp('kv-desktop-cache-');
      final directory = Directory('${root.path}/store');
      final store = DesktopBrowserAutofillCacheStore(directory: directory);
      await store.writeBridgeDescriptor(
        DesktopBrowserAutofillBridgeDescriptor(
          version: desktopBrowserAutofillBridgeDescriptorVersion,
          port: 12345,
          token: 'a' * 64,
          databaseId: 'sha256:test',
          cacheGeneration: 'cache-gen',
          bridgeGeneration: 'bridge-gen',
          createdAtEpochMs: 1,
        ),
      );

      String modeOf(String path) {
        final stat = FileStat.statSync(path);
        return (stat.mode & 0xFFF).toRadixString(8);
      }

      expect(modeOf(directory.path), '700');
      expect(modeOf(store.bridgeDescriptorFile!.path), '600');
    });

    test('publishes metadata without passwords or URL paths', () async {
      final directory = await Directory.systemTemp.createTemp(
        'kv-desktop-cache-',
      );
      final store = DesktopBrowserAutofillCacheStore(directory: directory);
      const mapper = DesktopBrowserAutofillMetadataMapper();

      final cache = mapper.mapVault(
        databasePath: '/vaults/example.kdbx',
        generatedAtEpochMs: 1,
        entries: [
          _entry(
            id: 'entry-1',
            title: 'Example',
            username: 'alice',
            password: 'super-secret',
            url: 'https://www.Example.com/login?token=secret#frag',
            customFields: const [
              VaultCustomField(
                key: 'KPH: URL',
                value: 'https://accounts.example.org/path?q=ignored',
              ),
            ],
          ),
        ],
      );

      await store.writeMetadataCache(cache);
      final encoded = await store.metadataFile!.readAsString();
      final reloaded = await store.readMetadataCache();

      expect(reloaded, isNotNull);
      expect(reloaded!.entries.single.displayService, 'example.com');
      expect(encoded, contains('https://example.com'));
      expect(encoded, contains('https://accounts.example.org'));
      expect(encoded, isNot(contains('super-secret')));
      expect(encoded, isNot(contains('/login')));
      expect(encoded, isNot(contains('token=secret')));
      expect(encoded, isNot(contains('frag')));
      expect(encoded, isNot(contains('/path')));
      expect(encoded, isNot(contains('q=ignored')));
    });

    test(
      'clearCredentials removes metadata and descriptor, and keeps the pending '
      'associations: a lock must not lose them',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'kv-desktop-cache-',
        );
        final store = DesktopBrowserAutofillCacheStore(directory: directory);
        await store.writeMetadataCache(
          const DesktopBrowserAutofillMetadataCache(
            version: desktopBrowserAutofillCacheVersion,
            databaseId: 'db-1',
            cacheGeneration: 'cache-gen-1',
            generatedAtEpochMs: 1,
            entries: [
              DesktopBrowserAutofillCredentialMetadata(
                id: 'entry-1',
                title: 'Example',
                username: 'alice',
                displayService: 'example.com',
                serviceIdentifiers: [
                  DesktopBrowserAutofillServiceIdentifier(
                    type: 'domain',
                    value: 'example.com',
                  ),
                ],
                updatedAtEpochMs: 1,
              ),
            ],
          ),
        );
        await store.savePendingAssociation(
          entryId: 'entry-1',
          target: const DesktopBrowserAutofillAssociationTarget(
            type: 'domain',
            value: 'example.org',
            displayService: 'example.org',
          ),
        );
        await store.writeBridgeDescriptor(
          const DesktopBrowserAutofillBridgeDescriptor(
            version: desktopBrowserAutofillBridgeDescriptorVersion,
            port: 49152,
            token: 'test-token-test-token-test-token-test-token',
            databaseId: 'db-1',
            cacheGeneration: 'cache-gen-1',
            bridgeGeneration: 'bridge-gen-1',
            createdAtEpochMs: 1,
          ),
        );

        expect(await store.metadataFile!.exists(), isTrue);
        expect(await store.pendingAssociationsFile!.exists(), isTrue);
        expect(await store.bridgeDescriptorFile!.exists(), isTrue);

        await store.clearCredentials();

        expect(await store.metadataFile!.exists(), isFalse);
        expect(await store.pendingAssociationsFile!.exists(), isTrue);
        expect(
          (await store.readPendingAssociations()).single.databaseId,
          'db-1',
        );
        expect(await store.bridgeDescriptorFile!.exists(), isFalse);
      },
    );

    test('bridge descriptor contains token metadata only', () async {
      final directory = await Directory.systemTemp.createTemp(
        'kv-desktop-cache-',
      );
      final store = DesktopBrowserAutofillCacheStore(directory: directory);

      await store.writeBridgeDescriptor(
        const DesktopBrowserAutofillBridgeDescriptor(
          version: desktopBrowserAutofillBridgeDescriptorVersion,
          port: 49152,
          token: 'test-token-test-token-test-token-test-token',
          databaseId: 'db-1',
          cacheGeneration: 'cache-gen-1',
          bridgeGeneration: 'bridge-gen-1',
          createdAtEpochMs: 1,
        ),
      );

      final encoded = await store.bridgeDescriptorFile!.readAsString();
      final descriptor = await store.readBridgeDescriptor();

      expect(descriptor, isNotNull);
      expect(descriptor!.databaseId, 'db-1');
      expect(encoded, contains('test-token'));
      expect(encoded, isNot(contains('super-secret')));
      expect(encoded, isNot(contains('password')));
      expect(encoded, isNot(contains('username')));
    });

    test(
      'savePendingAssociation strips URL path from direct targets',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'kv-desktop-cache-',
        );
        final store = DesktopBrowserAutofillCacheStore(directory: directory);
        await store.writeMetadataCache(
          const DesktopBrowserAutofillMetadataCache(
            version: desktopBrowserAutofillCacheVersion,
            databaseId: 'db-1',
            cacheGeneration: 'cache-gen-1',
            generatedAtEpochMs: 1,
            entries: [
              DesktopBrowserAutofillCredentialMetadata(
                id: 'entry-1',
                title: 'Example',
                username: 'alice',
                displayService: 'example.com',
                serviceIdentifiers: [
                  DesktopBrowserAutofillServiceIdentifier(
                    type: 'domain',
                    value: 'example.com',
                  ),
                ],
                updatedAtEpochMs: 1,
              ),
            ],
          ),
        );

        final pending = await store.savePendingAssociation(
          entryId: 'entry-1',
          target: const DesktopBrowserAutofillAssociationTarget(
            type: 'domain',
            value: 'https://Example.org/login?token=secret#frag',
            displayService: 'https://Example.org/login?token=secret#frag',
          ),
        );

        expect(pending, isNotNull);
        expect(pending!.serviceIdentifierValue, 'example.org');
        expect(pending.displayService, 'example.org');
        final encoded = await store.pendingAssociationsFile!.readAsString();
        expect(encoded, isNot(contains('/login')));
        expect(encoded, isNot(contains('token=secret')));
        expect(encoded, isNot(contains('frag')));
      },
    );
  });

  group('service identifiers only pin a declared scheme', () {
    const mapper = DesktopBrowserAutofillMetadataMapper();

    List<DesktopBrowserAutofillServiceIdentifier> identifiersFor(
      String url, {
      List<VaultCustomField> customFields = const [],
    }) {
      return mapper
          .mapEntry(
            _entry(
              id: 'entry-1',
              title: 'Example',
              username: 'alice',
              password: 'secret',
              url: url,
              customFields: customFields,
            ),
            updatedAtEpochMs: 1,
          )!
          .serviceIdentifiers;
    }

    test('a bare host emits no url identifier', () {
      expect(identifiersFor('bank.example'), const [
        DesktopBrowserAutofillServiceIdentifier(
          type: 'domain',
          value: 'bank.example',
        ),
      ]);
    });

    test('a protocol-relative url declares no scheme either', () {
      expect(
        identifiersFor('//bank.example/login')
            .where((identifier) => identifier.type == 'url'),
        isEmpty,
      );
    });

    test('a declared scheme is still pinned', () {
      expect(identifiersFor('https://bank.example/login'), const [
        DesktopBrowserAutofillServiceIdentifier(
          type: 'url',
          value: 'https://bank.example',
        ),
        DesktopBrowserAutofillServiceIdentifier(
          type: 'domain',
          value: 'bank.example',
        ),
        // 009 / A011. The `url` value above has already been through
        // `_cleanHost`, so it cannot authorize an exact-origin fill; the
        // overlay policy reads this third identifier instead.
        DesktopBrowserAutofillServiceIdentifier(
          type: exactOriginServiceIdentifierType,
          value: 'https://bank.example',
        ),
      ]);
    });

    test('the exact-origin identifier keeps every hostname label', () {
      // The `url` and `domain` values below have been through `_cleanHost` and
      // no longer say `www.`; the exact-origin one must.
      final identifiers = identifiersFor('https://www.bank.example/login');
      expect(
        identifiers.singleWhere(
          (i) => i.type == exactOriginServiceIdentifierType,
        ),
        const DesktopBrowserAutofillServiceIdentifier(
          type: exactOriginServiceIdentifierType,
          value: 'https://www.bank.example',
        ),
      );
      expect(
        identifiers.where((i) => i.type != exactOriginServiceIdentifierType),
        everyElement(
          isA<DesktopBrowserAutofillServiceIdentifier>().having(
            (i) => i.value,
            'value',
            isNot(contains('www.')),
          ),
        ),
      );
    });

    test('a non-http scheme silently declasses the entry to domain-only', () {
      expect(identifiersFor('ftp://files.example/pub'), const [
        DesktopBrowserAutofillServiceIdentifier(
          type: 'domain',
          value: 'files.example',
        ),
      ]);
    });

    test('the same rule applies to url custom fields', () {
      final identifiers = identifiersFor(
        '',
        customFields: const [
          VaultCustomField(key: 'loginUrl', value: 'nas.local'),
        ],
      );

      expect(identifiers.where((i) => i.type == 'url'), isEmpty);
      expect(identifiers.single.value, 'nas.local');
    });
  });

  group('spec 023 T210 — the cache carries no passkey field', () {
    const mapper = DesktopBrowserAutofillMetadataMapper();

    VaultPasskey passkey() => VaultPasskey(
      relyingPartyId: 'webauthn.io',
      credentialId: Uint8List.fromList(utf8.encode('cred-1')),
      userHandle: Uint8List.fromList(utf8.encode('handle-1')),
      privateKeyPem: 'FIXTURE-KEY-MUST-NOT-BE-PUBLISHED',
      algorithm: VaultPasskeyAlgorithm.es256,
      username: 'alice',
    );

    // E1 of quickstart.md: a passkey and no password.
    VaultEntry e1() => VaultEntry(
      id: 'e1',
      groupId: 'root',
      title: 'webauthn.io',
      username: 'alice',
      password: '',
      url: 'https://webauthn.io',
      notes: 'not published',
      passkeys: [passkey()],
    );

    // E3: a passkey and a password, plus a protected custom field.
    VaultEntry e3() => VaultEntry(
      id: 'e3',
      groupId: 'root',
      title: 'webauthn.io both',
      username: 'alice',
      password: _fixturePassword,
      url: 'https://webauthn.io',
      notes: 'not published',
      customFields: const [
        VaultCustomField(
          key: 'Recovery',
          value: 'PROTECTED-MUST-NOT-BE-PUBLISHED',
          isProtected: true,
        ),
      ],
      passkeys: [passkey()],
    );

    test('a passkey-only entry is skipped from the password cache', () {
      final cache = mapper.mapVault(
        databasePath: '/tmp/vault.kdbx',
        entries: [e1(), e3()],
        generatedAtEpochMs: 1,
      );

      // E1 has nothing to fill: listing it would offer an empty password.
      expect(cache.entries.map((entry) => entry.id), ['e3']);
    });

    test('the published JSON holds no KPEX_ key and no protected value', () {
      final cache = mapper.mapVault(
        databasePath: '/tmp/vault.kdbx',
        entries: [e1(), e3()],
        generatedAtEpochMs: 1,
      );

      final json = jsonEncode(cache.toJson());

      expect(json, isNot(contains('KPEX_')));
      expect(json, isNot(contains('FIXTURE-KEY')));
      expect(json, isNot(contains('PROTECTED-MUST-NOT-BE-PUBLISHED')));
      // Nor the entry's password or notes, which were never published either.
      expect(json, isNot(contains(_fixturePassword)));
      expect(json, isNot(contains('not published')));
    });

    test('the reveal bridge may still map a passkey-only entry', () {
      // requirePassword: false is the reveal bridge's call — a passkey-only
      // entry does have something to sign with. Nothing it builds is cached.
      final metadata = mapper.mapEntry(
        e1(),
        updatedAtEpochMs: 1,
        requirePassword: false,
      );

      expect(metadata, isNotNull);
      expect(jsonEncode(metadata!.toJson()), isNot(contains('KPEX_')));
    });
  });
}

VaultEntry _entry({
  required String id,
  required String title,
  required String username,
  required String password,
  required String url,
  List<VaultCustomField> customFields = const [],
}) {
  return VaultEntry(
    id: id,
    groupId: 'root',
    title: title,
    username: username,
    password: password,
    url: url,
    notes: 'not published',
    customFields: customFields,
  );
}

/// The app and the native host, two processes, both rewrite this file, and no
/// lock of the vault removes it any more.
void _pendingAssociationsFileTests() {
  group('pending associations file', () {
    late Directory directory;
    late DesktopBrowserAutofillCacheStore store;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('kv-pending-');
      store = DesktopBrowserAutofillCacheStore(directory: directory);
      await store.writeMetadataCache(
        const DesktopBrowserAutofillMetadataCache(
          version: desktopBrowserAutofillCacheVersion,
          databaseId: 'db-1',
          cacheGeneration: 'cache-gen-1',
          generatedAtEpochMs: 1,
          entries: [
            DesktopBrowserAutofillCredentialMetadata(
              id: 'entry-1',
              title: 'Example',
              username: 'alice',
              displayService: 'example.com',
              serviceIdentifiers: [],
              updatedAtEpochMs: 1,
            ),
          ],
        ),
      );
    });

    tearDown(() => directory.delete(recursive: true));

    Future<DesktopBrowserAutofillPendingAssociation?> save(String site) =>
        store.savePendingAssociation(
          entryId: 'entry-1',
          target: DesktopBrowserAutofillAssociationTarget(
            type: 'domain',
            value: site,
            displayService: site,
          ),
        );

    Future<Process> spawn(List<String> args) => Process.start(
      '${Platform.environment['FLUTTER_ROOT']}/bin/cache/dart-sdk/bin/dart',
      [
        'test/features/password_manager/data/services/'
            'pending_associations_process.dart',
        ...args,
      ],
    );

    test('concurrent processes lose no record, and a reader never finds the '
        'file gone', () async {
      await save('first.example.com');
      final writers = [
        for (final name in ['a', 'b', 'c'])
          await spawn(['save', directory.path, name, '20']),
      ];
      // Windows cannot delete the directory while one still runs.
      addTearDown(() async {
        for (final writer in writers) {
          writer.kill();
          await writer.exitCode;
        }
      });
      var done = false;
      final codes = Future.wait([for (final writer in writers) writer.exitCode])
          .whenComplete(() => done = true);
      // In this process too, as the app does while the host writes.
      for (var i = 0; i < 20; i++) {
        while (await save('app$i.example.com') == null) {}
      }
      while (!done) {
        expect(await store.readPendingAssociations(), isNotEmpty);
      }

      expect(await codes, [0, 0, 0]);
      expect(await store.readPendingAssociations(), hasLength(81));
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('a taken lock fails the save in bounded time, and a killed holder '
        'releases it', () async {
      await save('first.example.com');
      final holder = await spawn(['hold', directory.path]);
      addTearDown(() async {
        holder.kill();
        await holder.exitCode;
      });
      await holder.stdout
          .transform(utf8.decoder)
          .firstWhere((line) => line.contains('locked'));

      expect(await save('second.example.com'), isNull);
      expect(await store.readPendingAssociations(), hasLength(1));

      holder.kill(ProcessSignal.sigkill);
      await holder.exitCode;
      expect(await save('second.example.com'), isNotNull);
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('the lock file is owner-only', () async {
      await save('x.example.com');

      final lock = File('${store.pendingAssociationsFile!.path}.lock');
      expect(lock.statSync().modeString(), 'rw-------');
    }, testOn: '!windows');

    test('overlapping metadata writes all succeed', () async {
      final cache = (await store.readMetadataCache())!;

      for (var i = 0; i < 10; i++) {
        await Future.wait([
          store.writeMetadataCache(cache),
          store.writeMetadataCache(cache),
        ]);
      }
    });

    group('a delete refused while the file is in use', () {
      // Windows refuses these for real; elsewhere the refusal is simulated.
      setUp(() => DesktopBrowserAutofillCacheStore.retryWhileInUse = true);
      tearDown(
        () => DesktopBrowserAutofillCacheStore.retryWhileInUse =
            Platform.isWindows,
      );

      Future<void> refusing(
        int times,
        Future<void> Function(_BusyFile busy) body,
      ) {
        final busy = _BusyFile(store.metadataFile!, times);
        return IOOverrides.runZoned(
          () => body(busy),
          createFile: (path) =>
              path == busy.path ? busy : Zone.root.run(() => File(path)),
        );
      }

      test('is tried again', () async {
        await refusing(2, (busy) async {
          await store.clearCredentials();
          expect(busy.deletes, 3);
        });
        expect(store.metadataFile!.existsSync(), isFalse);
      });

      test('never removes what was written after it', () async {
        final cache = (await store.readMetadataCache())!;
        await refusing(8, (busy) async {
          final cleared = store.clearCredentials();
          await busy.refused.future;
          await Future.wait([cleared, store.writeMetadataCache(cache)]);
        });
        expect(await store.readMetadataCache(), isNotNull);
      });
    });

    test('a corrupt file is replaced by the next save', () async {
      for (final bytes in [
        utf8.encode('{'),
        utf8.encode('{"not":"a list"}'),
        [0xff, 0xfe],
      ]) {
        await store.pendingAssociationsFile!.writeAsBytes(bytes);
        expect(await store.readPendingAssociations(), isEmpty);
        expect(await save('example.org'), isNotNull);
        expect(await store.readPendingAssociations(), hasLength(1));
      }
    });

    test('a file that cannot be read is not overwritten', () async {
      await save('first.example.com');
      final path = store.pendingAssociationsFile!.path;
      final before = await File(path).readAsString();
      await Process.run('chmod', ['000', path]);

      expect(await save('second.example.com'), isNull);

      await Process.run('chmod', ['600', path]);
      expect(await File(path).readAsString(), before);
    }, skip: Platform.isWindows ? 'POSIX permissions' : false);
  });
}

/// [file], refusing its first [refusals] deletes as Windows does while another
/// process has it open.
class _BusyFile implements File {
  _BusyFile(this.file, this.refusals);

  final File file;
  final int refusals;
  final refused = Completer<void>();
  int deletes = 0;

  @override
  String get path => file.path;

  @override
  Directory get parent => file.parent;

  @override
  Future<bool> exists() => file.exists();

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    if (++deletes <= refusals) {
      if (!refused.isCompleted) refused.complete();
      throw FileSystemException('in use', path);
    }
    return file.delete();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
