// spec 017 T503 — the redaction sweep (FR-004, SC-003, quickstart E).
//
// One session over a real `.kdbx` exercises every history flow, including the
// ones that fail, and everything it prints, logs, throws or describes is
// collected. No secret, historical or current, may be in there.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kdbx/kdbx.dart';
import 'package:loggy/loggy.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_autofill_cache.dart';
import 'package:password_manager/features/password_manager/data/services/vault_csv_import_service.dart';
import 'package:password_manager/features/password_manager/data/services/vault_duplicate_service.dart';
import 'package:password_manager/features/password_manager/data/services/vault_kdbx_service.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_custom_field.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_encryption.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_entry.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_entry_revision.dart';
import 'package:password_manager/features/password_manager/domain/services/apple_autofill_v2_payload_mapper.dart';
import 'package:password_manager/features/password_manager/domain/usecases/link_database_to_remote_usecase.dart';
import 'package:password_manager/features/password_manager/domain/usecases/sync_database_now_usecase.dart';
import 'package:password_manager/features/password_manager/domain/usecases/vault_credentials.dart';
import 'package:password_manager/features/password_manager/domain/usecases/vault_encryption_kdbx.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/vault/vault_bloc.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/vault/vault_event.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/vault/vault_state.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/entry_history_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/session_secret_holder.dart';

import '../../coordinators/fake_database_ports.dart';
import 'vault_bloc_harness.dart';

/// Every secret of the session carries this, so one search finds any of them.
const _marker = 'SWEEP';
const _master = '$_marker-master';

String _password(int n) => '$_marker-password-$n';

void main() {
  late Directory temp;
  late String vaultPath;
  late List<String> output;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('history_redaction_');
    vaultPath = '${temp.path}/vault.kdbx';
    final file = KdbxFormat().create(
      composeVaultCredentials(password: _master),
      'Sweep',
      header: kdbxHeaderFor(
        const VaultEncryption(
          cipher: VaultCipher.aes256,
          kdf: VaultKdf.aesKdf,
          rounds: 10,
        ),
      ),
    );
    await File(vaultPath).writeAsBytes(await file.save());
    output = [];
    final observer = Bloc.observer;
    Bloc.observer = _Recorder(output);
    addTearDown(() => Bloc.observer = observer);
    Loggy.initLoggy(logPrinter: _RecordingPrinter(output));
    addTearDown(() => Loggy.initLoggy());
  });

  tearDown(() => temp.delete(recursive: true));

  test('no secret is printed, logged, thrown or described', () async {
    final published = RecordingAutofillCoordinator();
    final revisionsSeen = <VaultEntryRevision>[];

    await runZoned(
      () async {
        final secrets = SessionSecretHolder()..set(_master);
        final service = VaultKdbxService();
        final sync = FakeSyncRepository();
        final bloc = VaultBloc(
          databasePath: vaultPath,
          getSelectedKeyFilePath: () async => null,
          sessionSecretHolder: secrets,
          vaultKdbxService: service,
          vaultCsvImportService: VaultCsvImportService(),
          vaultDuplicateService: VaultDuplicateService(),
          databaseSyncRepository: sync,
          linkDatabaseToRemote: LinkDatabaseToRemoteUseCase(sync),
          syncDatabaseNow: SyncDatabaseNowUseCase(sync),
          appleAutofillV2Coordinator: published,
          entryHistoryCoordinator: EntryHistoryCoordinator(
            vaultKdbxService: service,
            sessionSecretHolder: secrets,
            databaseFileRepository: _CopyingFileRepository(),
          ),
        );

        Future<void> send(
          VaultEvent event,
          bool Function(VaultState state) done,
        ) async {
          bloc.add(event);
          final deadline = DateTime.now().add(const Duration(seconds: 20));
          // Lets the handler start, so `done` is not read off the old state.
          await Future<void>.delayed(const Duration(milliseconds: 20));
          while (!done(bloc.state) ||
              bloc.state.isSaving ||
              bloc.state.isLoading ||
              bloc.state.isEntryHistoryLoading) {
            if (DateTime.now().isAfter(deadline)) {
              fail('${event.runtimeType} did not finish: ${bloc.state}');
            }
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
        }

        int count() => bloc.state.entryHistory?.revisions.length ?? -1;

        // Read: three password changes, one of them with other secrets too.
        await send(
          const InitializeVault(),
          (s) => (s.rootGroupId ?? '').isNotEmpty,
        );
        await send(
          CreateVaultEntry(
            title: 'Mail',
            username: 'ada',
            password: _password(0),
            url: 'https://mail.example',
            notes: '$_marker-notes',
            customFields: const [
              VaultCustomField(
                key: 'otp',
                value: 'otpauth://totp/Mail?secret=$_marker',
                isProtected: true,
              ),
              VaultCustomField(key: 'PIN', value: '$_marker-pin'),
            ],
          ),
          (s) => s.allEntries.length == 1,
        );
        final entryId = bloc.state.allEntries.single.id;
        for (var n = 1; n <= 3; n++) {
          await send(
            UpdateVaultEntry(
              entryId: entryId,
              title: 'Mail',
              username: 'ada',
              password: _password(n),
              url: 'https://mail.example',
              notes: '$_marker-notes-$n',
            ),
            (s) => s.allEntries.single.password == _password(n),
          );
        }
        await send(LoadEntryHistory(entryId), (_) => count() == 3);
        revisionsSeen.addAll(bloc.state.entryHistory!.revisions);
        final history = bloc.state.entryHistory!;
        output.addAll([
          '$history',
          '${history.props}',
          '${history.revisions}',
          for (final (index, revision) in history.revisions.indexed)
            '${changedFieldsForRevision(revision: revision, currentEntry: bloc.state.allEntries.single, replacedBy: index == 0 ? null : history.revisions[index - 1])}',
        ]);

        // Recover and remove.
        final oldest = history.revisions.last;
        await send(
          RestoreEntryRevision(
            entryId: entryId,
            replacedAt: oldest.replacedAt,
            ordinal: oldest.ordinal,
          ),
          (_) => count() == 4,
        );
        expect(bloc.state.allEntries.single.password, _password(0));
        final newest = bloc.state.entryHistory!.revisions.first;
        await send(
          DeleteEntryRevision(
            entryId: entryId,
            replacedAt: newest.replacedAt,
            ordinal: newest.ordinal,
          ),
          (_) => count() == 3,
        );

        // Recycle bin and back.
        await send(DeleteVaultEntry(entryId), (s) => s.allEntries.isEmpty);
        await send(RestoreVaultEntry(entryId), (s) => s.allEntries.length == 1);

        // Failures: no such revision, then a file that is not a vault.
        final nowhere = DateTime.utc(1999);
        await send(
          RestoreEntryRevision(entryId: entryId, replacedAt: nowhere),
          (s) => s.errorMessage != null,
        );
        await send(
          DeleteEntryRevision(entryId: entryId, replacedAt: nowhere),
          (s) => s.errorMessage != null,
        );
        final good = await File(vaultPath).readAsBytes();
        await File(vaultPath).writeAsBytes(good.sublist(0, good.length ~/ 2));
        await send(
          LoadEntryHistory(entryId),
          (s) => s.entryHistoryError != null,
        );
        await File(vaultPath).writeAsBytes(good);

        // Master password change, then the wrong one.
        await service.changeCredentials(
          databasePath: vaultPath,
          currentPassword: _master,
          newPassword: '$_master-2',
        );
        await send(
          LoadEntryHistory(entryId),
          (s) => s.entryHistoryError != null,
        );
        secrets.set('$_master-2');
        // What Settings does after a change.
        await send(
          const InitializeVault(),
          (s) => s.errorMessage == null && s.allEntries.length == 1,
        );
        await send(LoadEntryHistory(entryId), (_) => count() == 3);

        // Clear, then the locked refusals.
        await send(ClearEntryHistoryInFile(entryId), (_) => count() == 0);
        secrets.clear();
        await send(
          ClearEntryHistoryInFile(entryId),
          (s) => s.errorMessage?.contains('locked') ?? false,
        );
        await send(
          const ClearEntryHistory(),
          (s) => s.entryHistoryEntryId == null,
        );
        await bloc.close();
      },
      zoneSpecification: ZoneSpecification(
        print: (_, _, _, line) => output.add(line),
      ),
    );

    // The sweep saw the session: what it searches is not an empty transcript,
    // and the values it searches for were really there.
    final transcript = output.join('\n');
    expect(transcript, contains('Failed deleting entry revision.'));
    expect(transcript, contains('Failed loading entry history.'));
    expect(transcript, contains('VaultEntryRevision('));
    expect(transcript, contains('UpdateVaultEntry('));
    expect(revisionsSeen.map((revision) => revision.password), [
      _password(2),
      _password(1),
      _password(0),
    ]);

    final leaks = output.where((line) => line.contains(_marker));
    expect(leaks, isEmpty);

    // The autofill caches get the entry as it stands, never its history.
    expect(published.published, isNotEmpty);
    for (final entries in published.published) {
      for (final entry in entries) {
        _expectOnlyCurrentPassword(entry, vaultPath);
      }
    }
  });
}

void _expectOnlyCurrentPassword(VaultEntry entry, String vaultPath) {
  final apple = jsonEncode([
    for (final credential in const AppleAutofillV2PayloadMapper().mapEntries([
      entry,
    ]))
      credential.toChannelMap(),
  ]);
  final browser = jsonEncode(
    const DesktopBrowserAutofillMetadataMapper()
        .mapVault(databasePath: vaultPath, entries: [entry])
        .toJson(),
  );
  expect(apple, contains(entry.password));
  expect(browser, isNot(contains(_marker)));
  for (var n = 0; n <= 3; n++) {
    if (_password(n) == entry.password) continue;
    expect(apple, isNot(contains(_password(n))));
  }
}

/// What an observer, a crash report or a debug log would make of the session.
class _Recorder extends BlocObserver {
  _Recorder(this.output);

  final List<String> output;

  @override
  void onEvent(Bloc<dynamic, dynamic> bloc, Object? event) {
    super.onEvent(bloc, event);
    output.add('$event');
    if (event is VaultEvent) output.add('${event.props}');
  }

  @override
  void onTransition(
    Bloc<dynamic, dynamic> bloc,
    Transition<dynamic, dynamic> transition,
  ) {
    super.onTransition(bloc, transition);
    output.add('$transition');
    final next = transition.nextState;
    if (next is VaultState) output.add('${next.props}');
  }

  @override
  void onError(BlocBase<dynamic> bloc, Object error, StackTrace stackTrace) {
    output.add('$error\n$stackTrace');
    super.onError(bloc, error, stackTrace);
  }
}

/// The app's printer drops the error object; a crash reporter would not.
class _RecordingPrinter extends LoggyPrinter {
  const _RecordingPrinter(this.output);

  final List<String> output;

  @override
  void onLog(LogRecord record) {
    const PrettyPrinter().onLog(record);
    output.add('${record.message} ${record.error}\n${record.stackTrace}');
  }
}

/// The dated backup, really written.
class _CopyingFileRepository extends FakeDatabaseFileRepository {
  @override
  Future<void> copyFile({
    required String sourcePath,
    required String targetPath,
  }) => File(sourcePath).copy(targetPath);
}
