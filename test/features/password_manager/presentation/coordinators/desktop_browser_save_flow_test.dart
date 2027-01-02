import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kdbx/kdbx.dart';
import 'package:password_manager/features/password_manager/data/services/database_path_mutex.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_autofill_cache.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_autofill_reveal_bridge_service.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_save_service.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_passkey_approval_service.dart';
import 'package:password_manager/features/password_manager/data/services/vault_kdbx_service.dart';
import 'package:password_manager/features/password_manager/domain/errors/newer_password_lost.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_entry.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/desktop_browser_autofill_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/passkey_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/session_secret_holder.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../../../tool/native_host_protocol.dart';
import 'fake_database_ports.dart';

const _master = 'master';
const _origin = 'https://example.com';

/// "Save this account?" from the native message to the vault file: the real
/// host protocol, bridge, coordinator and vault service.
void main() {
  late Directory directory;
  late String databasePath;
  late DesktopBrowserAutofillCacheStore store;
  late DatabasePathMutex mutex;
  late VaultKdbxService vault;
  late DesktopBrowserSaveService saves;
  late DesktopPasskeyApprovalService approvals;
  late DesktopBrowserAutofillCoordinator coordinator;
  late DesktopBrowserAutofillRevealBridgeService bridge;
  late SessionSecretHolder session;
  // What the shell and its cover would say.
  late bool overdue;
  late int locks;

  Future<List<VaultEntry>> entries() =>
      vault.loadAllEntries(databasePath: databasePath, password: _master);

  Future<void> publish() async => coordinator.publishVault(
    databasePath: databasePath,
    entries: await entries(),
  );

  Future<String> addEntry({String password = ' old '}) async =>
      vault.createEntry(
        databasePath: databasePath,
        password: _master,
        groupId: (await vault.loadVault(
          databasePath: databasePath,
          password: _master,
        )).rootGroupId,
        title: 'Example',
        username: 'alice',
        entryPassword: password,
        url: _origin,
        notes: 'keep me',
      );

  Future<Map<String, Object?>> send(
    String type,
    Map<String, Object?> payload,
  ) => handleNativeHostRequest({
    'version': nativeProtocolVersion,
    'id': 'r',
    'type': type,
    'payload': payload,
  }, store: store);

  Map<String, Object?> dataOf(Map<String, Object?> response) {
    expect(response['ok'], isTrue, reason: '$response');
    return response['data']! as Map<String, Object?>;
  }

  String? codeOf(Map<String, Object?> response) =>
      (response['error'] as Map<String, Object?>?)?['code'] as String?;

  Future<Map<String, Object?>> capture({
    String username = 'alice',
    String password = ' new ',
    String origin = _origin,
  }) => send('saveCapture', {
    'origin': origin,
    'username': username,
    'submittedPassword': password,
    'isNewPassword': false,
  });

  Future<Map<String, Object?>> offerOn(Object? id, [String page = _origin]) =>
      send('saveOffer', {
        'origin': _origin,
        'proposalId': id,
        'pageOrigin': page,
      });

  Future<Map<String, Object?>> answer(Object? id, String value) => send(
    'saveAnswer',
    {'origin': _origin, 'proposalId': id, 'answer': value},
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    directory = await Directory.systemTemp.createTemp('kv-save-flow-');
    addTearDown(() => directory.delete(recursive: true));
    databasePath = '${directory.path}/vault/v.kdbx';
    await Directory('${directory.path}/vault').create();
    await File(databasePath).writeAsBytes(
      await KdbxFormat()
          .create(Credentials(ProtectedValue.fromString(_master)), 'V')
          .save(),
    );
    store = DesktopBrowserAutofillCacheStore(
      directory: Directory('${directory.path}/store'),
    );
    const mapper = DesktopBrowserAutofillMetadataMapper();
    mutex = DatabasePathMutex();
    vault = VaultKdbxService(mutex: mutex);
    session = SessionSecretHolder()..set(_master);
    overdue = false;
    locks = 0;
    approvals = DesktopPasskeyApprovalService()..lockCheck = () => overdue;
    saves = DesktopBrowserSaveService(
      mapper: mapper,
      sharedPreferences: await SharedPreferences.getInstance(),
      locked: approvals.lockedListenable,
      lockCheck: () => approvals.lockedNow,
      endedSessions: () => session.endedSessions,
    );
    bridge =
        DesktopBrowserAutofillRevealBridgeService(
            store: store,
            mapper: mapper,
            saveService: saves,
          )
          ..isLocked = (() => approvals.lockedNow)
          ..lockCount = (() => locks);
    coordinator = DesktopBrowserAutofillCoordinator(
      store: store,
      mapper: mapper,
      revealBridge: bridge,
      passkeyApprovals: approvals,
      saveService: saves,
      vaultKdbxService: vault,
      sessionSecretHolder: session,
      passkeyCoordinator: PasskeyCoordinator(
        vaultKdbxService: vault,
        sessionSecretHolder: session,
        databaseFileRepository: FakeDatabaseFileRepository(),
      ),
    );
    addTearDown(approvals.dispose);
    addTearDown(bridge.stop);
    addTearDown(saves.unbind);
  });

  test('a new account lands in the vault as it was typed', () async {
    await publish();
    var reloads = 0;
    approvals.writtenListenable.addListener(() => reloads++);

    final captured = dataOf(await capture(username: 'bo\u0001b'));
    expect(captured.keys, ['proposalId']);
    final id = captured['proposalId'];
    final offer = await offerOn(id);
    expect(dataOf(offer)['kind'], 'save');
    expect(jsonEncode(offer), isNot(contains('new')));
    expect(dataOf(await answer(id, 'save')), {'result': 'saved'});

    final saved = (await entries()).single;
    expect(
      (saved.title, saved.username, saved.password, saved.url),
      ('example.com', 'bob', ' new ', _origin),
    );
    expect(reloads, 1);
  });

  test('an update changes the password, keeps the old one in the history and '
      'touches nothing else', () async {
    final entryId = await addEntry();
    await publish();
    final before = (await entries()).single;

    final id = dataOf(await capture())['proposalId'];
    expect(dataOf(await offerOn(id)), {'kind': 'update', 'username': 'alice'});
    expect(dataOf(await answer(id, 'update')), {'result': 'updated'});

    final after = (await entries()).single;
    expect(after.password, ' new ');
    expect(
      (after.id, after.title, after.username, after.url, after.notes),
      (before.id, before.title, before.username, before.url, before.notes),
    );
    final history = await vault.loadEntryHistory(
      databasePath: databasePath,
      password: _master,
      entryId: entryId,
    );
    expect(history.revisions.single.password, ' old ');
  });

  group('with the record open in the editor', () {
    late String entryId;
    late Object? id;
    setUp(() async {
      entryId = await addEntry();
      await publish();
      id = dataOf(await capture())['proposalId'];
    });
    Future<bool> saveEditor(String typed) => vault.updateEntry(
      databasePath: databasePath,
      password: _master,
      entryId: entryId,
      title: 'Renamed',
      username: 'alice',
      entryPassword: typed,
      openedPassword: ' old ',
      url: _origin,
      notes: '',
    );
    Future<List<String>> history() async => [
      for (final revision in (await vault.loadEntryHistory(
        databasePath: databasePath,
        password: _master,
        entryId: entryId,
      )).revisions)
        revision.password,
    ];

    test('an editor that left the password alone keeps the update', () async {
      expect(dataOf(await answer(id, 'update')), {'result': 'updated'});
      expect(await saveEditor(' old '), isFalse);
      final after = (await entries()).single;
      expect((after.title, after.password), ('Renamed', ' new '));
    });

    test('a password typed in the editor wins, out loud, and the update stays '
        'in the history', () async {
      expect(dataOf(await answer(id, 'update')), {'result': 'updated'});
      expect(await saveEditor('typed'), isTrue);
      expect((await entries()).single.password, 'typed');
      expect(await history(), containsAll([' new ', ' old ']));
    });

    Future<void> setLimits({int? items, int? bytes}) async {
      final file = await KdbxFormat().read(
        await File(databasePath).readAsBytes(),
        Credentials(ProtectedValue.fromString(_master)),
      );
      if (items != null) file.body.meta.historyMaxItems.set(items);
      if (bytes != null) file.body.meta.historyMaxSize.set(bytes);
      await File(databasePath).writeAsBytes(await file.save());
    }

    for (final (name, items, bytes) in [
      ('no revisions', 0, null),
      ('no bytes', null, 0),
      ('too few bytes for one revision', 20, 10),
    ]) {
      test('a history of $name: the editor does not lose the update', () async {
        await setLimits(items: items, bytes: bytes);
        expect(dataOf(await answer(id, 'update')), {'result': 'updated'});
        expect(await history(), isEmpty);
        final before = await File(databasePath).readAsBytes();

        await expectLater(
          saveEditor('typed'),
          throwsA(
            isA<NewerPasswordLost>()
                .having((e) => e.newerPassword, 'newerPassword', ' new ')
                .having((e) => '$e', 'text', isNot(contains(' new '))),
          ),
        );
        expect(await File(databasePath).readAsBytes(), before);
        expect((await entries()).single.password, ' new ');

        // Nothing would be lost here, so nothing is asked.
        expect(await saveEditor(' old '), isFalse);
        expect((await entries()).single.title, 'Renamed');
      });
    }

    for (final (name, items, bytes, keeps) in [
      ('the defaults', null, null, true),
      ('no limits', -1, -1, true),
      ('one revision', 1, null, true),
      ('no revisions', 0, null, false),
      ('no bytes', null, 0, false),
      ('too few bytes for one revision', 20, 10, false),
    ]) {
      test('with $name, whether a replaced password is kept is known before, '
          'and asking writes nothing', () async {
        await setLimits(items: items, bytes: bytes);
        final before = await File(databasePath).readAsBytes();
        expect(
          await vault.keepsReplacedPassword(
            databasePath: databasePath,
            password: _master,
            entryId: entryId,
            newPassword: 'typed',
          ),
          keeps,
        );
        expect(await File(databasePath).readAsBytes(), before);
        expect((await entries()).single.password, ' old ');

        // The same answer as the write itself.
        await saveEditor('typed');
        expect((await history()).contains(' old '), keeps);
      });
    }

    for (final items in [1, -1]) {
      test('a history limit of $items still holds the update', () async {
        await setLimits(items: items);
        expect(dataOf(await answer(id, 'update')), {'result': 'updated'});
        expect(await saveEditor('typed'), isTrue);
        expect(await history(), contains(' new '));
      });
    }

    test(
      'an update does not replace what the editor saved meanwhile',
      () async {
        expect(await saveEditor('typed'), isFalse);
        expect(dataOf(await answer(id, 'update')), {'result': 'changed'});
        expect((await entries()).single.password, 'typed');
      },
    );

    test('the question goes away once the editor saved a password', () async {
      await saveEditor('typed');
      await publish();
      expect(dataOf(await offerOn(id)), isEmpty);
      expect(saves.pendingCount, 0);
    });
  });

  test('a placeholder never reaches the file', () async {
    await publish();
    var id = dataOf(await capture(password: '{PASSWORD}'))['proposalId'];
    final bytes = await File(databasePath).readAsBytes();
    expect(dataOf(await answer(id, 'save')), {'result': 'refused'});
    expect(await File(databasePath).readAsBytes(), bytes);

    id = dataOf(await capture(username: '{S:x}'))['proposalId'];
    expect(dataOf(await answer(id, 'save')), {'result': 'saved'});
    expect((await entries()).single.username, '(S:x)');
  });

  test('only a page of the same site may show the question', () async {
    await publish();
    final id = dataOf(await capture())['proposalId'];
    expect(dataOf(await offerOn(id, 'https://app.example.com')), isNotEmpty);
    for (final page in [
      'https://evil.test',
      'https://example.com.evil.test',
      'http://example.com',
      'null',
    ]) {
      expect(codeOf(await offerOn(id, page)), 'forbidden', reason: page);
    }
    expect(dataOf(await offerOn(id)), isNotEmpty);
  });

  test('an unchanged password says nothing', () async {
    await addEntry();
    await publish();
    expect(dataOf(await capture(password: ' old ')), isEmpty);
  });

  test('a vault changed behind the banner is not overwritten', () async {
    final entryId = await addEntry();
    await publish();
    final id = dataOf(await capture())['proposalId'];
    await vault.deleteEntry(
      databasePath: databasePath,
      password: _master,
      entryId: entryId,
    );
    final bytes = await File(databasePath).readAsBytes();
    expect(dataOf(await answer(id, 'update')), {'result': 'changed'});
    expect(await File(databasePath).readAsBytes(), bytes);
  });

  test('a vault that cannot be written is reported', () async {
    await publish();
    final id = dataOf(await capture())['proposalId'];
    final folder = '${directory.path}/vault';
    await Process.run('chmod', ['-R', 'a-w', folder]);
    addTearDown(() => Process.run('chmod', ['-R', 'u+w', folder]));
    expect(dataOf(await answer(id, 'save')), {'result': 'failed'});
    await Process.run('chmod', ['-R', 'u+w', folder]);
    expect(await entries(), isEmpty);
  }, testOn: '!windows');

  test('a locked vault takes nothing in and forgets what it had', () async {
    await publish();
    final id = dataOf(await capture())['proposalId'];
    await coordinator.clearCredentials(databasePath: databasePath);
    expect(saves.pendingCount, 0);
    expect(codeOf(await capture()), 'app_bridge_unavailable');

    await publish();
    expect(dataOf(await answer(id, 'save')), {'result': 'gone'});
    expect(await entries(), isEmpty);
  });

  test(
    'the inactivity lock, with the bridge still up, does the same',
    () async {
      await publish();
      final id = dataOf(await capture())['proposalId'];
      approvals.locked = true;
      expect(codeOf(await capture()), 'app_bridge_unavailable');
      expect(codeOf(await offerOn(id)), 'app_bridge_unavailable');
      expect(codeOf(await answer(id, 'save')), 'app_bridge_unavailable');
      // A reload meanwhile must not switch the feature off for good.
      await publish();
      approvals.locked = false;
      expect(dataOf(await offerOn(id)), isEmpty);
      expect(dataOf(await answer(id, 'save')), {'result': 'gone'});
      expect(await entries(), isEmpty);
      expect(dataOf(await capture()), isNotEmpty);
    },
  );

  void lockAndUnlock() {
    locks++;
    approvals
      ..locked = true
      ..locked = false;
  }

  void endSession() => session
    ..clear()
    ..set(_master);

  /// Runs [start] while the file is busy, then [act], then lets it go on.
  /// The file must be as it was.
  Future<T> whileBusy<T>(
    Future<T> Function() start,
    void Function() act,
  ) async {
    final bytes = await File(databasePath).readAsBytes();
    final busy = Completer<void>();
    final other = mutex.withDatabaseLock([databasePath], () => busy.future);
    final pending = start();
    await Future<void>.delayed(const Duration(seconds: 1));
    act();
    busy.complete();
    await other;
    final result = await pending;
    expect(await File(databasePath).readAsBytes(), bytes);
    approvals
      ..locked = false
      ..lockCheck = () => overdue;
    overdue = false;
    return result;
  }

  Future<BrowserSaveResult> accept(Object? id, {required bool known}) =>
      saves.accept(
        id! as String,
        origin: _origin,
        kind: known ? BrowserSaveKind.update : BrowserSaveKind.save,
      );

  for (final (name, act) in <(String, void Function())>[
    ('a lock', () => approvals.locked = true),
    ('a lock that is due but not up yet', () => overdue = true),
    ('a lock lifted again', lockAndUnlock),
    ('a session that ended, with the next one open', endSession),
  ]) {
    test('$name while the file is busy stops a save and a passkey', () async {
      for (final known in [false, true]) {
        final entryId = known ? await addEntry() : null;
        await publish();
        final id = dataOf(await capture())['proposalId'];
        expect(
          await whileBusy(() => accept(id, known: known), act),
          BrowserSaveResult.gone,
        );
        final passkey = await whileBusy(
          () => bridge.writePasskey!(
            entryId: entryId,
            relyingPartyId: 'example.com',
            username: 'alice',
            userHandle: null,
            replaceExisting: false,
            userVerified: false,
          ),
          act,
        );
        expect(passkey.reason, 'vault_locked');
        expect(passkey.credentialId, isNull);
      }
    });
  }

  test('a lock while the new file is being encrypted stops the save', () async {
    for (final known in [false, true]) {
      if (known) await addEntry();
      await publish();
      final id = dataOf(await capture())['proposalId'];
      final result = await whileBusy(
        () => accept(id, known: known),
        // The next question comes right before the encryption starts.
        () => approvals.lockCheck = () {
          approvals.lockCheck = null;
          scheduleMicrotask(lockAndUnlock);
          return false;
        },
      );
      expect(result, BrowserSaveResult.gone);
    }
  });

  test('a login waiting for an answer goes with its session or a due lock, '
      'and none is taken in', () async {
    await publish();
    final ended = dataOf(await capture())['proposalId'];
    endSession();
    expect(dataOf(await offerOn(ended)), isEmpty);
    expect(await accept(ended, known: false), BrowserSaveResult.gone);

    final id = dataOf(await capture())['proposalId'];
    overdue = true;
    expect(saves.offer(id! as String, origin: _origin), isNull);
    expect(await accept(id, known: false), BrowserSaveResult.gone);
    expect(
      saves.capture(
        origin: _origin,
        username: 'bob',
        password: 'x',
        isNewPassword: false,
      ),
      isNull,
    );
    expect(await entries(), isEmpty);
  });

  test('an account a sync brings in meanwhile is neither doubled nor left '
      'ambiguous', () async {
    for (final known in [false, true]) {
      if (known) {
        await File(databasePath).writeAsBytes(
          await KdbxFormat()
              .create(Credentials(ProtectedValue.fromString(_master)), 'V')
              .save(),
        );
        await addEntry();
      }
      await publish();
      final id = dataOf(await capture())['proposalId'];
      final busy = Completer<void>();
      final other = mutex.withDatabaseLock([databasePath], () => busy.future);
      final accepted = saves.accept(
        id! as String,
        origin: _origin,
        kind: known ? BrowserSaveKind.update : BrowserSaveKind.save,
      );
      await Future<void>.delayed(const Duration(seconds: 1));
      // What a sync does: other bytes under the same path.
      final copy = '${directory.path}/vault/remote.kdbx';
      await File(databasePath).copy(copy);
      final remote = VaultKdbxService();
      await remote.createEntry(
        databasePath: copy,
        password: _master,
        groupId: (await remote.loadVault(
          databasePath: copy,
          password: _master,
        )).rootGroupId,
        title: 'Example',
        username: 'alice',
        entryPassword: 'from afar',
        url: _origin,
        notes: '',
      );
      await File(copy).rename(databasePath);
      busy.complete();
      await other;
      expect(await accepted, BrowserSaveResult.changed);
      expect(
        (await entries()).map((entry) => entry.password),
        unorderedEquals([if (known) ' old ', 'from afar']),
      );
    }
  });

  test('nothing submitted is written outside the vault or logged', () async {
    final logged = <String>[];
    final before = debugPrint;
    debugPrint = (message, {wrapWidth}) => logged.add('$message');
    addTearDown(() => debugPrint = before);
    await publish();
    final id = dataOf(
      await capture(username: 'zz-user', password: 'zz-secret'),
    )['proposalId'];
    final folder = '${directory.path}/vault';
    if (!Platform.isWindows) {
      // The path most likely to log: a write that fails.
      await Process.run('chmod', ['-R', 'a-w', folder]);
      addTearDown(() => Process.run('chmod', ['-R', 'u+w', folder]));
      expect(dataOf(await answer(id, 'save')), {'result': 'failed'});
    }
    await capture(username: 'zz-user', password: 'zz-secret');
    expect(
      '$logged${await capture(password: 'zz-secret')}',
      isNot(contains('zz-')),
    );
    await for (final file in directory.list(recursive: true)) {
      if (file is! File) continue;
      final text = latin1.decode(await file.readAsBytes());
      expect(text, isNot(contains('zz-secret')));
      expect(text, isNot(contains('zz-user')));
    }
  });

  test('the capability follows the app, and an old app is not asked', () async {
    Future<Object?> capabilities() async =>
        dataOf(await send('hello', const {}))['capabilities'];
    await publish();
    expect(await capabilities(), contains('saveCredentialV1'));

    final descriptor = (await store.readBridgeDescriptor())!;
    await store.writeBridgeDescriptor(
      DesktopBrowserAutofillBridgeDescriptor(
        version: descriptor.version,
        port: descriptor.port,
        token: descriptor.token,
        databaseId: descriptor.databaseId,
        cacheGeneration: descriptor.cacheGeneration,
        bridgeGeneration: descriptor.bridgeGeneration,
        createdAtEpochMs: descriptor.createdAtEpochMs,
      ),
    );
    expect(await capabilities(), isNot(contains('saveCredentialV1')));
    expect(codeOf(await capture()), 'unsupported_capability');
    expect(saves.pendingCount, 0);
  });

  test('malformed or insecure requests are refused', () async {
    await publish();
    expect(codeOf(await capture(password: '')), 'invalid_request');
    expect(
      codeOf(await capture(password: 'x' * (maxSavedPasswordLength + 1))),
      'invalid_request',
    );
    expect(
      codeOf(await capture(origin: 'http://example.com')),
      'invalid_request',
    );
    expect(
      codeOf(
        await send('saveCapture', {
          'origin': _origin,
          'username': 'a',
          'password': 'b',
        }),
      ),
      'legacy_fields_rejected',
    );
    final id = dataOf(await capture())['proposalId'];
    expect(codeOf(await answer(id, 'overwrite')), 'invalid_request');
    expect(saves.pendingCount, 1);
  });
}
