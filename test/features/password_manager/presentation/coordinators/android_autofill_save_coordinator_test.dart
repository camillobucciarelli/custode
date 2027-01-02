import 'package:flutter_test/flutter_test.dart';
import 'package:password_manager/features/password_manager/data/services/vault_kdbx_service.dart';
import 'package:password_manager/features/password_manager/domain/models/apple_autofill_v2_models.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_custom_field.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_entry.dart';
import 'package:password_manager/features/password_manager/domain/repositories/autofill_ports.dart';
import 'package:password_manager/features/password_manager/domain/services/apple_autofill_v2_payload_mapper.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/android_autofill_save_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/session_secret_holder.dart';

void main() {
  late _FakeClient client;
  late _FakeVaultKdbxService vaultKdbxService;
  late SessionSecretHolder sessionSecretHolder;
  late AndroidAutofillSaveCoordinator coordinator;

  setUp(() {
    client = _FakeClient();
    vaultKdbxService = _FakeVaultKdbxService();
    sessionSecretHolder = SessionSecretHolder()..set('master-password');
    coordinator = AndroidAutofillSaveCoordinator(
      client: client,
      mapper: const AppleAutofillV2PayloadMapper(),
      vaultKdbxService: vaultKdbxService,
      sessionSecretHolder: sessionSecretHolder,
    );
  });

  Future<AndroidAutofillPendingSave?> next([
    List<VaultEntry> entries = const [],
  ]) async => (await coordinator.takePendingSave(entries: entries)).firstOrNull;

  AndroidAutofillCapture capture({
    String username = 'alice',
    String password = 'submitted-secret',
    String? packageName = 'com.example.app',
    String? webDomain,
  }) {
    return AndroidAutofillCapture(
      token: 'token-1',
      username: username,
      password: password,
      packageName: packageName,
      webDomain: webDomain,
      capturedAtEpochMs: DateTime.now().millisecondsSinceEpoch,
    );
  }

  VaultEntry entry({
    String id = 'entry-1',
    String username = 'alice',
    String url = '',
    List<VaultCustomField> customFields = const [],
  }) {
    return VaultEntry(
      id: id,
      groupId: 'root',
      title: 'Example',
      username: username,
      password: 'old-password',
      url: url,
      notes: '',
      customFields: customFields,
    );
  }

  group('decide', () {
    test('an empty vault yields a new entry', () {
      final pending = coordinator.decide(capture: capture(), entries: const []);

      expect(pending.kind, AndroidAutofillSaveKind.create);
      expect(pending.existingEntry, isNull);
    });

    test('the same site and username is an update', () {
      final existing = entry(url: 'https://example.com/login');

      final pending = coordinator.decide(
        capture: capture(packageName: null, webDomain: 'example.com'),
        entries: [existing],
      );

      expect(pending.kind, AndroidAutofillSaveKind.update);
      expect(pending.existingEntry, existing);
    });

    test('an app matches through its android package custom field', () {
      final existing = entry(
        customFields: const [
          VaultCustomField(key: 'AndroidPackage', value: 'com.example.app'),
        ],
      );

      final pending = coordinator.decide(
        capture: capture(),
        entries: [existing],
      );

      expect(pending.kind, AndroidAutofillSaveKind.update);
    });

    test('the same site under another username is a new entry', () {
      final pending = coordinator.decide(
        capture: capture(
          username: 'bob',
          packageName: null,
          webDomain: 'example.com',
        ),
        entries: [entry(url: 'https://example.com/login')],
      );

      expect(pending.kind, AndroidAutofillSaveKind.create);
    });

    test('a name with braces matches as submitted and as stored', () {
      for (final username in ['{REF:P@I:46C9}', '(REF:P@I:46C9)']) {
        final pending = coordinator.decide(
          capture: capture(
            username: '{REF:P@I:46C9}',
            webDomain: 'example.com',
          ),
          entries: [entry(username: username, url: 'https://example.com')],
        );
        expect(pending.kind, AndroidAutofillSaveKind.update);
        expect(pending.displayUsername, username);
      }
    });

    test('the name as submitted wins over its stored form, in any order', () {
      final exact = entry(
        id: 'exact',
        username: 'a{b}',
        url: 'https://example.com',
      );
      final stored = entry(
        id: 'stored',
        username: 'a(b)',
        url: 'https://example.com',
      );
      for (final entries in [
        [exact, stored],
        [stored, exact],
      ]) {
        for (final (username, id) in [('a{b}', 'exact'), ('a(b)', 'stored')]) {
          final pending = coordinator.decide(
            capture: capture(
              username: username,
              packageName: null,
              webDomain: 'example.com',
            ),
            entries: entries,
          );
          expect(pending.existingEntry?.id, id);
        }
      }
    });

    test('a site that is no hostname matches nothing, not even its app', () {
      final pending = coordinator.decide(
        capture: capture(webDomain: '{password}.evil.example'),
        entries: [
          entry(
            customFields: const [
              VaultCustomField(key: 'AndroidPackage', value: 'com.example.app'),
            ],
          ),
        ],
      );
      expect(pending.kind, AndroidAutofillSaveKind.create);
    });

    test('a capture with no association is always a new entry', () {
      final pending = coordinator.decide(
        capture: capture(packageName: null),
        entries: [entry(url: 'https://example.com')],
      );

      expect(pending.kind, AndroidAutofillSaveKind.create);
    });
  });

  group('confirm', () {
    // Through takePendingSave: the password never leaves the coordinator.
    Future<AndroidAutofillPendingSave> take(
      AndroidAutofillCapture submitted, {
      List<VaultEntry> entries = const [],
    }) async {
      client
        ..pendingToken = submitted.token
        ..capture = submitted;
      final pending = await next(entries);
      client
        ..pendingToken = null
        ..capture = null;
      return pending!;
    }

    test(
      'a new capture is written as a new entry and resolves saved',
      () async {
        final result = await coordinator.confirm(
          pending: await take(capture()),
          databasePath: '/vault.kdbx',
          groupId: 'root',
        );

        expect(result.status, AndroidAutofillSaveStatus.created);
        expect(vaultKdbxService.createdPasswords, ['submitted-secret']);
        expect(vaultKdbxService.patches, isEmpty);
        expect(client.resolved, [
          ('token-1', AndroidAutofillCaptureOutcome.saved),
        ]);
      },
    );

    test('no placeholder reaches the name, title or website', () async {
      for (final (submitted, written) in [
        (
          capture(
            username: '{REF:P@I:46C9}',
            webDomain: '{password}.evil.example',
          ),
          ('com.example.app', '(REF:P@I:46C9)', ''),
        ),
        (
          capture(username: '{URL}', packageName: null, webDomain: 'a.b/{URL}'),
          ('(URL)', '(URL)', ''),
        ),
        (
          capture(webDomain: 'xn--bcher-kva.example'),
          ('xn--bcher-kva.example', 'alice', 'https://xn--bcher-kva.example'),
        ),
        (
          capture(webDomain: 'localhost'),
          ('localhost', 'alice', 'https://localhost'),
        ),
      ]) {
        vaultKdbxService.created.clear();
        await coordinator.confirm(
          pending: await take(submitted),
          databasePath: '/vault.kdbx',
          groupId: 'root',
        );
        expect(vaultKdbxService.created, [written]);
      }
    });

    test('a password another KeePass app would change is refused, new or '
        'updated, and dropped', () async {
      final site = entry(url: 'https://example.com');
      for (final entries in [
        <VaultEntry>[],
        [site],
      ]) {
        client.resolved.clear();
        final pending = await take(
          capture(
            password: 'x{ref:P@T:Bank}',
            packageName: null,
            webDomain: 'example.com',
          ),
          entries: entries,
        );
        expect(
          pending.kind,
          entries.isEmpty
              ? AndroidAutofillSaveKind.create
              : AndroidAutofillSaveKind.update,
        );
        final result = await coordinator.confirm(
          pending: pending,
          databasePath: '/vault.kdbx',
          groupId: 'root',
        );
        expect(result.status, AndroidAutofillSaveStatus.refused);
        expect(coordinator.holds('token-1'), isFalse);
        // Not declined: the site's next password may be asked about.
        expect(client.resolved, [
          ('token-1', AndroidAutofillCaptureOutcome.cancelled),
        ]);
      }
      expect(vaultKdbxService.createdPasswords, isEmpty);
      expect(vaultKdbxService.patches, isEmpty);

      await coordinator.confirm(
        pending: await take(capture(password: 'x{y}z')),
        databasePath: '/vault.kdbx',
        groupId: 'root',
      );
      expect(vaultKdbxService.createdPasswords, ['x{y}z']);
    });

    test('an update writes only the password and resolves updated', () async {
      final existing = entry(url: 'https://example.com');

      final result = await coordinator.confirm(
        pending: await take(
          capture(packageName: null, webDomain: 'example.com'),
          entries: [existing],
        ),
        databasePath: '/vault.kdbx',
        groupId: 'root',
      );

      expect(result.status, AndroidAutofillSaveStatus.updated);
      expect(vaultKdbxService.patches, [
        (
          'entry-1',
          (password: 'submitted-secret', url: null, customFields: null),
        ),
      ]);
      expect(client.resolved, [
        ('token-1', AndroidAutofillCaptureOutcome.updated),
      ]);
    });

    test('an update whose entry is gone writes nothing, keeps the capture, and '
        'is offered again as a new login', () async {
      final pending = await take(
        capture(packageName: null, webDomain: 'example.com'),
        entries: [entry(url: 'https://example.com')],
      );
      vaultKdbxService.entryGone = true;

      final result = await coordinator.confirm(
        pending: pending,
        databasePath: '/vault.kdbx',
        groupId: 'root',
      );

      expect(result.status, AndroidAutofillSaveStatus.entryGone);
      expect(vaultKdbxService.createdPasswords, isEmpty);
      expect(client.resolved, isEmpty);
      expect((await next())?.kind, AndroidAutofillSaveKind.create);
    });

    test('a lock between the prompt and the answer writes nothing and keeps '
        'the capture', () async {
      final pending = await take(capture());
      sessionSecretHolder.clear();

      final result = await coordinator.confirm(
        pending: pending,
        databasePath: '/vault.kdbx',
        groupId: 'root',
      );

      expect(result.status, AndroidAutofillSaveStatus.failed);
      expect(vaultKdbxService.createdPasswords, isEmpty);
      expect(client.resolved, isEmpty);
      expect(await next(const []), isNotNull);
    });

    // The native side hands the password over once: a failed write must not
    // be the end of it.
    AndroidAutofillCapture submittedAgo(Duration age) => AndroidAutofillCapture(
      token: 'token-1',
      username: 'alice',
      password: 'submitted',
      packageName: 'com.example.app',
      webDomain: 'example.com',
      capturedAtEpochMs: DateTime.now().subtract(age).millisecondsSinceEpoch,
    );

    test('a failed write keeps the capture for the next ask', () async {
      client.pendingToken = 'token-1';
      client.capture = submittedAgo(Duration.zero);
      final pending = await next(const []);
      vaultKdbxService.failCreate = true;

      final result = await coordinator.confirm(
        pending: pending!,
        databasePath: '/vault.kdbx',
        groupId: 'root',
      );

      expect(result.status, AndroidAutofillSaveStatus.failed);
      expect(client.resolved, isEmpty);

      client
        ..pendingToken = null
        ..capture = null;
      final again = await next(const []);
      expect(again?.capture.password, isEmpty);

      vaultKdbxService.failCreate = false;
      await coordinator.confirm(
        pending: again!,
        databasePath: '/vault.kdbx',
        groupId: 'root',
      );
      expect(vaultKdbxService.createdPasswords, ['submitted']);
      expect(client.resolved, [
        ('token-1', AndroidAutofillCaptureOutcome.saved),
      ]);
      expect(await next(const []), isNull);
    });

    test('the held password is dropped five minutes after submission, even '
        'while the prompt is up', () async {
      final pending = await take(
        submittedAgo(const Duration(minutes: 4, seconds: 59)),
      );
      await Future<void>.delayed(const Duration(milliseconds: 1100));

      final result = await coordinator.confirm(
        pending: pending,
        databasePath: '/vault.kdbx',
        groupId: 'root',
      );

      expect(result.status, AndroidAutofillSaveStatus.notSaved);
      expect(vaultKdbxService.createdPasswords, isEmpty);
      expect(await next(const []), isNull);
    });

    test('closing the vault drops the held capture', () async {
      await take(capture());

      await coordinator.discardCapture();

      expect(client.resolved, [
        ('token-1', AndroidAutofillCaptureOutcome.cancelled),
      ]);
      expect(await next(const []), isNull);
    });

    test('a held capture is not offered to another vault', () async {
      var vault = 'a';
      coordinator = AndroidAutofillSaveCoordinator(
        client: client,
        mapper: const AppleAutofillV2PayloadMapper(),
        vaultKdbxService: vaultKdbxService,
        sessionSecretHolder: sessionSecretHolder,
        activeDatabaseId: () async => vault,
      );
      await take(capture());
      expect(await next(const []), isNotNull);

      vault = 'b';

      expect(await next(const []), isNull);
      vault = 'a';
      expect(await next(const []), isNull);
    });
  });

  group('takePendingSave', () {
    test('no pending token yields nothing', () async {
      expect(await next(const []), isNull);
    });

    test('a pending token is read and decided', () async {
      client.pendingToken = 'token-1';
      client.capture = capture();

      final pending = await next(const []);

      expect(pending?.kind, AndroidAutofillSaveKind.create);
      expect(client.resolved, isEmpty);
    });

    test(
      'a claimed capture that is already gone is reported expired',
      () async {
        client.pendingToken = 'token-1';
        client.capture = null;

        await expectLater(
          coordinator.takePendingSave(entries: const []),
          throwsA(isA<AndroidAutofillCaptureExpired>()),
        );
        expect(client.resolved, isEmpty);
      },
    );

    test('a read failure resolves the token as failed', () async {
      client.pendingToken = 'token-1';
      client.readError = StateError('channel down');

      expect(await next(const []), isNull);
      expect(client.resolved, [
        ('token-1', AndroidAutofillCaptureOutcome.failed),
      ]);
    });

    test('a held token is used without asking the native side twice', () async {
      client.pendingToken = 'token-1';
      client.capture = capture();

      expect(await coordinator.hasPendingCapture(), isTrue);
      client.pendingToken = null;

      final pending = await next(const []);

      expect(pending?.kind, AndroidAutofillSaveKind.create);
      // Asked again: a newer submission may be waiting behind the held one.
      expect(client.tokenReads, 2);
    });

    test('abandoning a held capture cancels it right away', () async {
      client.pendingToken = 'token-1';
      expect(await coordinator.hasPendingCapture(), isTrue);

      await coordinator.abandonPendingCapture();

      expect(client.resolved, [
        ('token-1', AndroidAutofillCaptureOutcome.cancelled),
      ]);

      // Nothing is held any more, so a second abandon is a no-op.
      await coordinator.abandonPendingCapture();
      expect(client.resolved, hasLength(1));
    });

    test('nothing pending means nothing to abandon', () async {
      expect(await coordinator.hasPendingCapture(), isFalse);
      await coordinator.abandonPendingCapture();
      expect(client.resolved, isEmpty);
    });

    test('an unsupported platform is inert', () async {
      client.isSupported = false;

      expect(await next(const []), isNull);
    });
  });

  test('a second submission waits beside the first, and leaving the unlock '
      'screen drops both', () async {
    client
      ..pendingToken = 'token-1'
      ..capture = capture();
    await coordinator.takePendingSave(entries: const []);
    client
      ..pendingToken = 'token-2'
      ..capture = AndroidAutofillCapture(
        token: 'token-2',
        username: 'bob',
        password: 'other',
        packageName: 'com.example.app',
        webDomain: null,
        capturedAtEpochMs: DateTime.now().millisecondsSinceEpoch,
      );

    final waiting = await coordinator.takePendingSave(entries: const []);
    expect([for (final w in waiting) w.capture.token], ['token-1', 'token-2']);
    expect(coordinator.waitingCaptureCount, 2);

    client.pendingToken = null;
    await coordinator.abandonPendingCapture();

    expect(client.resolved, [
      ('token-1', AndroidAutofillCaptureOutcome.cancelled),
      ('token-2', AndroidAutofillCaptureOutcome.cancelled),
    ]);
    expect(coordinator.waitingCaptureCount, 0);
  });

  test('declining is reported as declined so it is remembered', () async {
    final pending = coordinator.decide(capture: capture(), entries: const []);

    final result = await coordinator.decline(pending);

    expect(result.status, AndroidAutofillSaveStatus.notSaved);
    expect(client.resolved, [
      ('token-1', AndroidAutofillCaptureOutcome.declined),
    ]);
  });

  test('dismissing is reported as cancelled so it may prompt again', () async {
    final pending = coordinator.decide(capture: capture(), entries: const []);

    await coordinator.cancel(pending);

    expect(client.resolved, [
      ('token-1', AndroidAutofillCaptureOutcome.cancelled),
    ]);
  });
}

class _FakeVaultKdbxService implements VaultKdbxService {
  final List<String> createdPasswords = [];
  final List<(String, String, String)> created = [];
  final List<(String, VaultEntryPatch?)> patches = [];
  bool entryGone = false;
  bool failCreate = false;

  @override
  Future<String> createEntry({
    required String databasePath,
    required String password,
    String? keyFilePath,
    required String groupId,
    required String title,
    required String username,
    required String entryPassword,
    required String url,
    required String notes,
    List<VaultCustomField> customFields = const [],
  }) async {
    if (failCreate) {
      throw StateError('write failed');
    }
    createdPasswords.add(entryPassword);
    created.add((title, username, url));
    return 'new-entry';
  }

  @override
  Future<bool> patchEntry({
    required String databasePath,
    required String password,
    String? keyFilePath,
    required String entryId,
    bool Function(List<VaultEntry> current)? onlyIf,
    bool Function()? isOpen,
    required VaultEntryPatch? Function(VaultEntry current) change,
  }) async {
    if (entryGone) return false;
    patches.add((
      entryId,
      change(
        VaultEntry(
          id: entryId,
          groupId: 'root',
          title: 'Edited',
          username: 'alice',
          password: 'old-password',
          url: '',
          notes: '',
        ),
      ),
    ));
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeClient implements AppleAutofillV2Client {
  @override
  bool isSupported = true;

  String? pendingToken;
  AndroidAutofillCapture? capture;
  Object? readError;
  final List<(String, AndroidAutofillCaptureOutcome)> resolved = [];

  int tokenReads = 0;

  @override
  Future<String?> takePendingCaptureToken() async {
    tokenReads += 1;
    return pendingToken;
  }

  @override
  Future<AndroidAutofillCapture?> readPendingCapture(String token) async {
    final error = readError;
    if (error != null) {
      throw error;
    }
    return capture;
  }

  @override
  Future<AppleAutofillV2ClearPendingAssociationsResult> resolvePendingCapture({
    required String token,
    required AndroidAutofillCaptureOutcome outcome,
  }) async {
    resolved.add((token, outcome));
    return const AppleAutofillV2ClearPendingAssociationsResult(clearedCount: 1);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
