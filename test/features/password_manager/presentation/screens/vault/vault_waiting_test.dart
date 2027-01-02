// The Waiting screen: site links, captured logins, one-time code links, the
// row and dots that point at it, and what a locked vault says.
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:password_manager/features/password_manager/domain/models/apple_autofill_v2_models.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_entry.dart';
import 'package:password_manager/features/password_manager/domain/services/apple_autofill_v2_payload_mapper.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/vault/vault_bloc.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/vault/vault_event.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/vault/vault_state.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/android_autofill_save_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/otpauth_deep_link_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/pending_passkey_adoption_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/session_secret_holder.dart';
import 'package:password_manager/features/password_manager/presentation/utils/waiting_counts.dart';
import 'package:password_manager/injection_container.dart' as di;

import '../../bloc/vault/vault_bloc_harness.dart'
    show FakePendingPasskeyAdoptionCoordinator;
import 'vault_shell_test_utils.dart';
import 'vault_waiting_fixture.dart';

const _failed = "Couldn't save. Nothing was changed.";
const _otp = 'otpauth://totp/GitHub:ada?secret=JBSWY3DPEHPK3PXP&issuer=GitHub';

/// The record a capture of token `one` updates.
const _matching = VaultEntry(
  id: 'e1',
  groupId: 'root',
  title: 'One',
  username: 'ada',
  password: 'pw',
  url: 'https://one.example.com',
  notes: 'old',
);

final _row = find.byKey(const ValueKey('waiting-row'));
final _page = find.byKey(const ValueKey('waiting-page'));

void main() {
  tearDown(resetVaultShellTestDi);

  Future<void> pump(
    WidgetTester tester, {
    WaitingKdbx? kdbx,
    FakeAssociations? links,
    FakeCaptureClient? capture,
    Size size = const Size(390, 844),
    bool locked = false,
    PendingPasskeyAdoptionCoordinator? adoption,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final vault = kdbx ?? WaitingKdbx();
    await tester.pumpWidget(
      await pumpableVaultShell(
        vaultKdbxService: vault,
        appleAutofillV2Coordinator: links,
        debugInitiallyLocked: locked,
        pendingPasskeyAdoptionCoordinator: adoption,
        androidAutofillSaveCoordinator: capture == null
            ? null
            : AndroidAutofillSaveCoordinator(
                client: capture,
                mapper: const AppleAutofillV2PayloadMapper(),
                vaultKdbxService: vault,
                sessionSecretHolder: SessionSecretHolder()..set('pw'),
              ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> open(WidgetTester tester) async {
    await tester.tap(_row);
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String label) async {
    await tester.tap(find.text(label).last);
    await tester.pumpAndSettle();
  }

  VaultBloc bloc(WidgetTester tester) => BlocProvider.of<VaultBloc>(
    tester.element(
      find.byKey(const ValueKey('vault-tab-bar'), skipOffstage: false),
    ),
  );

  void edit(WidgetTester tester, String notes) {
    bloc(tester).add(
      UpdateVaultEntry(
        entryId: 'e1',
        title: 'Renamed',
        username: 'ada',
        password: 'pw',
        url: 'https://one.example.com',
        notes: notes,
      ),
    );
  }

  Future<void> resume(WidgetTester tester) async {
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pump();
  }

  /// Answers are ignored for half a second after the list has moved.
  Future<void> rearm(WidgetTester tester) =>
      tester.pump(const Duration(milliseconds: 500));

  /// The capture holder arms a five minute expiry: let it run out.
  Future<void> drain(WidgetTester tester) =>
      tester.pump(const Duration(minutes: 6));

  test('the count adds every kind', () {
    expect(waitingItemCount(VaultState.initial(databasePath: 'p')), 0);
    expect(
      waitingItemCount(
        VaultState(
          databasePath: 'p',
          passkeyUnreadableCount: 2,
          pendingAppleAutofillAssociations: [siteLink('a', 'x.com', 1)],
        ),
        generatedPasswords: 1,
        oneTimeCodes: 3,
      ),
      7,
    );
  });

  testWidgets('no row at zero', (tester) async {
    await pump(tester);
    expect(_row, findsNothing);
  });

  group('site link', () {
    FakeAssociations two() => FakeAssociations([
      siteLink('new', 'b.example.com', 2),
      siteLink('old', 'accounts.google.com', 1),
    ]);

    testWidgets('lists oldest first, with labels that name the item', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await pump(tester, links: two());
      expect(find.text('2 items waiting'), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
      await open(tester);

      expect(find.text('Waiting'), findsOneWidget);
      expect(find.text('Site links'), findsOneWidget);
      expect(find.text('Link to Google · ada@example.com'), findsNWidgets(2));
      expect(
        tester.getTopLeft(find.text('accounts.google.com')).dy,
        lessThan(tester.getTopLeft(find.text('b.example.com')).dy),
      );
      expect(
        find.bySemanticsLabel('Link accounts.google.com to Google'),
        findsOneWidget,
      );
      for (final button in find.byType(TextButton).evaluate()) {
        expect(button.size!.height, greaterThanOrEqualTo(44));
      }
      semantics.dispose();
    });

    testWidgets('link writes, focus moves on, dont link only clears', (
      tester,
    ) async {
      final kdbx = WaitingKdbx();
      final links = two();
      await pump(tester, kdbx: kdbx, links: links);
      await open(tester);

      await tester.tap(find.text('Link').first);
      await tester.pumpAndSettle();
      expect(kdbx.updated, hasLength(1));
      expect(links.cleared, ['old']);
      // The next card's title has the focus: Enter answers nothing there.
      bool focused(Finder text) =>
          Focus.of(tester.element(text)).hasPrimaryFocus;
      expect(focused(find.text('b.example.com')), isTrue);
      await rearm(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(links.cleared, ['old']);

      // Tab goes on to its actions, and never back to a title.
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(focused(find.text('Link')), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(focused(find.text("Don't link")), isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(links.cleared, ['old', 'new']);
      expect(kdbx.updated, hasLength(1));
      expect(find.text('Nothing is waiting'), findsOneWidget);
      expect(
        find.text(
          'Logins, passkeys and links that need your answer appear here.',
        ),
        findsOneWidget,
      );
    });

    testWidgets('a second tap during the write writes once', (tester) async {
      final gate = Completer<void>();
      final kdbx = WaitingKdbx()..gate = gate.future;
      await pump(tester, kdbx: kdbx, links: two());
      await open(tester);

      await tester.tap(find.text('Link').first);
      await tester.tap(find.text('Link').last);
      await tester.pump();
      await tester.tap(find.text('Link').first, warnIfMissed: false);
      gate.complete();
      await tester.pumpAndSettle();

      expect(kdbx.updated, hasLength(1));
      expect(find.text('Link'), findsOneWidget);
    });

    FakeAssociations three() => FakeAssociations([
      siteLink('a', 'a.com', 1),
      siteLink('b', 'b.com', 2),
      siteLink('c', 'c.com', 3),
    ]);

    testWidgets('a double tap answers one card', (tester) async {
      final links = three();
      await pump(tester, links: links);
      await open(tester);
      final at = tester.getCenter(find.text("Don't link").first);

      await tester.tapAt(at);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.tapAt(at);
      await tester.pumpAndSettle();
      expect(links.cleared, ['a']);

      await rearm(tester);
      await tester.tapAt(at);
      await tester.pumpAndSettle();
      expect(links.cleared, ['a', 'b']);
    });

    testWidgets('holding Enter answers one card', (tester) async {
      final links = three();
      await pump(tester, links: links);
      await open(tester);
      Focus.of(tester.element(find.text('Link').first)).requestFocus();
      await tester.pump();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 40));
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
      }
      await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      expect(links.cleared, ['a']);
    });

    testWidgets('a resume during the write lets no second one in', (
      tester,
    ) async {
      final kdbx = OneRecordKdbx();
      final links = three();
      await pump(
        tester,
        kdbx: kdbx,
        links: links,
        adoption: FakePendingPasskeyAdoptionCoordinator(),
      );
      await open(tester);
      final gate = Completer<void>();
      kdbx.gate = gate.future;

      await tester.tap(find.text('Link').first);
      await tester.pump();
      await resume(tester);
      await rearm(tester);
      expect(bloc(tester).state.isSaving, isTrue);
      await tester.tap(find.text('Link').last, warnIfMissed: false);
      gate.complete();
      await tester.pumpAndSettle();
      expect(links.cleared, ['a']);
      expect(kdbx.entry!.url, contains('a.com'));

      await rearm(tester);
      await tester.tap(find.text('Link').first);
      await tester.pumpAndSettle();
      expect(links.cleared, ['a', 'b']);
      expect(kdbx.entry!.url, contains('a.com'));
      expect(kdbx.entry!.customFields.single.value, contains('b.com'));
    });

    testWidgets('a failed write keeps the item', (tester) async {
      final links = two();
      await pump(tester, kdbx: WaitingKdbx()..fail = true, links: links);
      await open(tester);

      await tester.tap(find.text('Link').first);
      await tester.pumpAndSettle();

      expect(links.cleared, isEmpty);
      expect(find.text('Link'), findsNWidgets(2));
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('waiting-old')),
          matching: find.text(_failed),
        ),
        findsOneWidget,
      );
    });
  });

  group('captured login', () {
    const prompt = 'Save to your vault?';

    testWidgets('prompts once; Not now keeps it in Waiting', (tester) async {
      final capture = FakeCaptureClient()..token = 'one';
      await pump(tester, capture: capture);
      expect(find.text(prompt), findsOneWidget);
      await tap(tester, 'Not now');

      expect(find.text(prompt), findsNothing);
      expect(capture.resolved, isEmpty);
      expect(find.text('Next expires in 4:59'), findsOneWidget);
      await open(tester);
      expect(find.text('Save login'), findsOneWidget);
      expect(find.text('one.example.com'), findsOneWidget);
      expect(find.text('ada'), findsOneWidget);
      await drain(tester);
    });

    testWidgets('the prompt and the card show the name that is stored', (
      tester,
    ) async {
      final capture = FakeCaptureClient()
        ..token = 'one'
        ..username = '{PASSWORD}\u202e\nbob';
      await pump(tester, capture: capture);
      expect(find.textContaining('for (PASSWORD) bob on'), findsOneWidget);
      await tap(tester, 'Not now');
      await open(tester);
      expect(find.text('(PASSWORD) bob'), findsOneWidget);
      await drain(tester);
    });

    testWidgets('discard is the remembered no', (tester) async {
      final capture = FakeCaptureClient()..token = 'one';
      await pump(tester, capture: capture);
      await tap(tester, 'Not now');
      await open(tester);
      await tap(tester, 'Discard');

      expect(capture.resolved, [
        ('one', AndroidAutofillCaptureOutcome.declined),
      ]);
      expect(find.text('Nothing is waiting'), findsOneWidget);
    });

    testWidgets('a failed save keeps it, and saving again works', (
      tester,
    ) async {
      final kdbx = WaitingKdbx()..fail = true;
      final capture = FakeCaptureClient()..token = 'one';
      await pump(tester, kdbx: kdbx, capture: capture);
      await tap(tester, 'Save');
      expect(capture.resolved, isEmpty);
      expect(find.text('1 item waiting'), findsOneWidget);
      expect(find.text(prompt), findsNothing);

      await open(tester);
      expect(find.text(_failed), findsWidgets);
      kdbx.fail = false;
      await tap(tester, 'Save');

      expect(kdbx.created, hasLength(1));
      expect(capture.resolved, [('one', AndroidAutofillCaptureOutcome.saved)]);
      expect(find.text('Nothing is waiting'), findsOneWidget);
    });

    testWidgets('update keeps what was edited while it waited', (tester) async {
      final kdbx = OneRecordKdbx(_matching);
      await pump(
        tester,
        kdbx: kdbx,
        capture: FakeCaptureClient()..token = 'one',
      );
      await tap(tester, 'Not now');
      edit(tester, 'new');
      await tester.pumpAndSettle();

      await open(tester);
      await tap(tester, 'Update');

      expect(kdbx.entry!.password, 'submitted');
      expect(kdbx.entry!.notes, 'new');
      expect(kdbx.entry!.title, 'Renamed');
    });

    for (final keeps in [true, false, null]) {
      testWidgets('the update says what happens to the old password, kept: '
          '$keeps', (tester) async {
        await pump(
          tester,
          kdbx: OneRecordKdbx(_matching)..keepsHistory = keeps,
          capture: FakeCaptureClient()..token = 'one',
        );
        expect(find.text('Update this password?'), findsOneWidget);
        expect(
          find.textContaining('The previous one is kept in the'),
          keeps ?? false ? findsOneWidget : findsNothing,
        );
        expect(
          find.textContaining('will be replaced for good'),
          keeps ?? false ? findsNothing : findsOneWidget,
        );
        await tap(tester, 'Update');
      });
    }

    testWidgets('an update whose record is gone says so and waits as a new '
        'login', (tester) async {
      final kdbx = OneRecordKdbx(_matching);
      final capture = FakeCaptureClient()..token = 'one';
      await pump(tester, kdbx: kdbx, capture: capture);
      await tap(tester, 'Not now');
      await open(tester);
      expect(find.text('Update password'), findsOneWidget);

      kdbx.entry = null;
      await tap(tester, 'Update');

      expect(
        find.textContaining('That record is no longer in your vault.'),
        findsOneWidget,
      );
      expect(capture.resolved, isEmpty);
      expect(kdbx.created, isEmpty);
      expect(find.text('Save login'), findsOneWidget);

      await rearm(tester);
      await tap(tester, 'Save');
      expect(kdbx.created, hasLength(1));
    });

    testWidgets('one that arrives during another write is asked about after '
        'it', (tester) async {
      final kdbx = OneRecordKdbx();
      final capture = FakeCaptureClient();
      await pump(tester, kdbx: kdbx, capture: capture);
      final gate = Completer<void>();
      kdbx.gate = gate.future;
      edit(tester, '');
      await tester.pump();

      capture.token = 'two';
      await resume(tester);
      expect(find.text(prompt), findsNothing);
      gate.complete();
      await tester.pumpAndSettle();

      expect(find.text(prompt), findsOneWidget);
      await drain(tester);
    });

    testWidgets('a Save during another write says so and keeps it', (
      tester,
    ) async {
      final kdbx = OneRecordKdbx();
      final capture = FakeCaptureClient()..token = 'one';
      await pump(tester, kdbx: kdbx, capture: capture);
      final gate = Completer<void>();
      kdbx.gate = gate.future;
      edit(tester, '');
      await tester.pump();

      await tester.tap(find.text('Save'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(kAnswerRefusedWhileSaving), findsOneWidget);

      gate.complete();
      await tester.pumpAndSettle();
      expect(kdbx.created, isEmpty);
      expect(capture.resolved, isEmpty);
      expect(find.text('1 item waiting'), findsOneWidget);
      await drain(tester);
    });

    testWidgets('leaves when its five minutes are over', (tester) async {
      final capture = FakeCaptureClient()..token = 'one';
      await pump(tester, capture: capture);
      await tap(tester, 'Not now');
      await open(tester);

      await tester.pump(const Duration(minutes: 5));
      await tester.pumpAndSettle();

      expect(find.text('Nothing is waiting'), findsOneWidget);
      expect(capture.resolved, isEmpty);
    });

    testWidgets('a password with a placeholder is not saved, and the reason '
        'does not show it', (tester) async {
      final kdbx = WaitingKdbx();
      final capture = FakeCaptureClient()
        ..token = 'one'
        ..password = 'x{REF:P@T:Bank}';
      await pump(tester, kdbx: kdbx, capture: capture);
      await tap(tester, 'Save');

      expect(find.textContaining('Not saved. This password'), findsOneWidget);
      expect(find.textContaining('Bank'), findsNothing);
      expect(kdbx.created, isEmpty);
      expect(find.text('1 item waiting'), findsNothing);
    });

    testWidgets('a prompt answered past the limit says it was discarded', (
      tester,
    ) async {
      final kdbx = WaitingKdbx();
      final capture = FakeCaptureClient()..token = 'one';
      await pump(tester, kdbx: kdbx, capture: capture);

      await tester.pump(const Duration(minutes: 5));
      await tap(tester, 'Save');

      expect(
        find.text('Not saved. The credential was discarded.'),
        findsOneWidget,
      );
      expect(kdbx.created, isEmpty);
      expect(find.text('1 item waiting'), findsNothing);
    });
  });

  group('one-time code link', () {
    Future<OtpAuthDeepLinkCoordinator> receive(WidgetTester tester) async {
      final coordinator = di.sl<OtpAuthDeepLinkCoordinator>()..receiveUrl(_otp);
      await tester.pumpAndSettle();
      return coordinator;
    }

    testWidgets('prompts once; closing it keeps the link until discarded', (
      tester,
    ) async {
      await pump(tester);
      final coordinator = await receive(tester);
      expect(find.text('Add OTP account?'), findsOneWidget);
      await tap(tester, 'Not now');

      expect(find.text('1 item waiting'), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
      await open(tester);
      expect(find.text('One-time codes'), findsOneWidget);
      await tap(tester, 'Discard');

      expect(coordinator.waiting.value, isEmpty);
      expect(find.text('Nothing is waiting'), findsOneWidget);
    });

    testWidgets('review: cancel keeps, save removes, failure keeps', (
      tester,
    ) async {
      final kdbx = WaitingKdbx();
      await pump(tester, kdbx: kdbx);
      final coordinator = await receive(tester);
      await tap(tester, 'Not now');
      await open(tester);

      await tap(tester, 'Review');
      await tester.tap(find.byTooltip('Cancel'));
      await tester.pumpAndSettle();
      expect(coordinator.waiting.value, hasLength(1));

      kdbx.fail = true;
      await tap(tester, 'Review');
      await tester.tap(find.byTooltip('Save'));
      await tester.pumpAndSettle();
      expect(coordinator.waiting.value, hasLength(1));
      expect(find.text(_failed), findsOneWidget);

      kdbx.fail = false;
      await tap(tester, 'Review');
      await tester.tap(find.byTooltip('Save'));
      await tester.pumpAndSettle();
      expect(coordinator.waiting.value, isEmpty);
      expect(kdbx.created, ['GitHub']);
      expect(find.text('Nothing is waiting'), findsOneWidget);
    });

    testWidgets('opened twice it asks once, and again on a later scan', (
      tester,
    ) async {
      await pump(tester);
      di.sl<OtpAuthDeepLinkCoordinator>().receiveUrl(_otp);
      await receive(tester);
      await tap(tester, 'Review');
      await tester.tap(find.byTooltip('Save'));
      await tester.pumpAndSettle();
      expect(find.text('Add OTP account?'), findsNothing);

      await receive(tester);
      expect(find.text('Add OTP account?'), findsOneWidget);
      await tap(tester, 'Not now');
      // Still waiting, but scanned again on purpose.
      await receive(tester);
      expect(find.text('Add OTP account?'), findsOneWidget);
      await tap(tester, 'Not now');
      expect(find.text('1 item waiting'), findsOneWidget);
    });

    testWidgets('the saved link holds no placeholder', (tester) async {
      final kdbx = WaitingKdbx();
      await pump(tester, kdbx: kdbx);
      di.sl<OtpAuthDeepLinkCoordinator>().receiveUrl('$_otp&x={PASSWORD}');
      await tester.pumpAndSettle();
      await tap(tester, 'Review');
      await tester.tap(find.byTooltip('Save'));
      await tester.pumpAndSettle();

      final field = kdbx.createdFields.single.single;
      expect((field.key, field.value), ('otp', '$_otp&x=%7BPASSWORD%7D'));
    });

    testWidgets('behind the lock overlay it only counts, then asks', (
      tester,
    ) async {
      await pump(tester, locked: true);
      await receive(tester);

      expect(find.byType(AlertDialog), findsNothing);
      expect(
        find.text('1 item is waiting\nUnlock to review it.'),
        findsOneWidget,
      );
      expect(find.textContaining('GitHub'), findsNothing);
    });
  });

  testWidgets('the locked overlay says nothing at zero', (tester) async {
    await pump(tester, locked: true);
    expect(find.textContaining('waiting'), findsNothing);
  });

  testWidgets('the Vault dot shows only from another destination', (
    tester,
  ) async {
    await pump(tester, links: FakeAssociations([siteLink('a', 'x.com', 1)]));
    Finder dot() => find.descendant(
      of: find.byKey(const ValueKey('vault-tab-bar')),
      matching: find.byWidgetPredicate(
        (w) =>
            w is Container &&
            w.constraints?.maxWidth == 9 &&
            w.decoration is BoxDecoration,
      ),
    );
    // Settings has its own dot while auto-lock is unset.
    expect(dot(), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('vault-tab-bar')),
        matching: find.text('Health'),
      ),
    );
    await tester.pumpAndSettle();
    expect(dot(), findsNWidgets(2));
  });

  testWidgets('on desktop it opens in the detail pane, by keyboard', (
    tester,
  ) async {
    final links = FakeAssociations([siteLink('a', 'x.com', 1)]);
    await pump(tester, links: links, size: const Size(1280, 800));

    Focus.of(tester.element(find.text('1 item waiting'))).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    expect(
      find.descendant(
        of: find.byKey(const ValueKey('vault-detail-pane')),
        matching: _page,
      ),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('vault-list-pane')), findsOneWidget);

    Focus.of(tester.element(find.text('Link'))).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(links.cleared, ['a']);
  });

  testWidgets('scaled text wraps without overflow', (tester) async {
    await pump(
      tester,
      links: FakeAssociations([
        siteLink('a', 'a-very-long-site-name.accounts.example.com', 1),
      ]),
      size: const Size(360, 640),
    );
    await open(tester);

    tester.platformDispatcher.textScaleFactorTestValue = 2.5;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('Link'), findsOneWidget);
  });
}
