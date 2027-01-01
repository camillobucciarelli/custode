import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_autofill_cache.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_autofill_reveal_bridge_service.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_passkey_approval_service.dart';
import 'package:password_manager/features/password_manager/domain/repositories/menu_bar_port.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/vault/vault_event.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/database_selection/database_selection_bloc.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/database_unlock/database_unlock_bloc.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/database_session_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/vault_session_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/screens/vault_screen.dart';
import 'package:password_manager/features/password_manager/data/datasources/biometric_data_source.dart';
import 'package:password_manager/injection_container.dart' as di;

import 'vault_shell_test_utils.dart';

const _lockText = 'is still open in memory';

/// The inactivity timeout of a desktop window that is not in front, and what
/// the browser bridge is told meanwhile.
void main() {
  late DesktopBrowserAutofillRevealBridgeService bridge;
  late _Session session;
  // How far the wall clock is ahead of the timers: time spent asleep.
  var asleep = Duration.zero;

  tearDown(() async {
    asleep = Duration.zero;
    debugLockOverlayNowOverride = DateTime.now;
    await resetVaultShellTestDi();
  });

  Future<void> pumpShell(
    WidgetTester tester, {
    int? timeout = 60,
    DesktopPasskeyApprovalService? approvals,
  }) async {
    debugLockOverlayNowOverride = () => tester.binding.clock.now().add(asleep);
    session = _Session(timeout);
    final selection = DatabaseSelectionBloc(
      databaseSessionCoordinator: _NoCalls(),
    );
    addTearDown(selection.close);
    final shell = await pumpableVaultShell(
      vaultSessionCoordinator: session,
      passkeyApprovalService: approvals,
    );
    bridge = DesktopBrowserAutofillRevealBridgeService(
      store: DesktopBrowserAutofillCacheStore(),
      mapper: const DesktopBrowserAutofillMetadataMapper(),
    );
    di.sl.registerSingleton(bridge);
    await tester.pumpWidget(
      BlocProvider<DatabaseSelectionBloc>.value(value: selection, child: shell),
    );
    di.sl.registerFactoryParam<DatabaseUnlockBloc, String, void>(
      (path, _) => DatabaseUnlockBloc(
        databasePath: path,
        biometricDataSource: di.sl<BiometricDataSource>(),
        databaseSessionCoordinator: _NoCalls(),
      ),
    );
    await tester.pump();
    await tester.pump();
  }

  Future<void> passes(WidgetTester tester, int seconds) =>
      tester.pump(Duration(seconds: seconds));

  void lifecycle(WidgetTester tester, List<AppLifecycleState> states) =>
      states.forEach(tester.binding.handleAppLifecycleStateChanged);

  void unfocus(WidgetTester tester) =>
      lifecycle(tester, [AppLifecycleState.inactive]);
  void focus(WidgetTester tester) =>
      lifecycle(tester, [AppLifecycleState.resumed]);
  void minimize(WidgetTester tester) =>
      lifecycle(tester, [AppLifecycleState.inactive, AppLifecycleState.hidden]);
  void restore(WidgetTester tester) => lifecycle(tester, [
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ]);

  void expectLocked(bool locked) => expect(
    find.textContaining(_lockText, skipOffstage: false),
    locked ? findsOneWidget : findsNothing,
  );

  final desktop = TargetPlatformVariant({
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  });
  final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);

  testWidgets('an unfocused window locks when the timeout passes', (
    tester,
  ) async {
    await pumpShell(tester);
    unfocus(tester);
    await passes(tester, 59);
    expect(bridge.isLocked!(), isFalse);
    final locks = bridge.lockCount!();
    await passes(tester, 1);

    expectLocked(true);
    expect(bridge.isLocked!(), isTrue);
    expect(bridge.lockCount!(), locks + 1);
    focus(tester);
    await tester.pump();
    expectLocked(true);
  }, variant: desktop);

  testWidgets(
    'a minimized window locks when the timeout passes',
    (tester) async {
      await pumpShell(tester);
      minimize(tester);
      await passes(tester, 60);

      expect(bridge.isLocked!(), isTrue);
      restore(tester);
      await tester.pump();
      expectLocked(true);
      // A Mac also locks a hidden window fully, as before.
    },
    variant: TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.linux,
    }),
  );

  testWidgets('moving the focus back and forth does not move the deadline', (
    tester,
  ) async {
    await pumpShell(tester);
    for (var i = 0; i < 5; i++) {
      unfocus(tester);
      await passes(tester, 6);
      focus(tester);
      await passes(tester, 6);
    }
    expectLocked(true);
  }, variant: desktop);

  testWidgets('a fill starts the countdown again', (tester) async {
    await pumpShell(tester);
    unfocus(tester);
    await passes(tester, 50);
    bridge.onCredentialFilled!();
    await passes(tester, 59);
    expect(bridge.isLocked!(), isFalse);
    await passes(tester, 1);
    expect(bridge.isLocked!(), isTrue);
  }, variant: desktop);

  testWidgets('a fill keeps the vault open for whoever comes back after the '
      'first deadline', (tester) async {
    await pumpShell(tester);
    unfocus(tester);
    await passes(tester, 50);
    bridge.onCredentialFilled!();
    await passes(tester, 40);
    focus(tester);
    await tester.pump();

    expectLocked(false);
  }, variant: desktop);

  testWidgets('at the deadline, asking or filling is too late', (tester) async {
    await pumpShell(tester);
    unfocus(tester);
    // The deadline is reached and the timer has not run yet.
    asleep = const Duration(seconds: 60);

    bridge.onCredentialFilled!();

    expect(bridge.isLocked!(), isTrue);
    await tester.pump();
    expectLocked(true);
  }, variant: desktop);

  testWidgets('after a sleep the bridge is refused before any timer runs', (
    tester,
  ) async {
    await pumpShell(tester);
    unfocus(tester);
    asleep = const Duration(hours: 8);

    expect(bridge.isLocked!(), isTrue);
  }, variant: desktop);

  testWidgets('after a sleep a focused window locks within a second', (
    tester,
  ) async {
    await pumpShell(tester);
    asleep = const Duration(hours: 8);
    await passes(tester, 1);

    expectLocked(true);
  }, variant: desktop);

  testWidgets('a pointer after a sleep locks rather than restarts', (
    tester,
  ) async {
    await pumpShell(tester);
    asleep = const Duration(hours: 8);
    await tester.tapAt(const Offset(400, 300));
    await tester.pump();

    expectLocked(true);
  }, variant: desktop);

  _Biometric fakeBiometric() {
    final biometric = _Biometric(Completer<bool>());
    di.sl.unregister<BiometricDataSource>();
    di.sl.registerSingleton<BiometricDataSource>(biometric);
    return biometric;
  }

  testWidgets('a lock in the background asks for biometrics only once the app '
      'is in front', (tester) async {
    await pumpShell(tester);
    final biometric = fakeBiometric();
    unfocus(tester);
    await passes(tester, 60);
    await tester.pump();
    expect(biometric.calls, 0);

    focus(tester);
    await tester.pump();
    expect(biometric.calls, 1);
    unfocus(tester);
    focus(tester);
    await tester.pump();
    expect(biometric.calls, 1);
  }, variant: desktop);

  testWidgets('the biometrics button works before any focus change', (
    tester,
  ) async {
    await pumpShell(tester);
    final biometric = fakeBiometric();
    unfocus(tester);
    await passes(tester, 60);
    await tester.pump();

    await tester.tap(find.text('Unlock with biometrics'));
    await tester.pump();
    expect(biometric.calls, 1);
  }, variant: desktop);

  testWidgets('a passkey yes given after a sleep, before any tick, is a no', (
    tester,
  ) async {
    final approvals = DesktopPasskeyApprovalService();
    await pumpShell(tester, approvals: approvals);
    final assertion = approvals.request(
      const PasskeyAssertionPrompt(
        relyingPartyId: 'example.com',
        origin: 'https://example.com',
        accounts: [
          PasskeyAssertionAccount(entryTitle: 'Example', username: 'alice'),
        ],
      ),
    );
    await tester.pumpAndSettle();
    asleep = const Duration(hours: 8);
    approvals.resolve(0);
    expect(await assertion, isNull);
    await tester.pump();
    expectLocked(true);
  }, variant: desktop);

  testWidgets('a passkey creation approved after a sleep is declined', (
    tester,
  ) async {
    final approvals = DesktopPasskeyApprovalService();
    await pumpShell(tester, approvals: approvals);
    final creation = approvals.requestCreation(
      const PasskeyCreationPrompt(
        relyingPartyId: 'example.com',
        origin: 'https://example.com',
        username: 'alice',
        candidateEntries: [],
      ),
    );
    await tester.pumpAndSettle();
    asleep = const Duration(hours: 8);
    approvals.resolveCreation(const PasskeyCreationDecision(entryId: 'e'));
    expect(await creation, isNull);
    await tester.pump();
  }, variant: desktop);

  testWidgets('a resume that locks does not go looking for passkeys', (
    tester,
  ) async {
    final observer = _Events();
    final previous = Bloc.observer;
    Bloc.observer = observer;
    addTearDown(() => Bloc.observer = previous);
    await pumpShell(tester);
    unfocus(tester);
    asleep = const Duration(hours: 8);
    observer.events.clear();

    focus(tester);

    expect(observer.events.whereType<AdoptPendingPasskeys>(), isEmpty);
    await tester.pump();
    expectLocked(true);
  }, variant: desktop);

  testWidgets('a fill that reaches a shell that is gone starts no timer', (
    tester,
  ) async {
    await pumpShell(tester);
    final filled = bridge.onCredentialFilled!;
    await tester.pumpWidget(const SizedBox());

    filled();

    expect(bridge.isLocked!(), isTrue);
    // A timer left running fails the test on its own.
  }, variant: desktop);

  testWidgets('after the unlock the countdown starts over, not from the old '
      'deadline', (tester) async {
    await pumpShell(tester);
    final biometric = fakeBiometric();
    di.sl.unregister<DatabaseUnlockBloc>();
    di.sl.registerFactoryParam<DatabaseUnlockBloc, String, void>(
      (path, _) => DatabaseUnlockBloc(
        databasePath: path,
        biometricDataSource: di.sl<BiometricDataSource>(),
        databaseSessionCoordinator: _Unlocking(),
      ),
    );
    unfocus(tester);
    asleep = const Duration(hours: 8);
    expect(bridge.isLocked!(), isTrue);
    focus(tester);
    await tester.pump();
    biometric.unlock.complete(true);
    await tester.pumpAndSettle();
    // The next lock stays up.
    biometric.unlock = Completer<bool>();

    expectLocked(false);
    await passes(tester, 59);
    expect(bridge.isLocked!(), isFalse);
    await passes(tester, 1);
    expect(bridge.isLocked!(), isTrue);
  }, variant: desktop);

  testWidgets('Never stays never', (tester) async {
    await pumpShell(tester, timeout: null);
    unfocus(tester);
    asleep = const Duration(hours: 8);
    await passes(tester, 3600);

    expect(bridge.isLocked!(), isFalse);
    expectLocked(false);
  }, variant: desktop);

  testWidgets('a full lock leaves no cover over the unlock screen', (
    tester,
  ) async {
    await pumpShell(tester);
    di.sl<MenuBarPort>().initialize();
    minimize(tester);
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'dev.camillobucciarelli.custode/menu_bar',
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('lockVault'),
      ),
      (_) {},
    );
    // Still mounted: a hidden window draws no frames.
    expect(bridge.isLocked!(), isTrue);
    await passes(tester, 120);
    restore(tester);
    await tester.pumpAndSettle();

    expect(session.locks, 1);
    expectLocked(false);
  }, variant: macOS);

  testWidgets('a hidden window still locks fully at the timeout', (
    tester,
  ) async {
    await pumpShell(tester);
    minimize(tester);
    asleep = const Duration(seconds: 60);

    expect(bridge.isLocked!(), isTrue);
    expect(session.locks, 1);
  }, variant: macOS);

  testWidgets('restoring after a full lock asks for biometrics once, from the '
      'unlock screen', (tester) async {
    await pumpShell(tester);
    final biometric = fakeBiometric();
    di.sl.unregister<DatabaseUnlockBloc>();
    di.sl.registerFactoryParam<DatabaseUnlockBloc, String, void>(
      (path, _) => DatabaseUnlockBloc(
        databasePath: path,
        biometricDataSource: di.sl<BiometricDataSource>(),
        databaseSessionCoordinator: _BiometricRequired(),
      ),
    );
    minimize(tester);
    await passes(tester, 61);
    expect(session.locks, 1);

    restore(tester);
    for (var frame = 0; frame < 40; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
    }

    expect(biometric.calls, 1);
  }, variant: macOS);

  testWidgets('a hidden window with Never locks fully after 15 minutes, also '
      'slept through', (tester) async {
    await pumpShell(tester, timeout: null);
    minimize(tester);
    expect(bridge.isLocked!(), isFalse);
    asleep = const Duration(minutes: 15);

    expect(bridge.isLocked!(), isTrue);
    expect(session.locks, 1);
  }, variant: macOS);

  testWidgets('a phone still waits for the resume, which restarts the '
      'countdown', (tester) async {
    await pumpShell(tester);
    unfocus(tester);
    await passes(tester, 59);
    focus(tester);
    await passes(tester, 59);

    expectLocked(false);
  });
}

class _Events extends BlocObserver {
  final events = <Object?>[];

  @override
  void onEvent(Bloc<dynamic, dynamic> bloc, Object? event) {
    super.onEvent(bloc, event);
    events.add(event);
  }
}

class _Session implements VaultSessionCoordinator {
  _Session(this.timeout);

  final int? timeout;
  int locks = 0;

  @override
  Future<void> lockVault({required String currentDatabasePath}) async =>
      locks++;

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
  }) async => timeout;

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Biometric implements BiometricDataSource {
  _Biometric(this.unlock);

  Completer<bool> unlock;

  @override
  Future<bool> isBiometricAvailable() async => true;
  @override
  Future<bool> authenticate({required String reason}) {
    calls++;
    return unlock.future;
  }

  int calls = 0;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Unlocking implements DatabaseSessionCoordinator {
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

class _BiometricRequired implements DatabaseSessionCoordinator {
  @override
  Future<UnlockBootstrapResult> initializeUnlock({
    required String databasePath,
    required bool biometricAvailable,
  }) async => const UnlockBootstrapResult(
    keyFilePath: null,
    biometricRequired: true,
    biometricAvailable: true,
  );

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _NoCalls implements DatabaseSessionCoordinator {
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}
