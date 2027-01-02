import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:password_manager/features/password_manager/data/datasources/biometric_data_source.dart';
import 'package:password_manager/features/password_manager/data/services/vault_kdbx_service.dart';
import 'package:password_manager/features/password_manager/domain/models/apple_autofill_v2_models.dart';
import 'package:password_manager/features/password_manager/domain/models/database_sync_mapping.dart';
import 'package:password_manager/features/password_manager/domain/models/sync_conflict.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_entry.dart';
import 'package:password_manager/features/password_manager/domain/repositories/autofill_ports.dart';
import 'package:password_manager/features/password_manager/domain/repositories/database_sync_repository.dart';
import 'package:password_manager/features/password_manager/domain/services/apple_autofill_v2_payload_mapper.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/android_autofill_save_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/apple_autofill_v2_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/otpauth_deep_link_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/session_secret_holder.dart';
import 'package:password_manager/features/password_manager/presentation/screens/vault_screen.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_snapshot.dart';
import 'package:password_manager/injection_container.dart' as di;

import 'vault_shell_test_utils.dart';

const _savePrompt = 'Save to your vault?';
const _linkCard = 'Link to Example · alice';

/// What waits for the app while it is closed, backgrounded or locked.
const _otpUrl = 'otpauth://totp/Acme:me?secret=JBSWY3DPEHPK3PXP&issuer=Acme';
const _otpPrompt = 'Add OTP account?';

void main() {
  tearDown(() async {
    debugLockOverlayNowOverride = DateTime.now;
    await resetVaultShellTestDi();
  });

  void phone(WidgetTester tester) {
    // Wide enough for the lock overlay's button in the test font.
    tester.view.physicalSize = const Size(500, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  /// Backgrounds and resumes. [longEnoughToLock] backdates the departure.
  Future<void> leaveAndReturn(
    WidgetTester tester, {
    void Function()? away,
    bool longEnoughToLock = false,
  }) async {
    if (longEnoughToLock) {
      debugLockOverlayNowOverride = () =>
          DateTime.now().subtract(const Duration(hours: 1));
    }
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    debugLockOverlayNowOverride = DateTime.now;
    await tester.pump();
    away?.call();
    for (final state in [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pumpAndSettle();
  }

  /// Pumps a shell and returns the switch that passes the lock overlay.
  Future<Completer<bool>> pumpShell(
    WidgetTester tester, {
    _Client? capture,
    AppleAutofillV2CoordinatorContract? associations,
    DatabaseSyncRepository? sync,
    bool locked = false,
  }) async {
    phone(tester);
    final widget = await pumpableVaultShell(
      debugInitiallyLocked: locked,
      androidAutofillSaveCoordinator: capture == null
          ? null
          : AndroidAutofillSaveCoordinator(
              client: capture,
              mapper: const AppleAutofillV2PayloadMapper(),
              vaultKdbxService: _Kdbx(),
              sessionSecretHolder: SessionSecretHolder()..set('pw'),
            ),
      appleAutofillV2Coordinator: associations,
      databaseSyncRepository: sync,
      vaultKdbxService: _Kdbx(),
    );
    final unlock = Completer<bool>();
    di.sl.unregister<BiometricDataSource>();
    di.sl.registerSingleton<BiometricDataSource>(_Biometric(unlock));
    await tester.pumpWidget(widget);
    await tester.pumpAndSettle();
    return unlock;
  }

  testWidgets('a capture made while the vault is open is offered on resume', (
    tester,
  ) async {
    final client = _Client();
    await pumpShell(tester, capture: client);

    await leaveAndReturn(tester, away: () => client.token = 't1');

    expect(find.text(_savePrompt), findsOneWidget);
    await tester.pump(const Duration(minutes: 6));
  });

  testWidgets('a capture that expired says so', (tester) async {
    await pumpShell(
      tester,
      capture: _Client()
        ..token = 't1'
        ..expired = true,
    );

    expect(
      find.text(
        'The password to save has expired. Submit the form again to save it.',
      ),
      findsOneWidget,
    );
    expect(find.text(_savePrompt), findsNothing);
  });

  testWidgets('the save prompt waits behind the lock overlay', (tester) async {
    final client = _Client()..token = 't1';
    final unlock = await pumpShell(tester, capture: client, locked: true);
    expect(find.text(_savePrompt), findsNothing);

    unlock.complete(true);
    await tester.pumpAndSettle();

    expect(find.text(_savePrompt), findsOneWidget);
    await tester.pump(const Duration(minutes: 6));
  });

  testWidgets(
    'an open save prompt is covered by the lock, keeps the capture, and '
    'is there after the unlock',
    (tester) async {
      final client = _Client()..token = 't1';
      final unlock = await pumpShell(tester, capture: client);
      expect(find.text(_savePrompt), findsOneWidget);

      await leaveAndReturn(tester, longEnoughToLock: true);
      expect(find.text(_savePrompt).hitTestable(), findsNothing);
      expect(client.resolved, isEmpty);

      unlock.complete(true);
      await tester.pumpAndSettle();
      expect(find.text(_savePrompt), findsOneWidget);
      await tester.pump(const Duration(minutes: 6));
    },
  );

  testWidgets('a second capture is asked about after the first, and both '
      'wait', (tester) async {
    final client = _Client()..token = 't1';
    await pumpShell(tester, capture: client);
    expect(find.text(_savePrompt), findsOneWidget);
    await leaveAndReturn(tester, away: () => client.token = 't2');

    await tester.tap(find.text('Not now'));
    await tester.pumpAndSettle();
    expect(find.text(_savePrompt), findsOneWidget);

    await tester.tap(find.text('Not now'));
    await tester.pumpAndSettle();
    expect(find.text(_savePrompt), findsNothing);
    expect(find.text('2 items waiting'), findsOneWidget);
    expect(client.resolved, isEmpty);
    await tester.pump(const Duration(minutes: 6));
  });

  testWidgets('a capture that expired behind the lock is not offered after the '
      'unlock, even with its timer held back', (tester) async {
    final client = _Client()
      ..token = 't1'
      ..capturedAt =
          DateTime.now().millisecondsSinceEpoch -
          AndroidAutofillSaveCoordinator.captureLifetime.inMilliseconds +
          2000;
    final unlock = await pumpShell(tester, capture: client);
    await leaveAndReturn(tester, longEnoughToLock: true);

    // Real time passes while the fake timers stand still, as on a suspended
    // device.
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2200)),
    );
    unlock.complete(true);
    await tester.pumpAndSettle();

    expect(find.text(_savePrompt), findsNothing);
    expect(find.text('1 item waiting'), findsNothing);
  });

  testWidgets('a link that arrives while locked is asked about after the '
      'unlock', (tester) async {
    final unlock = await pumpShell(tester, locked: true);
    di.sl<OtpAuthDeepLinkCoordinator>().receiveUrl(_otpUrl);
    await tester.pumpAndSettle();
    expect(find.text(_otpPrompt), findsNothing);

    unlock.complete(true);
    await tester.pumpAndSettle();
    expect(find.text(_otpPrompt), findsOneWidget);
  });

  testWidgets('the editor behind Review is covered by the lock '
      'and kept', (tester) async {
    final unlock = await pumpShell(tester);
    di.sl<OtpAuthDeepLinkCoordinator>().receiveUrl(_otpUrl);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Review'));
    await tester.pumpAndSettle();
    final editor = find.byKey(const ValueKey('entry-otp-uri-$_otpUrl'));
    expect(editor, findsOneWidget);

    await leaveAndReturn(tester, longEnoughToLock: true);
    expect(editor.hitTestable(), findsNothing);

    unlock.complete(true);
    await tester.pumpAndSettle();
    expect(editor.hitTestable(), findsOneWidget);
    expect(find.text(_otpPrompt), findsNothing);
  });

  testWidgets('pending associations are read again on resume', (tester) async {
    final associations = _Associations();
    await pumpShell(tester, associations: associations);
    expect(find.text('1 item waiting'), findsNothing);

    await leaveAndReturn(
      tester,
      away: () => associations.pending = [_association],
    );

    expect(find.text('1 item waiting'), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets(
    'Waiting is covered by the lock and the link is still there after the '
    'unlock',
    (tester) async {
      final associations = _Associations()..pending = [_association];
      final unlock = await pumpShell(tester, associations: associations);
      await tester.tap(find.byKey(const ValueKey('waiting-row')));
      await tester.pumpAndSettle();
      expect(find.text(_linkCard), findsOneWidget);

      await leaveAndReturn(tester, longEnoughToLock: true);
      expect(find.text(_linkCard).hitTestable(), findsNothing);
      expect(associations.cleared, isEmpty);

      unlock.complete(true);
      await tester.pumpAndSettle();
      expect(find.text(_linkCard).hitTestable(), findsOneWidget);
    },
  );

  testWidgets('an association whose entry is gone is discarded', (
    tester,
  ) async {
    final associations = _Associations()
      ..pending = [
        const AppleAutofillV2PendingAssociation(
          id: 'orphan',
          databaseId: 'db',
          entryId: 'deleted',
          serviceIdentifierType: 'domain',
          serviceIdentifierValue: 'example.com',
          displayService: 'example.com',
          createdAtEpochMs: 1,
        ),
      ];
    await pumpShell(tester, associations: associations);

    expect(find.text('1 item waiting'), findsNothing);
    expect(associations.cleared, ['orphan']);
  });

  testWidgets('an upload that failed offline is retried on resume, throttled', (
    tester,
  ) async {
    final repo = _Sync()..offline = true;
    await pumpShell(tester, sync: repo);
    expect(repo.syncs, 1);
    // A status on the header and the Sync tab, never an item.
    expect(find.text('Waiting for a connection'), findsOneWidget);
    expect(find.byKey(const ValueKey('waiting-row')), findsNothing);

    await leaveAndReturn(tester, away: () => repo.offline = false);
    expect(repo.syncs, 2);

    // macOS resumes on every focus.
    await leaveAndReturn(tester);
    expect(repo.syncs, 2);
  });

  testWidgets('a locked vault does not sync, and does once unlocked', (
    tester,
  ) async {
    final repo = _Sync();
    final unlock = await pumpShell(tester, sync: repo);
    expect(repo.syncs, 1);

    await leaveAndReturn(tester, longEnoughToLock: true);
    expect(repo.syncs, 1);

    unlock.complete(true);
    await tester.pumpAndSettle();
    expect(repo.syncs, 2);
  });
}

const _entry = VaultEntry(
  id: 'e1',
  groupId: 'root',
  title: 'Example',
  username: 'alice',
  password: 'pw',
  url: '',
  notes: '',
);

const _association = AppleAutofillV2PendingAssociation(
  id: 'a1',
  databaseId: 'db',
  entryId: 'e1',
  serviceIdentifierType: 'domain',
  serviceIdentifierValue: 'example.com',
  displayService: 'example.com',
  createdAtEpochMs: 1,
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

class _Associations extends NoopAppleAutofillV2Coordinator {
  List<AppleAutofillV2PendingAssociation> pending = const [];
  final cleared = <String>[];

  @override
  Future<List<AppleAutofillV2PendingAssociation>> readPendingAssociations({
    String? databasePath,
  }) async => [
    for (final a in pending)
      if (!cleared.contains(a.id)) a,
  ];

  @override
  Future<void> clearPendingAssociations({List<String>? ids}) async =>
      cleared.addAll(ids ?? const []);
}

class _Client implements AppleAutofillV2Client {
  String? token;
  bool expired = false;
  int? capturedAt;
  final resolved = <AndroidAutofillCaptureOutcome>[];

  @override
  bool get isSupported => true;
  @override
  Future<String?> takePendingCaptureToken() async {
    final taken = token;
    token = null;
    return taken;
  }

  @override
  Future<AndroidAutofillCapture?> readPendingCapture(String token) async =>
      expired
      ? null
      : AndroidAutofillCapture(
          token: token,
          username: 'alice',
          password: 'submitted',
          packageName: 'com.example.app',
          webDomain: 'example.com',
          capturedAtEpochMs:
              capturedAt ?? DateTime.now().millisecondsSinceEpoch,
        );
  @override
  Future<AppleAutofillV2ClearPendingAssociationsResult> resolvePendingCapture({
    required String token,
    required AndroidAutofillCaptureOutcome outcome,
  }) async {
    resolved.add(outcome);
    return const AppleAutofillV2ClearPendingAssociationsResult(clearedCount: 1);
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Kdbx implements VaultKdbxService {
  @override
  Future<VaultSnapshot> loadVault({
    required String databasePath,
    required String password,
    String? keyFilePath,
    String? currentGroupId,
  }) async => const VaultSnapshot(
    rootGroupId: 'root',
    currentGroupId: 'root',
    groups: [],
    entries: [_entry],
    allEntries: [_entry],
    encryption: kTestVaultEncryption,
  );

  @override
  Future<List<VaultEntry>> loadRecycleBinEntries({
    required String databasePath,
    required String password,
    String? keyFilePath,
  }) async => const [];

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Sync implements DatabaseSyncRepository {
  bool offline = false;
  int syncs = 0;

  @override
  Set<String> get availableProviderIds => const {'google_drive'};
  @override
  Future<bool> isConnected({required String providerId}) async => true;
  @override
  Future<DatabaseSyncMapping?> getMapping(String path) async =>
      const DatabaseSyncMapping(
        databasePath: kTestDatabasePath,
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
    syncs++;
    if (offline) throw const SocketException('offline');
    return const SyncNowSuccess();
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}
