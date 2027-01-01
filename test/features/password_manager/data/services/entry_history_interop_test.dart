// spec 017 T504 — the history Custode writes is the history another KeePass
// implementation reads, and the reverse (SC-004, US25).
//
// The second implementation is KeePassXC, through `keepassxc-cli`. Where it is
// not installed (CI) those tests are skipped, and only the committed KeePassXC
// fixture and the Custode-only checks run.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kdbx/kdbx.dart';
import 'package:password_manager/features/password_manager/data/services/vault_kdbx_service.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_custom_field.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_encryption.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_entry.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_entry_revision.dart';
import 'package:password_manager/features/password_manager/domain/usecases/vault_credentials.dart';
import 'package:password_manager/features/password_manager/domain/usecases/vault_encryption_kdbx.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/entry_history_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/session_secret_holder.dart';
import 'package:xml/xml.dart';

import '../../presentation/coordinators/fake_database_ports.dart';

const _master = 'interop-master';

/// What both programs must agree on for one version of an entry.
typedef _Version = ({
  String title,
  String username,
  String password,
  String url,
  String notes,
  String otp,
  DateTime savedAt,
});

void main() {
  final cli = _findKeePassXcCli();
  final skipLive = cli == null ? 'keepassxc-cli is not installed' : false;

  late Directory temp;
  late String vaultPath;
  late VaultKdbxService service;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('entry_history_interop_');
    vaultPath = '${temp.path}/vault.kdbx';
    service = VaultKdbxService();
  });

  tearDown(() => temp.delete(recursive: true));

  Future<String> runCli(List<String> arguments, List<String> input) async {
    final process = await Process.start(
      cli!,
      arguments,
      // Its own HOME, so the run never touches the user's KeePassXC settings.
      environment: {'HOME': temp.path},
    );
    final output = process.stdout.transform(utf8.decoder).join();
    final errors = process.stderr.transform(utf8.decoder).join();
    process.stdin.writeAll(input.map((line) => '$line\n'));
    await process.stdin.close();
    final code = await process.exitCode;
    expect(
      code,
      0,
      reason: 'keepassxc-cli ${arguments.first}: ${await errors}',
    );
    return output;
  }

  /// KeePassXC's view of an entry: itself, then its history newest first.
  Future<(_Version, List<_Version>)> keePassXcView(
    String entryId, {
    String? path,
    String master = _master,
  }) async {
    final document = XmlDocument.parse(
      await runCli(['export', '-q', path ?? vaultPath], [master]),
    );
    final entry = document
        .findAllElements('Entry')
        .where((e) => e.parentElement!.name.local == 'Group')
        .singleWhere((e) => e.getElement('UUID')!.innerText == entryId);
    return (
      _versionFromXml(entry),
      entry
          .getElement('History')!
          .findElements('Entry')
          .map(_versionFromXml)
          .toList()
          .reversed
          .toList(),
    );
  }

  Future<VaultEntryHistory> history(
    String entryId, {
    String? path,
    String master = _master,
  }) => VaultKdbxService().loadEntryHistory(
    databasePath: path ?? vaultPath,
    password: master,
    entryId: entryId,
  );

  Future<VaultEntry> entryOf(String entryId, {String master = _master}) async =>
      (await service.loadAllEntries(
        databasePath: vaultPath,
        password: master,
      )).singleWhere((entry) => entry.id == entryId);

  Future<void> expectSameView(
    String entryId, {
    required int revisions,
    String master = _master,
  }) async {
    final (current, older) = await keePassXcView(entryId, master: master);
    final ours = (await history(entryId, master: master)).revisions;
    expect(ours, hasLength(revisions));
    expect(older, ours.map(_versionFromRevision).toList());
    final entry = await entryOf(entryId, master: master);
    expect(current.password, entry.password);
    expect(current.title, entry.title);
  }

  Future<String> createEntry(String title, {String secret = 'p0'}) async {
    final snapshot = await service.loadVault(
      databasePath: vaultPath,
      password: _master,
    );
    return service.createEntry(
      databasePath: vaultPath,
      password: _master,
      groupId: snapshot.rootGroupId,
      title: title,
      username: 'ada',
      entryPassword: secret,
      url: 'https://mail.example',
      notes: 'notes 0',
      customFields: const [
        VaultCustomField(
          key: 'otp',
          value: 'otpauth://totp/Mail?secret=AAAA',
          isProtected: true,
        ),
      ],
    );
  }

  Future<void> edit(String entryId, int n) => service.updateEntry(
    databasePath: vaultPath,
    password: _master,
    entryId: entryId,
    title: 'Mail',
    username: 'ada$n',
    // Non-ASCII and XML-special, so encoding differences would show.
    entryPassword: 'pà<$n>&"',
    url: 'https://mail.example/$n',
    notes: 'notes $n\nsecond line',
  );

  /// Distinct save times, one minute apart, all in the past. KDBX stores whole
  /// seconds and these edits run within one.
  Future<void> spreadTimes(String entryId) async {
    final file = await KdbxFormat().read(
      await File(vaultPath).readAsBytes(),
      composeVaultCredentials(password: _master),
    );
    final entry = file.body.rootGroup.getAllEntries().singleWhere(
      (candidate) => candidate.uuid.uuid == entryId,
    );
    final base = DateTime.utc(2026, 3, 1, 12);
    for (final (index, version) in [...entry.history, entry].indexed) {
      version.times.lastModificationTime.set(
        base.add(Duration(minutes: index)),
      );
    }
    await File(vaultPath).writeAsBytes(await file.save());
  }

  Future<String> entryWithThreeRevisions() async {
    final entryId = await createEntry('Mail');
    for (var n = 1; n <= 3; n++) {
      await edit(entryId, n);
    }
    await spreadTimes(entryId);
    return entryId;
  }

  EntryHistoryCoordinator coordinator() => EntryHistoryCoordinator(
    vaultKdbxService: service,
    sessionSecretHolder: SessionSecretHolder()..set(_master),
    databaseFileRepository: _CopyingFileRepository(),
  );

  group('KeePassXC reads what Custode wrote', skip: skipLive, () {
    setUp(() => _createVault(vaultPath));

    test('after edits, a restore, a delete and a clear', () async {
      final entryId = await entryWithThreeRevisions();
      await expectSameView(entryId, revisions: 3);

      final oldest = (await history(entryId)).revisions.last;
      final restored = await coordinator().restore(
        databasePath: vaultPath,
        entryId: entryId,
        replacedAt: oldest.replacedAt,
        ordinal: oldest.ordinal,
      );
      expect(restored.outcome, EntryHistoryOutcome.done);
      await expectSameView(entryId, revisions: 4);
      final (current, older) = await keePassXcView(entryId);
      expect(current.password, 'p0');
      expect(current.otp, 'otpauth://totp/Mail?secret=AAAA');
      expect(older.first.password, 'pà<3>&"');

      final middle = (await history(entryId)).revisions[1];
      await service.deleteEntryRevision(
        databasePath: vaultPath,
        password: _master,
        entryId: entryId,
        replacedAt: middle.replacedAt,
        ordinal: middle.ordinal,
      );
      await expectSameView(entryId, revisions: 3);

      final beforeClear = (await keePassXcView(entryId)).$2;
      final cleared = await coordinator().clearHistory(
        databasePath: vaultPath,
        entryId: entryId,
      );
      expect(cleared.outcome, EntryHistoryOutcome.done);
      await expectSameView(entryId, revisions: 0);
      // Quickstart C3: the backup is what makes the clear survivable.
      final backup = await keePassXcView(entryId, path: cleared.backupPath);
      expect(backup.$2, beforeClear);
      expect(backup.$2, hasLength(3));

      // FR-014 as the other program sees it.
      await edit(entryId, 9);
      await expectSameView(entryId, revisions: 1);
    });

    test(
      'after a recycle bin round trip and a master password change',
      () async {
        final entryId = await entryWithThreeRevisions();

        await service.deleteEntry(
          databasePath: vaultPath,
          password: _master,
          entryId: entryId,
        );
        await service.restoreEntryFromRecycleBin(
          databasePath: vaultPath,
          password: _master,
          entryId: entryId,
        );
        await expectSameView(entryId, revisions: 3);

        await service.changeCredentials(
          databasePath: vaultPath,
          currentPassword: _master,
          newPassword: 'interop-master-2',
        );
        await expectSameView(entryId, revisions: 3, master: 'interop-master-2');
      },
    );

    test('with the same retention limit', () async {
      final entryId = await createEntry('Mail');
      final document = XmlDocument.parse(
        await runCli(['export', '-q', vaultPath], [_master]),
      );
      final retention = (await history(entryId)).retention;
      String meta(String name) =>
          document.findAllElements(name).single.innerText;
      expect(meta('HistoryMaxItems'), '${retention.maxItems}');
      expect(meta('HistoryMaxSize'), '${retention.maxSizeBytes}');
    });
  });

  group('Custode reads what KeePassXC wrote', () {
    test('history in a committed KeePassXC 2.8.0 file', () async {
      // See sync_merge_repository_impl_test.dart for how it was made: the only
      // revision in it was recorded by `keepassxc-cli edit`.
      await File('test/fixtures/sync_merge/keepassxc_merge_remote.kdbx')
          .copy(vaultPath);
      final file = await VaultKdbxService().loadEntryHistory(
        databasePath: vaultPath,
        password: _fixtureMaster,
        entryId: 'DDDDDDDDDDDDDDDDDDDDAg==',
      );
      final revision = file.revisions.single;
      expect(revision.title, 'Remote Edited');
      expect(revision.username, isNot('remote-user-by-keepassxc'));
      expect(revision.replacedAt, DateTime.utc(2020));
    });

    test('in a vault KeePassXC created and edited', skip: skipLive, () async {
      await runCli(['db-create', '-q', '-p', vaultPath], [_master, _master]);
      await runCli(
        ['add', '-q', '-p', '-u', 'ada', vaultPath, 'Mail'],
        [_master, 'xc-0'],
      );
      await runCli(['edit', '-q', '-p', vaultPath, 'Mail'], [_master, 'xc-1']);
      await runCli(
        ['edit', '-q', '-p', '-t', 'Mail 2', vaultPath, 'Mail'],
        [_master, 'xc-é<2>'],
      );

      final entryId = (await service.loadAllEntries(
        databasePath: vaultPath,
        password: _master,
      )).single.id;
      await expectSameView(entryId, revisions: 2);
      final revisions = (await history(entryId)).revisions;
      expect(revisions.map((r) => r.password), ['xc-1', 'xc-0']);
      expect((await entryOf(entryId)).password, 'xc-é<2>');

      // And back: a revision KeePassXC wrote, restored by Custode.
      final result = await coordinator().restore(
        databasePath: vaultPath,
        entryId: entryId,
        replacedAt: revisions.last.replacedAt,
        ordinal: revisions.last.ordinal,
      );
      expect(result.outcome, EntryHistoryOutcome.done);
      await expectSameView(entryId, revisions: 3);
      expect((await keePassXcView(entryId)).$1.password, 'xc-0');
    });

    test('added to a history Custode started', skip: skipLive, () async {
      await _createVault(vaultPath);
      final entryId = await entryWithThreeRevisions();
      final before = (await history(entryId)).revisions;

      await runCli(['edit', '-q', '-p', vaultPath, 'Mail'], [_master, 'xc-4']);

      final after = (await history(entryId)).revisions;
      expect(after.first.password, 'pà<3>&"');
      expect(after.skip(1).toList(), before);
      await expectSameView(entryId, revisions: 4);
    });
  });

  // The edge cases the spec declares. They run without KeePassXC too.
  group('edge cases on a real file', () {
    setUp(() => _createVault(vaultPath));

    test(
      'the recycle bin keeps history and is not a password change',
      () async {
        final entryId = await entryWithThreeRevisions();
        final before = (await history(entryId)).revisions;
        final changedAt = (await entryOf(entryId)).lastPasswordChangedAt;

        await service.deleteEntry(
          databasePath: vaultPath,
          password: _master,
          entryId: entryId,
        );
        await service.restoreEntryFromRecycleBin(
          databasePath: vaultPath,
          password: _master,
          entryId: entryId,
        );

        expect((await history(entryId)).revisions, before);
        final restored = await entryOf(entryId);
        expect(restored.lastPasswordChangedAt, changedAt);
        expect(changedAt, DateTime.utc(2026, 3, 1, 12, 3).toLocal());
      },
    );

    test('a master password change makes no entry read as changed', () async {
      final edited = await entryWithThreeRevisions();
      final untouched = await createEntry('Never edited');
      final historyBefore = (await history(edited)).revisions;
      final entriesBefore = await service.loadAllEntries(
        databasePath: vaultPath,
        password: _master,
      );

      await service.changeCredentials(
        databasePath: vaultPath,
        currentPassword: _master,
        newPassword: 'interop-master-2',
      );

      expect(
        (await history(edited, master: 'interop-master-2')).revisions,
        historyBefore,
      );
      expect(
        (await history(untouched, master: 'interop-master-2')).revisions,
        isEmpty,
      );
      // Equality covers updatedAt and lastPasswordChangedAt.
      expect(
        await service.loadAllEntries(
          databasePath: vaultPath,
          password: 'interop-master-2',
        ),
        entriesBefore,
      );
    });

    test('200 edits list 200 revisions, or what the limit keeps', () async {
      final limited = await createEntry('Limited');
      for (var n = 1; n <= 25; n++) {
        await edit(limited, n);
      }
      final kept = await history(limited);
      expect(kept.revisions, hasLength(kept.retention.maxItems!));

      final file = await KdbxFormat().read(
        await File(vaultPath).readAsBytes(),
        composeVaultCredentials(password: _master),
      );
      file.body.meta.historyMaxItems.set(-1);
      await File(vaultPath).writeAsBytes(await file.save());
      final entryId = await createEntry('Long');
      for (var n = 1; n <= 200; n++) {
        await edit(entryId, n);
      }

      final all = await history(entryId);
      expect(all.revisions, hasLength(200));
      expect(all.retention.maxItems, -1);
      if (cli != null) await expectSameView(entryId, revisions: 200);
    }, timeout: const Timeout(Duration(minutes: 3)));
  });
}

/// The test-only password of the files in `test/fixtures/sync_merge`.
const _fixtureMaster = 'repo-not-a-real-password-9f2b';

Future<void> _createVault(String path) async {
  final file = KdbxFormat().create(
    composeVaultCredentials(password: _master),
    'Interop',
    header: kdbxHeaderFor(
      const VaultEncryption(
        cipher: VaultCipher.aes256,
        kdf: VaultKdf.aesKdf,
        rounds: 10,
      ),
    ),
  );
  await File(path).writeAsBytes(await file.save());
}

String? _findKeePassXcCli() {
  const names = [
    '/Applications/KeePassXC.app/Contents/MacOS/keepassxc-cli',
    'keepassxc-cli',
  ];
  for (final name in names) {
    try {
      if (Process.runSync(name, ['--version']).exitCode == 0) return name;
    } on ProcessException {
      continue;
    }
  }
  return null;
}

_Version _versionFromRevision(VaultEntryRevision revision) => (
  title: revision.title,
  username: revision.username,
  password: revision.password,
  url: revision.url,
  notes: revision.notes,
  otp: revision.otpUri ?? '',
  savedAt: revision.replacedAt,
);

_Version _versionFromXml(XmlElement entry) {
  final strings = {
    for (final string in entry.findElements('String'))
      string.getElement('Key')!.innerText: string
          .getElement('Value')!
          .innerText,
  };
  return (
    title: strings['Title'] ?? '',
    username: strings['UserName'] ?? '',
    password: strings['Password'] ?? '',
    url: strings['URL'] ?? '',
    notes: strings['Notes'] ?? '',
    otp: strings['otp'] ?? '',
    savedAt: _xmlTime(
      entry.getElement('Times')!.getElement('LastModificationTime')!.innerText,
    ),
  );
}

/// KDBX 4 stores seconds since year 1 as base64, KDBX 3 an ISO string.
DateTime _xmlTime(String text) {
  if (text.contains(':')) return DateTime.parse(text).toUtc();
  final seconds = ByteData.sublistView(base64.decode(text))
      .getInt64(0, Endian.little);
  return DateTime.utc(1).add(Duration(seconds: seconds));
}

/// The coordinator's backup step, for real: these tests open the copy.
class _CopyingFileRepository extends FakeDatabaseFileRepository {
  @override
  Future<void> copyFile({
    required String sourcePath,
    required String targetPath,
  }) => File(sourcePath).copy(targetPath);
}
