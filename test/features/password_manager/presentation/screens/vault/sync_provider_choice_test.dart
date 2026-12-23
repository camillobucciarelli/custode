// Issue #296 T019: the provider choice, the pending sign-in and the disconnect
// action of the Sync destination, through the real bloc and coordinator.
import 'dart:ui' show Tristate;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:password_manager/core/theme/app_theme.dart';
import 'package:password_manager/features/password_manager/domain/models/cloud_storage_error.dart';
import 'package:password_manager/features/password_manager/domain/models/database_sync_mapping.dart';
import 'package:password_manager/features/password_manager/domain/models/database_sync_status.dart';
import 'package:password_manager/features/password_manager/domain/models/remote_file.dart';
import 'package:password_manager/features/password_manager/presentation/utils/sync_provider_presentation.dart';
import 'package:password_manager/features/password_manager/presentation/widgets/database/source_option_card.dart';
import 'package:password_manager/features/password_manager/presentation/widgets/sync/sync_status_hero.dart';

import '../../coordinators/fake_database_ports.dart';
import '../database_selection_unlock_test_utils.dart' show pumpFrames;
import 'vault_shell_test_utils.dart';

const _google = googleDriveProviderId;
const _dropbox = dropboxProviderId;
const _names = {_google: 'Google Drive', _dropbox: 'Dropbox'};
const _safety = {
  _google:
      'If two devices save at the same moment, one save can replace the other. '
      'The replaced save then stays as a backup on the device that made it.',
  _dropbox:
      'If two devices save at the same moment, Dropbox refuses the second '
      'save, so nothing is replaced silently.',
};

void main() {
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

  Future<void> openSync(
    WidgetTester tester,
    FakeDatabaseSyncRepository repo,
  ) async {
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      await pumpableVaultShell(databaseSyncRepository: repo),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sync'));
    await tester.pumpAndSettle();
  }

  Finder card(String id) => find.widgetWithText(SourceOptionCard, _names[id]!);

  void link(FakeDatabaseSyncRepository repo, String id) =>
      repo.mappings[kTestDatabasePath] = DatabaseSyncMapping(
        databasePath: kTestDatabasePath,
        providerId: id,
        remoteFileId: 'r1',
        remoteFileName: 'Shared.kdbx',
        autoSyncEnabled: false,
      );

  testWidgets('no sign-in starts before a provider is chosen, even with an '
      'account connected', (tester) async {
    final repo = TwoProviderSyncRepository()..connected = true;
    await openSync(tester, repo);

    for (final id in [_google, _dropbox]) {
      expect(card(id), findsOneWidget);
      expect(find.text(_safety[id]!), findsOneWidget);
    }
    expect(find.text('Sync via your Google account · Connected'), findsOne);
    expect(find.text('Sync via your Dropbox account'), findsOne);
    expect(find.textContaining('Create a new file'), findsNothing);
    expect(repo.connects, isEmpty);
  });

  testWidgets('with one provider there is no choice step', (tester) async {
    final repo = FakeDatabaseSyncRepository()..connected = true;
    await openSync(tester, repo);
    expect(find.text('Create a new file on Google Drive'), findsOneWidget);
    expect(find.text('Change provider'), findsNothing);
    expect(find.textContaining('If two devices'), findsNothing);
  });

  for (final id in [_google, _dropbox]) {
    final name = _names[id]!;

    testWidgets('$name, already connected, is selected without a sign-in and '
        'creates the file there', (tester) async {
      final repo = TwoProviderSyncRepository()
        ..connectedProviderIds.addAll([_google, _dropbox]);
      await openSync(tester, repo);
      await tester.tap(card(id));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Create a new file on $name'));
      await tester.pumpAndSettle();
      expect(repo.connects, isEmpty);
      expect(repo.mappings[kTestDatabasePath]!.providerId, id);
      expect(find.text('Up to date'), findsOneWidget);
      expect(find.text(name), findsOneWidget);
    });

    testWidgets('$name, already connected, links an existing file', (
      tester,
    ) async {
      final repo = TwoProviderSyncRepository()
        ..connectedProviderIds.addAll([_google, _dropbox])
        ..remoteFiles = [
          RemoteFile(providerId: id, id: 'r7', name: 'Old.kdbx'),
        ];
      await openSync(tester, repo);
      await tester.tap(card(id));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Pick an existing .kdbx'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Old.kdbx'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Link this file'));
      await tester.pumpAndSettle();

      expect(repo.connects, isEmpty);
      final mapping = repo.mappings[kTestDatabasePath]!;
      expect((mapping.providerId, mapping.remoteFileId), (id, 'r7'));
    });

    testWidgets('$name: Change provider goes back to the choice and stays '
        'connected', (tester) async {
      final repo = TwoProviderSyncRepository()..connectedProviderIds.add(id);
      await openSync(tester, repo);
      await tester.tap(card(id));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Change provider'));
      await tester.pumpAndSettle();

      expect(card(_google), findsOneWidget);
      expect(card(_dropbox), findsOneWidget);
      expect(repo.connectedProviderIds, {id});
      expect(repo.connects, isEmpty);
    });

    testWidgets('disconnecting $name leaves the other, after a confirmation', (
      tester,
    ) async {
      final other = id == _google ? _dropbox : _google;
      final repo = TwoProviderSyncRepository()
        ..connectedProviderIds.addAll([_google, _dropbox]);
      // The open vault does not use it.
      link(repo, other);
      await openSync(tester, repo);

      await tester.tap(find.text('Disconnect $name'));
      await tester.pumpAndSettle();
      expect(find.text('Disconnect $name?'), findsOneWidget);
      expect(
        find.text(
          'This signs this device out of $name for every vault. Your vault '
          'files stay on this device and in $name. ${_names[other]} is not '
          'affected.',
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(repo.disconnects, isEmpty);

      await tester.tap(find.text('Disconnect $name'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Disconnect'));
      await tester.pumpAndSettle();
      expect(repo.disconnects, [id]);
      expect(repo.connectedProviderIds, {other});
      expect(find.text('$name disconnected.'), findsOneWidget);
      expect(find.text('Disconnect $name'), findsNothing);
      expect(find.text('Disconnect ${_names[other]}'), findsOneWidget);
      expect(find.text('Up to date'), findsOneWidget);
    });

    testWidgets('linked to $name, whose account is disconnected: only $name is '
        'shown, and its sign-in starts', (tester) async {
      final other = id == _google ? _dropbox : _google;
      final repo = TwoProviderSyncRepository()..connectedProviderIds.add(other);
      link(repo, id);
      await openSync(tester, repo);

      final hero = find.byType(SyncStatusHero);
      Finder inHero(String text) =>
          find.descendant(of: hero, matching: find.textContaining(text));
      final (mine, theirs) = id == _google
          ? ('Google', 'Dropbox')
          : ('Dropbox', 'Google');
      expect(inHero('Connect a $mine account'), findsOneWidget);
      expect(inHero('Sync via your $mine account'), findsOneWidget);
      expect(inHero(theirs), findsNothing);
      expect(find.byType(SourceOptionCard), findsNothing);
      expect(repo.connects, isEmpty);

      await tester.tap(inHero('Sync via your $mine account'));
      await pumpFrames(tester);
      expect(repo.connects, [id]);
      if (id == _dropbox) repo.finishDropbox();
      await tester.pumpAndSettle();
      expect(find.text('Up to date'), findsOneWidget);
      expect(find.text('Shared.kdbx'), findsOneWidget);
    });

    testWidgets('disconnecting $name, the provider of the vault, keeps the '
        'link and offers only its sign-in', (tester) async {
      final repo = TwoProviderSyncRepository()..connectedProviderIds.add(id);
      link(repo, id);
      await openSync(tester, repo);
      await tester.tap(find.text('Disconnect $name'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Disconnect'));
      await tester.pumpAndSettle();

      expect(repo.mappings, isNotEmpty);
      expect(find.byType(SourceOptionCard), findsNothing);
      expect(find.text(name), findsOneWidget);
    });
  }

  testWidgets('a failed disconnect says so and can be tried again', (
    tester,
  ) async {
    final repo = TwoProviderSyncRepository()
      ..connectedProviderIds.addAll([_google, _dropbox])
      ..disconnectError = Exception('storage');
    link(repo, _google);
    await openSync(tester, repo);
    await tester.tap(find.text('Disconnect Dropbox'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Disconnect'));
    await tester.pumpAndSettle();
    expect(find.text('Unable to disconnect Dropbox.'), findsOneWidget);
    expect(find.text('Disconnect Dropbox'), findsOneWidget);
  });

  testWidgets('a pending Dropbox sign-in opens its page again, and Cancel '
      'returns to the choice', (tester) async {
    final repo = TwoProviderSyncRepository();
    await openSync(tester, repo);
    await tester.tap(card(_dropbox));
    await pumpFrames(tester);
    expect(find.textContaining('Waiting for Dropbox'), findsOneWidget);
    expect(find.byType(SourceOptionCard), findsNothing);

    await tester.tap(find.text('Open browser again'));
    await pumpFrames(tester);
    expect(repo.connects, [_dropbox, _dropbox]);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(card(_google), findsOneWidget);
    expect(card(_dropbox), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);

    await tester.tap(card(_dropbox));
    await pumpFrames(tester);
    repo.finishDropbox();
    await tester.pumpAndSettle();
    expect(find.text('Dropbox connected.'), findsOneWidget);
    expect(find.text('Create a new file on Dropbox'), findsOneWidget);
  });

  testWidgets('a reconnect of Dropbox can be cancelled, and names it', (
    tester,
  ) async {
    final repo = _ExpiredDropbox();
    link(repo, _dropbox);
    await openSync(tester, repo);
    await tester.tap(find.byTooltip('Sync now'));
    await tester.pumpAndSettle();
    expect(find.text('Reconnect Dropbox'), findsOneWidget);
    // Linked: the provider cannot be changed here.
    expect(find.text('Change provider'), findsNothing);

    tester.widget<ElevatedButton>(find.byType(ElevatedButton)).onPressed!();
    await pumpFrames(tester);
    expect(find.textContaining('Waiting for Dropbox'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Reconnect'), findsWidgets);
    expect(find.textContaining('Waiting for'), findsNothing);
  });

  testWidgets('the file list of Dropbox can be reconnected, and that '
      'cancelled', (tester) async {
    final repo = _ExpiredDropbox();
    await openSync(tester, repo);
    await tester.tap(card(_dropbox));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Pick an existing .kdbx'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reconnect'));
    await pumpFrames(tester);
    expect(find.textContaining('Waiting for Dropbox'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(repo.cancelledProviderIds, [_dropbox]);
    expect(find.text('Reconnect'), findsOneWidget);
  });

  testWidgets('an unlinked vault whose Dropbox access expired can change '
      'provider', (tester) async {
    final repo = _ExpiredDropbox();
    await openSync(tester, repo);
    await tester.tap(card(_dropbox));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Create a new file on Dropbox'));
    await tester.pumpAndSettle();
    expect(find.text('Reconnect Dropbox'), findsOneWidget);
    await tester.tap(find.text('Change provider'));
    await tester.pumpAndSettle();
    expect(card(_google), findsOneWidget);
    expect(card(_dropbox), findsOneWidget);
  });

  testWidgets('a build without Dropbox names it and offers no sign-in', (
    tester,
  ) async {
    final repo = _UnsupportedDropbox();
    link(repo, _dropbox);
    await openSync(tester, repo);
    expect(find.text('Dropbox'), findsOneWidget);
    await tester.tap(find.byTooltip('Sync now'));
    await tester.pumpAndSettle();
    expect(find.text('Dropbox is not available'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(SyncStatusHero),
        matching: find.textContaining('Google'),
      ),
      findsNothing,
    );
    expect(find.text('Reconnect'), findsNothing);
    expect(find.textContaining('Disconnect'), findsNothing);
  });

  testWidgets('a vault linked to Dropbox, disconnected, in a build without it: '
      'named, no sign-in', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.lightTheme,
        home: Scaffold(
          body: SyncStatusHero(
            status: DatabaseSyncStatus.disconnected,
            providers: offeredSyncProviders(const {_google}),
            providerId: _dropbox,
            isDriveLinked: true,
            onConnect: (_) => fail('no sign-in'),
            onReconnect: () => fail('no sign-in'),
          ),
        ),
      ),
    );
    expect(find.text('Dropbox is not available'), findsOneWidget);
    expect(find.textContaining('Google'), findsNothing);
    expect(find.byType(InkWell), findsNothing);
  });

  testWidgets('by keyboard and screen reader', (tester) async {
    final handle = tester.ensureSemantics();
    final repo = TwoProviderSyncRepository();
    await openSync(tester, repo);
    final dropbox = find.bySemanticsLabel(
      'Dropbox, Sync via your Dropbox account. ${_safety[_dropbox]}',
    );
    expect(
      tester.getSemantics(dropbox),
      isSemantics(isButton: true, isFocusable: true, hasTapAction: true),
    );

    for (var i = 0; i < 30; i++) {
      if (tester.getSemantics(dropbox).flagsCollection.isFocused ==
          Tristate.isTrue) {
        break;
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
    expect(tester.getSemantics(dropbox), isSemantics(isFocused: true));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await pumpFrames(tester);
    expect(repo.connects, [_dropbox]);
    expect(
      tester.getSemantics(find.textContaining('Waiting for Dropbox')),
      isSemantics(isLiveRegion: true),
    );
    // The focus moved to the first control of the new state.
    expect(
      tester.getSemantics(find.text('Open browser again')),
      isSemantics(isFocused: true),
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(repo.cancelledProviderIds, [_dropbox]);
    expect(
      tester.getSemantics(find.bySemanticsLabel(RegExp('^Google Drive, Sync'))),
      isSemantics(isFocused: true),
    );
    handle.dispose();
  });

  testWidgets('nothing is cut at text scale 2 on a phone 320 wide', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Future<void> pump(Widget child) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.lightTheme,
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(320, 640),
              textScaler: TextScaler.linear(2),
            ),
            child: Scaffold(
              // The margins of the Sync destination.
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(20),
                child: child,
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      for (final text in tester.renderObjectList<RenderParagraph>(
        find.byType(RichText),
      )) {
        expect(text.didExceedMaxLines, isFalse, reason: '${text.text}');
      }
    }

    await pump(
      SyncStatusHero(
        status: DatabaseSyncStatus.idle,
        providers: kSyncProviders,
        connectedProviderIds: const {_google},
        onConnect: (_) {},
      ),
    );
    for (final line in _safety.values) {
      expect(find.text(line), findsOneWidget);
      expect(tester.widget<Text>(find.text(line)).maxLines, isNull);
    }
    await pump(
      const SyncStatusHero(
        status: DatabaseSyncStatus.syncing,
        providers: kSyncProviders,
        providerId: _dropbox,
        isSignInPending: true,
      ),
    );
  });
}

/// Connected, until the first call finds the access withdrawn.
class _ExpiredDropbox extends TwoProviderSyncRepository {
  _ExpiredDropbox() {
    connectedProviderIds.add(_dropbox);
  }

  @override
  Future<List<RemoteFile>> listRemoteFiles({
    required String providerId,
    String? query,
  }) async => throw const CloudStorageException(
    CloudStorageErrorCode.authorizationRequired,
  );

  @override
  Future<DatabaseSyncMapping> linkDatabaseToRemote({
    required String databasePath,
    required String providerId,
    String? remoteFileId,
    String? remoteFileName,
  }) async => throw const CloudStorageException(
    CloudStorageErrorCode.authorizationRequired,
  );

  @override
  Future<Never> syncNow(
    String databasePath, {
    Object? resolution,
    Object? shownConflict,
  }) async => throw const CloudStorageException(
    CloudStorageErrorCode.authorizationRequired,
  );
}

/// A build without `DROPBOX_APP_KEY`.
class _UnsupportedDropbox extends FakeDatabaseSyncRepository {
  static const _unsupported = CloudStorageException(
    CloudStorageErrorCode.unsupportedProvider,
  );

  @override
  Future<bool> isConnected({required String providerId}) async =>
      providerId == _dropbox ? throw _unsupported : false;

  @override
  Future<Never> syncNow(
    String databasePath, {
    Object? resolution,
    Object? shownConflict,
  }) async => throw _unsupported;
}
