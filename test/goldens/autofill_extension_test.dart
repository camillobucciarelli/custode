@Tags(['golden'])
library;

import 'dart:io';

// spec-006 T16: goldens for screens 6 (iOS autofill enablement), 8 (Browser setup, 3 steps) and 9
// (Host-not-found diagnostic).
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:password_manager/core/theme/app_theme.dart';
import 'package:password_manager/features/password_manager/data/services/browser_setup_service.dart';
import 'package:password_manager/features/password_manager/presentation/screens/autofill_enablement_screen.dart';
import 'package:password_manager/features/password_manager/presentation/screens/browser_setup_screen.dart';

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

  Future<void> setSize(WidgetTester tester, Size size) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  testWidgets('autofill_enablement_390x844_light.png', (tester) async {
    await setSize(tester, const Size(390, 844));
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.lightTheme,
        home: const AutofillEnablementScreen(entryCount: 128),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('autofill_enablement_390x844_light.png'),
    );
  });

  testWidgets('browser_setup_1024x768_light.png', (tester) async {
    await setSize(tester, const Size(1024, 768));
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.lightTheme,
        home: BrowserSetupScreen(service: _FakeBrowserSetupService()),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('browser_setup_1024x768_light.png'),
    );
  });

  testWidgets('host_not_found_diagnostic_1024x768_light.png', (tester) async {
    await setSize(tester, const Size(1024, 768));
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.lightTheme,
        home: HostNotFoundDiagnosticScreen(service: _FakeBrowserSetupService()),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    // T9: names the real native-host id, not a placeholder.
    expect(
      find.textContaining('dev.camillobucciarelli.keyvault_native_host'),
      findsOneWidget,
    );
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('host_not_found_diagnostic_1024x768_light.png'),
    );
  });
}

// Same shape as `_FakeBrowserSetupService` in
// `browser_setup_screen_test.dart` — subclassing (not implementing) lets the
// pure/no-IO members (like `nativeHostInstallCommandText`) run for real
// while stubbing out the ones that would otherwise touch a socket/process.
class _FakeBrowserSetupService extends BrowserSetupService {
  @override
  bool get canRunNativeHostInstaller => true;

  @override
  Future<BridgeCheckResult> checkBridgeConnection() async {
    return BridgeCheckResult.notRunning;
  }

  // Neither may depend on what the machine that renders the image has.
  @override
  Future<bool> isNativeHostRegistered() async => false;

  @override
  Future<List<File>> staleUserManifests({
    String extensionId = BrowserSetupService.chromeExtensionId,
  }) async => const [];
}
