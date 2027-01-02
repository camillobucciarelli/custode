part of '../vault_screen.dart';

/// spec 023 T502 / FR-015 — the in-app confirmation for a passkey sign-in a
/// desktop browser asked for.
///
/// Invisible until the bridge has a question. It mounts inside the vault
/// shell, so it exists exactly while a vault is open and unlocked: the
/// window where a signature is possible at all.
///
/// The prompt names the site the page is on, the record and the account, and
/// nothing else. A signature is not a secret the user reads, so there is
/// nothing here to reveal or copy.
class _PasskeyApprovalListener extends StatefulWidget {
  const _PasskeyApprovalListener();

  @override
  State<_PasskeyApprovalListener> createState() =>
      _PasskeyApprovalListenerState();
}

class _PasskeyApprovalListenerState extends State<_PasskeyApprovalListener> {
  // Captured in initState, never resolved from the locator in dispose: a
  // teardown must not require the registration to still be there (the golden
  // ordering rule in AGENTS.md).
  //
  // Nullable because the service is desktop-only and the shell is not: a
  // host that never registered it — a widget test, a mobile build — mounts
  // this widget and it simply does nothing. Resolving unconditionally would
  // make every vault-shell test depend on a desktop bridge.
  DesktopPasskeyApprovalService? _approvals;
  bool _isAsking = false;

  @override
  void initState() {
    super.initState();
    if (di.sl.isRegistered<DesktopPasskeyApprovalService>()) {
      final approvals = di.sl<DesktopPasskeyApprovalService>();
      _approvals = approvals;
      approvals.pendingListenable.addListener(_onPendingChanged);
      approvals.pendingCreationListenable.addListener(_onPendingCreation);
      approvals.writtenListenable.addListener(_onPasskeyWritten);
    }
  }

  @override
  void dispose() {
    final approvals = _approvals;
    if (approvals != null) {
      approvals.pendingListenable.removeListener(_onPendingChanged);
      approvals.pendingCreationListenable.removeListener(_onPendingCreation);
      approvals.writtenListenable.removeListener(_onPasskeyWritten);
      // The shell is going away — a lock, a database switch, a close.
      // Whatever was waiting on this window gets its no rather than a
      // signature nobody is left to approve.
      approvals.declineAll();
    }
    super.dispose();
  }

  void _onPendingChanged() {
    final prompt = _approvals?.pendingListenable.value;
    if (prompt == null || _isAsking || !mounted) return;
    unawaited(bringAppWindowToFront());
    unawaited(_ask(prompt));
  }

  /// A question that replaced the one just closed arrived while its dialog was
  /// still up, so its own notification was skipped.
  void _askNext() {
    _onPendingChanged();
    _onPendingCreation();
  }

  /// True once [prompt] is no longer the question the service is waiting on —
  /// it expired, the vault locked, or the bridge was torn down.
  ///
  /// Drives the dialog's own dismissal. Without it the user reads a
  /// confirmation whose request has already been answered no, presses the
  /// positive action, and nothing happens. The service refuses to apply a late
  /// answer to anything, so this is about not leaving a dead question on
  /// screen, not about safety.
  ValueNotifier<bool> _staleWhenNotPending<T>(
    ValueListenable<T?> pending,
    T prompt,
  ) {
    final stale = ValueNotifier<bool>(false);
    void check() {
      if (!identical(pending.value, prompt)) stale.value = true;
    }

    pending.addListener(check);
    _detachStale = () => pending.removeListener(check);
    return stale;
  }

  VoidCallback? _detachStale;

  Future<void> _ask(PasskeyAssertionPrompt prompt) async {
    _isAsking = true;
    final stale = _staleWhenNotPending(_approvals!.pendingListenable, prompt);
    try {
      if (prompt.accounts.length > 1) {
        // Choosing a row is the approval: it names the account and it is the
        // only way forward, so a second question would add nothing.
        final chosen = await _showAssertionAccountSheet(
          context,
          prompt,
          stale: stale,
          armed: _approvals!.armedListenable,
        );
        _approvals?.resolve(chosen, prompt: prompt);
        return;
      }
      final only = prompt.accounts.single;
      final account = _passkeyAccountText(only.username);
      final title = displayText(only.entryTitle);
      final record = title.isEmpty ? 'a record in this vault' : '“$title”';
      final approved = await showKvConfirmDialog(
        context,
        title: 'Sign in to ${prompt.relyingPartyId}?',
        body:
            'This site is asking to sign in with the passkey on '
            '$record, for $account.\n\n'
            'Approving signs one challenge from that page. It does not give '
            'the page your passkey, your password or anything else from this '
            'vault.',
        verifiedSite: prompt.requester,
        confirmLabel: 'Sign in',
        closeWhen: stale,
        confirmEnabled: _approvals!.armedListenable,
      );
      _approvals?.resolve(approved == true ? 0 : null, prompt: prompt);
    } finally {
      _detachStale?.call();
      _detachStale = null;
      stale.dispose();
      _isAsking = false;
      _askNext();
    }
  }

  /// A browser just had a passkey written into the open vault.
  ///
  /// The vault on disk is ahead of everything in memory: this record shows no
  /// passkey, and the reveal bridge's own credential map and advertised
  /// capabilities still describe the vault as it was before, so a sign-in
  /// straight after registering would find nothing and fall back to the
  /// browser. Reloading rebuilds the screen and republishes the bridge, which
  /// is where both come from.
  void _onPasskeyWritten() {
    if (!mounted) return;
    context.read<VaultBloc>().add(const RefreshVault());
  }

  void _onPendingCreation() {
    final prompt = _approvals?.pendingCreationListenable.value;
    if (prompt == null || _isAsking || !mounted) return;
    unawaited(bringAppWindowToFront());
    unawaited(_askCreation(prompt));
  }

  /// spec 023 US3 / FR-018–FR-019 — where should the new passkey go, and may
  /// an existing one be replaced?
  ///
  /// Two decisions, so two steps rather than one crowded sheet: first the
  /// record, then — only when it already holds a passkey for this site — the
  /// replacement. A user who declines the second has declined the whole thing;
  /// nothing is written either way until the coordinator runs.
  Future<void> _askCreation(PasskeyCreationPrompt prompt) async {
    _isAsking = true;
    final stale = _staleWhenNotPending(
      _approvals!.pendingCreationListenable,
      prompt,
    );
    try {
      if (prompt.excludedBy case final record?) {
        final tell = await _confirmExcluded(prompt, record, stale: stale);
        _approvals?.resolveCreation(
          tell == true ? const PasskeyCreationDecision(entryId: null) : null,
          prompt: prompt,
        );
        return;
      }

      if (prompt.candidateEntries.isEmpty) {
        final create = await _confirmNewRecord(prompt, stale: stale);
        _approvals?.resolveCreation(
          create == true ? const PasskeyCreationDecision(entryId: null) : null,
          prompt: prompt,
        );
        return;
      }

      final target = await _chooseCreationTarget(prompt, stale: stale);
      if (target == null || !mounted) {
        _approvals?.resolveCreation(null, prompt: prompt);
        return;
      }

      if (target.holdsPasskeyForThisSite) {
        final title = displayText(target.title);
        final replace = await showKvConfirmDialog(
          context,
          title: 'Replace the passkey on “$title”?',
          verifiedSite: prompt.requester,
          body:
              '“$title” already holds a passkey for '
              '${prompt.relyingPartyId}. Creating this one replaces it, and '
              'the old passkey cannot be recovered — you would have to remove '
              'it at ${prompt.relyingPartyId} as well.\n\n'
              'A dated copy of the vault is saved on this device first.',
          confirmLabel: 'Replace passkey',
          closeWhen: stale,
        );
        if (replace != true) {
          _approvals?.resolveCreation(null, prompt: prompt);
          return;
        }
      }

      _approvals?.resolveCreation(
        PasskeyCreationDecision(
          entryId: target.entryId,
          replaceExisting: target.holdsPasskeyForThisSite,
        ),
        prompt: prompt,
      );
    } finally {
      _detachStale?.call();
      _detachStale = null;
      stale.dispose();
      _isAsking = false;
      _askNext();
    }
  }

  /// The site listed a passkey this vault holds: there is nothing to create.
  ///
  /// Saying so to the site confirms that the account is here, so the user
  /// decides. A no sends the site on to the browser.
  Future<bool?> _confirmExcluded(
    PasskeyCreationPrompt prompt,
    String record, {
    required ValueListenable<bool> stale,
  }) => showKvConfirmDialog(
    context,
    title: 'You already have a passkey for ${prompt.relyingPartyId}',
    body:
        'This site asked to create a passkey, but “${displayText(record)}” already '
        'holds one for this account. Nothing will be created.\n\n'
        'Tell the site, so that it can offer you to sign in instead?',
    verifiedSite: prompt.requester,
    confirmLabel: 'Tell the site',
    closeWhen: stale,
    confirmEnabled: _approvals!.armedListenable,
  );

  /// No record for the site yet. The new one takes its values from the request
  /// and the dialog shows them all, so there is nothing to fill in while the
  /// site waits; everything can be edited afterwards.
  Future<bool?> _confirmNewRecord(
    PasskeyCreationPrompt prompt, {
    required ValueListenable<bool> stale,
  }) {
    // What will be stored, not what the site sent.
    final stored = siteFieldText(prompt.username).trim();
    final username = displayText(stored);
    final note = username == stored
        ? ''
        : 'The site’s name is too long to show or has hidden characters. All '
              '${stored.runes.length} characters are saved.\n';
    return showKvConfirmDialog(
      context,
      title: 'No record for ${prompt.relyingPartyId}',
      body:
          'This site asked to create a passkey, but this vault has '
          'no record for it yet. Custode can create one and save the '
          'passkey in it:\n\n'
          'Title: ${prompt.relyingPartyId}\n'
          'Username: ${username.isEmpty ? 'none' : username}\n$note'
          'Website: https://${prompt.relyingPartyId}\n\n'
          'The passkey is protected by your master password — not by hardware '
          'key isolation.',
      verifiedSite: prompt.requester,
      confirmLabel: 'Create new record',
      closeWhen: stale,
      confirmEnabled: _approvals!.armedListenable,
    );
  }

  /// Which of the matching records the passkey lands on.
  Future<PasskeyCreationCandidate?> _chooseCreationTarget(
    PasskeyCreationPrompt prompt, {
    required ValueListenable<bool> stale,
  }) async {
    final candidates = prompt.candidateEntries;
    if (candidates.length == 1) {
      final only = candidates.single;
      final username = displayText(only.username);
      final confirmed = await showKvConfirmDialog(
        context,
        title: 'Create a passkey for ${prompt.relyingPartyId}?',
        body:
            'This site is asking to create a passkey. It will be saved '
            'on “${displayText(only.title)}”'
            '${username.isEmpty ? '' : ' ($username)'}, in this '
            'vault, protected by your master password — not by hardware key '
            'isolation.',
        verifiedSite: prompt.requester,
        confirmLabel: 'Create passkey',
        closeWhen: stale,
        confirmEnabled: _approvals!.armedListenable,
      );
      return confirmed == true ? only : null;
    }
    return _showCreationTargetSheet(
      context,
      prompt,
      stale: stale,
      armed: _approvals!.armedListenable,
    );
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

/// A passkey's user name inside a sentence. The site chose it.
String _passkeyAccountText(String username) => switch (displayText(username)) {
  '' => 'the account with no username',
  final name => '“$name”',
};

/// spec 023 US3 — which of several matching records the new passkey goes on.
///
/// A chooser with a list, so a bottom sheet on a phone and a dialog elsewhere,
/// which is this app's rule for exactly this shape (`KvBottomSheet`). Each row
/// says whether it already holds a passkey for the site, because that is the
/// choice that leads to a replacement.
Future<PasskeyCreationCandidate?> _showCreationTargetSheet(
  BuildContext context,
  PasskeyCreationPrompt prompt, {
  required ValueListenable<bool> stale,
  required ValueListenable<bool> armed,
}) {
  return KvBottomSheet.show<PasskeyCreationCandidate>(
    context: context,
    builder: (sheetContext) {
      final colors = Theme.of(sheetContext).extension<CustodeColors>()!;
      return KvClosableDialog(
        closeWhen: stale,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 26),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Create a passkey for ${prompt.relyingPartyId}?',
                style: AppTextStyles.screenTitle.copyWith(
                  color: colors.textPrimary,
                ),
              ),
              const SizedBox(height: AppSpacing.s1),
              KvVerifiedSite(prompt.requester),
              const SizedBox(height: AppSpacing.s1),
              Text(
                'This site is asking to create a passkey. Choose the record '
                'it should be saved on.',
                style: AppTextStyles.secondary.copyWith(
                  color: colors.textSecondary,
                ),
              ),
              const SizedBox(height: AppSpacing.s2),
              for (final candidate in prompt.candidateEntries) ...[
                ValueListenableBuilder<bool>(
                  valueListenable: armed,
                  builder: (_, armed, _) => KvListRow(
                    title: switch (displayText(candidate.title)) {
                      '' => '(Untitled)',
                      final title => title,
                    },
                    subtitle: [
                      if (displayText(candidate.username) case final username
                          when username.isNotEmpty)
                        username,
                      if (candidate.holdsPasskeyForThisSite)
                        'already has a passkey for this site',
                    ].join(' · '),
                    onTap: armed
                        ? () => Navigator.of(sheetContext).pop(candidate)
                        : null,
                  ),
                ),
                const SizedBox(height: AppSpacing.s1),
              ],
              const SizedBox(height: AppSpacing.s1),
              Text(
                _kPasskeySecurityNote,
                style: AppTextStyles.meta.copyWith(color: colors.textSecondary),
              ),
            ],
          ),
        ),
      );
    },
  );
}

/// spec 023 FR-015 — which of several passkeys for the site signs in.
///
/// Resolves the index of the chosen account, or null when the user cancels or
/// the request behind the question ends.
Future<int?> _showAssertionAccountSheet(
  BuildContext context,
  PasskeyAssertionPrompt prompt, {
  required ValueListenable<bool> stale,
  required ValueListenable<bool> armed,
}) {
  return KvBottomSheet.show<int>(
    context: context,
    builder: (sheetContext) {
      final colors = Theme.of(sheetContext).extension<CustodeColors>()!;
      return KvClosableDialog(
        closeWhen: stale,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 26),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Sign in to ${prompt.relyingPartyId}?',
                style: AppTextStyles.screenTitle.copyWith(
                  color: colors.textPrimary,
                ),
              ),
              const SizedBox(height: AppSpacing.s1),
              KvVerifiedSite(prompt.requester),
              const SizedBox(height: AppSpacing.s1),
              Text(
                'This site is asking to sign in with a passkey. Choose '
                'the account: Custode signs in with it straight away.',
                style: AppTextStyles.secondary.copyWith(
                  color: colors.textSecondary,
                ),
              ),
              const SizedBox(height: AppSpacing.s2),
              for (final (index, account) in prompt.accounts.indexed) ...[
                ValueListenableBuilder<bool>(
                  valueListenable: armed,
                  builder: (_, armed, _) => KvListRow(
                    title: switch (displayText(account.username)) {
                      '' => 'No username',
                      final username => username,
                    },
                    subtitle: switch (displayText(account.entryTitle)) {
                      '' => '(Untitled)',
                      final title => title,
                    },
                    onTap: armed
                        ? () => Navigator.of(sheetContext).pop(index)
                        : null,
                  ),
                ),
                const SizedBox(height: AppSpacing.s1),
              ],
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: () => Navigator.of(sheetContext).pop(),
                  child: const Text('Cancel'),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}
