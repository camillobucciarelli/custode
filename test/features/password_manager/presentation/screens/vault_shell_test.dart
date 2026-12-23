// spec-002 T4/T5: vault shell width-breakpoint geometry.
//
// Verifies the exact arithmetic at every boundary the specs name: no
// overflow, and the expected pane keys present/absent per width.
//
// spec-018 T018 moved two of those boundaries. They are no longer bare
// constants but derivations from the design's column widths (FR-002a):
//
//   detail pane : 72 + 330 + 300 + 2 dividers       = 704  (was a bare 708,
//                 the same arithmetic with the pre-correction rail of 76)
//   folder pane : 72 + 236 + 330 + 300 + 3 dividers = 941  (was Breakpoints
//                 .tablet, i.e. 1024, which is not where the columns fit)
//
// The 600 boundary is unchanged and still swaps the tab bar for the rail.
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:password_manager/features/password_manager/data/services/database_path_mutex.dart';
import 'package:password_manager/features/password_manager/data/datasources/biometric_data_source.dart';
import 'package:password_manager/features/password_manager/data/datasources/local_data_source.dart';
import 'package:password_manager/features/password_manager/data/datasources/secure_data_source.dart';
import 'package:password_manager/features/password_manager/data/services/database_rename_transaction.dart';
import 'package:password_manager/features/password_manager/domain/entities/database_record.dart';
import 'package:password_manager/features/password_manager/domain/models/apple_autofill_v2_models.dart';
import 'package:password_manager/features/password_manager/domain/repositories/autofill_ports.dart';
import 'package:password_manager/features/password_manager/domain/repositories/database_file_repository.dart';
import 'package:password_manager/features/password_manager/domain/repositories/database_registry_repository.dart';
import 'package:password_manager/features/password_manager/domain/repositories/database_security_repository.dart';
import 'package:password_manager/features/password_manager/domain/services/apple_autofill_v2_payload_mapper.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/database_unlock/database_unlock_bloc.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/desktop_browser_autofill_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/session_secret_holder.dart';
import 'package:password_manager/features/password_manager/presentation/screens/database_unlock_screen.dart';
import 'package:password_manager/features/password_manager/domain/models/database_sync_mapping.dart';
import 'package:password_manager/features/password_manager/domain/models/sync_conflict.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_entry.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_snapshot.dart';
import 'package:password_manager/features/password_manager/domain/repositories/database_sync_repository.dart';
import 'package:password_manager/features/password_manager/domain/repositories/menu_bar_port.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/database_selection/database_selection_bloc.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/database_selection/database_selection_event.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/vault/vault_bloc.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/vault/vault_event.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/apple_autofill_v2_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/database_session_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/vault_session_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/navigation/vault_shell_router.dart';
import 'package:password_manager/features/password_manager/presentation/screens/database_selection_screen.dart';
import 'package:password_manager/features/password_manager/presentation/screens/vault_screen.dart';
import 'package:password_manager/injection_container.dart' as di;

import 'vault/vault_navigation_fixture.dart';
import 'vault/vault_shell_test_utils.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(resetVaultShellTestDi);

  Future<void> pumpAtWidth(WidgetTester tester, double width) async {
    tester.view.physicalSize = Size(width, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(await pumpableVaultShell());
    await tester.pumpAndSettle();
  }

  group('mobile / rail boundary (600)', () {
    testWidgets('599 renders mobile tab bar, not rail', (tester) async {
      await pumpAtWidth(tester, 599);

      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('vault-tab-bar')), findsOneWidget);
      expect(find.byKey(const ValueKey('vault-rail')), findsNothing);
    });

    testWidgets('600 renders rail, not mobile tab bar', (tester) async {
      await pumpAtWidth(tester, 600);

      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('vault-rail')), findsOneWidget);
      expect(find.byKey(const ValueKey('vault-tab-bar')), findsNothing);
    });
  });

  group('single-pane / detail-pane boundary (704, spec-018 FR-002d)', () {
    testWidgets('703 renders one content pane only', (tester) async {
      await pumpAtWidth(tester, 703);

      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('vault-single-pane')), findsOneWidget);
      expect(find.byKey(const ValueKey('vault-list-pane')), findsNothing);
      expect(find.byKey(const ValueKey('vault-detail-pane')), findsNothing);
    });

    testWidgets('704 renders list + detail panes', (tester) async {
      await pumpAtWidth(tester, 704);

      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('vault-single-pane')), findsNothing);
      expect(find.byKey(const ValueKey('vault-list-pane')), findsOneWidget);
      expect(find.byKey(const ValueKey('vault-detail-pane')), findsOneWidget);
      // Below 1024 the folder column must not reserve space.
      expect(find.byKey(const ValueKey('vault-folder-pane')), findsNothing);
    });

    // The band the previous code got wrong: it handed out a detail pane from
    // 600 up, in widths where the design's columns do not fit.
    testWidgets('the 600-703 band shows the rail but no detail pane', (
      tester,
    ) async {
      await pumpAtWidth(tester, 650);

      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('vault-rail')), findsOneWidget);
      expect(find.byKey(const ValueKey('vault-single-pane')), findsOneWidget);
      expect(find.byKey(const ValueKey('vault-detail-pane')), findsNothing);
    });
  });

  group('folder-column boundary (1024, spec-018 FR-002d amended '
      '2026-08-31)', () {
    testWidgets('1023 has no folder column', (tester) async {
      await pumpAtWidth(tester, 1023);

      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('vault-folder-pane')), findsNothing);
      expect(find.byKey(const ValueKey('vault-list-pane')), findsOneWidget);
      expect(find.byKey(const ValueKey('vault-detail-pane')), findsOneWidget);
    });

    testWidgets('1024 shows the folder column', (tester) async {
      await pumpAtWidth(tester, 1024);

      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('vault-folder-pane')), findsOneWidget);
      expect(find.byKey(const ValueKey('vault-list-pane')), findsOneWidget);
      expect(find.byKey(const ValueKey('vault-detail-pane')), findsOneWidget);
    });

    testWidgets('1024 still shows the folder column', (tester) async {
      await pumpAtWidth(tester, 1024);

      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('vault-folder-pane')), findsOneWidget);
      expect(find.byKey(const ValueKey('vault-list-pane')), findsOneWidget);
      expect(find.byKey(const ValueKey('vault-detail-pane')), findsOneWidget);
    });
  });

  testWidgets('starts at Vault destination for a newly constructed shell', (
    tester,
  ) async {
    await pumpAtWidth(tester, 1024);

    expect(tester.takeException(), isNull);
    final tabBar = find.byKey(const ValueKey('vault-rail'));
    expect(tabBar, findsOneWidget);
    // Vault destination selected: rail is drawn at Vault width (76), and
    // Vault's own content pane (list) is visible rather than a
    // Health/Sync/Settings placeholder.
    expect(find.byKey(const ValueKey('vault-list-pane')), findsOneWidget);
  });

  group('destinations are reachable', () {
    // spec-005: Health/Sync/Settings got first-class screens instead of a
    // placeholder button (FR-4/FR-1/FR-8) — these two cases now assert the
    // real content renders, not the superseded placeholder.
    testWidgets('Health destination shows real health content at rail width', (
      tester,
    ) async {
      await pumpAtWidth(tester, 1024);
      await tester.tap(find.byTooltip('Health'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('Weak passwords'), findsOneWidget);
    });

    testWidgets(
      // spec-006 T1: Settings used to alias to the Backups screen (a
      // spec-005 stopgap before Settings had its own content) — it now
      // shows the real Settings destination, and Backups is reached one
      // level deeper via its "Backups & import" row.
      'Settings destination shows real settings content at mobile width',
      (tester) async {
        await pumpAtWidth(tester, 390);
        await tester.tap(find.text('Settings'));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('Change master password'), findsOneWidget);
        expect(find.text('Biometric protection'), findsOneWidget);
        expect(find.text('Import from CSV'), findsNothing);
      },
    );

    testWidgets('the Encryption row shows the open vault\'s settings and '
        'opens the read-only page', (tester) async {
      await pumpAtWidth(tester, 390);
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();

      final row = find.text('Encryption');
      await tester.ensureVisible(row);
      expect(find.text('AES-256 \u00b7 Argon2id'), findsOneWidget);
      await tester.tap(row);
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('ALGORITHM'), findsOneWidget);
      expect(
        find.text('64 MiB memory \u00b7 10 iterations \u00b7 parallelism 4'),
        findsOneWidget,
      );

      expect(await tester.binding.handlePopRoute(), isTrue);
      await tester.pumpAndSettle();
      expect(find.text('ALGORITHM'), findsNothing);
      expect(find.text('Rename database'), findsOneWidget);
    });

    testWidgets('"Backups & import" row still reaches the Backups screen', (
      tester,
    ) async {
      await pumpAtWidth(tester, 390);
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('Backups & import'));
      await tester.tap(find.text('Backups & import'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('Import from CSV'), findsOneWidget);
    });
  });

  group('T6: destination change vs. an open sub-surface discard guard', () {
    // Exercises the real consumer wiring (`_VaultViewState._selectDestination`
    // in vault_shell.part.dart), not just `VaultShellRouter` in isolation:
    // proves the shell actually calls `cancelForDestinationChange()` when
    // the user taps a different destination tab/rail item.
    testWidgets(
      'a rejecting discard guard keeps the current destination selected',
      (tester) async {
        await pumpAtWidth(tester, 1024);
        final router = VaultShellRouterScope.of(
          tester.element(find.byKey(const ValueKey('vault-rail'))),
        );

        final future = router.open<VaultDone>(
          context: tester.element(find.byKey(const ValueKey('vault-rail'))),
          surface: EntrySurface<VaultDone>(
            builder: (context) =>
                const SizedBox.shrink(key: ValueKey('surface-child')),
          ),
        );
        await tester.pump();
        final scope = VaultOperationScope.of(
          tester.element(find.byKey(const ValueKey('surface-child'))),
        );
        scope.registerDiscardGuard(() async => false);

        await tester.tap(find.byTooltip('Health'));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        // Destination unchanged: the Vault list pane is still showing, the
        // Health placeholder content never appears, and the open session
        // survived the (rejected) destination-change attempt.
        expect(find.byKey(const ValueKey('vault-list-pane')), findsOneWidget);
        expect(find.text('Weak passwords'), findsNothing);
        expect(router.debugLiveSessionCount, 1);

        router.cancel(scope.operationId);
        expect(await future, isNull);
      },
    );

    testWidgets(
      'an accepting discard guard cancels the surface and changes destination',
      (tester) async {
        await pumpAtWidth(tester, 1024);
        final router = VaultShellRouterScope.of(
          tester.element(find.byKey(const ValueKey('vault-rail'))),
        );

        final future = router.open<VaultDone>(
          context: tester.element(find.byKey(const ValueKey('vault-rail'))),
          surface: EntrySurface<VaultDone>(
            builder: (context) =>
                const SizedBox.shrink(key: ValueKey('surface-child')),
          ),
        );
        await tester.pump();
        final scope = VaultOperationScope.of(
          tester.element(find.byKey(const ValueKey('surface-child'))),
        );
        scope.registerDiscardGuard(() async => true);

        await tester.tap(find.byTooltip('Health'));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('Weak passwords'), findsOneWidget);
        expect(router.debugLiveSessionCount, 0);
        expect(await future, isNull);
      },
    );
  });

  group('closing the database', () {
    late _LinkedSyncRepository sync;
    late _PublishCountingAutofill autofill;
    late _ClosingSessionCoordinator session;
    late _GatedVaultKdbxService kdbx;

    /// A vault with entries, linked to a connected Drive, on Settings.
    Future<VaultBloc> pumpSettings(
      WidgetTester tester, {
      VaultSessionCoordinator? sessionCoordinator,
    }) async {
      tester.view.physicalSize = const Size(1024, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      sync = _LinkedSyncRepository();
      autofill = _PublishCountingAutofill();
      session = _ClosingSessionCoordinator();
      kdbx = _GatedVaultKdbxService();
      final selectionBloc = DatabaseSelectionBloc(
        databaseSessionCoordinator: _EmptyDatabaseSessionCoordinator(),
      )..add(CheckInitialDatabase());
      addTearDown(selectionBloc.close);
      await tester.pumpWidget(
        BlocProvider<DatabaseSelectionBloc>.value(
          value: selectionBloc,
          child: await pumpableVaultShell(
            databaseSyncRepository: sync,
            vaultKdbxService: kdbx,
            appleAutofillV2Coordinator: autofill,
            vaultSessionCoordinator: sessionCoordinator ?? session,
            sessionPassword: 'fixture-master',
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Settings'));
      await tester.pumpAndSettle();
      return tester.element(find.byType(Scaffold).first).read<VaultBloc>();
    }

    Future<void> confirmClose(WidgetTester tester) async {
      await tester.tap(find.byTooltip('Close database'));
      // Not `pumpAndSettle`: a held reload keeps a spinner running.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      // The dialog's title carries the same words as its button.
      await tester.tap(find.text('Close database').last);
      await tester.pump(const Duration(milliseconds: 400));
    }

    void expectOnSelectionScreen(WidgetTester tester) {
      expect(find.byType(DatabaseSelectionScreen), findsOneWidget);
      expect(find.byType(VaultScreen, skipOffstage: false), findsNothing);
      final navigator = tester.state<NavigatorState>(
        find.byType(Navigator).first,
      );
      expect(navigator.canPop(), isFalse);
    }

    testWidgets('a sync waiting in the debounce never runs', (tester) async {
      final bloc = await pumpSettings(tester);
      final cleared = session.changeGate = Completer<void>();
      bloc.add(
        const UpdateVaultEntry(
          entryId: 'entry-gmail',
          title: 'Renamed',
          username: 'user',
          password: 'pw',
          url: '',
          notes: '',
        ),
      );
      await tester.pump();
      expect(kdbx.calls, hasLength(1));

      await confirmClose(tester);
      expect(session.changeDatabaseCalls, 1);
      final syncs = sync.syncNowCalls;
      final published = autofill.publishCalls;

      await tester.pump(const Duration(seconds: 3));

      expect(sync.syncNowCalls, syncs);
      expect(autofill.publishCalls, published);

      cleared.complete();
      await tester.pumpAndSettle();
      expectOnSelectionScreen(tester);
    });

    testWidgets('a lock asked for meanwhile does not run on top of it', (
      tester,
    ) async {
      await pumpSettings(tester);
      final cleared = session.changeGate = Completer<void>();
      await confirmClose(tester);

      // A lock asked for meanwhile must not run on top of the close.
      di.sl<MenuBarPort>().initialize();
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'dev.camillobucciarelli.custode/menu_bar',
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('lockVault'),
        ),
        (_) {},
      );
      await tester.pump();
      expect(session.lockVaultCalls, 0);

      cleared.complete();
      await tester.pumpAndSettle();
      expectOnSelectionScreen(tester);
    });

    testWidgets('a reload in flight finishes with its password and never '
        'publishes', (tester) async {
      final bloc = await pumpSettings(tester);
      final published = autofill.publishCalls;
      final gate = kdbx.loadGate = Completer<void>();
      bloc.add(const RefreshVault());
      await tester.pump();

      await confirmClose(tester);
      await tester.pumpAndSettle();
      expectOnSelectionScreen(tester);
      kdbx.recycleBinPasswords.clear();
      gate.complete();
      await tester.pumpAndSettle();

      expect(kdbx.recycleBinPasswords, ['fixture-master']);
      expect(autofill.publishCalls, published);
    });

    testWidgets('a sync in flight never publishes', (tester) async {
      final bloc = await pumpSettings(tester);
      final published = autofill.publishCalls;
      final syncs = sync.syncNowCalls;
      final gate = sync.syncGate = Completer<void>();
      bloc.add(const BackgroundDriveSync());
      await tester.pump();
      expect(sync.syncNowCalls, syncs + 1);

      await confirmClose(tester);
      gate.complete();
      await tester.pumpAndSettle();

      expect(autofill.publishCalls, published);
      expectOnSelectionScreen(tester);
    });

    /// The real session and AutoFill coordinators over a failing platform.
    VaultSessionCoordinator realSession({
      bool clearFails = false,
      bool deselectFails = false,
    }) {
      final registry = _Registry(setActiveFails: deselectFails);
      final syncRepository = _LinkedSyncRepository();
      return VaultSessionCoordinator(
        databaseFileRepository: _Unused(),
        databaseRenameTransaction: DatabaseRenameTransaction(
          mutex: DatabasePathMutex(),
          syncRepository: syncRepository,
        ),
        localDataSource: _Unused(),
        databaseRegistryRepository: registry,
        databaseSecurityRepository: _Unused(),
        secureDataSource: _Unused(),
        databaseSyncRepository: syncRepository,
        vaultKdbxService: NavigationFixtureVaultKdbxService(),
        sessionSecretHolder: SessionSecretHolder(),
        appleAutofillV2Coordinator: CompositeAutofillV2Coordinator([
          AppleAutofillV2Coordinator(
            client: _PlatformClient(clearFails: clearFails),
            mapper: const AppleAutofillV2PayloadMapper(),
          ),
        ]),
      );
    }

    const closeWarnings = {
      (clearFails: true, deselectFails: false):
          'Database closed, but its AutoFill credentials may not have been '
          'removed.',
      (clearFails: false, deselectFails: true):
          'Database closed, but it may still be selected the next time '
          'Custode starts.',
      (clearFails: true, deselectFails: true):
          'Database closed, but its AutoFill credentials may not have been '
          'removed, and it may still be selected the next time Custode '
          'starts.',
      (clearFails: false, deselectFails: false): null,
    };
    for (final MapEntry(key: failure, value: warning)
        in closeWarnings.entries) {
      testWidgets('a close leaves and tells the truth: $failure', (
        tester,
      ) async {
        final bloc = await pumpSettings(
          tester,
          sessionCoordinator: realSession(
            clearFails: failure.clearFails,
            deselectFails: failure.deselectFails,
          ),
        );
        expect(bloc.state.allEntries, isNotEmpty);

        await confirmClose(tester);
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(bloc.state.allEntries, isEmpty);
        expectOnSelectionScreen(tester);
        if (warning == null) {
          expect(find.byType(SnackBar), findsNothing);
          return;
        }
        expect(
          find
              .descendant(
                of: find.byType(DatabaseSelectionScreen),
                matching: find.text(warning),
              )
              .hitTestable(),
          findsOneWidget,
        );
      });
    }

    for (final clearFails in [true, false]) {
      testWidgets('a lock reaches the unlock screen, clear failing: '
          '$clearFails', (tester) async {
        final bloc = await pumpSettings(
          tester,
          sessionCoordinator: realSession(clearFails: clearFails),
        );
        di.sl.registerFactoryParam<DatabaseUnlockBloc, String, void>(
          (path, _) => DatabaseUnlockBloc(
            databasePath: path,
            biometricDataSource: di.sl<BiometricDataSource>(),
            databaseSessionCoordinator: _EmptyDatabaseSessionCoordinator(),
          ),
        );

        di.sl<MenuBarPort>().initialize();
        await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'dev.camillobucciarelli.custode/menu_bar',
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('lockVault'),
          ),
          (_) {},
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(bloc.state.allEntries, isEmpty);
        expect(find.byType(VaultScreen, skipOffstage: false), findsNothing);
        expect(find.byType(DatabaseUnlockScreen), findsOneWidget);
        expect(
          find
              .descendant(
                of: find.byType(DatabaseUnlockScreen),
                matching: find.text(
                  'Vault locked, but its AutoFill credentials may not have '
                  'been removed.',
                ),
              )
              .hitTestable(),
          clearFails ? findsOneWidget : findsNothing,
        );
      });
    }
  });
}

class _Unused
    implements
        DatabaseFileRepository,
        LocalDataSource,
        DatabaseSecurityRepository,
        SecureDataSource {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Registry implements DatabaseRegistryRepository {
  _Registry({required this.setActiveFails});

  final bool setActiveFails;

  @override
  Future<List<DatabaseRecord>> list() async => const [];

  @override
  Future<String?> getActive() async => null;

  @override
  Future<void> setActive(String? databaseId) async {
    if (setActiveFails) throw Exception('registry write failed');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _PlatformClient implements AppleAutofillV2Client {
  _PlatformClient({required this.clearFails});

  final bool clearFails;

  @override
  bool get isSupported => true;

  @override
  Future<AppleAutofillV2ClearResult> clearCredentials({
    String? databaseId,
  }) async {
    if (clearFails) throw PlatformException(code: 'clear_failed');
    return const AppleAutofillV2ClearResult(
      cleared: true,
      identityStoreCleared: true,
      keychainKeyCleared: true,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _LinkedSyncRepository implements DatabaseSyncRepository {
  @override
  Set<String> get availableProviderIds => const {'google_drive'};

  int syncNowCalls = 0;
  Completer<void>? syncGate;

  @override
  Future<bool> isConnected({required String providerId}) async => true;

  @override
  Future<DatabaseSyncMapping?> getMapping(String path) async =>
      DatabaseSyncMapping(
        databasePath: path,
        providerId: 'google_drive',
        remoteFileId: 'file-123',
        remoteFileName: 'test.kdbx',
        autoSyncEnabled: true,
      );

  @override
  Future<SyncNowResult> syncNow(
    String path, {
    SyncConflictResolution? resolution,
    SyncConflict? shownConflict,
  }) async {
    syncNowCalls++;
    await syncGate?.future;
    return const SyncNowSuccess();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _PublishCountingAutofill extends NoopAppleAutofillV2Coordinator {
  int publishCalls = 0;

  @override
  Future<void> publishVault({
    required String databasePath,
    required List<VaultEntry> entries,
  }) async {
    publishCalls++;
  }
}

class _ClosingSessionCoordinator implements VaultSessionCoordinator {
  int changeDatabaseCalls = 0;
  int lockVaultCalls = 0;
  Completer<void>? changeGate;

  @override
  Future<void> changeDatabase({required String currentDatabasePath}) async {
    changeDatabaseCalls++;
    await changeGate?.future;
  }

  @override
  Future<void> lockVault({required String currentDatabasePath}) async {
    lockVaultCalls++;
  }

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
  }) async => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The navigation fixture, able to hold a read and recording the password.
class _GatedVaultKdbxService extends NavigationFixtureVaultKdbxService {
  Completer<void>? loadGate;
  final List<String> recycleBinPasswords = [];

  @override
  Future<VaultSnapshot> loadVault({
    required String databasePath,
    required String password,
    String? keyFilePath,
    String? currentGroupId,
  }) async {
    await loadGate?.future;
    return super.loadVault(
      databasePath: databasePath,
      password: password,
      keyFilePath: keyFilePath,
      currentGroupId: currentGroupId,
    );
  }

  @override
  Future<List<VaultEntry>> loadRecycleBinEntries({
    required String databasePath,
    required String password,
    String? keyFilePath,
  }) async {
    recycleBinPasswords.add(password);
    return const [];
  }
}

/// No registered database: the selection screen settles on Welcome.
class _EmptyDatabaseSessionCoordinator implements DatabaseSessionCoordinator {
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
  Future<DatabaseSelectionSessionResult> checkInitialDatabase() async =>
      const DatabaseSelectionSessionResult(
        status: DatabaseSessionStatus.unselected,
        items: [],
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
