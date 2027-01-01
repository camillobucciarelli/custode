// spec 023 FR-015 — the queue between the loopback bridge and the app window.
//
// The property under test is the deadline. The bridge's caller (the native
// host) gives up after 90 seconds, at which point the page has already
// fallen back to the browser's own authenticator. A prompt that outlives that
// moment can still be approved, and an approval then either signs a challenge
// nobody is waiting for or — worse, and what FR-020 forbids — writes a
// credential the relying party was never told about. The one-at-a-time rule
// compounded it: an unanswered prompt declined every later request without
// asking anyone.
import 'package:flutter_test/flutter_test.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_autofill_reveal_bridge_service.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_passkey_approval_service.dart';

void main() {
  const assertionPrompt = PasskeyAssertionPrompt(
    relyingPartyId: 'webauthn.io',
    origin: 'https://webauthn.io',
    accounts: [
      PasskeyAssertionAccount(entryTitle: 'Webauthn', username: 'ada'),
    ],
  );
  const creationPrompt = PasskeyCreationPrompt(
    relyingPartyId: 'webauthn.io',
    origin: 'https://webauthn.io',
    username: 'ada',
    candidateEntries: [],
  );

  DesktopPasskeyApprovalService build() => DesktopPasskeyApprovalService(
    // Short enough to await for real: the number is not the property, the
    // expiry is.
    promptBudget: const Duration(milliseconds: 20),
    armingDelay: Duration.zero,
  );

  test('the default budget expires before the host gives up', () {
    // The host's own budget for /passkey-assert and /passkey-create. A prompt
    // that outlived it could be approved after the page moved on.
    expect(
      DesktopPasskeyApprovalService.defaultPromptBudget,
      lessThan(const Duration(seconds: 90)),
    );
  });

  test('an unanswered sign-in prompt expires as a decline', () async {
    final service = build();
    addTearDown(service.dispose);

    expect(await service.request(assertionPrompt), isNull);
    // And it is off the screen: nothing is left for the user to approve into
    // a request that has already ended.
    expect(service.pendingListenable.value, isNull);
  });

  test('an unanswered creation prompt expires as a decline', () async {
    final service = build();
    addTearDown(service.dispose);

    expect(await service.requestCreation(creationPrompt), isNull);
    expect(service.pendingCreationListenable.value, isNull);
  });

  test('an answer inside the budget is the answer', () async {
    final service = DesktopPasskeyApprovalService(
      promptBudget: const Duration(seconds: 30),
    );
    addTearDown(service.dispose);

    final pending = service.request(assertionPrompt);
    service.resolve(0);

    expect(await pending, 0);
  });

  test("an answered prompt's deadline never expires a later one", () async {
    final service = DesktopPasskeyApprovalService(
      promptBudget: const Duration(milliseconds: 40),
      armingDelay: Duration.zero,
    );
    addTearDown(service.dispose);

    // First prompt is answered well inside its budget, so its timer is still
    // pending when the second prompt opens.
    final first = service.request(assertionPrompt);
    service.resolve(0);
    expect(await first, 0);

    final second = service.request(assertionPrompt);
    // Past the first prompt's deadline but not the second's: if the first
    // timer still owned the slot it would take this prompt off the screen and
    // decline it under the user.
    await Future<void>.delayed(const Duration(milliseconds: 25));
    expect(service.pendingListenable.value, isNotNull);
    service.resolve(0);

    expect(await second, 0);
  });

  // The regression the deadline itself introduced. Expiring frees the request,
  // but the dialog the user is looking at outlives it — nothing in this service
  // can reach into the widget tree — so the answer it eventually produces must
  // not become the answer to a different site's request.
  group('a prompt that expired while its dialog was still up', () {
    test('does not let a later request be accepted into its slot', () async {
      final service = build();
      addTearDown(service.dispose);

      // First prompt expires. Its dialog is, as far as this service knows,
      // still on screen: nothing has answered.
      expect(await service.request(assertionPrompt), isNull);

      // A second sign-in for another site must not be accepted, or the stale
      // dialog's "Sign in" would answer it.
      const other = PasskeyAssertionPrompt(
        relyingPartyId: 'evil.example',
        origin: 'https://evil.example',
        accounts: [
          PasskeyAssertionAccount(entryTitle: 'Other', username: 'bob'),
        ],
      );
      expect(await service.request(other), isNull);
      expect(
        service.pendingListenable.value,
        isNull,
        reason: 'and the second prompt was never put on screen either',
      );
    });

    test('its late approval signs nothing', () async {
      final service = build();
      addTearDown(service.dispose);
      await service.request(assertionPrompt);

      // The user presses "Sign in" on the stale dialog. It resolves nothing,
      // and it releases the slot.
      service.resolve(0);

      final next = service.request(assertionPrompt);
      expect(service.pendingListenable.value, isNotNull);
      service.resolve(0);
      expect(await next, 0);
    });

    test('blocks a creation request too, and vice versa', () async {
      final service = build();
      addTearDown(service.dispose);

      await service.request(assertionPrompt);
      expect(await service.requestCreation(creationPrompt), isNull);

      service.resolve(null);

      await service.requestCreation(creationPrompt);
      expect(await service.request(assertionPrompt), isNull);
    });

    test("a stale creation's late decision creates nothing", () async {
      final service = build();
      addTearDown(service.dispose);
      await service.requestCreation(creationPrompt);

      service.resolveCreation(
        const PasskeyCreationDecision(entryId: 'e1', replaceExisting: true),
      );

      final next = service.requestCreation(creationPrompt);
      expect(service.pendingCreationListenable.value, isNotNull);
      service.resolveCreation(null);
      expect(await next, isNull);
    });

    test('a teardown leaves neither slot outstanding', () async {
      final service = build();
      addTearDown(service.dispose);
      await service.request(assertionPrompt);
      await service.requestCreation(creationPrompt);

      service.declineAll();

      // Both slots are free again: a lock must not leave the app unable to
      // ask anything for the rest of the session.
      final next = service.request(assertionPrompt);
      expect(service.pendingListenable.value, isNotNull);
      service.resolve(0);
      expect(await next, 0);
    });
  });

  test('a decline never asks the shell whether it is locked', () async {
    // The check can put the lock up, which a shell being torn down cannot.
    final service = build()..lockCheck = () => throw StateError('torn down');
    addTearDown(service.dispose);

    final assertion = service.request(assertionPrompt);
    service.resolve(null);
    expect(await assertion, isNull);

    final creation = service.requestCreation(creationPrompt);
    service.resolveCreation(null);
    expect(await creation, isNull);
  });

  for (final (name, lock)
      in <(String, void Function(DesktopPasskeyApprovalService))>[
        ('the lock flag', (s) => s.locked = true),
        ('the live check', (s) => s.lockCheck = () => true),
      ]) {
    test('$name turns a yes into a no, for both questions', () async {
      final service = build();
      addTearDown(service.dispose);

      final assertion = service.request(assertionPrompt);
      lock(service);
      service.resolve(0);
      expect(await assertion, isNull);

      final creation = service.requestCreation(creationPrompt);
      service.resolveCreation(
        const PasskeyCreationDecision(entryId: 'e1', replaceExisting: false),
      );
      expect(await creation, isNull);
    });
  }

  test('a written passkey is announced exactly once per write', () {
    final service = build();
    addTearDown(service.dispose);
    var notifications = 0;
    service.writtenListenable.addListener(() => notifications++);

    service.notePasskeyWritten();
    service.notePasskeyWritten();

    expect(notifications, 2);
  });

  group('a page that asks again', () {
    PasskeyAssertionPrompt from(
      String origin, {
      String? topOrigin,
      int? sequence,
    }) => PasskeyAssertionPrompt(
      sequence: sequence,
      relyingPartyId: 'webauthn.io',
      origin: origin,
      topOrigin: topOrigin,
      accounts: const [
        PasskeyAssertionAccount(entryTitle: 'Webauthn', username: 'ada'),
      ],
    );

    test('replaces its own prompt, and never the one of another', () async {
      final service = DesktopPasskeyApprovalService(armingDelay: Duration.zero);
      addTearDown(service.dispose);
      final first = service.request(assertionPrompt);
      final firstEnds = expectLater(
        first,
        throwsA(isA<PasskeyPromptSuperseded>()),
      );

      // Another site, and the same site inside another one's page.
      expect(await service.request(from('https://evil.example')), isNull);
      expect(
        await service.request(
          from('https://webauthn.io', topOrigin: 'https://evil.example'),
        ),
        isNull,
      );
      expect(service.pendingListenable.value, same(assertionPrompt));

      final retry = from('https://webauthn.io');
      final second = service.request(retry);
      await firstEnds;
      expect(service.pendingListenable.value, same(retry));

      // The old dialog's answer is about the old question.
      service.resolve(0, prompt: assertionPrompt);
      expect(service.pendingListenable.value, same(retry));
      service.resolve(0, prompt: retry);
      expect(await second, 0);
    });

    test(
      'two calls that arrive in the wrong order: the later one wins',
      () async {
        final service = DesktopPasskeyApprovalService(
          armingDelay: Duration.zero,
        );
        addTearDown(service.dispose);
        final later = from('https://webauthn.io', sequence: 2);
        final asked = service.request(later);
        await expectLater(
          service.request(from('https://webauthn.io', sequence: 1)),
          throwsA(isA<PasskeyPromptSuperseded>()),
        );
        expect(service.pendingListenable.value, same(later));
        service.resolve(0);
        expect(await asked, 0);
      },
    );

    test('approved prompts do not count against the page', () async {
      final service = DesktopPasskeyApprovalService(armingDelay: Duration.zero);
      addTearDown(service.dispose);
      for (
        var i = 0;
        i <= DesktopPasskeyApprovalService.maxPromptsPerMinute;
        i++
      ) {
        final asked = service.request(from('https://webauthn.io'));
        service.resolve(0);
        expect(await asked, 0);
      }
    });

    test('a registration replaces a sign-in of the same page', () async {
      final service = DesktopPasskeyApprovalService();
      addTearDown(service.dispose);
      final signIn = expectLater(
        service.request(assertionPrompt),
        throwsA(isA<PasskeyPromptSuperseded>()),
      );
      final creation = service.requestCreation(creationPrompt);
      await signIn;
      expect(service.pendingListenable.value, isNull);
      expect(service.pendingCreationListenable.value, same(creationPrompt));
      service.resolveCreation(null);
      expect(await creation, isNull);
    });

    test('a withdrawn prompt frees the slot at once', () async {
      final service = DesktopPasskeyApprovalService();
      addTearDown(service.dispose);
      final asked = service.request(assertionPrompt);
      service.cancel(creationPrompt);
      expect(service.pendingListenable.value, isNotNull);
      service.cancel(assertionPrompt);
      expect(await asked, isNull);
      final next = service.request(from('https://other.example'));
      expect(service.pendingListenable.value, isNotNull);
      service.resolve(null);
      expect(await next, isNull);
    });

    test('a prompt that follows another refuses a yes at first', () async {
      final service = DesktopPasskeyApprovalService(
        armingDelay: const Duration(milliseconds: 40),
      );
      addTearDown(service.dispose);
      final first = service.request(assertionPrompt);
      expect(service.armedListenable.value, isTrue);
      service.cancel(assertionPrompt);
      await first;

      // A click meant for the first prompt.
      final second = service.request(assertionPrompt);
      expect(service.armedListenable.value, isFalse);
      service.resolve(0);
      expect(await second, isNull);

      final third = service.request(assertionPrompt);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(service.armedListenable.value, isTrue);
      service.resolve(0);
      expect(await third, 0);
    });

    test('cannot keep asking, whatever its frames are called', () async {
      final service = DesktopPasskeyApprovalService();
      addTearDown(service.dispose);
      for (
        var i = 0;
        i < DesktopPasskeyApprovalService.maxPromptsPerMinute;
        i++
      ) {
        final prompt = from(
          'https://frame$i.evil.example',
          topOrigin: 'https://evil.example',
        );
        final asked = service.request(prompt);
        expect(service.pendingListenable.value, same(prompt));
        service.cancel(prompt);
        await asked;
      }
      expect(await service.request(from('https://evil.example')), isNull);
      expect(service.pendingListenable.value, isNull);

      // Another site is not made to pay for it.
      final other = service.request(assertionPrompt);
      expect(service.pendingListenable.value, same(assertionPrompt));
      service.resolve(null);
      await other;
    });
  });
}
