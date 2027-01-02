import 'dart:async';

import 'package:flutter/foundation.dart';

import 'desktop_browser_autofill_reveal_bridge_service.dart';

/// spec 023 FR-015 — the queue between the reveal bridge, which needs a yes
/// or a no, and the app window, which is where the user gives one.
///
/// The bridge runs on a loopback HTTP server with no UI of its own, so it
/// cannot ask anybody anything. It calls [request]; this holds the prompt in
/// [pendingListenable] until a widget in the vault shell answers it.
///
/// Strictly in-memory and app-owned. It holds no key and no assertion — only
/// the names the confirmation shows — and everything outstanding is
/// declined when the vault locks or the app tears the bridge down, because a
/// question nobody is there to answer is a no.
class DesktopPasskeyApprovalService {
  DesktopPasskeyApprovalService({
    Duration? promptBudget,
    this.armingDelay = const Duration(milliseconds: 800),
  }) : promptBudget = promptBudget ?? defaultPromptBudget;

  /// Shorter than the native host's own 90s budget for `/passkey-assert` and
  /// `/passkey-create`, on purpose.
  ///
  /// A prompt with no deadline outlives the request it answers: the host has
  /// already given up, the page has already fallen back to the browser's
  /// authenticator, and the dialog is still on screen. Approving it then would
  /// write a credential the site was never told about — the one outcome FR-020
  /// exists to prevent — or sign a challenge nobody is waiting for. The
  /// one-at-a-time rule made it worse: until the stale prompt was answered,
  /// every later sign-in was declined without asking.
  ///
  /// Expiring first means the answer always reaches a live request, and a
  /// timed-out prompt reads as a decline, which is what an unanswered question
  /// is.
  static const defaultPromptBudget = Duration(seconds: 80);

  final Duration promptBudget;

  /// How long a prompt that follows another one refuses a yes.
  ///
  /// A page decides when its prompts open and close. Without the delay it
  /// could put a new question under a click meant for the one before it.
  final Duration armingDelay;

  /// A prompt opened within this long of the last one closing waits
  /// [armingDelay].
  static const _rearmWindow = Duration(seconds: 1);

  /// Prompts one top page may open in a minute, its frames included, not
  /// counting those the user said yes to.
  ///
  /// A page can withdraw and repeat its own question, and each one brings the
  /// window to the front. Beyond this the request is declined unseen.
  static const maxPromptsPerMinute = 10;

  final Map<String, List<DateTime>> _recentPrompts = {};
  final Stopwatch _sinceLastPrompt = Stopwatch();
  final ValueNotifier<bool> _armed = ValueNotifier<bool>(true);
  Timer? _armTimer;

  /// False while the open prompt must not accept a yes yet.
  ValueListenable<bool> get armedListenable => _armed;

  final ValueNotifier<PasskeyAssertionPrompt?> _pending =
      ValueNotifier<PasskeyAssertionPrompt?>(null);
  final ValueNotifier<PasskeyCreationPrompt?> _pendingCreation =
      ValueNotifier<PasskeyCreationPrompt?>(null);
  Completer<int?>? _completer;
  Completer<PasskeyCreationDecision?>? _creationCompleter;
  final ValueNotifier<int> _written = ValueNotifier<int>(0);
  final ValueNotifier<bool> _locked = ValueNotifier<bool>(false);

  /// Set by the vault shell while its lock is up. No yes is accepted then. A
  /// request still opens its prompt, which waits, out of reach, for the
  /// unlock within [promptBudget].
  bool get locked => _locked.value;
  set locked(bool value) => _locked.value = value;
  ValueListenable<bool> get lockedListenable => _locked;

  /// The shell's live answer, by the clock: after a sleep an answer can arrive
  /// before the timer that sets [locked].
  bool Function()? lockCheck;

  /// Asked live: it raises a lock that is due.
  bool get lockedNow => (lockCheck?.call() ?? false) || locked;

  /// True from the moment a prompt's budget expires until the widget that was
  /// showing it reports back.
  ///
  /// The expiry frees the *request*, not the slot. A dialog the user is looking
  /// at outlives the request it belongs to — the app cannot reach into the
  /// widget tree from here — and the answer it eventually produces must not
  /// become the answer to a different site's request. So while a stale prompt
  /// is outstanding this service keeps refusing new ones, exactly as it did
  /// before the deadline existed, and swallows the late answer that clears it.
  ///
  /// Two guards, deliberately: the widget also closes the dialog when its
  /// prompt stops being the pending one, which is what makes this state
  /// short-lived. This one is what makes the outcome safe if it is not.
  bool _staleAssertion = false;
  bool _staleCreation = false;

  ValueListenable<PasskeyAssertionPrompt?> get pendingListenable => _pending;

  /// spec 023 US3 — the open "create a passkey here?" question, if any.
  ValueListenable<PasskeyCreationPrompt?> get pendingCreationListenable =>
      _pendingCreation;

  /// Bumped once per passkey or login written to the vault from a browser.
  ///
  /// The write happens outside the app window, so nothing in the UI would
  /// otherwise know the vault changed: the record would show no passkey and
  /// the bridge's own caches would still describe the vault as it was before.
  /// The vault shell listens here and reloads, which republishes both.
  ValueListenable<int> get writtenListenable => _written;

  void notePasskeyWritten() => _written.value++;

  /// Ask the user about one signature. Resolves the index of the account they
  /// chose, or null if they decline or nothing answers.
  ///
  /// One at a time: a second request arriving while a prompt is open is
  /// declined rather than queued. Two sign-in confirmations stacked on each
  /// other is exactly the situation in which someone approves the wrong one.
  ///
  /// The exception is the page that opened the prompt. Its new request takes
  /// the place of the old one, which throws [PasskeyPromptSuperseded]: a retry
  /// must not wait for a question its own page gave up on.
  Future<int?> request(PasskeyAssertionPrompt prompt) {
    if (_isOvertaken(prompt.source, prompt.sequence)) {
      return Future.error(const PasskeyPromptSuperseded());
    }
    if (!_admit(prompt.source)) return Future.value(null);
    final completer = Completer<int?>();
    _completer = completer;
    _pending.value = prompt;
    return completer.future.timeout(
      promptBudget,
      onTimeout: () {
        // Only if this prompt is still the open one: a later request must not
        // be cancelled by an earlier request's deadline.
        if (identical(_completer, completer)) _expire();
        return null;
      },
    );
  }

  /// Whether a newer request of the same page is already on screen. Two calls
  /// made together can arrive in the other order.
  bool _isOvertaken(PasskeyPromptSource source, int? sequence) {
    final open = _pending.value?.source ?? _pendingCreation.value?.source;
    final openSequence =
        _pending.value?.sequence ?? _pendingCreation.value?.sequence;
    return open == source &&
        sequence != null &&
        openSequence != null &&
        sequence < openSequence;
  }

  /// Whether [source] may open a prompt now. Takes its own open one away.
  bool _admit(PasskeyPromptSource source) {
    if (_staleAssertion || _staleCreation) return false;
    final open = _pending.value?.source ?? _pendingCreation.value?.source;
    if (open != null && open != source) return false;

    final now = DateTime.now();
    _recentPrompts.removeWhere((_, times) {
      times.removeWhere((time) => now.difference(time).inSeconds >= 60);
      return times.isEmpty;
    });
    final recent = _recentPrompts.putIfAbsent(
      source.topOrigin ?? source.origin,
      () => [],
    );
    if (recent.length >= maxPromptsPerMinute) return false;
    recent.add(now);

    if (open != null) {
      _closeAssertion()?.completeError(const PasskeyPromptSuperseded());
      _closeCreation()?.completeError(const PasskeyPromptSuperseded());
    }
    if (_sinceLastPrompt.isRunning && _sinceLastPrompt.elapsed < _rearmWindow) {
      _armed.value = armingDelay == Duration.zero;
      if (!_armed.value) {
        _armTimer = Timer(armingDelay, () => _armed.value = true);
      }
    }
    return true;
  }

  /// Takes the prompt the user just approved out of the count.
  void _forgive(PasskeyPromptSource? source) {
    final recent = _recentPrompts[source?.topOrigin ?? source?.origin];
    if (recent != null && recent.isNotEmpty) recent.removeLast();
  }

  /// Frees the slot and hands back the completer, for the caller to settle.
  Completer<int?>? _closeAssertion() {
    final completer = _completer;
    _completer = null;
    if (completer != null) _noteClosed();
    _pending.value = null;
    return completer;
  }

  Completer<PasskeyCreationDecision?>? _closeCreation() {
    final completer = _creationCompleter;
    _creationCompleter = null;
    if (completer != null) _noteClosed();
    _pendingCreation.value = null;
    return completer;
  }

  void _noteClosed() {
    _armTimer?.cancel();
    _armed.value = true;
    _sinceLastPrompt
      ..reset()
      ..start();
  }

  /// Withdraws [prompt] if it is still the open one: its page aborted or went
  /// away. Reads as a decline.
  void cancel(Object prompt) {
    if (identical(_pending.value, prompt)) {
      _closeAssertion()?.complete(null);
    } else if (identical(_pendingCreation.value, prompt)) {
      _closeCreation()?.complete(null);
    }
  }

  /// The deadline passed. Take the prompt off the screen, free the request, and
  /// hold the slot until whatever was showing it answers.
  void _expire() {
    _closeAssertion();
    _staleAssertion = true;
  }

  void _expireCreation() {
    _closeCreation();
    _staleCreation = true;
  }

  /// spec 023 US3 — ask the user where a new passkey should go.
  ///
  /// Same one-at-a-time rule as [request], with the same exception and for the
  /// same reason: two stacked confirmations is how someone approves the wrong
  /// one.
  Future<PasskeyCreationDecision?> requestCreation(
    PasskeyCreationPrompt prompt,
  ) {
    if (_isOvertaken(prompt.source, prompt.sequence)) {
      return Future.error(const PasskeyPromptSuperseded());
    }
    if (!_admit(prompt.source)) return Future.value(null);
    final completer = Completer<PasskeyCreationDecision?>();
    _creationCompleter = completer;
    _pendingCreation.value = prompt;
    return completer.future.timeout(
      promptBudget,
      onTimeout: () {
        if (identical(_creationCompleter, completer)) _expireCreation();
        return null;
      },
    );
  }

  /// Answer the open creation prompt. `null` is a decline.
  ///
  /// An answer that arrives after the prompt expired is discarded, not applied
  /// to whatever is open now: it was given about a site and a record the user
  /// was looking at then, and the request it belonged to has already been told
  /// no. [prompt] is the question the answer is about; the window always says
  /// it, so an answer can never land on the prompt that replaced its own.
  void resolveCreation(
    PasskeyCreationDecision? decision, {
    PasskeyCreationPrompt? prompt,
  }) {
    if (_staleCreation) {
      _staleCreation = false;
      return;
    }
    if (prompt != null && !identical(prompt, _pendingCreation.value)) return;
    final answer = _armed.value && decision != null && !lockedNow
        ? decision
        : null;
    if (answer != null) _forgive(_pendingCreation.value?.source);
    _closeCreation()?.complete(answer);
  }

  /// Answer the open prompt, if there is still one, with the index of the
  /// chosen account; `null` is a decline. Same rule as [resolveCreation] for an
  /// answer that arrives too late or is about another [prompt].
  void resolve(int? account, {PasskeyAssertionPrompt? prompt}) {
    if (_staleAssertion) {
      _staleAssertion = false;
      return;
    }
    if (prompt != null && !identical(prompt, _pending.value)) return;
    final answer = _armed.value && account != null && !lockedNow
        ? account
        : null;
    if (answer != null) _forgive(_pending.value?.source);
    _closeAssertion()?.complete(answer);
  }

  /// Decline whatever is outstanding — a lock, a database switch, a bridge
  /// teardown. Safe to call when nothing is pending.
  void declineAll() {
    // Twice over for the stale case: the first call clears the stale flag, the
    // second declines whatever is genuinely open. A teardown must leave nothing
    // outstanding in either slot.
    resolve(null);
    resolve(null);
    resolveCreation(null);
    resolveCreation(null);
  }

  void dispose() {
    declineAll();
    _armTimer?.cancel();
    _armed.dispose();
    _pending.dispose();
    _pendingCreation.dispose();
    _written.dispose();
    _locked.dispose();
  }
}
