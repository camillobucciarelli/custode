@Tags(['golden'])
library;

// The Waiting screen, and the row that leads to it.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:material_ui/material_ui.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_pending_generation_service.dart';
import 'package:password_manager/features/password_manager/domain/services/apple_autofill_v2_payload_mapper.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/android_autofill_save_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/otpauth_deep_link_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/pending_passkey_adoption_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/session_secret_holder.dart';
import 'package:password_manager/features/password_manager/presentation/screens/vault_screen.dart';
import 'package:password_manager/injection_container.dart' as di;

import '../features/password_manager/presentation/bloc/vault/vault_bloc_harness.dart';
import '../features/password_manager/presentation/screens/vault/vault_shell_test_utils.dart';
import '../features/password_manager/presentation/screens/vault/vault_waiting_fixture.dart';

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

  tearDown(() async {
    debugWaitingNowOverride = DateTime.now;
    await resetVaultShellTestDi();
  });

  /// One item of every kind, [open] on the Waiting screen.
  Future<void> pump(
    WidgetTester tester, {
    required Size size,
    ThemeMode themeMode = ThemeMode.light,
    bool items = true,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    // One instant for every countdown.
    final now = DateTime.now();
    debugWaitingNowOverride = () => now;
    final generation = DesktopBrowserPendingGenerationService(clock: () => now);
    addTearDown(generation.clearAll);
    if (items) {
      generation.create(
        databaseId: 'db',
        cacheGeneration: 'c',
        bridgeGeneration: 'b',
        settingsRevision: 1,
        origin: 'https://shop.example.com',
        password: 'never-shown',
      );
    }
    final capture = FakeCaptureClient()
      ..token = items ? 'forum' : null
      ..capturedAtEpochMs = now
          .subtract(const Duration(seconds: 48))
          .millisecondsSinceEpoch;
    final vault = WaitingKdbx();

    await tester.pumpWidget(
      await pumpableVaultShell(
        themeMode: themeMode,
        vaultKdbxService: vault,
        pendingGenerationService: generation,
        appleAutofillV2Coordinator: FakeAssociations([
          if (items) siteLink('l', 'accounts.google.com', 1),
        ]),
        androidAutofillSaveCoordinator: AndroidAutofillSaveCoordinator(
          client: capture,
          mapper: const AppleAutofillV2PayloadMapper(),
          vaultKdbxService: vault,
          sessionSecretHolder: SessionSecretHolder()..set('pw'),
        ),
        pendingPasskeyAdoptionCoordinator:
            FakePendingPasskeyAdoptionCoordinator(
              waiting: items ? 0 : 1,
              adoptResult: PendingPasskeyAdoptionResult(
                clashes: [
                  if (items)
                    const PasskeyClashRequest(
                      recordId: 'c',
                      rpId: 'webauthn.io',
                      username: 'ada@example.com',
                      candidateEntryIds: ['e1'],
                    ),
                ],
                otherVault: [
                  if (items)
                    const PendingPasskeyOtherVault(
                      recordId: 'o',
                      rpId: 'github.com',
                      username: 'ada',
                      databaseId: 'x',
                      vaultName: 'Work',
                    ),
                ],
              ),
            ),
      ),
    );
    await tester.pumpAndSettle();
    if (!items) return;
    await tester.tap(find.text('Not now'));
    await tester.pumpAndSettle();
    di.sl<OtpAuthDeepLinkCoordinator>().receiveUrl(
      'otpauth://totp/GitHub:ada?secret=JBSWY3DPEHPK3PXP&issuer=GitHub',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Not now'));
    await tester.pumpAndSettle();
  }

  Future<void> open(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('waiting-row')));
    await tester.pumpAndSettle();
  }

  Future<void> check(WidgetTester tester, String name) async {
    expect(tester.takeException(), isNull);
    await expectLater(find.byType(MaterialApp), matchesGoldenFile(name));
    // The capture holder arms a five minute expiry: let it run out.
    await tester.pump(const Duration(minutes: 6));
  }

  testWidgets('waiting_row_390x844_light.png', (tester) async {
    await pump(tester, size: const Size(390, 844));
    await check(tester, 'waiting_row_390x844_light.png');
  });

  for (final mode in [ThemeMode.light, ThemeMode.dark]) {
    testWidgets('waiting_390x1300_${mode.name}.png', (tester) async {
      // Tall enough to show every section of the phone page at once.
      await pump(tester, size: const Size(390, 1300), themeMode: mode);
      await open(tester);
      await check(tester, 'waiting_390x1300_${mode.name}.png');
    });
  }

  testWidgets('waiting_1280x800_light.png', (tester) async {
    await pump(tester, size: const Size(1280, 800));
    await open(tester);
    await check(tester, 'waiting_1280x800_light.png');
  });

  testWidgets('waiting_empty_390x844_light.png', (tester) async {
    await pump(tester, size: const Size(390, 844), items: false);
    // With nothing to list, the Settings row is the way in.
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
    await check(tester, 'waiting_empty_390x844_light.png');
  });

  testWidgets('waiting_scaled_390x844_light.png', (tester) async {
    await pump(tester, size: const Size(390, 844));
    await open(tester);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpAndSettle();
    await check(tester, 'waiting_scaled_390x844_light.png');
  });
}
