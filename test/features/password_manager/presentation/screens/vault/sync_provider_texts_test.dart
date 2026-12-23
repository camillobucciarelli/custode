// Issue #296 T020/T021: the linked provider is the only one named, in every
// connection state and every flow of a Dropbox vault, and Google Drive keeps
// its texts.
import 'dart:async';

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:password_manager/core/theme/app_glyph.dart';
import 'package:password_manager/core/widgets/kv_icon.dart';
import 'package:password_manager/features/password_manager/domain/entities/database_record.dart';
import 'package:password_manager/features/password_manager/domain/models/cloud_storage_error.dart';
import 'package:password_manager/features/password_manager/domain/models/database_sync_mapping.dart';
import 'package:password_manager/features/password_manager/domain/models/remote_file.dart';
import 'package:password_manager/features/password_manager/domain/models/storage_account_summary.dart';
import 'package:password_manager/features/password_manager/domain/models/sync_conflict.dart';
import 'package:password_manager/features/password_manager/domain/models/sync_merge_models.dart';
import 'package:password_manager/features/password_manager/domain/repositories/database_sync_repository.dart';
import 'package:password_manager/features/password_manager/domain/services/sync_merge_policy.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/database_selection/database_selection_bloc.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/database_selection/database_selection_event.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/vault/vault_event.dart';
import 'package:password_manager/features/password_manager/presentation/utils/cloud_storage_error_presentation.dart';
import 'package:password_manager/features/password_manager/presentation/utils/sync_provider_presentation.dart';
import 'package:password_manager/features/password_manager/presentation/widgets/database/database_conflict_sheet.dart';
import 'package:password_manager/features/password_manager/presentation/widgets/database/source_option_card.dart';
import 'package:password_manager/features/password_manager/presentation/widgets/sync/sync_status_hero.dart';

import '../../coordinators/fake_database_ports.dart';
import '../../widgets/sync/sync_merge_screen_fixtures.dart';
import '../database_selection_unlock_test_utils.dart';
import 'vault_shell_test_utils.dart';

const _google = googleDriveProviderId;
const _dropbox = dropboxProviderId;
const _safe = 'Your vault is safe on this device.';
const _emptyDropbox =
    'No .kdbx files here yet. Custode sees only its own folder in Dropbox. '
    'Move your .kdbx file into that folder, then open this list again.';

/// What the user can read or hear now.
Iterable<String> _words(WidgetTester tester) sync* {
  for (final text in tester.renderObjectList<RenderParagraph>(
    find.byType(RichText),
  )) {
    yield text.text.toPlainText();
  }
  final nodes = [
    tester.binding.renderViews.first.owner!.semanticsOwner!.rootSemanticsNode!,
  ];
  while (nodes.isNotEmpty) {
    final node = nodes.removeLast();
    final data = node.getSemanticsData();
    yield* [data.label, data.value, data.hint, data.tooltip];
    node.visitChildren((child) {
      nodes.add(child);
      return true;
    });
  }
}

void _expectNoGoogle(WidgetTester tester) {
  final words = _words(tester).toList();
  expect(words, isNotEmpty);
  expect(
    words.where(
      RegExp(r'google|\bdrive\b|\bmd5\b', caseSensitive: false).hasMatch,
    ),
    isEmpty,
  );
}

/// Both providers, each with an answer to the next call.
class _Repo extends TwoProviderSyncRepository {
  /// Thrown when it is an error; a future is awaited.
  Object? answer;

  T _answer<T>(T ok) => switch (answer) {
    null => ok,
    final T value => value,
    final error => throw error,
  };

  @override
  Future<SyncNowResult> syncNow(
    String databasePath, {
    SyncConflictResolution? resolution,
    SyncConflict? shownConflict,
  }) async => answer is Future<SyncNowResult>
      ? await (answer! as Future<SyncNowResult>)
      : _answer<SyncNowResult>(const SyncNowSuccess());

  @override
  Future<List<RemoteFile>> listRemoteFiles({
    required String providerId,
    String? query,
  }) async => _answer(
    remoteFiles.where((it) => it.name.contains(query?.trim() ?? '')).toList(),
  );

  @override
  Future<Uint8List> downloadRemoteFile(
    String fileId, {
    required String providerId,
  }) async => _answer(downloadBytes);

  @override
  Future<DatabaseSyncMapping> linkDatabaseToRemote({
    required String databasePath,
    required String providerId,
    String? remoteFileId,
    String? remoteFileName,
  }) async {
    if (answer case final error?) throw error;
    return super.linkDatabaseToRemote(
      databasePath: databasePath,
      providerId: providerId,
      remoteFileId: remoteFileId,
      remoteFileName: remoteFileName,
    );
  }
}

DatabaseSyncMapping _mapping(String id, [String path = kTestDatabasePath]) =>
    DatabaseSyncMapping(
      databasePath: path,
      providerId: id,
      remoteFileId: 'r1',
      remoteFileName: 'Shared.kdbx',
      autoSyncEnabled: false,
    );

const _conflict = SyncNowConflict(
  SyncConflict(
    databasePath: kTestDatabasePath,
    remoteFileId: 'r1',
    remoteFileName: 'Shared.kdbx',
    localChecksum: 'aaaa',
    remoteChecksum: 'bbbb',
  ),
);

DatabaseRecord _record(String path) => DatabaseRecord(
  databaseId: 'db',
  displayName: 'work.kdbx',
  canonicalPath: path,
  fileHash: 'hash',
  sourceType: DatabaseSourceType.local,
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
);

/// The texts of Dropbox for each failed sync.
const _syncErrors = {
  CloudStorageErrorCode.fileTooLarge:
      'This vault is too large to sync with Dropbox. $_safe',
  CloudStorageErrorCode.storageFull:
      'Your Dropbox is full. $_safe Free some space there, then try again.',
  CloudStorageErrorCode.rateLimited: 'Dropbox is busy. $_safe Try again later.',
  CloudStorageErrorCode.timeout:
      'Dropbox took too long to answer. $_safe Try again.',
  CloudStorageErrorCode.serverFailure:
      'Dropbox is temporarily unavailable. $_safe Try again later.',
  CloudStorageErrorCode.conflict:
      'The file changed in Dropbox in the meantime. $_safe Sync again to '
      'compare the two versions.',
  CloudStorageErrorCode.notFound:
      "The file is no longer in Custode's Dropbox folder. $_safe",
  CloudStorageErrorCode.unknown:
      'Something went wrong with Dropbox. $_safe Try again.',
};

void main() {
  final dropbox = syncProviderById(_dropbox);

  setUpAll(() async {
    await (FontLoader(
      'Caprasimo',
    )..addFont(rootBundle.load('assets/fonts/Caprasimo-Regular.ttf'))).load();
    await (FontLoader('Figtree')
          ..addFont(rootBundle.load('assets/fonts/Figtree-Regular.ttf'))
          ..addFont(rootBundle.load('assets/fonts/Figtree-SemiBold.ttf'))
          ..addFont(rootBundle.load('assets/fonts/Figtree-Bold.ttf')))
        .load();
  });
  tearDown(resetVaultShellTestDi);

  Future<void> size(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  Future<void> openSync(WidgetTester tester, _Repo repo) async {
    await size(tester);
    await tester.pumpWidget(
      await pumpableVaultShell(databaseSyncRepository: repo),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sync'));
    await tester.pumpAndSettle();
  }

  Future<void> choose(WidgetTester tester, String id) async {
    await tester.tap(
      find.widgetWithText(SourceOptionCard, syncProviderById(id).name),
    );
    await pumpFrames(tester);
  }

  Future<void> syncNow(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Sync now'));
    await pumpFrames(tester);
  }

  /// [texts] are shown, and with Dropbox nothing names the other provider.
  void expectState(WidgetTester tester, String id, List<String> texts) {
    for (final text in texts) {
      expect(find.text(text), findsWidgets, reason: text);
    }
    if (id == _dropbox) {
      _expectNoGoogle(tester);
    } else {
      expect(
        find.descendant(
          of: find.byType(SyncStatusHero),
          matching: find.textContaining('Dropbox'),
        ),
        findsNothing,
      );
    }
  }

  for (final id in [_google, _dropbox]) {
    final isGoogle = id == _google;
    final name = isGoogle ? 'Google Drive' : 'Dropbox';

    _Repo linked() => _Repo()
      ..connectedProviderIds.add(id)
      ..mappings[kTestDatabasePath] = _mapping(id);

    group(name, () {
      testWidgets('connected and unlinked', (tester) async {
        await openSync(tester, _Repo()..connectedProviderIds.add(id));
        await choose(tester, id);
        await tester.pumpAndSettle();
        expectState(tester, id, [
          'Create a new file on $name',
          isGoogle ? 'In My Drive root' : "In Custode's Dropbox folder",
          isGoogle
              ? 'Browse your Google Drive files'
              : "Browse Custode's Dropbox folder",
        ]);
      });

      testWidgets('linked: idle, syncing, synced', (tester) async {
        final repo = linked();
        await openSync(tester, repo);
        expectState(tester, id, ['Up to date', name, 'Shared.kdbx']);

        final running = Completer<SyncNowResult>();
        repo.answer = running.future;
        await syncNow(tester);
        expectState(tester, id, [
          'Comparing checksums with ${isGoogle ? 'Drive' : 'Dropbox'}',
        ]);

        running.complete(const SyncNowSuccess());
        await tester.pumpAndSettle();
        expectState(tester, id, [
          'Up to date',
          'Synced with ${isGoogle ? 'Drive' : 'Dropbox'}',
        ]);

        await tester.tap(find.byTooltip('Unlink'));
        await tester.pumpAndSettle();
        expect(
          find.text(
            'Database unlinked from ${isGoogle ? 'Drive' : 'Dropbox'}.',
          ),
          findsOneWidget,
        );
      });

      testWidgets('offline', (tester) async {
        final repo = linked()
          ..answer = const CloudStorageException(
            CloudStorageErrorCode.networkUnavailable,
          );
        await openSync(tester, repo);
        await syncNow(tester);
        expectState(tester, id, ['Waiting for a connection', 'Retry now']);
      });

      testWidgets('access withdrawn', (tester) async {
        final repo = linked()
          ..answer = const CloudStorageException(
            CloudStorageErrorCode.authorizationRequired,
          );
        await openSync(tester, repo);
        await syncNow(tester);
        expectState(tester, id, [
          'Reconnect $name',
          isGoogle
              ? 'Google authorization expired. Reconnect Google Drive to '
                    'continue.'
              : 'Custode no longer has access to Dropbox. $_safe Reconnect '
                    'Dropbox to continue.',
          'Reconnect',
        ]);
      });

      testWidgets('conflict', (tester) async {
        final repo = linked()..answer = _conflict;
        await openSync(tester, repo);
        await syncNow(tester);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Technical details'));
        await tester.pumpAndSettle();
        expectState(tester, id, [
          isGoogle
              ? 'This device and "Shared.kdbx" on Drive were both edited since '
                    'the last sync. Pick which one to keep — the other is not '
                    'deleted, it stays as a Drive revision.'
              : 'This device and "Shared.kdbx" on Dropbox were both edited '
                    'since the last sync. Pick which one to keep, or review '
                    'them field by field.',
          isGoogle ? 'Drive' : 'Dropbox',
          isGoogle ? 'metadata-md5' : 'metadata-content-hash',
        ]);

        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(find.byType(SyncStatusHero), findsOneWidget);
        expectState(tester, id, const []);
      });

      testWidgets('the list to link from', (tester) async {
        final repo = _Repo()..connectedProviderIds.add(id);
        await openSync(tester, repo);
        await choose(tester, id);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Pick an existing .kdbx'));
        await tester.pumpAndSettle();
        final title = 'Link to a ${isGoogle ? 'Drive' : 'Dropbox'} file';
        expectState(tester, id, [
          title,
          isGoogle ? 'No .kdbx files found.' : _emptyDropbox,
        ]);

        // A search that finds nothing says nothing about the folder.
        await tester.enterText(find.byType(TextField).last, 'x');
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpAndSettle();
        expectState(tester, id, [title, 'No .kdbx files found.']);

        repo.answer = const CloudStorageException(
          CloudStorageErrorCode.rateLimited,
        );
        await tester.enterText(find.byType(TextField).last, 'xy');
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpAndSettle();
        expectState(tester, id, [
          'Unable to connect to $name',
          isGoogle
              ? 'Unable to load remote Drive files.'
              : _syncErrors[CloudStorageErrorCode.rateLimited]!,
        ]);
        expect(find.bySemanticsLabel('Retry $name connection'), findsOneWidget);
      });

      testWidgets('a failed first upload', (tester) async {
        final repo = _Repo()..connectedProviderIds.add(id);
        await openSync(tester, repo);
        await choose(tester, id);
        await tester.pumpAndSettle();
        repo.answer = const CloudStorageException(
          CloudStorageErrorCode.conflict,
        );
        await tester.tap(find.text('Create a new file on $name'));
        await tester.pumpAndSettle();
        expectState(tester, id, [
          isGoogle
              ? 'Unable to link current database.'
              : 'A file with this name already exists in Dropbox, and it was '
                    'not replaced. $_safe Pick that file, or rename this '
                    'vault and try again.',
        ]);
      });
    });
  }

  testWidgets('a Dropbox sign-in names only Dropbox', (tester) async {
    final repo = _Repo();
    await openSync(tester, repo);
    await choose(tester, _dropbox);
    expectState(tester, _dropbox, ['Open browser again', 'Cancel']);
    expect(find.textContaining('Waiting for Dropbox'), findsOneWidget);
  });

  testWidgets('a Dropbox vault in a build without Dropbox', (tester) async {
    final repo = _Repo()
      ..availableProviderIds = {_google}
      ..mappings[kTestDatabasePath] = _mapping(_dropbox);
    await openSync(tester, repo);
    expectState(tester, _dropbox, [
      'Dropbox is not available',
      'This version of Custode cannot sync with Dropbox. $_safe',
    ]);
  });

  for (final MapEntry(key: code, value: text) in _syncErrors.entries) {
    testWidgets('a sync that fails with ${code.name}', (tester) async {
      final repo = _Repo()
        ..connectedProviderIds.add(_dropbox)
        ..mappings[kTestDatabasePath] = _mapping(_dropbox)
        ..answer = CloudStorageException(code);
      await openSync(tester, repo);
      await syncNow(tester);
      expectState(tester, _dropbox, ['Problem with Dropbox', text]);

      // The card still says it once the message is gone and the user
      // comes back.
      ScaffoldMessenger.of(tester.element(find.byType(SyncStatusHero)))
          .removeCurrentSnackBar();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Health'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Sync'));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(SyncStatusHero),
          matching: find.text(text),
        ),
        findsOneWidget,
      );
      expect(find.text('Reconnect'), findsNothing);

      repo.answer = null;
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expectState(tester, _dropbox, ['Up to date']);
    });
  }

  testWidgets('Google Drive keeps its error card', (tester) async {
    final repo = _Repo()
      ..connectedProviderIds.add(_google)
      ..mappings[kTestDatabasePath] = _mapping(_google)
      ..answer = const CloudStorageException(CloudStorageErrorCode.rateLimited);
    await openSync(tester, repo);
    await syncNow(tester);
    expectState(tester, _google, [
      'Unable to sync with Google Drive.',
      'Reconnect Google Drive',
      'Sync is paused, nothing was lost. Sign in again to resume uploading '
          'changes.',
      'Reconnect',
    ]);
    expect(find.text('Try again'), findsNothing);
  });

  test('every error of Dropbox has a text that shows nothing of its own', () {
    for (final (vaultIsHere, creating) in [
      (true, false),
      (true, true),
      (false, false),
      (false, true),
    ]) {
      String say(Object error) => cloudErrorMessage(
        error,
        dropbox,
        vaultIsHere: vaultIsHere,
        creating: creating,
      );
      for (final code in CloudStorageErrorCode.values) {
        final text = say(CloudStorageException(code));
        expect(text, isNot(matches(RegExp('google|drive|cloud_storage'))));
        expect(
          text.contains(_safe),
          vaultIsHere && code != CloudStorageErrorCode.cancelled,
          reason: code.name,
        );
      }
      expect(
        say(Exception('token abc for me@example.com in /tmp/a.kdbx')),
        say(const CloudStorageException(CloudStorageErrorCode.unknown)),
      );
    }
  });

  test('a text shown before any choice names every provider of the build', () {
    expect(databaseSourceNames(const {_google}), 'this device or Google Drive');
    expect(
      databaseSourceNames(const {_google, _dropbox}),
      'this device, Google Drive or Dropbox',
    );
    expect(databaseSourceNames(const {}), 'this device');
  });

  group('outside the vault', () {
    const path = '/tmp/work.kdbx';

    testWidgets('welcome and Add a database name both providers', (
      tester,
    ) async {
      await size(tester);
      final welcome = await pumpableSelectionScreen(syncRepository: _Repo());
      await tester.pumpWidget(welcome.widget);
      await tester.pumpAndSettle();
      expect(
        _words(tester),
        contains(
          contains(
            'Choose a .kdbx file from this device, Google Drive or Dropbox',
          ),
        ),
      );

      await resetDatabaseTestDi();
      final list = await pumpableSelectionScreen(
        syncRepository: _Repo(),
        records: [_record(path)],
        existingPaths: {path},
      );
      await tester.pumpWidget(
        KeyedSubtree(key: UniqueKey(), child: list.widget),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Add database'));
      await tester.pumpAndSettle();
      expect(
        find.text('From this device, Google Drive or Dropbox'),
        findsOneWidget,
      );
    });

    testWidgets('the list, the file picker and the download name Dropbox', (
      tester,
    ) async {
      await size(tester);
      final repo = _Repo()
        ..connectedProviderIds.add(_dropbox)
        ..account = const StorageAccountSummary(
          displayLabel: 'Dropbox account',
          email: 'me@example.com',
        )
        ..mappings[path] = _mapping(_dropbox, path);
      final result = await pumpableSelectionScreen(
        syncRepository: repo,
        records: [_record(path)],
        existingPaths: {path},
      );
      await tester.pumpWidget(result.widget);
      await tester.pumpAndSettle();
      expect(find.text('Dropbox · me@example.com'), findsOneWidget);
      _expectNoGoogle(tester);

      Future<void> openPicker() async {
        await tester.tap(find.byTooltip('Add database'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Open a database'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(SourceOptionCard, 'Dropbox'));
        await tester.pumpAndSettle();
      }

      await openPicker();
      expect(find.text('Dropbox account'), findsOneWidget);
      expect(find.text(_emptyDropbox), findsOneWidget);
      _expectNoGoogle(tester);
      await tester.enterText(find.byType(TextField).last, 'x');
      await tester.pumpAndSettle();
      expect(find.text(_emptyDropbox), findsNothing);
      _expectNoGoogle(tester);

      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      repo.answer = const CloudStorageException(
        CloudStorageErrorCode.networkUnavailable,
      );
      await openPicker();
      // The vault is only in Dropbox: nothing is said to be on this device.
      const offline =
          'Unable to reach Dropbox. Check your connection and try again.';
      expect(find.text(offline), findsOneWidget);
      _expectNoGoogle(tester);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      tester
          .element(find.byType(Scaffold).first)
          .read<DatabaseSelectionBloc>()
          .add(
            const SelectDriveDatabase(
              remoteProviderId: _dropbox,
              remoteFileId: 'r2',
              remoteFileName: 'Family.kdbx',
            ),
          );
      await tester.pump();
      await tester.pump();
      _expectNoGoogle(tester);
      await tester.pumpAndSettle();
      expect(find.text(offline), findsOneWidget);
    });

    testWidgets('the download names Dropbox while it runs', (tester) async {
      final repo = _HangingDownload();
      final result = await pumpableSelectionScreen(syncRepository: repo);
      await tester.pumpWidget(result.widget);
      await tester.pumpAndSettle();
      tester
          .element(find.byType(Scaffold).first)
          .read<DatabaseSelectionBloc>()
          .add(
            const SelectDriveDatabase(
              remoteProviderId: _dropbox,
              remoteFileId: 'r2',
              remoteFileName: 'Family.kdbx',
            ),
          );
      await tester.pump();
      await tester.pump();
      expect(find.text('Downloading from Dropbox…'), findsOneWidget);
      repo.download.complete(Uint8List(0));
      await tester.pumpAndSettle();
    });

    testWidgets('a vault created here whose upload fails', (tester) async {
      await size(tester);
      final repo = _Repo()
        ..connectedProviderIds.add(_dropbox)
        ..answer = const CloudStorageException(CloudStorageErrorCode.conflict);
      final result = await pumpableSelectionScreen(
        syncRepository: repo,
        fakeCreate: true,
      );
      await tester.pumpWidget(result.widget);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Create new database'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Dropbox'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      for (final field in [0, 1]) {
        await tester.enterText(find.byType(TextFormField).at(field), 'pw-test');
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('Create database'));
      await tester.pumpAndSettle();
      expect(
        find.text(
          'Database created on this device. It could not be uploaded to '
          'Dropbox. A file with this name already exists in Dropbox, and it '
          'was not replaced. Pick that file, or rename this vault and try '
          'again. You can link it from Sync.',
        ),
        findsOneWidget,
      );
      _expectNoGoogle(tester);
    });

    testWidgets('unlock and the missing file', (tester) async {
      await size(tester);
      final result = await pumpableUnlockScreen(
        databasePath: path,
        records: [_record(path)],
      );
      final harness = result.harness;
      harness.syncRepository.mappings[path] = _mapping(_dropbox, path);
      Widget app() => BlocProvider<DatabaseSelectionBloc>(
        key: UniqueKey(),
        create: (_) => DatabaseSelectionBloc(
          databaseSessionCoordinator: harness.coordinator,
        ),
        child: result.widget,
      );
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      expect(find.text('Dropbox'), findsOneWidget);
      _expectNoGoogle(tester);

      harness.fileRepository
        ..existingPaths.remove(path)
        ..stageError = const CloudStorageException(
          CloudStorageErrorCode.notFound,
        );
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await tester.tap(find.text('Download again from Dropbox'));
      await tester.pumpAndSettle();
      expect(
        find.text("The file is no longer in Custode's Dropbox folder."),
        findsOneWidget,
      );
      _expectNoGoogle(tester);
    });

    testWidgets('the duplicate sheet', (tester) async {
      await size(tester);
      await tester.pumpWidget(
        pumpableSheetHost(
          onOpen: (context) => showDatabaseConflictSheet(
            context,
            importedName: 'Personal.kdbx',
            importedProviderId: _dropbox,
            existingName: 'Personal.kdbx',
            existingProviderId: null,
            recommendExisting: false,
            allowReplace: true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('(Dropbox)'), findsOneWidget);
      _expectNoGoogle(tester);
    });

    testWidgets('the password change', (tester) async {
      await size(tester);
      await tester.pumpWidget(
        await pumpableVaultShell(
          databaseSyncRepository: _Repo()
            ..connectedProviderIds.add(_dropbox)
            ..mappings[kTestDatabasePath] = _mapping(_dropbox),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Change master password'));
      await tester.pumpAndSettle();
      for (final (field, text) in ['old-pw', 'new-pw-1', 'new-pw-1'].indexed) {
        await tester.enterText(find.byType(TextField).at(field), text);
      }
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save changes'));
      await tester.pumpAndSettle();
      expect(
        find.text('Biometric protection · Dropbox link · entries'),
        findsOneWidget,
      );
      _expectNoGoogle(tester);
    });
  });

  group('the merge review of a Dropbox vault', () {
    Future<MergeScreenHarness> review(WidgetTester tester) async {
      await setMergeTestSize(tester, const Size(1200, 1600));
      final harness = MergeScreenHarness();
      addTearDown(harness.dispose);
      await tester.pumpWidget(harness.app());
      harness.bloc.add(const CloudProviderSelected(_dropbox));
      await harness.startReview(tester);
      return harness;
    }

    testWidgets('its decisions, their detail and the summary', (tester) async {
      final harness = await review(tester);
      expect(find.textContaining('Your vault and Dropbox stay'), findsOne);
      _expectNoGoogle(tester);
      for (final decision in harness.bloc.state.mergeReview!.decisions) {
        for (final choice in MergeChoice.values) {
          harness.bloc.add(
            UpdateSyncMergeDecision(
              decisionId: decision.decisionId,
              choice: choice,
            ),
          );
          await tester.pumpAndSettle();
          _expectNoGoogle(tester);
        }
      }
      expect(find.textContaining('Dropbox.'), findsWidgets);

      await tester.tap(find.text('Merge and sync'));
      await tester.pumpAndSettle();
      expect(find.text('Merge complete'), findsOneWidget);
      _expectNoGoogle(tester);
    });

    testWidgets('its detail pane', (tester) async {
      await review(tester);
      final rows = find.byWidgetPredicate(
        (it) => it is KvIcon && it.glyph == AppGlyph.chevronRight,
      );
      expect(rows, findsWidgets);
      var sides = 0;
      for (var i = 0; i < rows.evaluate().length; i++) {
        await tester.tap(rows.at(i));
        await tester.pumpAndSettle();
        sides += find.text('Dropbox').evaluate().length;
        _expectNoGoogle(tester);
      }
      // A deletion has no sides to pick.
      expect(sides, 2);
    });

    for (final code in MergeFailureCode.values) {
      testWidgets('${code.name}, with and without a local write', (
        tester,
      ) async {
        for (final written in [false, true]) {
          final harness = await review(tester);
          harness.bloc.add(
            const ApplySyncMergeShortcut(MergeShortcut.preferLocal),
          );
          await tester.pumpAndSettle();
          harness.port.commitOutcome = MergeRejected(
            code,
            localCommitCompleted: written,
          );
          await tester.tap(find.text('Merge and sync'));
          await tester.pumpAndSettle();
          expect(find.text('Merge and sync'), findsNothing);
          _expectNoGoogle(tester);
          await tester.pumpWidget(const SizedBox());
        }
      });
    }
  });
}

class _HangingDownload extends TwoProviderSyncRepository {
  final download = Completer<Uint8List>();

  @override
  Future<Uint8List> downloadRemoteFile(
    String fileId, {
    required String providerId,
  }) => download.future;
}
