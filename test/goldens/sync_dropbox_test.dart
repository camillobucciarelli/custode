@Tags(['golden'])
library;

// Issue #296 T021: the Sync destination of a build with both providers, for a
// Dropbox vault. The Google Drive states are in sync_health_import_test.dart.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:material_ui/material_ui.dart';
import 'package:password_manager/features/password_manager/domain/models/database_sync_mapping.dart';
import 'package:password_manager/features/password_manager/domain/models/sync_conflict.dart';
import 'package:password_manager/features/password_manager/domain/repositories/database_sync_repository.dart';
import 'package:password_manager/features/password_manager/presentation/widgets/database/source_option_card.dart';
import 'package:password_manager/features/password_manager/presentation/widgets/sync/sync_status_hero.dart';

import '../features/password_manager/presentation/coordinators/fake_database_ports.dart';
import '../features/password_manager/presentation/screens/vault/vault_shell_test_utils.dart';
import 'golden_asset_warmup.dart';

class _ConflictRepository extends TwoProviderSyncRepository {
  /// Off while the vault opens, which syncs too.
  bool hasConflict = false;

  @override
  Future<SyncNowResult> syncNow(
    String databasePath, {
    SyncConflictResolution? resolution,
    SyncConflict? shownConflict,
  }) async => !hasConflict
      ? const SyncNowSuccess()
      : SyncNowConflict(
          SyncConflict(
            databasePath: databasePath,
            remoteFileId: 'file-123',
            remoteFileName: 'Personal.kdbx',
            localChecksum: 'a91f000000000000000000000000007c40',
            remoteChecksum: '3d0c0000000000000000000000000000b18e',
            remoteModifiedTime: DateTime(2026, 8, 2, 8, 41),
          ),
        );
}

void main() {
  GoogleFonts.config.allowRuntimeFetching = false;
  final fixedNow = DateTime(2026, 8, 8, 12);

  setUpAll(() async {
    await (FontLoader(
      'Caprasimo',
    )..addFont(rootBundle.load('assets/fonts/Caprasimo-Regular.ttf'))).load();
    await (FontLoader('Figtree')
          ..addFont(rootBundle.load('assets/fonts/Figtree-Regular.ttf'))
          ..addFont(rootBundle.load('assets/fonts/Figtree-SemiBold.ttf'))
          ..addFont(rootBundle.load('assets/fonts/Figtree-Bold.ttf')))
        .load();
    await warmUpGoldenAssets();
  });
  setUp(() => SyncStatusHero.debugNowOverride = fixedNow);
  tearDown(() {
    SyncStatusHero.debugNowOverride = null;
    return resetVaultShellTestDi();
  });

  Future<void> openSync(
    WidgetTester tester,
    FakeDatabaseSyncRepository repo, [
    ThemeMode themeMode = ThemeMode.light,
  ]) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      await pumpableVaultShell(
        databaseSyncRepository: repo,
        themeMode: themeMode,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sync'));
    await tester.pumpAndSettle();
  }

  Future<void> expectGolden(WidgetTester tester, String name) async {
    expect(tester.takeException(), isNull);
    await expectLater(find.byType(MaterialApp), matchesGoldenFile(name));
  }

  void link(FakeDatabaseSyncRepository repo) => repo
    ..connectedProviderIds.add(dropboxProviderId)
    ..mappings[kTestDatabasePath] = DatabaseSyncMapping(
      databasePath: kTestDatabasePath,
      providerId: dropboxProviderId,
      remoteFileId: 'file-123',
      remoteFileName: 'Personal.kdbx',
      lastSyncAt: fixedNow.subtract(const Duration(hours: 2)),
      lastSyncedLocalChecksum: 'a91f00000000000000000000000000007c40',
    );

  for (final themeMode in [ThemeMode.light, ThemeMode.dark]) {
    final name = 'sync_provider_choice_390x844_${themeMode.name}.png';
    testWidgets(name, (tester) async {
      await openSync(tester, TwoProviderSyncRepository(), themeMode);
      await expectGolden(tester, name);
    });
  }

  testWidgets('sync_dropbox_pending_390x844_light.png', (tester) async {
    await openSync(tester, TwoProviderSyncRepository());
    await tester.tap(find.widgetWithText(SourceOptionCard, 'Dropbox'));
    // The spinner never settles.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await expectGolden(tester, 'sync_dropbox_pending_390x844_light.png');
  });

  testWidgets('sync_dropbox_linked_390x844_light.png', (tester) async {
    final repo = TwoProviderSyncRepository();
    link(repo);
    await openSync(tester, repo);
    await expectGolden(tester, 'sync_dropbox_linked_390x844_light.png');
  });

  testWidgets('sync_dropbox_conflict_390x844_light.png', (tester) async {
    final repo = _ConflictRepository();
    link(repo);
    await openSync(tester, repo);
    repo.hasConflict = true;
    await tester.tap(find.byTooltip('Sync now'));
    await tester.pumpAndSettle();
    await expectGolden(tester, 'sync_dropbox_conflict_390x844_light.png');
  });
}
