import 'dart:async';

import 'package:file_picker/file_picker.dart';
// ignore: implementation_imports
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:password_manager/features/password_manager/data/services/vault_kdbx_service.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_entry.dart';
import 'package:password_manager/features/password_manager/data/datasources/biometric_data_source.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_autofill_reveal_bridge_service.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_passkey_approval_service.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/database_unlock/database_unlock_bloc.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/database_session_coordinator.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_custom_field.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_entry_revision.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/vault_session_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/otpauth_deep_link_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/screens/vault_screen.dart';
import 'package:password_manager/injection_container.dart' as di;

import 'vault_navigation_fixture.dart';
import 'vault_shell_test_utils.dart';

const _lockText = 'is still open in memory';

/// Whatever is open when the inactivity lock engages stays alive beneath it,
/// and out of reach.
void main() {
  tearDown(() async {
    debugLockOverlayNowOverride = DateTime.now;
    await resetVaultShellTestDi();
  });

  /// Pumps a phone shell and returns the switch that passes the lock.
  Future<Completer<bool>> pumpShell(
    WidgetTester tester, {
    DesktopPasskeyApprovalService? approvals,
    NavigationFixtureVaultKdbxService? service,
    VaultSessionCoordinator? sessionCoordinator,
  }) async {
    tester.view.physicalSize = const Size(500, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final widget = await pumpableVaultShell(
      vaultKdbxService: service ?? NavigationFixtureVaultKdbxService(),
      passkeyApprovalService: approvals,
      vaultSessionCoordinator: sessionCoordinator,
    );
    final unlock = Completer<bool>();
    di.sl.unregister<BiometricDataSource>();
    di.sl.registerSingleton<BiometricDataSource>(_Biometric(unlock));
    await tester.pumpWidget(widget);
    await tester.pumpAndSettle();
    return unlock;
  }

  Future<void> lock(WidgetTester tester) async {
    debugLockOverlayNowOverride = () =>
        DateTime.now().subtract(const Duration(hours: 1));
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    debugLockOverlayNowOverride = DateTime.now;
    await tester.pump();
    for (final state in [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pumpAndSettle();
    expect(find.textContaining(_lockText, skipOffstage: false), findsOneWidget);
  }

  Future<void> unlockWith(WidgetTester tester, Completer<bool> unlock) async {
    unlock.complete(true);
    await tester.pumpAndSettle();
    expect(find.textContaining(_lockText), findsNothing);
  }

  Future<void> openDetail(WidgetTester tester) async {
    await tester.tap(find.text('Gmail').first);
    await tester.pumpAndSettle();
  }

  Future<void> openEditor(WidgetTester tester) async {
    await openDetail(tester);
    await tester.tap(find.byTooltip('Edit'));
    await tester.pumpAndSettle();
  }

  /// One message of Android's predictive back, as the engine sends it.
  Future<void> back(
    WidgetTester tester,
    String method, [
    double? progress,
  ]) async {
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      SystemChannels.backGesture.name,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall(
          method,
          progress == null
              ? null
              : {
                  'touchOffset': [5.0, 300.0],
                  'progress': progress,
                  'swipeEdge': 0,
                },
        ),
      ),
      (_) {},
    );
    await tester.pump();
  }

  final android = TargetPlatformVariant.only(TargetPlatform.android);

  testWidgets('predictive back pops an uncovered route', (tester) async {
    await pumpShell(tester);
    await openDetail(tester);

    await back(tester, 'startBackGesture', 0);
    await back(tester, 'updateBackGestureProgress', 0.5);
    await back(tester, 'commitBackGesture');
    await tester.pumpAndSettle();

    expect(find.byTooltip('Edit'), findsNothing);
  }, variant: android);

  for (final end in ['commitBackGesture', 'cancelBackGesture']) {
    testWidgets('predictive back does not reach a covered editor ($end)', (
      tester,
    ) async {
      final unlock = await pumpShell(tester);
      await openEditor(tester);
      await lock(tester);

      await back(tester, 'startBackGesture', 0);
      await back(tester, 'updateBackGestureProgress', 0.5);
      await back(tester, end);
      await tester.pumpAndSettle();
      await unlockWith(tester, unlock);

      expect(
        find.widgetWithText(TextFormField, 'Gmail').hitTestable(),
        findsOneWidget,
      );
    }, variant: android);

    testWidgets('a predictive back under way when the lock engages pops '
        'nothing ($end)', (tester) async {
      final unlock = await pumpShell(tester);
      await openDetail(tester);
      await back(tester, 'startBackGesture', 0);
      await back(tester, 'updateBackGestureProgress', 0.5);

      await lock(tester);
      await back(tester, end);
      await tester.pumpAndSettle();
      await unlockWith(tester, unlock);

      expect(find.byTooltip('Edit').hitTestable(), findsOneWidget);
    }, variant: android);
  }

  testWidgets('a button pressed before the lock does not fire', (tester) async {
    await pumpShell(tester);
    bool? answer;
    unawaited(
      showDialog<bool>(
        context: tester.element(find.text('Gmail').first),
        builder: (context) => AlertDialog(
          actions: [
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Yes'),
            ),
          ],
        ),
      ).then((value) => answer = value),
    );
    await tester.pumpAndSettle();
    final finger = await tester.startGesture(
      tester.getCenter(find.text('Yes')),
    );

    await lock(tester);
    await finger.up();
    await tester.pumpAndSettle();

    expect(answer, isNull);
  });

  testWidgets('a drag and a long press under way do not complete', (
    tester,
  ) async {
    await pumpShell(tester);
    var dropped = false;
    var pressed = false;
    unawaited(
      showDialog<void>(
        context: tester.element(find.text('Gmail').first),
        builder: (_) => Material(
          child: Column(
            children: [
              const Draggable<int>(
                data: 1,
                feedback: Text('x'),
                child: Text('drag'),
              ),
              DragTarget<int>(
                onAcceptWithDetails: (_) => dropped = true,
                builder: (_, _, _) =>
                    const SizedBox(height: 100, child: Text('target')),
              ),
              GestureDetector(
                onLongPress: () => pressed = true,
                child: const Text('hold'),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final drag = await tester.startGesture(tester.getCenter(find.text('drag')));
    await drag.moveTo(tester.getCenter(find.text('target')));
    final hold = await tester.startGesture(
      tester.getCenter(find.text('hold')),
      pointer: 7,
    );

    await lock(tester);
    await tester.pump(const Duration(seconds: 1));
    await drag.up();
    await hold.up();
    await tester.pumpAndSettle();

    expect(dropped, isFalse);
    expect(pressed, isFalse);
  });

  // A cancelled drag still ends for its recognizer, which would dismiss or pop.
  for (final (name, fling) in [('held past half', false), ('flung', true)]) {
    testWidgets('a sheet drag $name does not dismiss it at the lock', (
      tester,
    ) async {
      final unlock = await pumpShell(tester);
      var closed = false;
      unawaited(
        showModalBottomSheet<void>(
          context: tester.element(find.text('Gmail').first),
          useRootNavigator: true,
          builder: (_) => const SizedBox(
            height: 300,
            child: Column(children: [Text('grab'), TextField()]),
          ),
        ).then((_) => closed = true),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, 'typed');
      final finger = await tester.startGesture(
        tester.getCenter(find.text('grab')),
      );
      for (var i = 1; i <= 5; i++) {
        await finger.moveBy(
          Offset(0, fling ? 20 : 44),
          timeStamp: Duration(milliseconds: i * 8),
        );
        await tester.pump(const Duration(milliseconds: 8));
      }

      await lock(tester);
      await finger.up();
      await tester.pumpAndSettle();
      await unlockWith(tester, unlock);

      expect(closed, isFalse);
      expect(find.text('typed').hitTestable(), findsOneWidget);
    });

    testWidgets('a swipe back $name does not pop the page at the lock', (
      tester,
    ) async {
      final unlock = await pumpShell(tester);
      await openDetail(tester);
      final finger = await tester.startGesture(const Offset(5, 450));
      for (var i = 1; i <= 5; i++) {
        await finger.moveBy(
          Offset(fling ? 30 : 70, 0),
          timeStamp: Duration(milliseconds: i * 8),
        );
        await tester.pump(const Duration(milliseconds: 8));
      }

      await lock(tester);
      await finger.up();
      await tester.pumpAndSettle();
      await unlockWith(tester, unlock);

      expect(find.byTooltip('Edit').hitTestable(), findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  }

  testWidgets('a save under way finishes beneath the lock', (tester) async {
    final service = _SlowSave();
    final unlock = await pumpShell(tester, service: service);
    await openEditor(tester);
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Gmail'),
      'Gmail work',
    );
    await tester.pump();
    await tester.tap(find.byTooltip('Save'));
    await tester.pump(const Duration(milliseconds: 500));

    // The saving spinner never settles, so the lock cannot be pumped to rest.
    service.gate.complete();
    await lock(tester);
    await unlockWith(tester, unlock);

    expect(service.calls.where((call) => call.kind == 'update'), hasLength(1));
    expect(find.text('Gmail work').hitTestable(), findsWidgets);
  });

  testWidgets('a trackpad drag does not dismiss a sheet at the lock', (
    tester,
  ) async {
    await pumpShell(tester);
    var closed = false;
    unawaited(
      showModalBottomSheet<void>(
        context: tester.element(find.text('Gmail').first),
        useRootNavigator: true,
        builder: (_) => const SizedBox(height: 300, child: Text('grab')),
      ).then((_) => closed = true),
    );
    await tester.pumpAndSettle();
    final at = tester.getCenter(find.text('grab'));
    final pad = await tester.createGesture(kind: PointerDeviceKind.trackpad);
    await pad.panZoomStart(at);
    for (var i = 1; i <= 5; i++) {
      await pad.panZoomUpdate(
        at,
        pan: Offset(0, i * 44),
        timeStamp: Duration(milliseconds: i * 8),
      );
      await tester.pump(const Duration(milliseconds: 8));
    }

    await lock(tester);
    await pad.panZoomEnd();
    await tester.pumpAndSettle();

    expect(closed, isFalse);
  });

  testWidgets('a save that fails beneath the lock is reported after the '
      'unlock', (tester) async {
    final service = _SlowSave()..updateFailure = Exception('disk full');
    final unlock = await pumpShell(tester, service: service);
    await openEditor(tester);
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Gmail'),
      'Gmail work',
    );
    await tester.pump();
    await tester.tap(find.byTooltip('Save'));
    await tester.pump(const Duration(milliseconds: 500));

    await lock(tester);
    service.gate.complete();
    await tester.pumpAndSettle();
    // Longer than a snackbar lasts.
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
    await unlockWith(tester, unlock);

    expect(find.text('Unable to update entry.'), findsOneWidget);
  });

  testWidgets(
    'a deep link arriving while locked shows nothing above the lock',
    (tester) async {
      final unlock = await pumpShell(tester);
      await lock(tester);

      di.sl<OtpAuthDeepLinkCoordinator>().receiveUrl(
        'otpauth://totp/Acme:me?secret=JBSWY3DPEHPK3PXP&issuer=Acme',
      );
      await tester.pumpAndSettle();

      expect(find.byType(AlertDialog).hitTestable(), findsNothing);
      expect(find.textContaining(_lockText).hitTestable(), findsOneWidget);
      await unlockWith(tester, unlock);
      expect(find.text('Add OTP account?').hitTestable(), findsOneWidget);
    },
  );

  testWidgets('a snackbar action and a tooltip visible at lock time are '
      'covered', (tester) async {
    await pumpShell(tester);
    await openDetail(tester);
    var undone = false;
    ScaffoldMessenger.of(tester.element(find.byTooltip('Edit'))).showSnackBar(
      SnackBar(
        content: const Text('Moved'),
        action: SnackBarAction(label: 'Undo', onPressed: () => undone = true),
      ),
    );
    await tester.pumpAndSettle();
    await tester.longPress(find.byTooltip('Edit'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('Edit'), findsOneWidget);

    await lock(tester);

    expect(find.text('Undo').hitTestable(), findsNothing);
    expect(undone, isFalse);
    // The tooltip, if still up, is in the covered app, not over the lock.
    for (final tooltip in find.text('Edit').evaluate()) {
      expect(
        find.ancestor(
          of: find.byElementPredicate((element) => element == tooltip),
          matching: find.byWidgetPredicate(
            (widget) => widget is ExcludeFocus && widget.excluding,
          ),
        ),
        findsOneWidget,
      );
    }
  });

  testWidgets(
    'a file picked while locked is kept, and shows after the unlock',
    (tester) async {
      final picker = _SlowPicker();
      final original = FilePickerPlatform.instance;
      FilePickerPlatform.instance = picker;
      addTearDown(() => FilePickerPlatform.instance = original);
      final unlock = await pumpShell(tester);
      await openEditor(tester);
      // A record with no file offers attachments as a chip.
      await tester.ensureVisible(find.text('Attachment'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Attachment'));
      await tester.pump();

      await lock(tester);
      picker.result.complete(
        FilePickerResult([
          PlatformFile(path: '/tmp/picked.txt', name: 'picked.txt', size: 1),
        ]),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('picked.txt').hitTestable(), findsNothing);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.textContaining(_lockText).hitTestable(), findsOneWidget);
      await unlockWith(tester, unlock);
      await tester.ensureVisible(find.textContaining('picked.txt'));
      expect(find.textContaining('picked.txt').hitTestable(), findsOneWidget);
    },
  );

  // An OS prompt sits above the cover, so its answer can arrive behind it, or
  // after an unlock: neither may reveal what was asked for before the lock.
  for (final surface in ['detail', 'history']) {
    for (final unlockedFirst in [false, true]) {
      testWidgets('a $surface reveal allowed after a lock'
          '${unlockedFirst ? ' and an unlock' : ''} shows nothing', (
        tester,
      ) async {
        final service = NavigationFixtureVaultKdbxService();
        const old = 'Fixture-Old-Secret-1';
        service.histories[NavigationFixtureVaultKdbxService.gmail.id] =
            VaultEntryHistory(
              revisions: [
                VaultEntryRevision(
                  entryId: NavigationFixtureVaultKdbxService.gmail.id,
                  replacedAt: DateTime.utc(2026, 3, 2),
                  title: 'Gmail',
                  username: 'me@example.com',
                  password: old,
                  url: 'mail.google.com',
                  notes: '',
                ),
              ],
              retention: const VaultHistoryRetention(maxItems: 10),
            );
        await pumpShell(
          tester,
          service: service,
          sessionCoordinator: _Protected(),
        );
        final prompts = _Prompts();
        di.sl.unregister<BiometricDataSource>();
        di.sl.registerSingleton<BiometricDataSource>(prompts);
        await openDetail(tester);
        if (surface == 'history') {
          await tester.ensureVisible(find.text('View history'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('View history'));
          await tester.pumpAndSettle();
        }
        await tester.tap(
          find.byTooltip(
            surface == 'history'
                ? 'Show this version\u2019s password'
                : 'Show password',
          ),
        );
        await tester.pump();
        final reveal = prompts.asked['Reveal password']!;

        await lock(tester);
        if (unlockedFirst) {
          await unlockWith(tester, prompts.asked['Unlock vault']!);
        }
        reveal.complete(true);
        await tester.pumpAndSettle();
        if (!unlockedFirst) {
          await unlockWith(tester, prompts.asked['Unlock vault']!);
        }

        final secret = surface == 'history'
            ? old
            : NavigationFixtureVaultKdbxService.gmail.password;
        expect(find.text(secret, skipOffstage: false), findsNothing);
        expect(find.text('Confirm it\u2019s you'), findsNothing);
      });
    }
  }

  testWidgets('an attachment export is dropped when the lock engages while its '
      'folder picker is open', (tester) async {
    final picker = _SlowPicker();
    final original = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker;
    addTearDown(() => FilePickerPlatform.instance = original);
    final service = NavigationFixtureVaultKdbxService();
    final unlock = await pumpShell(tester, service: service);
    await tester.tap(find.text('Devs').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('GitHub').first);
    await tester.pumpAndSettle();
    final export = find.byTooltip('Export attachment').first;
    await tester.ensureVisible(export);
    await tester.pumpAndSettle();
    await tester.tap(export);
    await tester.pump();

    await lock(tester);
    picker.directory.complete('/tmp/out');
    await tester.pumpAndSettle();
    await unlockWith(tester, unlock);

    expect(service.calls.where((c) => c.kind == 'exportAttachment'), isEmpty);
    expect(find.text('Vault locked: nothing was exported.'), findsOneWidget);
  });

  testWidgets('an open record detail is covered, silent and kept', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final unlock = await pumpShell(tester);
    await openDetail(tester);
    expect(find.byTooltip('Edit').hitTestable(), findsOneWidget);

    await lock(tester);

    expect(find.byTooltip('Edit').hitTestable(), findsNothing);
    expect(find.semantics.byLabel('Gmail'), findsNothing);

    await unlockWith(tester, unlock);
    expect(find.byTooltip('Edit').hitTestable(), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('an open editor loses neither its draft nor, after the unlock, '
      'its focus; back and keys do not reach it', (tester) async {
    final unlock = await pumpShell(tester);
    await openDetail(tester);
    await tester.tap(find.byTooltip('Edit'));
    await tester.pumpAndSettle();
    final title = find.widgetWithText(TextFormField, 'Gmail');
    await tester.enterText(title, 'Gmail work');
    await tester.pump();
    final focused = FocusManager.instance.primaryFocus;

    await lock(tester);

    final draft = find.text('Gmail work');
    expect(draft.hitTestable(), findsNothing);
    expect(tester.testTextInput.isVisible, isFalse);
    expect(FocusManager.instance.primaryFocus, isNot(focused));
    await tester.binding.handlePopRoute();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Discard changes?'), findsNothing);

    await unlockWith(tester, unlock);
    expect(draft.hitTestable(), findsOneWidget);
    expect(FocusManager.instance.primaryFocus, focused);
  });

  testWidgets('a settings page pushed on the phone is covered', (tester) async {
    await pumpShell(tester);
    await tester.tap(find.text('Settings').last);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Change master password'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Change master password'));
    await tester.pumpAndSettle();
    expect(find.byType(TextField).hitTestable(), findsWidgets);

    await lock(tester);

    expect(find.byType(TextField).hitTestable(), findsNothing);
  });

  testWidgets('sheets, dialogs and menus are covered, opened before or after '
      'the lock', (tester) async {
    await pumpShell(tester);
    final context = tester.element(find.text('Gmail').first);
    unawaited(
      showModalBottomSheet<void>(
        context: context,
        useRootNavigator: true,
        builder: (_) => const SizedBox(height: 200, child: Text('a sheet')),
      ),
    );
    await tester.pumpAndSettle();
    unawaited(
      showMenu<void>(
        context: context,
        useRootNavigator: true,
        position: RelativeRect.fill,
        items: const [PopupMenuItem(child: Text('a menu'))],
      ),
    );
    await tester.pumpAndSettle();

    await lock(tester);
    unawaited(
      showDialog<void>(
        context: context,
        builder: (_) => const AlertDialog(title: Text('a late dialog')),
      ),
    );
    await tester.pumpAndSettle();

    for (final text in ['a sheet', 'a menu', 'a late dialog']) {
      expect(find.text(text), findsOneWidget);
      expect(find.text(text).hitTestable(), findsNothing);
    }
  });

  testWidgets('the close confirmation is above the lock', (tester) async {
    await pumpShell(tester);
    await openDetail(tester);
    await lock(tester);

    await tester.tap(find.text('Close the database instead'));
    await tester.pumpAndSettle();

    expect(find.text('Close database').hitTestable(), findsWidgets);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Close database'), findsNothing);
    expect(find.textContaining(_lockText).hitTestable(), findsOneWidget);
  });

  testWidgets('the full lock takes the cover down with the shell', (
    tester,
  ) async {
    final unlock = await pumpShell(tester);
    di.sl.registerFactoryParam<DatabaseUnlockBloc, String, void>(
      (path, _) => DatabaseUnlockBloc(
        databasePath: path,
        biometricDataSource: di.sl<BiometricDataSource>(),
        databaseSessionCoordinator: _Session(),
      ),
    );
    await openDetail(tester);
    await lock(tester);

    unlock.complete(false);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Use master password'));
    await tester.pumpAndSettle();

    expect(find.textContaining(_lockText), findsNothing);
    expect(find.byType(TextField).hitTestable(), findsWidgets);
  });

  testWidgets('a passkey request made while locked waits for the unlock', (
    tester,
  ) async {
    final approvals = DesktopPasskeyApprovalService();
    final unlock = await pumpShell(tester, approvals: approvals);
    await lock(tester);

    int? answer = -1;
    unawaited(approvals.request(_prompt).then((value) => answer = value));
    await tester.pumpAndSettle();
    expect(find.text('Sign in').hitTestable(), findsNothing);
    expect(answer, -1);

    await unlockWith(tester, unlock);
    await tester.tap(find.text('Sign in'));
    await tester.pumpAndSettle();
    expect(answer, 0);
  });

  testWidgets('a yes given while locked is a no', (tester) async {
    final approvals = DesktopPasskeyApprovalService();
    await pumpShell(tester, approvals: approvals);
    final answer = approvals.request(_prompt);
    await tester.pumpAndSettle();
    await lock(tester);

    expect(find.text('Sign in').hitTestable(), findsNothing);
    approvals.resolve(0);

    expect(await answer, isNull);
  });
}

const _prompt = PasskeyAssertionPrompt(
  relyingPartyId: 'example.com',
  origin: 'https://example.com',
  accounts: [PasskeyAssertionAccount(entryTitle: 'Example', username: 'alice')],
);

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

class _SlowSave extends NavigationFixtureVaultKdbxService {
  final gate = Completer<void>();

  @override
  Future<bool> updateEntry({
    required String databasePath,
    required String password,
    String? keyFilePath,
    required String entryId,
    required String title,
    required String username,
    required String entryPassword,
    String? openedPassword,
    required String url,
    required String notes,
    List<VaultCustomField> customFields = const [],
    List<String> addedAttachmentPaths = const [],
    List<String> removedAttachmentKeys = const [],
    RebasedEntryFields Function(VaultEntry now)? rebase,
  }) async {
    await gate.future;
    return super.updateEntry(
      databasePath: databasePath,
      password: password,
      keyFilePath: keyFilePath,
      entryId: entryId,
      title: title,
      username: username,
      entryPassword: entryPassword,
      openedPassword: openedPassword,
      url: url,
      notes: notes,
      customFields: customFields,
      rebase: rebase,
    );
  }
}

class _Prompts implements BiometricDataSource {
  /// The last prompt raised for each reason.
  final asked = <String, Completer<bool>>{};

  @override
  Future<bool> isBiometricAvailable() async => true;
  @override
  Future<bool> authenticate({required String reason}) =>
      (asked[reason] = Completer<bool>()).future;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Protected implements VaultSessionCoordinator {
  @override
  Future<bool> getBiometricProtectionEnabledForPath({
    required String databasePath,
  }) async => true;
  @override
  Future<String?> getSelectedKeyFilePath() async => null;
  @override
  Future<String?> getPersistedKeyFilePath(String databasePath) async => null;
  @override
  Future<int?> getInactivityLockTimeoutForPath({
    required String databasePath,
  }) async => null;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _SlowPicker extends FilePickerPlatform {
  final result = Completer<FilePickerResult?>();
  final directory = Completer<String?>();

  @override
  Future<String?> getDirectoryPath({
    String? dialogTitle,
    bool lockParentWindow = false,
    String? initialDirectory,
  }) => directory.future;

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
    bool cancelUploadOnWindowBlur = true,
  }) => result.future;
}
