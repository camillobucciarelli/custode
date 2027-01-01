// 009 / B005 — browser-generated pending secrets, on the Waiting screen.
//
// Secret-lifetime assertions follow the project method: the *actual*
// generated value is searched for in observable surfaces (rendered text,
// print/log output) — never inferred from internal state.
//
// The countdowns own a periodic ticker and the service arms a
// one-shot expiry timer, so these tests use bounded `tester.pump(...)`
// calls instead of `pumpAndSettle` (which would chase the ticker).
//
// GitGuardian note: test values are assembled with join() and use neutral
// names on purpose.
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_pending_generation_service.dart';
import 'package:password_manager/features/password_manager/data/services/vault_kdbx_service.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_custom_field.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_entry.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_snapshot.dart';
import 'package:password_manager/features/password_manager/data/datasources/biometric_data_source.dart';
import 'package:password_manager/features/password_manager/domain/repositories/menu_bar_port.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/database_selection/database_selection_bloc.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/database_unlock/database_unlock_bloc.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/vault/vault_bloc.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/database_session_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/vault_session_coordinator.dart';
import 'package:password_manager/injection_container.dart' as di;

import 'vault_shell_test_utils.dart';

final _generatedValue = ['kv', 'banner', 'test', 'value', '4f2'].join('-');
const _origin = 'https://example.com:8443';

PendingGeneratedEntrySnapshot _createPending(
  DesktopBrowserPendingGenerationService service, {
  String origin = _origin,
  Duration ttl = DesktopBrowserPendingGenerationService.maxTtl,
}) {
  return service.create(
    databaseId: 'db-a',
    cacheGeneration: 'cache-generation-a',
    bridgeGeneration: 'bridge-generation-a',
    settingsRevision: 4,
    origin: origin,
    password: _generatedValue,
    ttl: ttl,
  );
}

Future<void> _pumpShell(
  WidgetTester tester, {
  required DesktopBrowserPendingGenerationService service,
  VaultKdbxService? vaultKdbxService,
}) async {
  final widget = await pumpableVaultShell(
    pendingGenerationService: service,
    vaultKdbxService: vaultKdbxService,
  );
  await tester.pumpWidget(widget);
  await tester.pump();
  await tester.pump();
}

Finder get _row => find.byKey(const ValueKey('waiting-row'));

Future<void> _openRow(WidgetTester tester) async {
  await tester.tap(_row);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
}

Future<void> _review(WidgetTester tester) async {
  await tester.tap(find.text('Review'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
}

void main() {
  tearDown(resetVaultShellTestDi);

  testWidgets('a pending record raises the row and never shows the '
      'secret', (tester) async {
    final service = DesktopBrowserPendingGenerationService();
    _createPending(service);

    await _pumpShell(tester, service: service);

    expect(find.text('1 item waiting'), findsOneWidget);
    expect(find.textContaining('Next expires in'), findsOneWidget);
    await _openRow(tester);
    expect(find.text('Expires soon'), findsOneWidget);
    expect(find.text('New password'), findsOneWidget);
    expect(find.text('example.com:8443'), findsOneWidget);
    expect(find.textContaining('Expires in'), findsOneWidget);
    expect(find.textContaining(_generatedValue), findsNothing);

    // Cancels the service's pending expiry timer before the binding's
    // pending-timer invariant check.
    service.clearAll();
  });

  testWidgets('the item leaves when the record expires (service timer, '
      'no caller poke)', (tester) async {
    var now = DateTime(2026, 1, 1, 12);
    final service = DesktopBrowserPendingGenerationService(clock: () => now);
    _createPending(service);

    await _pumpShell(tester, service: service);
    expect(_row, findsOneWidget);

    now = now.add(const Duration(minutes: 5, seconds: 2));
    await tester.pump(const Duration(minutes: 6));

    expect(_row, findsNothing);
  });

  testWidgets('the row leaves on clearAll (lock / database switch path)', (
    tester,
  ) async {
    final service = DesktopBrowserPendingGenerationService();
    _createPending(service);

    await _pumpShell(tester, service: service);
    expect(_row, findsOneWidget);

    service.clearAll();
    await tester.pump();

    expect(_row, findsNothing);
  });

  testWidgets('discard rejects the record and empties the screen', (
    tester,
  ) async {
    final service = DesktopBrowserPendingGenerationService();
    final snapshot = _createPending(service);

    await _pumpShell(tester, service: service);
    await _openRow(tester);
    await tester.tap(find.text('Discard'));
    await tester.pump();

    expect(find.text('Nothing is waiting'), findsOneWidget);
    expect(
      service.find(snapshot.id)!.state,
      PendingGeneratedEntryState.rejected,
    );
  });

  testWidgets('tap opens the new-entry editor prefilled with the exact '
      'origin; save consumes the secret into the normal CreateVaultEntry '
      'path', (tester) async {
    final service = DesktopBrowserPendingGenerationService();
    final snapshot = _createPending(service);
    final kdbx = _CapturingVaultKdbxService();

    await _pumpShell(tester, service: service, vaultKdbxService: kdbx);
    await _openRow(tester);
    await _review(tester);

    expect(find.text('New item'), findsOneWidget);
    // Prefills: URL = exact origin, title suggestion from the host. The
    // password never appears in the editor before commit.
    expect(find.text(_origin), findsWidgets);
    expect(find.text('example.com'), findsWidgets);
    expect(find.textContaining(_generatedValue), findsNothing);
    // Finding M1: the empty password field explains itself, so the user
    // doesn't type a second password that desyncs vault and site.
    expect(
      find.textContaining('already generated and filled in the browser'),
      findsOneWidget,
    );

    await tester.tap(find.byTooltip('Save'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    await tester.pump();

    expect(kdbx.createEntryCalls, hasLength(1));
    final call = kdbx.createEntryCalls.single;
    expect(call.url, _origin);
    expect(call.entryPassword, _generatedValue);
    expect(
      service.find(snapshot.id)!.state,
      PendingGeneratedEntryState.consumed,
    );
    expect(find.text('Nothing is waiting'), findsOneWidget);
  });

  testWidgets('cancelling the editor leaves the record pending '
      '(consume-at-save)', (tester) async {
    final service = DesktopBrowserPendingGenerationService();
    final snapshot = _createPending(service);
    final kdbx = _CapturingVaultKdbxService();

    await _pumpShell(tester, service: service, vaultKdbxService: kdbx);
    await _openRow(tester);
    await _review(tester);
    expect(find.text('New item'), findsOneWidget);

    await tester.tap(find.byTooltip('Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(kdbx.createEntryCalls, isEmpty);
    expect(
      service.find(snapshot.id)!.state,
      PendingGeneratedEntryState.pending,
    );
    expect(find.text('Review'), findsOneWidget);

    service.clearAll();
  });

  testWidgets('plain http stays visible', (tester) async {
    final service = DesktopBrowserPendingGenerationService();
    _createPending(service, origin: 'http://example.com');

    await _pumpShell(tester, service: service);
    await _openRow(tester);

    expect(find.text('http://example.com'), findsOneWidget);
    service.clearAll();
  });

  testWidgets('a write that fails keeps the item and says so', (tester) async {
    final service = DesktopBrowserPendingGenerationService();
    _createPending(service);
    final kdbx = _CapturingVaultKdbxService()..fail = true;

    await _pumpShell(tester, service: service, vaultKdbxService: kdbx);
    await _openRow(tester);
    await _review(tester);
    await tester.tap(find.byTooltip('Save'));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    await tester.pump();

    expect(service.pendingListenable.value, hasLength(1));
    expect(find.text('Review'), findsOneWidget);
    expect(find.text("Couldn't save. Nothing was changed."), findsOneWidget);
    expect(find.textContaining(_generatedValue), findsNothing);

    service.clearAll();
  });

  group('a write that fails after the session changed', () {
    late DesktopBrowserPendingGenerationService service;
    late _CapturingVaultKdbxService kdbx;
    late VaultBloc bloc;

    /// A save of the generated password, held inside the vault write.
    Future<void> holdSave(WidgetTester tester, {int? lockAfter}) async {
      service = DesktopBrowserPendingGenerationService();
      addTearDown(service.clearAll);
      _createPending(service);
      kdbx = _CapturingVaultKdbxService()
        ..fail = true
        ..gate = Completer<void>();
      final selectionBloc = DatabaseSelectionBloc(
        databaseSessionCoordinator: _StubDatabaseSessionCoordinator(),
      );
      addTearDown(selectionBloc.close);
      await tester.pumpWidget(
        BlocProvider<DatabaseSelectionBloc>.value(
          value: selectionBloc,
          child: await pumpableVaultShell(
            pendingGenerationService: service,
            vaultKdbxService: kdbx,
            vaultSessionCoordinator: _ClearingSessionCoordinator(
              service,
              lockAfter,
            ),
          ),
        ),
      );
      di.sl.registerFactoryParam<DatabaseUnlockBloc, String, void>(
        (path, _) => DatabaseUnlockBloc(
          databasePath: path,
          biometricDataSource: di.sl<BiometricDataSource>(),
          databaseSessionCoordinator: _StubDatabaseSessionCoordinator(),
        ),
      );
      await tester.pump();
      await tester.pump();
      bloc = tester.element(find.byType(Scaffold).first).read<VaultBloc>();
      await _openRow(tester);
      await _review(tester);
      await tester.tap(find.byTooltip('Save'));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(kdbx.writes, 1);
      expect(service.pendingCount, 0);
    }

    Future<void> failSave(WidgetTester tester) async {
      kdbx.gate!.complete();
      await tester.pump();
      await tester.pump();
    }

    testWidgets('full lock: the password stays gone', (tester) async {
      await holdSave(tester);
      di.sl<MenuBarPort>().initialize();
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'dev.camillobucciarelli.custode/menu_bar',
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('lockVault'),
        ),
        (_) {},
      );
      // No frame yet: the shell is still mounted, as in a hidden window.
      expect(bloc.isClosed, isFalse);
      await failSave(tester);

      expect(service.pendingCount, 0);
      expect(find.text('Unable to create entry.'), findsNothing);
    });

    testWidgets('database closed and another one opened: only the new '
        'password waits', (tester) async {
      await holdSave(tester);
      // What closing does, before a frame disposes the shell.
      bloc.endSession();
      await di.sl<VaultSessionCoordinator>().changeDatabase(
        currentDatabasePath: kTestDatabasePath,
      );
      final next = _createPending(service, origin: 'https://example.org');
      expect(bloc.isClosed, isFalse);
      await failSave(tester);

      expect(service.pendingListenable.value.map((item) => item.id), [next.id]);
      service.clearAll();
    });

    testWidgets('window hidden past the timeout: the password stays gone', (
      tester,
    ) async {
      await holdSave(tester, lockAfter: 60);
      final binding = tester.binding
        ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
        ..handleAppLifecycleStateChanged(AppLifecycleState.hidden)
        ..handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(seconds: 61));
      expect(bloc.isClosed, isFalse);
      await failSave(tester);

      expect(service.pendingCount, 0);

      binding
        ..handleAppLifecycleStateChanged(AppLifecycleState.hidden)
        ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
        ..handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('inactivity overlay: the session goes on, the password is '
        'kept', (tester) async {
      await holdSave(tester, lockAfter: 60);
      final unlock = Completer<bool>();
      di.sl.unregister<BiometricDataSource>();
      di.sl.registerSingleton<BiometricDataSource>(_Biometric(unlock));
      di.sl.unregister<DatabaseUnlockBloc>();
      di.sl.registerFactoryParam<DatabaseUnlockBloc, String, void>(
        (path, _) => DatabaseUnlockBloc(
          databasePath: path,
          biometricDataSource: di.sl<BiometricDataSource>(),
          databaseSessionCoordinator: _Session(),
        ),
      );
      await tester.pump(const Duration(seconds: 61));
      expect(find.textContaining('is still open in memory'), findsOneWidget);
      await failSave(tester);

      expect(service.pendingCount, 1);
      // Longer than a snackbar lasts.
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpAndSettle();
      unlock.complete(true);
      await tester.pumpAndSettle();

      expect(find.text('Unable to create entry.'), findsOneWidget);
      expect(find.text("Couldn't save. Nothing was changed."), findsOneWidget);
      service.clearAll();
    });
  });

  testWidgets('record expiring while the editor is open aborts the save '
      'with an honest message', (tester) async {
    var now = DateTime(2026, 1, 1, 12);
    final service = DesktopBrowserPendingGenerationService(clock: () => now);
    _createPending(service);
    final kdbx = _CapturingVaultKdbxService();

    await _pumpShell(tester, service: service, vaultKdbxService: kdbx);
    await _openRow(tester);
    await _review(tester);
    expect(find.text('New item'), findsOneWidget);

    now = now.add(const Duration(minutes: 6));
    await tester.tap(find.byTooltip('Save'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();

    expect(kdbx.createEntryCalls, isEmpty);
    expect(find.textContaining('generated password expired'), findsOneWidget);

    service.clearAll();
  });
}

class _CreateEntryCall {
  const _CreateEntryCall({
    required this.title,
    required this.entryPassword,
    required this.url,
  });

  final String title;
  final String entryPassword;
  final String url;
}

/// Clears the generated passwords on lock and close, as the real one does
/// through the desktop AutoFill coordinator.
class _ClearingSessionCoordinator implements VaultSessionCoordinator {
  _ClearingSessionCoordinator(this.service, this.lockAfter);

  final DesktopBrowserPendingGenerationService service;
  final int? lockAfter;

  @override
  Future<void> lockVault({required String currentDatabasePath}) async =>
      service.clearAll();

  @override
  Future<void> changeDatabase({required String currentDatabasePath}) async =>
      service.clearAll();

  @override
  Future<String?> getSelectedKeyFilePath() async => null;

  @override
  Future<String?> getPersistedKeyFilePath(String databasePath) async => null;

  @override
  Future<bool> getBiometricProtectionEnabledForPath({
    required String databasePath,
  }) async => false;

  @override
  Future<int?> getInactivityLockTimeoutForPath({
    required String databasePath,
  }) async => lockAfter;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StubDatabaseSessionCoordinator implements DatabaseSessionCoordinator {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Biometric implements BiometricDataSource {
  _Biometric(this.unlock);

  final Completer<bool> unlock;

  @override
  Future<bool> isBiometricAvailable() async => true;
  @override
  Future<bool> authenticate({required String reason}) => unlock.future;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Session implements DatabaseSessionCoordinator {
  @override
  Future<UnlockBootstrapResult> initializeUnlock({
    required String databasePath,
    required bool biometricAvailable,
  }) async => const UnlockBootstrapResult(
    keyFilePath: null,
    biometricRequired: false,
    biometricAvailable: false,
  );

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _CapturingVaultKdbxService implements VaultKdbxService {
  final createEntryCalls = <_CreateEntryCall>[];
  bool fail = false;
  int writes = 0;
  Completer<void>? gate;

  @override
  Future<VaultSnapshot> loadVault({
    required String databasePath,
    required String password,
    String? keyFilePath,
    String? currentGroupId,
  }) async => const VaultSnapshot(
    rootGroupId: 'root',
    currentGroupId: 'root',
    groups: [],
    entries: [],
    allEntries: [],
  );

  @override
  Future<List<VaultEntry>> loadRecycleBinEntries({
    required String databasePath,
    required String password,
    String? keyFilePath,
  }) async => const [];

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
    writes++;
    await gate?.future;
    if (fail) throw StateError('disk full');
    createEntryCalls.add(
      _CreateEntryCall(title: title, entryPassword: entryPassword, url: url),
    );
    return 'new-entry-id';
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
