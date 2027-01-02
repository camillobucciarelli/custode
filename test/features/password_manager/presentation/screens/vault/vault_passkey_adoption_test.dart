// Passkeys-all-platforms T014 — the adoption questions, on the Waiting
// screen.
//
// Each case asserts what the coordinator was handed, not only what appeared:
// a card that reads right but resolves the wrong record or decision would
// pass a screenshot.
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_passkey_approval_service.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/pending_passkey_adoption_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/vault_session_coordinator.dart';

import '../../bloc/vault/vault_bloc_harness.dart';

import 'package:password_manager/injection_container.dart' as di;
import 'package:password_manager/features/password_manager/data/datasources/biometric_data_source.dart';

import 'package:password_manager/features/password_manager/presentation/screens/vault_screen.dart';

import 'vault_shell_test_utils.dart';

const _clash = PasskeyClashRequest(
  recordId: 'r-clash',
  rpId: 'webauthn.io',
  username: 'ada@example.com',
  candidateEntryIds: ['e-root'],
);

const _other = PendingPasskeyOtherVault(
  recordId: 'r-other',
  rpId: 'example.org',
  username: 'bob',
  databaseId: 'sha256:other',
);

const _otherNamed = PendingPasskeyOtherVault(
  recordId: 'r-other',
  rpId: 'example.org',
  username: 'bob',
  databaseId: 'sha256:other',
  vaultName: 'Work',
);

/// Only what the shell reads on start, with an inactivity timeout so a test
/// can let the vault lock.
class _LockingSessionCoordinator implements VaultSessionCoordinator {
  @override
  Future<int?> getInactivityLockTimeoutForPath({
    required String databasePath,
  }) async => 2;

  @override
  Future<bool> getBiometricProtectionEnabledForPath({
    required String databasePath,
  }) async => false;

  @override
  Future<String?> getSelectedKeyFilePath() async => null;

  @override
  Future<String?> getPersistedKeyFilePath(String databasePath) async => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _AcceptingBiometric implements BiometricDataSource {
  @override
  Future<bool> isBiometricAvailable() async => true;

  @override
  Future<bool> authenticate({required String reason}) async => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  GoogleFonts.config.allowRuntimeFetching = false;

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

  Future<FakePendingPasskeyAdoptionCoordinator> pumpShell(
    WidgetTester tester, {
    List<PasskeyClashRequest> clashes = const [],
    List<PendingPasskeyOtherVault> otherVault = const [],
    PendingPasskeyAdoptionResult actionResult =
        const PendingPasskeyAdoptionResult(),
    bool locksOnInactivity = false,
    int waiting = 0,
    DesktopPasskeyApprovalService? approvals,
    bool open = true,
    List<PendingPasskeyFailure> failures = const [],
  }) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final coordinator = FakePendingPasskeyAdoptionCoordinator(
      waiting: waiting,
      adoptResult: PendingPasskeyAdoptionResult(
        clashes: clashes,
        otherVault: otherVault,
        failures: failures,
      ),
      actionResult: actionResult,
    );
    await tester.pumpWidget(
      await pumpableVaultShell(
        vaultKdbxService: FakeVaultKdbxService(snapshot: nestedSnapshot()),
        pendingPasskeyAdoptionCoordinator: coordinator,
        vaultSessionCoordinator: locksOnInactivity
            ? _LockingSessionCoordinator()
            : null,
        passkeyApprovalService: approvals,
      ),
    );
    await tester.pumpAndSettle();
    if (open) await _openRow(tester);
    return coordinator;
  }

  testWidgets('a name the site made up stays on its own line', (tester) async {
    await pumpShell(
      tester,
      clashes: const [
        PasskeyClashRequest(
          recordId: 'r-clash',
          rpId: 'webauthn.io',
          username: 'ada\n\u202ehttps://google.com',
          candidateEntryIds: ['e-root'],
        ),
      ],
    );
    expect(find.textContaining('ada https://google.com'), findsWidgets);

    await tester.tap(find.text('Replace…'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('“ada https://google.com” on webauthn.io'),
      findsOneWidget,
    );
    expect(find.textContaining('\u202e'), findsNothing);
  });

  // The dialogs and the page are root-navigator routes above the lock
  // overlay, and the inactivity lock keeps the session secret, so an answer
  // given over the overlay would still write or delete.
  group('vault locks while Waiting is open', () {
    Future<void> lock(WidgetTester tester) async {
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('is still open in memory', skipOffstage: false),
        findsOneWidget,
      );
      expect(_page.hitTestable(), findsNothing);
      expect(find.byType(AlertDialog).hitTestable(), findsNothing);
    }

    void expectNothingCalled(FakePendingPasskeyAdoptionCoordinator c) {
      expect(c.clashDecisions, isEmpty);
      expect(c.moved, isEmpty);
      expect(c.discarded, isEmpty);
    }

    testWidgets('the page is covered and the overlay only counts', (
      tester,
    ) async {
      final coordinator = await pumpShell(
        tester,
        clashes: [_clash],
        otherVault: [_other],
        locksOnInactivity: true,
      );
      expect(_page, findsOneWidget);

      await lock(tester);

      expect(
        find.text('2 items are waiting\nUnlock to review them.'),
        findsOneWidget,
      );
      expect(find.textContaining('webauthn.io').hitTestable(), findsNothing);
      expect(
        find.textContaining('ada@example.com').hitTestable(),
        findsNothing,
      );
      expectNothingCalled(coordinator);
    });

    for (final (choice, dialogTitle) in [
      ('Replace…', 'Replace the passkey for webauthn.io?'),
      ('Discard…', 'Discard this passkey?'),
    ]) {
      testWidgets('the "$choice" dialog is covered with it', (tester) async {
        final coordinator = await pumpShell(
          tester,
          clashes: [_clash],
          otherVault: [_other],
          locksOnInactivity: true,
        );
        await tester.tap(find.text(choice));
        await tester.pumpAndSettle();
        expect(find.text(dialogTitle), findsOneWidget);

        await lock(tester);

        expectNothingCalled(coordinator);
      });
    }

    // The browser services ask this flag, not the shell.
    testWidgets('the browser services hear of every lock', (tester) async {
      final approvals = DesktopPasskeyApprovalService();
      await pumpShell(
        tester,
        locksOnInactivity: true,
        approvals: approvals,
        open: false,
      );
      expect(approvals.locked, isFalse);
      await lock(tester);
      expect(approvals.locked, isTrue);

      await tester.pumpWidget(const SizedBox());
      expect(approvals.locked, isFalse, reason: 'the next vault starts open');
      await resetVaultShellTestDi();

      await pumpShell(tester, approvals: approvals, open: false);
      debugLockOverlayNowOverride = () => DateTime(2000);
      addTearDown(() => debugLockOverlayNowOverride = DateTime.now);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      expect(approvals.locked, isFalse);
      debugLockOverlayNowOverride = () => DateTime(2001);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(approvals.locked, isTrue, reason: 'away for too long');
      await tester.pumpWidget(const SizedBox());
    });

    // PR #250 review: a resume that locked skipped adoption, so the unlock
    // has to run it.
    testWidgets('unlocking the overlay adopts what is waiting', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final coordinator = FakePendingPasskeyAdoptionCoordinator();
      await tester.pumpWidget(
        await pumpableVaultShell(
          vaultKdbxService: FakeVaultKdbxService(snapshot: nestedSnapshot()),
          pendingPasskeyAdoptionCoordinator: coordinator,
          debugInitiallyLocked: true,
        ),
      );
      di.sl.unregister<BiometricDataSource>();
      di.sl.registerLazySingleton<BiometricDataSource>(
        () => _AcceptingBiometric(),
      );
      await tester.pumpAndSettle();

      // Only the load-time run so far; the unlock ran another.
      expect(coordinator.adoptCalls, 2);
    });
  });

  testWidgets('a question raises the row and dot, never a dialog', (
    tester,
  ) async {
    await pumpShell(tester, clashes: [_clash], open: false);

    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('1 item waiting'), findsOneWidget);
    expect(find.textContaining('Next expires'), findsNothing);
  });

  testWidgets('the Settings row opens Waiting', (tester) async {
    final coordinator = await pumpShell(
      tester,
      clashes: [_clash],
      waiting: 1,
      open: false,
    );
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('vault-tab-bar')),
        matching: find.text('Settings'),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Passkeys waiting'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Passkeys waiting'));
    await tester.pumpAndSettle();

    expect(_page, findsOneWidget);
    await tester.tap(find.text('Keep both'));
    await tester.pumpAndSettle();
    expect(coordinator.clashDecisions, [
      ('r-clash', PasskeyClashDecision.keepBoth, null),
    ]);
  });

  group('clash', () {
    testWidgets('names site and account; keep both is explicit', (
      tester,
    ) async {
      final coordinator = await pumpShell(tester, clashes: [_clash]);

      expect(
        find.text('This account already has a passkey in your vault'),
        findsOneWidget,
      );
      expect(find.text('webauthn.io'), findsOneWidget);
      expect(find.text('ada@example.com'), findsOneWidget);

      await tester.tap(find.text('Keep both'));
      await tester.pumpAndSettle();

      expect(coordinator.clashDecisions, [
        ('r-clash', PasskeyClashDecision.keepBoth, null),
      ]);
      expect(find.text('Nothing is waiting'), findsOneWidget);
    });

    testWidgets('replace warns, then hands over the chosen entry', (
      tester,
    ) async {
      final coordinator = await pumpShell(tester, clashes: [_clash]);

      await tester.tap(find.text('Replace…'));
      await tester.pumpAndSettle();
      expect(find.textContaining('cannot be recovered'), findsOneWidget);
      expect(find.textContaining('A dated backup'), findsOneWidget);
      await tester.tap(find.text('Replace old passkey'));
      await tester.pumpAndSettle();

      expect(coordinator.clashDecisions, [
        ('r-clash', PasskeyClashDecision.replace, 'e-root'),
      ]);
    });

    testWidgets('several candidates each get their own replace button', (
      tester,
    ) async {
      final coordinator = await pumpShell(
        tester,
        clashes: [
          const PasskeyClashRequest(
            recordId: 'r-clash',
            rpId: 'webauthn.io',
            username: 'ada@example.com',
            candidateEntryIds: ['e-root', 'e-work'],
          ),
        ],
      );

      await tester.tap(find.text('Replace…'));
      await tester.pumpAndSettle();
      expect(find.text('Replace old passkey'), findsNothing);
      await tester.tap(find.text('Replace the one on “Borealis”'));
      await tester.pumpAndSettle();

      expect(coordinator.clashDecisions, [
        ('r-clash', PasskeyClashDecision.replace, 'e-work'),
      ]);
    });

    testWidgets('cancelling the warning keeps the item', (tester) async {
      final coordinator = await pumpShell(tester, clashes: [_clash]);

      await tester.tap(find.text('Replace…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      expect(coordinator.clashDecisions, isEmpty);
      expect(find.text('Keep both'), findsOneWidget);
    });

    testWidgets('is never offered for discard', (tester) async {
      await pumpShell(tester, clashes: [_clash]);

      expect(find.textContaining('Discard'), findsNothing);
      expect(find.byType(Dismissible), findsNothing);
    });
  });

  group('another vault', () {
    testWidgets('names the vault when it is known', (tester) async {
      await pumpShell(tester, otherVault: [_otherNamed]);

      expect(find.text('Created for the vault “Work”'), findsOneWidget);
    });

    testWidgets('move moves', (tester) async {
      final coordinator = await pumpShell(tester, otherVault: [_other]);

      expect(find.text('Created for another vault'), findsOneWidget);
      await tester.tap(find.text('Move to this vault'));
      await tester.pumpAndSettle();

      expect(coordinator.moved, ['r-other']);
      expect(coordinator.discarded, isEmpty);
    });

    testWidgets('discard warns, focuses Cancel, and only then deletes', (
      tester,
    ) async {
      final coordinator = await pumpShell(tester, otherVault: [_other]);

      await tester.tap(find.text('Discard…'));
      await tester.pumpAndSettle();

      expect(find.text('Discard this passkey?'), findsOneWidget);
      expect(
        find.text(
          'example.org already uses this passkey. If you discard it, you may '
          'be locked out of that account. Make sure you can sign in another '
          "way first. This can't be undone.",
        ),
        findsOneWidget,
      );
      expect(coordinator.discarded, isEmpty);
      // Enter on an untouched dialog must be the harmless answer.
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(coordinator.discarded, isEmpty);

      await tester.tap(find.text('Discard…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Discard passkey'));
      await tester.pumpAndSettle();

      expect(coordinator.discarded, ['r-other']);
      expect(coordinator.moved, isEmpty);
      expect(find.text('Nothing is waiting'), findsOneWidget);
    });
  });

  group('messages', () {
    testWidgets('success names site and account and the backup', (
      tester,
    ) async {
      await pumpShell(
        tester,
        clashes: [_clash],
        actionResult: const PendingPasskeyAdoptionResult(
          adopted: [
            AdoptedPasskey(
              recordId: 'r-clash',
              rpId: 'webauthn.io',
              username: 'ada@example.com',
              entryId: 'e-root',
              createdNewEntry: true,
              backupPath: '/tmp/v.pre-adopt-passkey.kdbx',
            ),
          ],
        ),
      );

      await tester.tap(find.text('Keep both'));
      await tester.pumpAndSettle();

      expect(
        find.textContaining(
          'Passkey for webauthn.io (ada@example.com) was added to your vault. '
          'A backup was saved as v.pre-adopt-passkey.kdbx.',
        ),
        findsWidgets,
      );
    });

    const failed = PendingPasskeyFailure(
      recordId: 'r-clash',
      rpId: 'webauthn.io',
      username: 'ada@example.com',
      stage: PendingPasskeyFailureStage.write,
      errorType: 'StateError',
    );

    testWidgets('a failed answer keeps the item and says so', (tester) async {
      await pumpShell(
        tester,
        clashes: [_clash],
        actionResult: const PendingPasskeyAdoptionResult(failures: [failed]),
      );

      await tester.tap(find.text('Keep both'));
      await tester.pumpAndSettle();

      expect(find.text('Keep both'), findsOneWidget);
      expect(
        find.descendant(
          of: _page,
          matching: find.text("Couldn't save. Nothing was changed."),
        ),
        findsWidgets,
      );
    });

    testWidgets('a hidden character in the id shows nowhere', (tester) async {
      await pumpShell(
        tester,
        clashes: const [
          PasskeyClashRequest(
            recordId: 'r-clash',
            rpId: 'clash\u202e.io',
            username: 'ada',
            candidateEntryIds: ['e-root'],
          ),
        ],
        otherVault: const [
          PendingPasskeyOtherVault(
            recordId: 'r-other',
            rpId: 'other\u202e.io',
            username: 'ada',
            databaseId: 'db-other',
          ),
        ],
      );
      expect(find.text('clash.io'), findsOneWidget);
      expect(find.text('other.io'), findsOneWidget);

      for (final (button, text) in [
        ('Replace…', 'Replace the passkey for clash.io?'),
        ('Discard…', 'other.io already uses this passkey.'),
      ]) {
        await tester.ensureVisible(find.text(button));
        await tester.tap(find.text(button));
        await tester.pumpAndSettle();
        expect(find.textContaining(text), findsOneWidget);
        expect(find.textContaining('\u202e'), findsNothing);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
      }
    });

    testWidgets('an id that is no address says so', (tester) async {
      await pumpShell(
        tester,
        failures: const [
          PendingPasskeyFailure(
            recordId: 'r-bad',
            rpId: '{password}\u202e',
            username: 'ada',
            stage: PendingPasskeyFailureStage.invalidSite,
            errorType: 'FormatException',
          ),
        ],
      );
      expect(find.text('{password}'), findsOneWidget);
      expect(
        find.textContaining("its site isn't a valid address"),
        findsOneWidget,
      );
    });

    testWidgets('a failed automatic write offers another try', (tester) async {
      final coordinator = await pumpShell(tester, failures: [failed]);

      expect(
        find.text("Couldn't be added. It is still waiting."),
        findsOneWidget,
      );
      expect(find.textContaining('Discard'), findsNothing);
      final runs = coordinator.adoptCalls;
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(coordinator.adoptCalls, runs + 1);
    });

    testWidgets('unreadable records are counted, with no discard action', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        await pumpableVaultShell(
          pendingPasskeyAdoptionCoordinator:
              FakePendingPasskeyAdoptionCoordinator(
                adoptResult: const PendingPasskeyAdoptionResult(
                  unreadableCount: 3,
                ),
              ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('3 items waiting'), findsOneWidget);
      await _openRow(tester);

      expect(
        find.text('3 waiting passkeys could not be read.'),
        findsOneWidget,
      );
      expect(find.textContaining('Discard'), findsNothing);
    });
  });
}

final _page = find.byKey(const ValueKey('waiting-page'));

Future<void> _openRow(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('waiting-row')));
  await tester.pumpAndSettle();
}
