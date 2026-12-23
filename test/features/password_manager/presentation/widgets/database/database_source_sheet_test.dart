import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Text;
import 'package:password_manager/core/theme/app_glyph.dart';
import 'package:password_manager/core/widgets/kv_icon.dart';
import 'package:password_manager/features/password_manager/domain/models/storage_account_summary.dart';
import 'package:password_manager/features/password_manager/presentation/widgets/database/database_source_sheet.dart';

import '../../../presentation/coordinators/fake_database_ports.dart';
import '../../screens/database_selection_unlock_test_utils.dart';

void main() {
  tearDown(() async {
    await resetDatabaseTestDi();
  });

  /// Opens the sheet over a host and reports what it resolved to.
  Future<DatabaseTestHarness> open(
    WidgetTester tester,
    List<DatabaseSource?> results, {
    FakeDatabaseSyncRepository? sync,
  }) async {
    final harness = (await pumpableSelectionScreen(syncRepository: sync))
        .harness;
    await tester.pumpWidget(
      pumpableSheetHost(
        onOpen: (context) async =>
            results.add(await showDatabaseSourceSheet(context)),
      ),
    );
    await tester.pumpAndSettle();
    return harness;
  }

  testWidgets('not connected: Connect action, privacy line, no sign-in', (
    tester,
  ) async {
    final sync = FakeDatabaseSyncRepository();
    await open(tester, [], sync: sync);

    expect(find.text('Where is your database?'), findsOneWidget);
    expect(find.text('This device'), findsOneWidget);
    expect(find.text('Pick a .kdbx file'), findsOneWidget);
    expect(find.text('Google Drive'), findsOneWidget);
    expect(find.text('Not connected'), findsOneWidget);
    expect(find.text('Connect'), findsOneWidget);
    expect(
      find.text(
        'Custode only reads the file you pick. Your master password never '
        'leaves this device.',
      ),
      findsOneWidget,
    );
    expect(sync.connectCalls, 0);
  });

  testWidgets('the title is a heading and This device is not drawn as a '
      'desktop monitor', (tester) async {
    final handle = tester.ensureSemantics();
    await open(tester, []);

    expect(
      tester.getSemantics(find.text('Where is your database?')),
      isSemantics(isHeader: true),
    );
    expect(
      tester.widgetList<KvIcon>(find.byType(KvIcon)).map((icon) => icon.glyph),
      isNot(contains(AppGlyph.desktop)),
    );
    handle.dispose();
  });

  testWidgets('connected with an email shows it and no Connect action', (
    tester,
  ) async {
    final sync = FakeDatabaseSyncRepository()
      ..connected = true
      ..account = const StorageAccountSummary(
        displayLabel: 'mara@example.com',
        email: 'mara@example.com',
      );
    await open(tester, [], sync: sync);

    expect(find.text('mara@example.com'), findsOneWidget);
    expect(find.text('Not connected'), findsNothing);
    expect(find.text('Connect'), findsNothing);
    expect(sync.connectCalls, 0);
  });

  testWidgets('connected without an email falls back to the generic label', (
    tester,
  ) async {
    final sync = FakeDatabaseSyncRepository()..connected = true;
    await open(tester, [], sync: sync);

    expect(find.text('Google Drive account'), findsOneWidget);
    expect(find.text('Connect'), findsNothing);
  });

  testWidgets('an account lookup failure degrades to Not connected', (
    tester,
  ) async {
    final sync = FakeDatabaseSyncRepository()
      ..connected = true
      ..accountError = Exception('offline');
    await open(tester, [], sync: sync);

    expect(find.text('Not connected'), findsOneWidget);
  });

  for (final entry in {
    'This device': null,
    'Google Drive': 'google_drive',
    'Dropbox': 'dropbox',
  }.entries) {
    testWidgets('${entry.key} resolves to ${entry.value}, without a sign-in', (
      tester,
    ) async {
      final results = <DatabaseSource?>[];
      final sync = TwoProviderSyncRepository();
      await open(tester, results, sync: sync);

      await tester.tap(find.text(entry.key));
      await tester.pumpAndSettle();

      expect(results, [(providerId: entry.value)]);
      expect(sync.connects, isEmpty);
    });
  }

  testWidgets('only the providers of the build are offered, and the safety '
      'line comes with a choice', (tester) async {
    await open(tester, []);
    expect(find.text('Dropbox'), findsNothing);
    expect(find.textContaining('If two devices'), findsNothing);
  });

  testWidgets('each provider is one button with its account and safety line, '
      'and works by keyboard', (tester) async {
    final handle = tester.ensureSemantics();
    final results = <DatabaseSource?>[];
    final sync = TwoProviderSyncRepository()
      ..connected = true
      ..account = const StorageAccountSummary(
        displayLabel: 'mara@example.com',
        email: 'mara@example.com',
      );
    await open(tester, results, sync: sync);

    expect(
      find.bySemanticsLabel(
        'Google Drive, mara@example.com. If two devices save at the same '
        'moment, one save can replace the other. The replaced save then stays '
        'as a backup on the device that made it.',
      ),
      findsOneWidget,
    );
    final dropbox = find.bySemanticsLabel(
      'Dropbox, Not connected. If two devices save at the same moment, Dropbox '
      'refuses the second save, so nothing is replaced silently.',
    );
    expect(
      tester.getSemantics(dropbox),
      isSemantics(isButton: true, isFocusable: true, hasTapAction: true),
    );

    // This device, Google Drive, Dropbox.
    for (var i = 0; i < 3; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    }
    await tester.pump();
    expect(tester.getSemantics(dropbox), isSemantics(isFocused: true));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(results, [(providerId: 'dropbox')]);
    handle.dispose();
  });

  testWidgets('the safety lines are whole at text scale 2, 320 wide', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await open(tester, [], sync: TwoProviderSyncRepository());
    expect(tester.takeException(), isNull);
    final lines = tester.widgetList<Text>(find.textContaining('If two'));
    expect(lines, hasLength(2));
    expect(lines.map((line) => line.maxLines), everyElement(isNull));
  });

  testWidgets('dismissal resolves to null', (tester) async {
    final results = <DatabaseSource?>[];
    await open(tester, results);

    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    expect(results, [null]);
    expect(tester.takeException(), isNull);
  });
}
