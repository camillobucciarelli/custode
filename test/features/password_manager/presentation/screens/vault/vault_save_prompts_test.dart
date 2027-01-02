// The two questions of the save flow that wait on the vault shell, against its
// lock: a newer password about to be lost, and a login that was not saved.
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:password_manager/features/password_manager/data/datasources/biometric_data_source.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_autofill_cache.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_save_service.dart';
import 'package:password_manager/features/password_manager/domain/errors/newer_password_lost.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_attachment.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_custom_field.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_entry.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/vault/vault_bloc.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/vault/vault_event.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/vault_session_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/screens/vault_screen.dart';
import 'package:password_manager/injection_container.dart' as di;
import 'package:shared_preferences/shared_preferences.dart';

import 'vault_navigation_fixture.dart';
import 'vault_shell_test_utils.dart';

const _question = 'Replace the newer password?';
const _refusal = 'Login not saved';
const _edit = UpdateVaultEntry(
  entryId: 'entry-gmail',
  title: 'Renamed',
  username: 'me',
  password: 'Typed-Pass-4w!z',
  openedPassword: 'opened',
  url: '',
  notes: '',
);

class _Session implements VaultSessionCoordinator {
  @override
  Future<int?> getInactivityLockTimeoutForPath({
    required String databasePath,
  }) async => 2;

  @override
  Future<bool> getBiometricProtectionEnabledForPath({
    required String databasePath,
  }) async => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => Future<String?>.value();
}

/// Says no to the overlay's own first try, yes to the button.
class _Biometric implements BiometricDataSource {
  bool accepts = false;

  @override
  Future<bool> isBiometricAvailable() async => true;

  @override
  Future<bool> authenticate({required String reason}) async => accepts;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  // How far the wall clock is ahead of the timers: time spent asleep.
  var asleep = Duration.zero;
  setUp(() => asleep = Duration.zero);
  tearDown(() async {
    debugLockOverlayNowOverride = DateTime.now;
    await resetVaultShellTestDi();
  });

  late NavigationFixtureVaultKdbxService kdbx;
  late DesktopBrowserSaveService saves;
  late _Biometric biometric;

  Future<VaultBloc> pump(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1024, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    debugLockOverlayNowOverride = () => tester.binding.clock.now().add(asleep);
    kdbx = NavigationFixtureVaultKdbxService()
      ..updateFailure = const NewerPasswordLost('Newer-Pass-7q!m');
    final shell = await pumpableVaultShell(
      vaultKdbxService: kdbx,
      vaultSessionCoordinator: _Session(),
    );
    saves = DesktopBrowserSaveService(
      mapper: const DesktopBrowserAutofillMetadataMapper(),
      sharedPreferences: await SharedPreferences.getInstance(),
    );
    di.sl
      ..registerSingleton(saves)
      ..unregister<BiometricDataSource>()
      ..registerSingleton<BiometricDataSource>(biometric = _Biometric());
    await tester.pumpWidget(shell);
    await tester.pumpAndSettle();
    return tester.element(find.byType(Scaffold).first).read<VaultBloc>();
  }

  final lockCover = find.textContaining(
    'is still open in memory',
    skipOffstage: false,
  );

  Future<void> lock(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(lockCover, findsOneWidget);
  }

  Future<void> unlock(WidgetTester tester) async {
    biometric.accepts = true;
    await tester.tap(find.text('Unlock with biometrics'));
    await tester.pumpAndSettle();
    expect(lockCover, findsNothing);
  }

  for (final replace in [true, false]) {
    testWidgets('locked while asking: closed, nothing written, asked again '
        'after the unlock, replace: $replace', (tester) async {
      final bloc = await pump(tester);
      bloc.add(_edit);
      await tester.pumpAndSettle();
      expect(find.text(_question), findsOneWidget);

      await lock(tester);
      expect(find.text(_question, skipOffstage: false), findsNothing);
      expect(kdbx.calls, hasLength(1));

      kdbx.updateFailure = null;
      await unlock(tester);
      expect(find.text(_question), findsOneWidget);
      expect(kdbx.calls, hasLength(1));

      await tester.tap(find.text(replace ? 'Replace' : 'Keep the newer one'));
      await tester.pumpAndSettle();
      expect(kdbx.calls, hasLength(2));
      expect(
        kdbx.lastEntryPassword,
        replace ? 'Typed-Pass-4w!z' : 'Newer-Pass-7q!m',
      );
      expect(kdbx.lastOpenedPassword, 'Newer-Pass-7q!m');
      expect(find.text(_question), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  }

  for (final replace in [true, false]) {
    testWidgets('a write that fails asks again with the typed password, and '
        'may be left until the unlock, replace: $replace', (tester) async {
      final bloc = await pump(tester);
      bloc.add(_edit);
      await tester.pumpAndSettle();
      expect(find.textContaining('could not be saved'), findsNothing);

      kdbx.updateFailure = StateError('disk full');
      await tester.tap(find.text(replace ? 'Replace' : 'Keep the newer one'));
      await tester.pumpAndSettle();
      expect(kdbx.calls, hasLength(2));
      expect(find.text(_question), findsOneWidget);
      expect(find.textContaining('could not be saved'), findsOneWidget);
      expect(bloc.state.pendingOverwrite?.password, 'Typed-Pass-4w!z');

      // No loop: the app is free again, and nothing was given up.
      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();
      expect(find.text(_question), findsNothing);
      kdbx.updateFailure = null;
      bloc.add(
        const UpdateVaultEntry(
          entryId: 'entry-github',
          title: 'Other',
          username: 'me',
          password: 'x',
          openedPassword: 'x',
          url: '',
          notes: '',
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(_question), findsNothing);
      expect(bloc.state.pendingOverwrite?.password, 'Typed-Pass-4w!z');

      await lock(tester);
      await unlock(tester);
      expect(find.text(_question), findsOneWidget);
      await tester.tap(find.text('Replace'));
      await tester.pumpAndSettle();
      expect(kdbx.calls, hasLength(4));
      expect(kdbx.lastEntryPassword, 'Typed-Pass-4w!z');
      expect(bloc.state.pendingOverwrite, isNull);
      expect(find.text(_question), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  }

  // With the newer password or with the one it had when first opened: neither
  // edit is the answer.
  for (final opened in ['Newer-Pass-7q!m', 'opened']) {
    testWidgets('a later edit of the same record is no answer to a question '
        'set aside, opened with $opened', (tester) async {
      final bloc = await pump(tester);
      bloc.add(_edit);
      await tester.pumpAndSettle();
      kdbx.updateFailure = StateError('disk full');
      await tester.tap(find.text('Replace'));
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();

      kdbx.updateFailure = null;
      bloc.add(
        UpdateVaultEntry(
          entryId: 'entry-gmail',
          title: 'Just the title',
          username: 'me',
          password: opened,
          openedPassword: opened,
          url: '',
          notes: '',
        ),
      );
      await tester.pumpAndSettle();
      expect(kdbx.calls, hasLength(3));
      expect(bloc.state.pendingOverwrite?.password, 'Typed-Pass-4w!z');

      await lock(tester);
      await unlock(tester);
      await tester.tap(find.text('Replace'));
      await tester.pumpAndSettle();
      expect(kdbx.lastEntryPassword, 'Typed-Pass-4w!z');
      expect(bloc.state.pendingOverwrite, isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }

  // [_edit] renames, changes the user name and clears the website.
  for (final replace in [true, false]) {
    testWidgets('a late answer keeps what a later edit changed, and says what '
        'it left out, replace: $replace', (tester) async {
      final bloc = await pump(tester);
      bloc.add(_edit);
      await tester.pumpAndSettle();
      kdbx.updateFailure = StateError('disk full');
      await tester.tap(find.text('Replace'));
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();

      kdbx.updateFailure = null;
      const gmail = NavigationFixtureVaultKdbxService.gmail;
      bloc.add(
        UpdateVaultEntry(
          entryId: gmail.id,
          title: 'Later title',
          username: gmail.username,
          password: 'Newer-Pass-7q!m',
          openedPassword: 'Newer-Pass-7q!m',
          url: gmail.url,
          notes: 'Later notes',
        ),
      );
      await tester.pumpAndSettle();
      await lock(tester);
      await unlock(tester);
      await tester.tap(find.text(replace ? 'Replace' : 'Keep the newer one'));
      await tester.pumpAndSettle();

      expect(kdbx.calls.last.fields, {
        'title': 'Later title',
        'username': 'me',
        'url': '',
        'notes': 'Later notes',
      });
      expect(
        kdbx.lastEntryPassword,
        replace ? 'Typed-Pass-4w!z' : 'Newer-Pass-7q!m',
      );
      // The notes were not in the first edit, so nothing of it was lost there.
      expect(find.textContaining('were not saved: title.'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('an edit that takes the place of a waiting one says so', (
    tester,
  ) async {
    final bloc = await pump(tester);
    bloc.add(_edit);
    await tester.pumpAndSettle();
    kdbx.updateFailure = StateError('disk full');
    await tester.tap(find.text('Replace'));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(4, 4));
    await tester.pumpAndSettle();

    kdbx.updateFailure = const NewerPasswordLost('Newest-Pass-9k!r');
    bloc.add(_edit);
    // After the message about the failed write.
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.textContaining('takes its place'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  test('an edit moved onto a changed record drops nothing unnamed', () {
    const old = VaultAttachment(key: 'a', name: 'a', size: 1);
    const mine = VaultCustomField(key: 'k', value: 'mine');
    const later = VaultCustomField(key: 'k', value: 'later');
    VaultEntry record({
      List<VaultCustomField> fields = const [],
      List<VaultAttachment> files = const [old],
    }) => VaultEntry(
      id: 'e',
      groupId: 'g',
      title: 't',
      username: 'u',
      password: '',
      url: 'w',
      notes: '',
      customFields: fields,
      attachments: files,
    );
    UpdateVaultEntry edit(VaultEntry? base) => UpdateVaultEntry(
      entryId: 'e',
      title: 't',
      username: 'u',
      password: '',
      url: 'w',
      notes: '',
      customFields: const [mine],
      removedAttachmentKeys: const ['a'],
      base: base,
      removedFiles: const [old],
    );

    final same = edit(record()).rebasedOn(record());
    expect(same.dropped, isEmpty);
    expect(same.fields.customFields, [mine]);
    expect(same.fields.removedAttachmentKeys, ['a']);

    final changed = record(
      fields: const [later],
      files: const [VaultAttachment(key: 'a', name: 'a', size: 2)],
    );
    // Without the record it started from, what is there now wins too.
    for (final base in [record(), null]) {
      final moved = edit(base).rebasedOn(changed);
      expect(moved.fields.customFields, [later]);
      expect(moved.fields.removedAttachmentKeys, isEmpty);
      expect(
        moved.dropped,
        unorderedEquals(['custom fields', 'removed attachments']),
      );
    }
  });

  testWidgets('locked before asking: not asked until the unlock', (
    tester,
  ) async {
    final bloc = await pump(tester);
    await lock(tester);
    bloc.add(_edit);
    await tester.pumpAndSettle();
    expect(bloc.state.pendingOverwrite, isNotNull);
    expect(find.text(_question, skipOffstage: false), findsNothing);

    await unlock(tester);
    expect(find.text(_question), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  // What the settings do after a new master password or key file (#359).
  testWidgets('the vault reopening keeps the question and both passwords', (
    tester,
  ) async {
    final bloc = await pump(tester);
    bloc.add(_edit);
    await tester.pumpAndSettle();
    bloc.add(const InitializeVault());
    await tester.pumpAndSettle();
    expect(find.text(_question), findsOneWidget);

    kdbx.updateFailure = null;
    await tester.tap(find.text('Keep the newer one'));
    await tester.pumpAndSettle();
    expect(kdbx.calls, hasLength(2));
    expect(kdbx.lastEntryPassword, 'Newer-Pass-7q!m');
    expect(find.text(_question), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a tap outside is no answer: neither password is given up', (
    tester,
  ) async {
    final bloc = await pump(tester);
    bloc.add(_edit);
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(4, 4));
    await tester.pumpAndSettle();
    expect(kdbx.calls, hasLength(1));
    expect(find.text(_question), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('an answer on wake, before any tick, is none: locked, and asked '
      'again after the unlock', (tester) async {
    final bloc = await pump(tester);
    bloc.add(_edit);
    await tester.pumpAndSettle();
    kdbx.updateFailure = null;
    asleep = const Duration(hours: 8);
    await tester.tap(find.text('Replace'));
    await tester.pump();
    expect(kdbx.calls, hasLength(1));
    await tester.pumpAndSettle();
    expect(lockCover, findsOneWidget);
    expect(kdbx.calls, hasLength(1));
    await unlock(tester);
    expect(find.text(_question), findsOneWidget);
    await tester.tap(find.text('Keep the newer one'));
    await tester.pumpAndSettle();
    expect(kdbx.calls, hasLength(2));

    saves.refusedSite.value = 'https://example.com';
    await tester.pumpAndSettle();
    biometric.accepts = false;
    asleep += const Duration(hours: 8);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(lockCover, findsOneWidget);
    expect(saves.refusedSite.value, isNotNull);
    await unlock(tester);
    expect(find.text(_refusal), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('on wake, before any tick, nothing is asked', (tester) async {
    await pump(tester);
    asleep = const Duration(hours: 8);
    saves.refusedSite.value = 'https://example.com';
    await tester.pump();
    expect(find.text(_refusal, skipOffstage: false), findsNothing);
    expect(lockCover, findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a refused login is explained once, after the unlock too', (
    tester,
  ) async {
    await pump(tester);
    saves.refusedSite.value = 'https://example.com';
    await tester.pumpAndSettle();
    expect(find.text(_refusal), findsOneWidget);
    expect(find.textContaining('for example.com contains'), findsOneWidget);

    await lock(tester);
    expect(find.text(_refusal, skipOffstage: false), findsNothing);
    await unlock(tester);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(find.text(_refusal), findsNothing);
    expect(saves.refusedSite.value, isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
