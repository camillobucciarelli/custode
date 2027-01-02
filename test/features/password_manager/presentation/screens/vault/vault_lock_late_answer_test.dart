import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
// ignore: implementation_imports
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:password_manager/core/widgets/app_cover.dart';
import 'package:password_manager/core/utils/mobile_file_storage.dart';
import 'package:password_manager/features/password_manager/data/datasources/biometric_data_source.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_autofill_cache.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_save_service.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_passkey_approval_service.dart';
import 'package:password_manager/features/password_manager/domain/models/database_sync_mapping.dart';
import 'package:password_manager/features/password_manager/domain/repositories/database_file_repository.dart';
import 'package:password_manager/features/password_manager/domain/repositories/database_sync_repository.dart';
import 'package:password_manager/features/password_manager/domain/repositories/menu_bar_port.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/database_selection/database_selection_bloc.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/database_unlock/database_unlock_bloc.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/vault/vault_bloc.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/vault/vault_event.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/database_session_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/vault_session_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/screens/database_unlock_screen.dart';
import 'package:password_manager/features/password_manager/presentation/screens/vault_screen.dart';
import 'package:password_manager/features/password_manager/presentation/widgets/internal_key_file_manager_sheet.dart';
import 'package:password_manager/injection_container.dart' as di;
import 'package:shared_preferences/shared_preferences.dart';

import 'vault_navigation_fixture.dart';
import 'vault_shell_test_utils.dart';

const _notice = 'Vault locked: nothing was exported.';

/// An answer to an OS picker, which sits above the cover, that arrives when the
/// vault should no longer give one: after a lock of any kind, or once one is
/// due.
void main() {
  late _Picker picker;
  late _Copies copies;
  late FilePickerPlatform originalPicker;
  late _Session session;
  // How far the wall clock is ahead of the timers: time spent asleep.
  var asleep = Duration.zero;

  setUp(() {
    originalPicker = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker = _Picker();
    IOOverrides.global = _VaultFilesExist();
  });

  tearDown(() async {
    IOOverrides.global = null;
    FilePickerPlatform.instance = originalPicker;
    asleep = Duration.zero;
    debugLockOverlayNowOverride = DateTime.now;
    await resetVaultShellTestDi();
  });

  Future<void> pumpShell(
    WidgetTester tester, {
    int? timeout = 60,
    DatabaseSyncRepository? sync,
    DesktopPasskeyApprovalService? approvals,
  }) async {
    tester.view.physicalSize = const Size(500, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    debugLockOverlayNowOverride = () => tester.binding.clock.now().add(asleep);
    final selection = DatabaseSelectionBloc(
      databaseSessionCoordinator: _NoCalls(),
    );
    addTearDown(selection.close);
    final shell = await pumpableVaultShell(
      vaultSessionCoordinator: session = _Session(timeout),
      vaultKdbxService: NavigationFixtureVaultKdbxService(),
      databaseSyncRepository: sync,
      passkeyApprovalService: approvals,
    );
    di.sl.registerSingleton<DatabaseFileRepository>(copies = _Copies());
    await tester.pumpWidget(
      BlocProvider<DatabaseSelectionBloc>.value(value: selection, child: shell),
    );
    di.sl.registerFactoryParam<DatabaseUnlockBloc, String, void>(
      (path, _) => DatabaseUnlockBloc(
        databasePath: path,
        biometricDataSource: di.sl<BiometricDataSource>(),
        databaseSessionCoordinator: _PasswordForm(),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> openBackups(WidgetTester tester, String row) async {
    await tester.tap(find.text('Settings').last);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Backups & import'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Backups & import'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(row));
    await tester.pumpAndSettle();
  }

  Future<void> openKeyManagerExport(WidgetTester tester) async {
    unawaited(
      showInternalKeyFileManagerSheet(
        tester.element(find.text('Gmail').first),
        listKeyFiles: ({required String subdirectory}) async => [
          AppStorageFileEntry(
            name: 'a.key',
            path: '/keys/a.key',
            sizeBytes: 1,
            modifiedAt: DateTime(2026),
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export'));
    await tester.pumpAndSettle();
  }

  Future<void> answer(WidgetTester tester) async {
    picker.saved.complete('/out/copy');
    await tester.pumpAndSettle();
  }

  void fullLock(WidgetTester tester) {
    di.sl<MenuBarPort>().initialize();
    unawaited(
      tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'dev.camillobucciarelli.custode/menu_bar',
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('lockVault'),
        ),
        (_) {},
      ),
    );
  }

  final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);
  final exports = <String, Future<void> Function(WidgetTester)>{
    'database': (t) => openBackups(t, 'Export the database'),
    'key file': (t) => openBackups(t, 'Export the key file'),
    'managed key file': openKeyManagerExport,
  };

  for (final MapEntry(key: name, value: start) in exports.entries) {
    testWidgets('$name export goes through while unlocked', (tester) async {
      await pumpShell(tester);
      await start(tester);
      await answer(tester);

      expect(copies.targets, hasLength(1));
    }, variant: macOS);

    testWidgets('$name export is dropped after a full lock', (tester) async {
      await pumpShell(tester);
      await start(tester);
      fullLock(tester);
      await tester.pumpAndSettle();
      await answer(tester);

      expect(copies.targets, isEmpty);
      expect(find.text(_notice), findsWidgets);
    }, variant: macOS);

    testWidgets('$name export answered on wake, before any tick, is dropped', (
      tester,
    ) async {
      await pumpShell(tester);
      await start(tester);
      asleep = const Duration(hours: 8);
      await answer(tester);

      expect(copies.targets, isEmpty);
    }, variant: macOS);
  }

  // With `Never` nothing counts down, and the resume locks after 15 minutes.
  for (final (minutes, copied) in [(16, 0), (14, 1)]) {
    testWidgets('Never: an export answered before the resume, $minutes '
        'minutes after leaving', (tester) async {
      await pumpShell(tester, timeout: null);
      await openBackups(tester, 'Export the database');
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      asleep = Duration(minutes: minutes);
      await answer(tester);

      expect(copies.targets, hasLength(copied));
    }, variant: macOS);
  }

  Future<void> rename(WidgetTester tester) async {
    await tester.tap(find.text('Settings').last);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Rename database'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Rename database'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField).last, 'renamed');
    await tester.tap(find.widgetWithText(FilledButton, 'Rename'));
    await tester.pump();
  }

  Future<void> renamed(WidgetTester tester) async {
    session.renaming.complete(_renamedResult);
    await tester.pumpAndSettle();
  }

  String unlockPath(WidgetTester tester) => tester
      .widget<DatabaseUnlockScreen>(find.byType(DatabaseUnlockScreen))
      .databasePath;

  testWidgets('a rename opens the renamed vault', (tester) async {
    await pumpShell(tester);
    await rename(tester);
    await renamed(tester);

    expect(
      tester.widget<VaultScreen>(find.byType(VaultScreen)).databasePath,
      '/tmp/renamed.kdbx',
    );
    expect(session.locked, isEmpty);
  }, variant: macOS);

  testWidgets('a rename that ends after the soft lock asks to unlock', (
    tester,
  ) async {
    await pumpShell(tester);
    await rename(tester);
    await tester.pump(const Duration(seconds: 61));
    await renamed(tester);

    expect(find.byType(VaultScreen), findsNothing);
    expect(unlockPath(tester), '/tmp/renamed.kdbx');
    expect(session.locked, ['/tmp/renamed.kdbx']);
  }, variant: macOS);

  testWidgets('a rename that ends when a lock is due asks to unlock', (
    tester,
  ) async {
    await pumpShell(tester);
    await rename(tester);
    asleep = const Duration(hours: 8);
    await renamed(tester);

    expect(find.byType(VaultScreen), findsNothing);
    expect(unlockPath(tester), '/tmp/renamed.kdbx');
  }, variant: macOS);

  testWidgets('a full lock waits for the rename and asks for the new file', (
    tester,
  ) async {
    await pumpShell(tester);
    await rename(tester);
    fullLock(tester);
    await tester.pump();
    // The secret does not wait.
    expect(session.locked, ['/tmp/vault_shell_test.kdbx']);
    await renamed(tester);

    expect(find.byType(VaultScreen), findsNothing);
    expect(unlockPath(tester), '/tmp/renamed.kdbx');
  }, variant: macOS);

  testWidgets('a full lock with a rename pending forgets the login waiting in '
      'the browser, and takes none in', (tester) async {
    final approvals = DesktopPasskeyApprovalService();
    await pumpShell(tester, approvals: approvals);
    final saves = DesktopBrowserSaveService(
      mapper: const DesktopBrowserAutofillMetadataMapper(),
      sharedPreferences: await SharedPreferences.getInstance(),
      locked: approvals.lockedListenable,
      lockCheck: () => approvals.lockedNow,
    );
    var writes = 0;
    saves.bind(
      databasePath: '/tmp/vault_shell_test.kdbx',
      vault: (
        entries: const [],
        loadEntries: () async => const [],
        write:
            ({
              required entryId,
              required origin,
              required username,
              required password,
              required isAgreed,
              required isOpen,
            }) async {
              writes++;
              return true;
            },
      ),
    );
    addTearDown(saves.unbind);
    String? capture() => saves.capture(
      origin: 'https://example.com',
      username: 'alice',
      password: 'typed',
      isNewPassword: false,
    );
    final id = capture()!;
    await rename(tester);
    fullLock(tester);
    await tester.pump();

    expect(approvals.locked, isTrue);
    expect(saves.pendingCount, 0);
    expect(capture(), isNull);
    await renamed(tester);

    // The shell is gone and no new one is there yet.
    expect(unlockPath(tester), '/tmp/renamed.kdbx');
    expect(capture(), isNull);
    expect(
      await saves.accept(
        id,
        origin: 'https://example.com',
        kind: BrowserSaveKind.save,
      ),
      BrowserSaveResult.gone,
    );
    expect(writes, 0);
  }, variant: macOS);

  Finder underCover(WidgetTester tester) => find.text('Gmail').hitTestable();

  // A handler that does not end keeps the bloc's decrypted state, so only the
  // cover hides it.
  for (final withRename in [true, false]) {
    testWidgets('a full lock covers the vault at once, with a busy handler '
        '(rename pending: $withRename)', (tester) async {
      final sync = _HangingSync();
      await pumpShell(tester, sync: sync);
      expect(underCover(tester), findsWidgets);
      final bloc = tester.element(find.text('Gmail').first).read<VaultBloc>();
      if (withRename) {
        await rename(tester);
        await tester.tap(find.text('Vault').last);
        await tester.pumpAndSettle();
      }
      final row = tester.getCenter(find.text('Gmail').first);
      bloc.add(const ToggleCurrentDatabaseAutoSync(true));
      await tester.pump();
      session.lockGate = Completer<void>();
      fullLock(tester);
      // One frame takes the menu bar's call, the next one draws.
      await tester.pump();
      await tester.pump();

      expect(
        AppCover.of(tester.element(find.byType(VaultScreen))).blocks,
        true,
      );
      expect(underCover(tester), findsNothing);
      await tester.tapAt(row);
      await tester.pump(const Duration(seconds: 1));
      expect(underCover(tester), findsNothing);
      // Coming and going does not take the cover down.
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
        await tester.pump();
      }
      expect(find.byType(PrivacyOverlay), findsOneWidget);

      session.lockGate!.complete();
      if (withRename) session.renaming.complete(_renamedResult);
      await tester.pumpAndSettle();

      expect(find.byType(DatabaseUnlockScreen).hitTestable(), findsOneWidget);
      expect(find.byType(PrivacyOverlay), findsNothing);
      sync.gate.complete();
      await tester.pumpAndSettle();
    }, variant: macOS);
  }

  testWidgets('a rename that never ends does not keep the unlock screen away', (
    tester,
  ) async {
    await pumpShell(tester);
    await rename(tester);
    fullLock(tester);
    await tester.pump();
    await tester.pump(
      VaultSessionCoordinator.settingsChangeWait - const Duration(seconds: 1),
    );
    expect(find.byType(DatabaseUnlockScreen), findsNothing);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();

    expect(unlockPath(tester), '/tmp/vault_shell_test.kdbx');
    expect(find.byType(PrivacyOverlay), findsNothing);
  }, variant: macOS);

  // The shell gives up on the whole cleanup a little after the coordinator
  // gives up on a change.
  const leaveLimit = Duration(seconds: 40);
  const warning = 'may not have been removed';

  testWidgets('a lock cleanup that never returns still reaches the unlock '
      'screen', (tester) async {
    await pumpShell(tester);
    session.lockGate = Completer<void>();
    fullLock(tester);
    await tester.pump(leaveLimit - const Duration(seconds: 1));
    expect(find.byType(DatabaseUnlockScreen), findsNothing);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();

    expect(unlockPath(tester), '/tmp/vault_shell_test.kdbx');
    expect(find.textContaining(warning), findsWidgets);
    expect(find.byType(PrivacyOverlay), findsNothing);
  }, variant: macOS);

  testWidgets('a lock says what it is doing', (tester) async {
    final semantics = tester.ensureSemantics();
    await pumpShell(tester);
    session.lockGate = Completer<void>();
    fullLock(tester);
    await tester.pump();
    await tester.pump();

    expect(find.text('Locking the vault…'), findsOneWidget);
    expect(find.bySemanticsLabel('Locking the vault…'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('backgrounded')), findsNothing);
    session.lockGate!.complete();
    await tester.pumpAndSettle();
    semantics.dispose();
  }, variant: macOS);

  testWidgets('a close covers the vault, says so, and gives up on a cleanup '
      'that never returns', (tester) async {
    await pumpShell(tester);
    session.closeGate = Completer<void>();
    await tester.tap(find.text('Settings').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Close database'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Close database'));
    // The vault beneath spins: it never settles.
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(find.text('Closing the database…'), findsOneWidget);
    expect(find.text('Rename database').hitTestable(), findsNothing);
    await tester.pump(leaveLimit - const Duration(seconds: 1));
    // The selection screen spins too, without its database list.
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));

    expect(find.byType(VaultScreen), findsNothing);
    expect(find.byType(PrivacyOverlay), findsNothing);
    expect(find.textContaining(warning), findsWidgets);
  }, variant: macOS);

  testWidgets('a rename that lands after the lock gave up moves the unlock '
      'screen to the new file', (tester) async {
    await pumpShell(tester);
    await rename(tester);
    fullLock(tester);
    await tester.pump();
    await tester.pump(VaultSessionCoordinator.settingsChangeWait);
    await tester.pumpAndSettle();
    expect(unlockPath(tester), '/tmp/vault_shell_test.kdbx');

    final field = find.byType(TextField).first;
    await tester.enterText(field, 'half typed');
    DatabaseUnlockBloc bloc() =>
        tester.element(field).read<DatabaseUnlockBloc>();
    final before = bloc();

    await renamed(tester);

    expect(unlockPath(tester), '/tmp/renamed.kdbx');
    // The same screen, not a new one: nothing asks or is typed again.
    expect(bloc(), same(before));
    expect(before.state.databasePath, '/tmp/renamed.kdbx');
    expect(tester.widget<TextField>(field).controller!.text, 'half typed');
  }, variant: macOS);

  testWidgets('a lock that could not clear autofill still waits for the '
      'rename', (tester) async {
    await pumpShell(tester);
    await rename(tester);
    session.failLock = true;
    fullLock(tester);
    await tester.pump();
    await renamed(tester);

    expect(unlockPath(tester), '/tmp/renamed.kdbx');
    expect(find.textContaining('may not have been removed'), findsWidgets);
  }, variant: macOS);

  testWidgets('a full lock during a rename that fails keeps the old file', (
    tester,
  ) async {
    await pumpShell(tester);
    await rename(tester);
    fullLock(tester);
    await tester.pump();
    session.renaming.completeError(Exception('taken'));
    await tester.pumpAndSettle();

    expect(find.byType(VaultScreen), findsNothing);
    expect(unlockPath(tester), '/tmp/vault_shell_test.kdbx');
  }, variant: macOS);

  testWidgets('a phone back after too long drops an export answered before it '
      'resumes', (tester) async {
    await pumpShell(tester);
    await openBackups(tester, 'Export the database');
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    asleep = const Duration(minutes: 2);
    await answer(tester);

    expect(copies.targets, isEmpty);
  });

  testWidgets('a phone back in time keeps its export', (tester) async {
    await pumpShell(tester);
    await openBackups(tester, 'Export the database');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    asleep = const Duration(seconds: 30);
    await answer(tester);

    expect(copies.targets, hasLength(1));
  });

  testWidgets('reopening the vault keeps the countdown and the lock', (
    tester,
  ) async {
    await pumpShell(tester);
    final bloc = tester.element(find.text('Gmail').first).read<VaultBloc>();
    await tester.pump(const Duration(seconds: 30));
    bloc.add(const InitializeVault());
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 30));
    final lockText = find.textContaining(
      'is still open in memory',
      skipOffstage: false,
    );
    expect(lockText, findsOneWidget);

    bloc.add(const InitializeVault());
    await tester.pumpAndSettle();
    expect(lockText, findsOneWidget);
  }, variant: macOS);
}

const _renamedResult = DatabaseSettingsUpdateResult(
  databasePath: '/tmp/renamed.kdbx',
  passwordChanged: false,
);

class _HangingSync implements DatabaseSyncRepository {
  final gate = Completer<void>();

  @override
  Set<String> get availableProviderIds => const {'google_drive'};

  @override
  Future<bool> isConnected({required String providerId}) async => false;

  @override
  Future<DatabaseSyncMapping?> getMapping(String path) async => null;

  @override
  Future<void> setAutoSync(String path, bool enabled) => gate.future;

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Picker extends FilePickerPlatform {
  // Made when asked: one made in setUp would answer outside the fake clock.
  late Completer<String?> saved;

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) => (saved = Completer<String?>()).future;
}

class _Copies implements DatabaseFileRepository {
  final targets = <String>[];

  @override
  Future<void> copyFile({
    required String sourcePath,
    required String targetPath,
  }) async => targets.add(targetPath);

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

base class _VaultFilesExist extends IOOverrides {
  @override
  // Only the vault's own files: assets must still be read for real.
  File createFile(String path) =>
      path.startsWith('/keys/') || path.endsWith('.kdbx')
      ? _ExistingFile(path)
      : super.createFile(path);
}

class _ExistingFile implements File {
  _ExistingFile(this.path);

  @override
  final String path;

  @override
  Future<bool> exists() async => true;

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Session implements VaultSessionCoordinator {
  _Session(this.timeout);

  final int? timeout;

  final locked = <String>[];
  bool failLock = false;
  Completer<void>? closeGate;

  @override
  Future<void> changeDatabase({required String currentDatabasePath}) async =>
      closeGate?.future;
  Completer<void>? lockGate;
  late Completer<DatabaseSettingsUpdateResult> renaming;

  @override
  Future<DatabaseSettingsUpdateResult> updateDatabaseSettings(
    DatabaseSettingsUpdateRequest request,
  ) => (renaming = Completer()).future;

  @override
  Future<void> lockVault({required String currentDatabasePath}) async {
    locked.add(currentDatabasePath);
    await lockGate?.future;
    if (failLock) throw Exception('autofill');
  }

  @override
  Future<String?> getSelectedKeyFilePath() async => '/keys/vault.key';

  @override
  Future<String?> getPersistedKeyFilePath(String databasePath) async => null;

  @override
  Future<bool> getBiometricProtectionEnabledForPath({
    required String databasePath,
  }) async => false;

  @override
  Future<int?> getInactivityLockTimeoutForPath({
    required String databasePath,
  }) async => timeout;

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// Enough for the unlock screen to show its password form.
class _PasswordForm extends _NoCalls {
  @override
  Future<UnlockBootstrapResult> initializeUnlock({
    required String databasePath,
    required bool biometricAvailable,
  }) async => const UnlockBootstrapResult(
    keyFilePath: null,
    biometricRequired: false,
    biometricAvailable: false,
  );
}

class _NoCalls implements DatabaseSessionCoordinator {
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}
