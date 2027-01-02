import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:password_manager/core/theme/app_theme.dart';
import 'package:password_manager/features/password_manager/data/services/browser_setup_service.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_autofill_cache.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_save_service.dart';
import 'package:password_manager/features/password_manager/presentation/screens/browser_setup_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('BrowserSetupScreen', () {
    Future<void> pumpScreen(
      WidgetTester tester,
      _FakeBrowserSetupService service,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.lightTheme,
          home: BrowserSetupScreen(service: service),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('a site answered with never can be asked about again', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({
        DesktopBrowserSaveService.neverSitesKey: ['https://example.com'],
      });
      final saves = DesktopBrowserSaveService(
        mapper: const DesktopBrowserAutofillMetadataMapper(),
        sharedPreferences: await SharedPreferences.getInstance(),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.lightTheme,
          home: BrowserSetupScreen(
            service: _FakeBrowserSetupService(
              installResult: Future.value(NativeHostInstallResult.success),
            ),
            saveService: saves,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('example.com'), findsOneWidget);

      await tester.ensureVisible(find.text('Ask again'));
      await tester.tap(find.text('Ask again'));
      await tester.pumpAndSettle();

      expect(saves.neverSites.value, isEmpty);
      expect(find.text('Sites never offered for saving'), findsNothing);
    });

    testWidgets('one button connects every browser', (tester) async {
      final installResult = Completer<NativeHostInstallResult>();
      final service = _FakeBrowserSetupService(
        installResult: installResult.future,
      );
      await pumpScreen(tester, service);

      expect(find.text('Apri Chrome Web Store'), findsOneWidget);
      expect(find.text('Verifica automatica'), findsOneWidget);
      expect(find.textContaining('Extension ID'), findsNothing);

      await tester.ensureVisible(find.text('Collega i browser'));
      await tester.tap(find.text('Collega i browser'));
      await tester.pump();

      expect(service.installCalls, 1);
      expect(find.text('Collegamento in corso…'), findsOneWidget);

      service.registered = true;
      installResult.complete(NativeHostInstallResult.success);
      await tester.pumpAndSettle();

      expect(
        find.text('Browser collegati. Riavvia il browser.'),
        findsOneWidget,
      );
      expect(find.text('Ripeti il collegamento'), findsOneWidget);
      // Registered is not proven: only a browser that answers is.
      expect(find.textContaining('Tutto pronto'), findsNothing);
    });

    testWidgets('completes by itself when the browser reaches the app', (
      tester,
    ) async {
      final service = _FakeBrowserSetupService(
        installResult: Future.value(NativeHostInstallResult.success),
      )..bridge = BridgeCheckResult.connected;
      await pumpScreen(tester, service);

      expect(find.textContaining('In attesa del browser'), findsOneWidget);
      expect(find.textContaining('Tutto pronto'), findsNothing);

      service.bridge = BridgeCheckResult.browserConnected;
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();

      expect(find.textContaining('Tutto pronto'), findsOneWidget);
      expect(find.text('Apri Chrome Web Store'), findsNothing);
    });

    // Issue #209: the Microsoft Store MSIX does not bundle the native host
    // installer, so step 2 must point at the GitHub sideload zip instead of
    // running an installer that is not there.
    testWidgets('sends to the GitHub release when the installer is missing', (
      tester,
    ) async {
      final service = _FakeBrowserSetupService(
        canRunInstaller: false,
        installResult: Future.value(NativeHostInstallResult.scriptNotFound),
      );
      final opened = <Uri>[];

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.lightTheme,
          home: BrowserSetupScreen(
            service: service,
            openUrl: (url) async {
              opened.add(url);
              return true;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.textContaining('non include il collegamento con il browser'),
        findsOneWidget,
      );
      expect(find.text('Collega i browser'), findsNothing);

      await tester.ensureVisible(find.text('Apri le release GitHub'));
      await tester.tap(find.text('Apri le release GitHub'));
      await tester.pumpAndSettle();

      expect(service.installCalls, 0);
      expect(opened, [Uri.parse(BrowserSetupService.sideloadReleasesUrl)]);
      expect(find.textContaining('Scarica lo zip di Custode'), findsOneWidget);
    });
  });
}

class _FakeBrowserSetupService extends BrowserSetupService {
  _FakeBrowserSetupService({
    required this.installResult,
    this.canRunInstaller = true,
  });

  final Future<NativeHostInstallResult> installResult;
  final bool canRunInstaller;
  int installCalls = 0;
  bool registered = false;
  BridgeCheckResult bridge = BridgeCheckResult.notRunning;

  @override
  Future<bool> isNativeHostRegistered() async => registered;

  @override
  Future<List<File>> staleUserManifests({
    String extensionId = BrowserSetupService.chromeExtensionId,
  }) async => const [];

  @override
  bool get canRunNativeHostInstaller => canRunInstaller;

  @override
  Future<BridgeCheckResult> checkBridgeConnection() async {
    return bridge;
  }

  @override
  Future<NativeHostInstallResult> installNativeHost() {
    installCalls++;
    return installResult;
  }
}
