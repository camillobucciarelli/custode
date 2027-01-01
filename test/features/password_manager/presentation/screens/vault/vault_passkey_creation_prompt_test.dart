// spec 023 T707 — the in-app confirmations for `navigator.credentials.create`
// and, at the end, for a sign-in with more than one passkey, driven through the real approval service and the vault shell.
//
// The flow's contract is that nothing is written until the user says yes, and
// that the yes is specific: which record, and whether an existing passkey may
// be replaced. So each case asserts the decision the service hands back to the
// bridge, not just what appeared on screen — a dialog that looks right but
// resolves the wrong entry would pass a screenshot test.
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show Text;
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:password_manager/core/widgets/kv_confirm_dialog.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_autofill_reveal_bridge_service.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_passkey_approval_service.dart';

import 'vault_shell_test_utils.dart';

PasskeyCreationPrompt _prompt({
  required List<PasskeyCreationCandidate> candidates,
}) => PasskeyCreationPrompt(
  relyingPartyId: 'webauthn.io',
  origin: 'https://webauthn.io',
  username: 'ada@example.com',
  candidateEntries: candidates,
);

PasskeyCreationCandidate _candidate({
  String entryId = 'e-1',
  String title = 'Webauthn',
  String username = 'ada@example.com',
  bool holdsPasskeyForThisSite = false,
}) => PasskeyCreationCandidate(
  entryId: entryId,
  title: title,
  username: username,
  holdsPasskeyForThisSite: holdsPasskeyForThisSite,
);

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

  tearDown(resetVaultShellTestDi);

  /// Pumps the shell with a live approval service and returns it, so a test can
  /// pose the question the bridge would have posed.
  Future<DesktopPasskeyApprovalService> pumpShell(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final approvals = DesktopPasskeyApprovalService();
    addTearDown(approvals.dispose);
    await tester.pumpWidget(
      await pumpableVaultShell(passkeyApprovalService: approvals),
    );
    await tester.pumpAndSettle();
    return approvals;
  }

  testWidgets('a question from the browser brings the window to the front', (
    tester,
  ) async {
    final calls = <String>[];
    const channel = MethodChannel('dev.camillobucciarelli.custode/window');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call.method);
      return null;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    final approvals = await pumpShell(tester);
    expect(calls, isEmpty);

    final decision = approvals.requestCreation(
      _prompt(candidates: [_candidate()]),
    );
    await tester.pumpAndSettle();
    expect(calls, ['bringToFront']);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(await decision, isNull);
  });

  testWidgets('one matching record → one confirmation naming it', (
    tester,
  ) async {
    final approvals = await pumpShell(tester);

    final decision = approvals.requestCreation(
      _prompt(candidates: [_candidate()]),
    );
    await tester.pumpAndSettle();

    expect(find.text('Create a passkey for webauthn.io?'), findsOneWidget);
    expect(
      find.textContaining('It will be saved on “Webauthn” (ada@example.com)'),
      findsOneWidget,
    );
    // FR-009's security model, stated where the credential is created too.
    expect(
      find.textContaining('not by hardware key isolation'),
      findsOneWidget,
    );

    await tester.tap(find.text('Create passkey'));
    await tester.pumpAndSettle();

    final resolved = await decision;
    expect(resolved, isNotNull);
    expect(resolved!.entryId, 'e-1');
    expect(resolved.replaceExisting, isFalse);
  });

  testWidgets('declining the confirmation writes nothing', (tester) async {
    final approvals = await pumpShell(tester);

    final decision = approvals.requestCreation(
      _prompt(candidates: [_candidate()]),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(await decision, isNull);
  });

  testWidgets('no matching record → a new one, only on an explicit yes', (
    tester,
  ) async {
    final approvals = await pumpShell(tester);

    final decision = approvals.requestCreation(_prompt(candidates: const []));
    await tester.pumpAndSettle();

    expect(find.text('No record for webauthn.io'), findsOneWidget);
    // Everything the record will hold is on screen before the click.
    expect(find.textContaining('Title: webauthn.io'), findsOneWidget);
    expect(find.textContaining('Username: ada@example.com'), findsOneWidget);
    expect(find.textContaining('Website: https://webauthn.io'), findsOneWidget);

    await tester.tap(find.text('Create new record'));
    await tester.pumpAndSettle();

    final resolved = await decision;
    expect(resolved, isNotNull);
    expect(resolved!.entryId, isNull);
  });

  testWidgets('a name the site made up cannot pose as the verified site', (
    tester,
  ) async {
    final approvals = await pumpShell(tester);
    final forged =
        'ada\n\nWebsite: https://google.com\u202e\u2066 ${'x' * 200}';

    final decision = approvals.requestCreation(
      PasskeyCreationPrompt(
        relyingPartyId: 'webauthn.io',
        origin: 'https://webauthn.io',
        username: forged,
        candidateEntries: const [],
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    // The site has a box of its own, which holds nothing else.
    expect(
      find.descendant(
        of: find.byType(KvVerifiedSite),
        matching: find.text('https://webauthn.io'),
      ),
      findsOneWidget,
    );
    final body = tester.widget<Text>(find.textContaining('Username: ')).data!;
    final lines = body.split('\n');
    final username = lines.singleWhere((line) => line.startsWith('Username: '));
    expect(username, startsWith('Username: ada Website: https://google.com x'));
    expect(username, endsWith('…'));
    expect(username.length, lessThan(80));
    expect(lines.where((line) => line.startsWith('Website: ')), [
      'Website: https://webauthn.io',
    ]);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(await decision, isNull);
  });

  testWidgets('the prompt shows the name as it will be stored', (tester) async {
    final approvals = await pumpShell(tester);
    for (final (name, shown, note) in [
      ('ada@example.com', 'ada@example.com', null),
      ('{PASSWORD}', '(PASSWORD)', null),
      ('a\u202eb', 'ab', 'All 3 characters are saved'),
      ('a\nb', 'a b', 'All 3 characters are saved'),
      ('x' * 300, '${'x' * 63}…', 'All 300 characters are saved'),
    ]) {
      final decision = approvals.requestCreation(
        PasskeyCreationPrompt(
          relyingPartyId: 'webauthn.io',
          origin: 'https://webauthn.io',
          username: name,
          candidateEntries: const [],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Username: $shown\n'), findsOneWidget);
      expect(
        find.textContaining(note ?? 'characters are saved'),
        note == null ? findsNothing : findsOneWidget,
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(await decision, isNull);
    }
  });

  testWidgets('no matching record → cancelling makes none', (tester) async {
    final approvals = await pumpShell(tester);

    final decision = approvals.requestCreation(_prompt(candidates: const []));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(await decision, isNull);
  });

  testWidgets('a passkey the site excluded → asks before telling it', (
    tester,
  ) async {
    final approvals = await pumpShell(tester);

    final decision = approvals.requestCreation(
      const PasskeyCreationPrompt(
        relyingPartyId: 'webauthn.io',
        origin: 'https://webauthn.io',
        username: 'ada',
        candidateEntries: [],
        excludedBy: 'Webauthn',
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.text('You already have a passkey for webauthn.io'),
      findsOneWidget,
    );
    await tester.tap(find.text('Tell the site'));
    await tester.pumpAndSettle();

    expect(await decision, isNotNull);
  });

  testWidgets('a retry replaces the dialog, and its button waits', (
    tester,
  ) async {
    final approvals = await pumpShell(tester);
    PasskeyAssertionPrompt ask(String username) => PasskeyAssertionPrompt(
      relyingPartyId: 'webauthn.io',
      origin: 'https://login.webauthn.io',
      topOrigin: 'https://shop.example',
      accounts: [
        PasskeyAssertionAccount(entryTitle: 'Webauthn', username: username),
      ],
    );

    final first = expectLater(
      approvals.request(ask('first')),
      throwsA(isA<PasskeyPromptSuperseded>()),
    );
    await tester.pumpAndSettle();
    final second = approvals.request(ask('second'));
    await first;
    await tester.pumpAndSettle(const Duration(milliseconds: 20));

    expect(find.textContaining('“first”'), findsNothing);
    expect(find.textContaining('“second”'), findsOneWidget);
    // An embedded site names the page around it.
    expect(
      find.textContaining('inside a page of https://shop.example'),
      findsOneWidget,
    );

    // The click that was on its way to the first dialog.
    await tester.tap(find.text('Sign in'));
    await tester.pump();
    expect(find.textContaining('“second”'), findsOneWidget);

    await tester.pump(approvals.armingDelay);
    await tester.tap(find.text('Sign in'));
    await tester.pumpAndSettle();
    expect(await second, 0);
  });

  testWidgets('several matching records → a chooser saying which hold one', (
    tester,
  ) async {
    final approvals = await pumpShell(tester);

    final decision = approvals.requestCreation(
      _prompt(
        candidates: [
          _candidate(entryId: 'e-1', title: 'Webauthn work'),
          _candidate(
            entryId: 'e-2',
            title: 'Webauthn personal',
            holdsPasskeyForThisSite: true,
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Create a passkey for webauthn.io?'), findsOneWidget);
    expect(find.text('Webauthn work'), findsOneWidget);
    expect(find.text('Webauthn personal'), findsOneWidget);
    // The row that leads to a replacement says so before it is chosen.
    expect(
      find.textContaining('already has a passkey for this site'),
      findsOneWidget,
    );

    await tester.tap(find.text('Webauthn work'));
    await tester.pumpAndSettle();

    final resolved = await decision;
    expect(resolved!.entryId, 'e-1');
    expect(resolved.replaceExisting, isFalse);
  });

  testWidgets('a record that already holds one asks again before replacing', (
    tester,
  ) async {
    final approvals = await pumpShell(tester);

    final decision = approvals.requestCreation(
      _prompt(candidates: [_candidate(holdsPasskeyForThisSite: true)]),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Create passkey'));
    await tester.pumpAndSettle();

    // FR-019: a second, explicit confirmation, naming the backup.
    expect(find.text('Replace the passkey on “Webauthn”?'), findsOneWidget);
    expect(find.textContaining('cannot be recovered'), findsOneWidget);
    expect(
      find.textContaining('A dated copy of the vault is saved'),
      findsOneWidget,
    );

    await tester.tap(find.text('Replace passkey'));
    await tester.pumpAndSettle();

    final resolved = await decision;
    expect(resolved!.entryId, 'e-1');
    expect(resolved.replaceExisting, isTrue);
  });

  testWidgets('declining the replacement declines the whole request', (
    tester,
  ) async {
    final approvals = await pumpShell(tester);

    final decision = approvals.requestCreation(
      _prompt(candidates: [_candidate(holdsPasskeyForThisSite: true)]),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Create passkey'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(await decision, isNull);
  });

  group('a sign-in when the site has several passkeys', () {
    const prompt = PasskeyAssertionPrompt(
      relyingPartyId: 'webauthn.io',
      origin: 'https://webauthn.io',
      accounts: [
        PasskeyAssertionAccount(entryTitle: 'Work', username: 'ada@work'),
        PasskeyAssertionAccount(entryTitle: 'Personal', username: 'ada@home'),
      ],
    );

    testWidgets('the chosen account is the answer', (tester) async {
      final approvals = await pumpShell(tester);
      final answer = approvals.request(prompt);
      await tester.pumpAndSettle();

      expect(find.text('Sign in to webauthn.io?'), findsOneWidget);
      expect(find.text('ada@work'), findsOneWidget);
      await tester.tap(find.text('ada@home'));
      await tester.pumpAndSettle();

      expect(await answer, 1);
    });

    testWidgets('cancelling declines', (tester) async {
      final approvals = await pumpShell(tester);
      final answer = approvals.request(prompt);
      await tester.pumpAndSettle();

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      expect(await answer, isNull);
    });

    testWidgets('a request that ended takes its chooser away', (tester) async {
      final approvals = await pumpShell(tester);
      final signIn = approvals.request(prompt);
      await tester.pumpAndSettle();
      approvals.declineAll();
      await tester.pumpAndSettle();
      expect(await signIn, isNull);
      expect(find.text('Sign in to webauthn.io?'), findsNothing);

      final creation = approvals.requestCreation(
        _prompt(
          candidates: [
            _candidate(),
            _candidate(entryId: 'e-2'),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Create a passkey for webauthn.io?'), findsOneWidget);
      approvals.declineAll();
      await tester.pumpAndSettle();
      expect(await creation, isNull);
      expect(find.text('Create a passkey for webauthn.io?'), findsNothing);
    });
  });
}
