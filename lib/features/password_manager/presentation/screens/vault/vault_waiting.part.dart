part of '../vault_screen.dart';

// The "Waiting" screen: every queued operation that needs the user's answer.
//
// It owns nothing. Items are read from `VaultState` and the two in-memory
// sources (browser-generated passwords, one-time code links), and answers go
// back to whoever holds the item.

/// Test-only clock seam for the expiry countdowns.
@visibleForTesting
DateTime Function() debugWaitingNowOverride = DateTime.now;

String _countdown(int expiresAtEpochMs) {
  final ms =
      expiresAtEpochMs - debugWaitingNowOverride().millisecondsSinceEpoch;
  final left = Duration(milliseconds: ms > 0 ? ms : 0);
  return '${left.inMinutes}:${(left.inSeconds % 60).toString().padLeft(2, '0')}';
}

int _captureExpiresAt(AndroidAutofillPendingSave pending) =>
    pending.capture.capturedAtEpochMs +
    AndroidAutofillSaveCoordinator.captureLifetime.inMilliseconds;

/// The site as the other cards name one: the host, with a port that is not the
/// default. Plain http stays visible.
String _originLabel(String origin) {
  final uri = Uri.tryParse(origin);
  if (uri == null || uri.host.isEmpty) return origin;
  return uri.scheme == 'https' ? uri.authority : origin;
}

/// What is waiting right now.
class _WaitingSources {
  const _WaitingSources(this.state, this.generated, this.codes);

  final VaultState state;
  final List<PendingGeneratedEntrySnapshot> generated;
  final List<OtpAuthPayload> codes;

  int get count => waitingItemCount(
    state,
    generatedPasswords: generated.length,
    oneTimeCodes: codes.length,
  );

  int? get nextExpiryEpochMs {
    final times = [
      for (final save in state.pendingAndroidAutofillSaves)
        _captureExpiresAt(save),
      for (final g in generated) g.expiresAtEpochMs,
    ]..sort();
    return times.firstOrNull;
  }
}

/// Rebuilds [builder] whenever any source of waiting items changes.
class _WaitingBuilder extends StatefulWidget {
  const _WaitingBuilder({required this.builder});

  final Widget Function(BuildContext context, _WaitingSources sources) builder;

  @override
  State<_WaitingBuilder> createState() => _WaitingBuilderState();
}

class _WaitingBuilderState extends State<_WaitingBuilder> {
  late final DesktopBrowserPendingGenerationService _generation;
  late final OtpAuthDeepLinkCoordinator _otp;

  @override
  void initState() {
    super.initState();
    _generation = di.sl<DesktopBrowserPendingGenerationService>();
    _otp = di.sl<OtpAuthDeepLinkCoordinator>();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        _generation.pendingListenable,
        _otp.waiting,
      ]),
      builder: (context, _) => BlocBuilder<VaultBloc, VaultState>(
        builder: (context, state) => widget.builder(
          context,
          _WaitingSources(
            state,
            _generation.pendingListenable.value,
            _otp.waiting.value,
          ),
        ),
      ),
    );
  }
}

/// Rebuilds once a second while [active], for a countdown.
class _EverySecond extends StatefulWidget {
  const _EverySecond({required this.active, required this.builder});

  final bool active;
  final WidgetBuilder builder;

  @override
  State<_EverySecond> createState() => _EverySecondState();
}

class _EverySecondState extends State<_EverySecond> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(_EverySecond oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  void _sync() {
    if (widget.active) {
      _timer ??= Timer.periodic(
        const Duration(seconds: 1),
        (_) => setState(() {}),
      );
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context);
}

/// The one row above the records list. Hidden at zero.
class _WaitingRow extends StatelessWidget {
  const _WaitingRow();

  @override
  Widget build(BuildContext context) {
    return _WaitingBuilder(
      builder: (context, sources) {
        final count = sources.count;
        if (count == 0) return const SizedBox.shrink();
        final colors = Theme.of(context).extension<CustodeColors>()!;
        final expiry = sources.nextExpiryEpochMs;
        return Padding(
          padding: const EdgeInsets.only(bottom: _VaultUiTokens.panelGap),
          child: Material(
            key: const ValueKey('waiting-row'),
            color: colors.surface,
            borderRadius: BorderRadius.circular(_VaultUiTokens.cardRadius),
            child: InkWell(
              borderRadius: BorderRadius.circular(_VaultUiTokens.cardRadius),
              onTap: () => unawaited(_openWaiting(context)),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 44),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: _VaultUiTokens.cardPadding,
                    vertical: 10,
                  ),
                  child: Row(
                    children: [
                      KvIcon(
                        glyph: AppGlyph.key,
                        size: 18,
                        color: colors.linkText,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                count == 1
                                    ? '1 item waiting'
                                    : '$count items waiting',
                                style: AppTextStyles.secondary.copyWith(
                                  color: colors.textPrimary,
                                ),
                              ),
                            ),
                            if (expiry != null)
                              // Its own node: a countdown inside the live
                              // region would be read out every second.
                              Semantics(
                                container: true,
                                child: _EverySecond(
                                  active: true,
                                  builder: (context) => Text(
                                    'Next expires in ${_countdown(expiry)}',
                                    style: AppTextStyles.secondary.copyWith(
                                      color: colors.textSecondary,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                      KvIcon(
                        glyph: AppGlyph.chevronRight,
                        size: 18,
                        color: colors.textSecondary,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

final _waitingOpenIn = Expando<bool>();

/// Opens the Waiting screen. Whatever it stacked closes when the vault locks.
Future<void> _openWaiting(BuildContext context) async {
  final router = VaultShellRouterScope.of(context);
  final session = VaultShellSessionScope.of(context);
  final bloc = context.read<VaultBloc>();
  if (_waitingOpenIn[session] == true) return;
  _waitingOpenIn[session] = true;
  VaultOperationId? id;
  void closeOnLock() {
    if (session.isLocked && id != null) router.cancel(id!);
  }

  try {
    // One detail at a time, and an open editor asks before it is dropped.
    if (!await router.cancelForDestinationChange() || !context.mounted) return;
    session.locked.addListener(closeOnLock);
    final focus = _WaitingFocus();
    await router.open<VaultDone>(
      context: context,
      surface: WaitingSurface<VaultDone>(
        builder: (surfaceContext) {
          id = VaultOperationScope.of(surfaceContext).operationId;
          return BlocProvider.value(
            value: bloc,
            child: _WaitingPage(focus: focus),
          );
        },
      ),
    );
  } finally {
    session.locked.removeListener(closeOnLock);
    _waitingOpenIn[session] = null;
  }
}

/// Where focus goes once the card at [index] is gone. Held outside the page,
/// which a pane on top of it unmounts.
class _WaitingFocus {
  String? id;
  int index = 0;
}

class _WaitingPage extends StatefulWidget {
  const _WaitingPage({required this.focus});

  final _WaitingFocus focus;

  @override
  State<_WaitingPage> createState() => _WaitingPageState();
}

class _WaitingPageState extends State<_WaitingPage> {
  /// A double tap's second half lands on whatever took the card's place.
  static const _settle = Duration(milliseconds: 500);

  final Map<String, FocusNode> _nodes = {};
  List<String> _order = const [];

  /// Answers are ignored while this runs.
  Timer? _settling;

  void _disarm() {
    _settling?.cancel();
    _settling = Timer(_settle, () => _settling = null);
  }

  @override
  void dispose() {
    _settling?.cancel();
    for (final node in _nodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  // Tab goes from button to button; only an answer puts the focus here.
  FocusNode _node(String id) =>
      _nodes.putIfAbsent(id, () => FocusNode(skipTraversal: true));

  void _acting(String id) {
    widget.focus
      ..id = id
      ..index = math.max(0, _order.indexOf(id));
  }

  void _listChanged(List<String> order) {
    final acted = widget.focus.id;
    if (!listEquals(order, _order) && (_order.isNotEmpty || acted != null)) {
      _disarm();
    }
    _order = order;
    if (acted == null || order.contains(acted)) return;
    widget.focus.id = null;
    if (order.isEmpty) return;
    final next = order[math.min(widget.focus.index, order.length - 1)];
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _node(next).requestFocus();
    });
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<CustodeColors>()!;
    return Scaffold(
      key: const ValueKey('waiting-page'),
      backgroundColor: colors.ground,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 12, 14, 0),
              child: Row(
                children: [
                  KvCircleIconButton(
                    glyph: AppGlyph.back,
                    tooltip: 'Back',
                    size: 44,
                    onPressed: () =>
                        VaultOperationScope.of(context)
                            .complete(const VaultDone()),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'Waiting',
                      style: AppTextStyles.panelTitleLarge.copyWith(
                        fontSize: 19,
                        color: colors.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              // A held Enter or Space answers one card, not every card.
              child: Focus(
                canRequestFocus: false,
                skipTraversal: true,
                onKeyEvent: (_, event) =>
                    event is KeyRepeatEvent &&
                        {
                          LogicalKeyboardKey.enter,
                          LogicalKeyboardKey.numpadEnter,
                          LogicalKeyboardKey.space,
                          LogicalKeyboardKey.select,
                          LogicalKeyboardKey.gameButtonA,
                        }.contains(event.logicalKey)
                    ? KeyEventResult.handled
                    : KeyEventResult.ignored,
                child: _WaitingBuilder(
                  builder: (context, sources) => _EverySecond(
                    active: sources.nextExpiryEpochMs != null,
                    builder: (context) => _body(context, sources),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _body(BuildContext context, _WaitingSources sources) {
    final colors = Theme.of(context).extension<CustodeColors>()!;
    final state = sources.state;
    final count = sources.count;
    // Read out when it changes; the cards say what each one is.
    final announcement = Semantics(
      liveRegion: true,
      label: count == 1 ? '1 item waiting' : '$count items waiting',
      child: const SizedBox(height: 1),
    );
    if (count == 0) {
      _listChanged(const []);
      return Column(
        children: [
          announcement,
          Expanded(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'Nothing is waiting',
                      textAlign: TextAlign.center,
                      style: AppTextStyles.panelTitle.copyWith(
                        color: colors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'Logins, passkeys and links that need your answer '
                      'appear here.',
                      textAlign: TextAlign.center,
                      style: AppTextStyles.body.copyWith(
                        color: colors.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      );
    }

    final expiring = _expiring(context, sources);
    final passkeys = _passkeys(context, state);
    final links = _siteLinks(context, state);
    final codes = _codes(context, sources);
    _listChanged([
      for (final card in [...expiring, ...passkeys, ...links, ...codes])
        card.id,
    ]);

    List<Widget> section(String title, List<Widget> children) => [
      if (children.isNotEmpty) ...[
        Padding(
          padding: const EdgeInsets.only(top: 12, bottom: 8),
          child: Semantics(
            header: true,
            child: Text(
              title,
              style: AppTextStyles.rowTitle.copyWith(
                color: colors.textSecondary,
              ),
            ),
          ),
        ),
        for (final child in children) ...[child, const SizedBox(height: 8)],
      ],
    ];
    final unreadable = state.passkeyUnreadableCount;

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          announcement,
          ...section('Expires soon', expiring),
          ...section('Passkeys', [
            ...passkeys,
            if (unreadable > 0)
              Text(
                unreadable == 1
                    ? '1 waiting passkey could not be read.'
                    : '$unreadable waiting passkeys could not be read.',
                style: AppTextStyles.secondary.copyWith(
                  color: colors.textSecondary,
                ),
              ),
          ]),
          ...section('Site links', links),
          ...section('One-time codes', codes),
        ],
      ),
    );
  }

  _WaitingCard _card(
    VaultState state, {
    required String id,
    required String title,
    required List<String> lines,
    required String label,
    required String semantics,
    required VoidCallback onPrimary,
    String? secondary,
    String? secondarySemantics,
    VoidCallback? onSecondary,
    String? expires,
    String? status,
  }) {
    // One write at a time: every answer waits for the one being saved.
    VoidCallback? guarded(VoidCallback? action) =>
        action == null || state.isSaving
        ? null
        : () {
            if (_settling != null) return;
            _disarm();
            _acting(id);
            action();
          };
    return _WaitingCard(
      key: ValueKey('waiting-$id'),
      id: id,
      title: title,
      lines: lines,
      expires: expires,
      status:
          status ??
          (state.pendingFailedIds.contains(id) ? kPendingSaveFailed : null),
      focusNode: _node(id),
      label: label,
      semantics: semantics,
      onPrimary: guarded(onPrimary),
      secondary: secondary,
      secondarySemantics: secondarySemantics,
      onSecondary: guarded(onSecondary),
    );
  }

  /// Soonest first.
  List<_WaitingCard> _expiring(BuildContext context, _WaitingSources sources) {
    final state = sources.state;
    final bloc = context.read<VaultBloc>();
    final cards = <(int, _WaitingCard)>[];

    for (final pending in state.pendingAndroidAutofillSaves) {
      final isUpdate = pending.kind == AndroidAutofillSaveKind.update;
      final site =
          pending.capture.webDomain ??
          pending.capture.association ??
          'this app';
      final user = pending.capture.username.trim();
      final name = user.isEmpty ? site : '$user on $site';
      final expiresAt = _captureExpiresAt(pending);
      cards.add((
        expiresAt,
        _card(
          state,
          id: pending.capture.token,
          title: isUpdate ? 'Update password' : 'Save login',
          lines: [site, user.isEmpty ? 'No username' : user],
          expires: 'Expires in ${_countdown(expiresAt)}',
          label: isUpdate ? 'Update' : 'Save',
          semantics: isUpdate
              ? 'Update the password for $name'
              : 'Save the login for $name',
          onPrimary: () =>
              bloc.add(ConfirmAndroidAutofillCapture(pending.capture.token)),
          secondary: 'Discard',
          secondarySemantics: 'Discard the login for $name',
          onSecondary: () =>
              bloc.add(DeclineAndroidAutofillCapture(pending.capture.token)),
        ),
      ));
    }

    for (final generated in sources.generated) {
      cards.add((
        generated.expiresAtEpochMs,
        _card(
          state,
          id: generated.id,
          title: 'New password',
          lines: [_originLabel(generated.origin)],
          expires: 'Expires in ${_countdown(generated.expiresAtEpochMs)}',
          label: 'Review',
          semantics:
              'Review the new password for ${_originLabel(generated.origin)}',
          onPrimary: () =>
              unawaited(_reviewGeneratedPassword(context, generated)),
          secondary: 'Discard',
          secondarySemantics:
              'Discard the new password for ${_originLabel(generated.origin)}',
          onSecondary: () => di
              .sl<DesktopBrowserPendingGenerationService>()
              .reject(generated.id),
        ),
      ));
    }

    cards.sort((a, b) => a.$1.compareTo(b.$1));
    return [for (final (_, card) in cards) card];
  }

  static String _user(PendingPasskeyRef ref) {
    final user = ref.username.trim();
    return user.isEmpty ? 'No username' : user;
  }

  static String _passkeyName(PendingPasskeyRef ref) {
    final user = ref.username.trim();
    return user.isEmpty ? ref.rpId : '$user on ${ref.rpId}';
  }

  /// Oldest first.
  List<_WaitingCard> _passkeys(BuildContext context, VaultState state) {
    final bloc = context.read<VaultBloc>();
    final items =
        <PendingPasskeyRef>[
          ...state.passkeyClashes,
          ...state.passkeyOtherVault,
          ...state.passkeyFailures,
        ]..sort(
          (a, b) => (a.createdAt ?? DateTime(0)).compareTo(
            b.createdAt ?? DateTime(0),
          ),
        );
    return [
      for (final item in items)
        switch (item) {
          PasskeyClashRequest() => _card(
            state,
            id: item.recordId,
            title: 'This account already has a passkey in your vault',
            lines: [item.rpId, _user(item)],
            label: 'Keep both',
            semantics: 'Keep both passkeys for ${_passkeyName(item)}',
            onPrimary: () => bloc.add(
              ResolvePasskeyClash(
                recordId: item.recordId,
                decision: PasskeyClashDecision.keepBoth,
              ),
            ),
            secondary: 'Replace…',
            secondarySemantics: 'Replace the passkey for ${_passkeyName(item)}',
            onSecondary: () => unawaited(_replacePasskey(context, item)),
          ),
          PendingPasskeyOtherVault() => _card(
            state,
            id: item.recordId,
            title: item.vaultName == null
                ? 'Created for another vault'
                : 'Created for the vault “${item.vaultName}”',
            lines: [item.rpId, _user(item)],
            label: 'Move to this vault',
            semantics:
                'Move the passkey for ${_passkeyName(item)} to this vault',
            onPrimary: () =>
                bloc.add(MovePendingPasskeyToThisVault(item.recordId)),
            secondary: 'Discard…',
            secondarySemantics: 'Discard the passkey for ${_passkeyName(item)}',
            onSecondary: () => unawaited(_discardPasskey(context, item)),
          ),
          _ => _card(
            state,
            id: item.recordId,
            title: item.rpId,
            lines: [_user(item)],
            status: "Couldn't be added. It is still waiting.",
            label: 'Try again',
            semantics: 'Try again to add the passkey for ${_passkeyName(item)}',
            onPrimary: () => bloc.add(const AdoptPendingPasskeys()),
          ),
        },
    ];
  }

  /// Oldest first.
  List<_WaitingCard> _siteLinks(BuildContext context, VaultState state) {
    final bloc = context.read<VaultBloc>();
    final pending = [...state.pendingAppleAutofillAssociations]
      ..sort((a, b) => a.createdAtEpochMs.compareTo(b.createdAtEpochMs));
    return [
      for (final link in pending)
        () {
          final entry = state.allEntries
              .where((e) => e.id == link.entryId)
              .firstOrNull;
          final site = [
            link.displayService.trim(),
            link.serviceIdentifierValue.trim(),
          ].firstWhere((v) => v.isNotEmpty, orElse: () => 'Unknown service');
          final title = entry == null
              ? 'Entry unavailable'
              : (entry.title.isEmpty ? '(Untitled)' : entry.title);
          final user = entry == null || entry.username.isEmpty
              ? 'No username'
              : entry.username;
          return _card(
            state,
            id: link.id,
            title: site,
            lines: ['Link to $title · $user'],
            label: 'Link',
            semantics: 'Link $site to $title',
            onPrimary: () =>
                bloc.add(ConfirmAppleAutofillPendingAssociation(link.id)),
            secondary: "Don't link",
            secondarySemantics: "Don't link $site to $title",
            onSecondary: () =>
                bloc.add(RejectAppleAutofillPendingAssociation(link.id)),
          );
        }(),
    ];
  }

  List<_WaitingCard> _codes(BuildContext context, _WaitingSources sources) {
    return [
      for (final code in sources.codes)
        _card(
          sources.state,
          id: _codeId(code),
          title: code.title,
          lines: [code.username.isEmpty ? 'No username' : code.username],
          label: 'Review',
          semantics: 'Review the one-time code for ${code.title}',
          onPrimary: () => unawaited(
            _reviewOneTimeCode(
              context,
              code,
              VaultShellRouterScope.of(context),
            ),
          ),
          secondary: 'Discard',
          secondarySemantics: 'Discard the one-time code for ${code.title}',
          onSecondary: () => di.sl<OtpAuthDeepLinkCoordinator>().remove(code),
        ),
    ];
  }
}

class _WaitingCard extends StatelessWidget {
  const _WaitingCard({
    super.key,
    required this.id,
    required this.title,
    required this.lines,
    required this.expires,
    required this.status,
    required this.focusNode,
    required this.label,
    required this.semantics,
    required this.onPrimary,
    required this.secondary,
    required this.secondarySemantics,
    required this.onSecondary,
  });

  final String id;
  final String title;
  final List<String> lines;
  final String? expires;

  /// Why the item is still here.
  final String? status;
  final FocusNode focusNode;
  final String label;
  final String semantics;
  final VoidCallback? onPrimary;
  final String? secondary;
  final String? secondarySemantics;
  final VoidCallback? onSecondary;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<CustodeColors>()!;
    final secondaryStyle = AppTextStyles.secondary.copyWith(
      color: colors.textSecondary,
    );
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Container(
        padding: const EdgeInsets.all(_VaultUiTokens.cardPadding),
        decoration: BoxDecoration(
          color: colors.surface,
          borderRadius: BorderRadius.circular(_VaultUiTokens.cardRadius),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Takes the focus when the card before it is answered: it says what
            // comes next, and Enter does nothing until the user moves on.
            Focus(
              focusNode: focusNode,
              child: AppFocusRing(
                focusNode: focusNode,
                borderRadius: BorderRadius.circular(4),
                child: Text(
                  title,
                  style: AppTextStyles.rowTitle.copyWith(
                    color: colors.textPrimary,
                  ),
                ),
              ),
            ),
            for (final line in lines) Text(line, style: secondaryStyle),
            if (expires != null) Text(expires!, style: secondaryStyle),
            if (status != null) ...[
              const SizedBox(height: 4),
              Semantics(
                liveRegion: true,
                child: Text(
                  status!,
                  style: AppTextStyles.secondary.copyWith(
                    color: colors.linkText,
                  ),
                ),
              ),
            ],
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                KvPillButton(
                  label: label,
                  semanticsLabel: semantics,
                  onPressed: onPrimary,
                  expand: false,
                  compact: true,
                ),
                if (secondary != null)
                  TextButton(
                    onPressed: onSecondary,
                    style: TextButton.styleFrom(
                      minimumSize: const Size(44, 44),
                    ),
                    child: Text(secondary!, semanticsLabel: secondarySemantics),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// The existing replace warning. Cancelling keeps the item.
Future<void> _replacePasskey(
  BuildContext context,
  PasskeyClashRequest clash,
) async {
  final bloc = context.read<VaultBloc>();
  final session = VaultShellSessionScope.maybeOf(context);
  final candidates = [
    for (final id in clash.candidateEntryIds)
      for (final entry in bloc.state.allEntries)
        if (entry.id == id) entry,
  ];
  final user = clash.username.trim();
  final account = user.isEmpty ? 'the account with no username' : '“$user”';
  final entryId = await showDialog<String>(
    context: context,
    useRootNavigator: true,
    builder: (dialogContext) => KvClosableDialog(
      closeWhen: session?.locked,
      child: AlertDialog(
        scrollable: true,
        title: Text('Replace the passkey for ${clash.rpId}?'),
        content: Text(
          'A new passkey for $account on ${clash.rpId} is waiting, but this '
          'vault already holds a passkey for that account.\n\n'
          'Replace removes the old passkey, and it cannot be recovered: '
          'remove it at ${clash.rpId} as well.\n\n'
          'A dated backup of the vault is saved first.',
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Cancel'),
          ),
          for (final entry in candidates)
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(entry.id),
              child: Text(
                candidates.length == 1
                    ? 'Replace old passkey'
                    : 'Replace the one on “${entry.title}”',
              ),
            ),
        ],
      ),
    ),
  );
  if (entryId == null || (session?.isLocked ?? false) || bloc.isClosed) return;
  bloc.add(
    ResolvePasskeyClash(
      recordId: clash.recordId,
      decision: PasskeyClashDecision.replace,
      replaceEntryId: entryId,
    ),
  );
}

/// Only ever offered for a passkey made for another vault, one at a time.
Future<void> _discardPasskey(
  BuildContext context,
  PendingPasskeyOtherVault passkey,
) async {
  final bloc = context.read<VaultBloc>();
  final session = VaultShellSessionScope.maybeOf(context);
  final discard = await showDialog<bool>(
    context: context,
    useRootNavigator: true,
    builder: (dialogContext) => KvClosableDialog(
      closeWhen: session?.locked,
      child: AlertDialog(
        scrollable: true,
        title: const Text('Discard this passkey?'),
        content: Text(
          '${passkey.rpId} already uses this passkey. If you discard it, you '
          'may be locked out of that account. Make sure you can sign in '
          "another way first. This can't be undone.",
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Discard passkey'),
          ),
        ],
      ),
    ),
  );
  if (discard != true || (session?.isLocked ?? false) || bloc.isClosed) return;
  bloc.add(DiscardPendingPasskey(passkey.recordId));
}

// 009 / B005: a browser-generated password goes through the app's normal
// new-entry editor and `CreateVaultEntry`. The one-shot, origin-bound
// `consume` runs only after the user commits the form, so cancelling the
// editor leaves the record pending, and the secret never sits in widget or
// bloc state before that.
Future<void> _reviewGeneratedPassword(
  BuildContext context,
  PendingGeneratedEntrySnapshot snapshot,
) async {
  // Everything is read before the editor opens: as a pane it unmounts the
  // page that asked.
  final bloc = context.read<VaultBloc>();
  final messenger = ScaffoldMessenger.of(context);
  final pendingGeneration = di.sl<DesktopBrowserPendingGenerationService>();
  final host = Uri.tryParse(snapshot.origin)?.host;
  final payload = await _showEntryDialog(
    context,
    initialTitle: (host == null || host.isEmpty) ? snapshot.origin : host,
    initialUrl: snapshot.origin,
    initialPendingHint: true,
    closeWhen: VaultShellSessionScope.maybeOf(context)?.locked,
  );
  if (payload == null || bloc.isClosed) return;
  // A password the user typed in the editor wins; the record is consumed
  // either way (the browser fill it backs was fulfilled by this save).
  final draft = pendingGeneration.consume(snapshot.id, origin: snapshot.origin);
  final password = payload.password.isNotEmpty
      ? payload.password
      : draft?.password;
  if (password == null) {
    messenger.showSnackBar(
      const SnackBar(
        content: Text(
          'The generated password expired before saving. Generate a new one '
          'from the browser.',
        ),
      ),
    );
    return;
  }
  bloc.add(
    CreateVaultEntry(
      title: payload.title,
      username: payload.username,
      password: password,
      url: payload.url,
      notes: payload.notes,
      customFields: payload.customFields,
      attachmentPaths: payload.attachmentPaths,
      onResult: (saved) {
        if (saved || draft == null || bloc.isClosed) return;
        // The consume was one-shot: hold it again, for the time it had left.
        final restored = pendingGeneration.create(
          databaseId: snapshot.databaseId,
          cacheGeneration: snapshot.cacheGeneration,
          bridgeGeneration: snapshot.bridgeGeneration,
          settingsRevision: snapshot.settingsRevision,
          origin: snapshot.origin,
          password: draft.password,
          ttl: Duration(
            milliseconds:
                snapshot.expiresAtEpochMs -
                DateTime.now().millisecondsSinceEpoch,
          ),
        );
        bloc.add(ReportPendingSaveFailed(restored.id));
      },
    ),
  );
}

/// Never the link itself: it carries the secret.
String _codeId(OtpAuthPayload code) => 'code-${identityHashCode(code)}';

Future<void> _reviewOneTimeCode(
  BuildContext context,
  OtpAuthPayload code,
  VaultShellRouter router, [
  // For a caller above the scope: the shell itself.
  ValueListenable<bool>? locked,
]) async {
  final bloc = context.read<VaultBloc>();
  final coordinator = di.sl<OtpAuthDeepLinkCoordinator>();
  final payload = await _showEntryDialog(
    context,
    initialOtpAuth: code,
    router: router,
    closeWhen: locked ?? VaultShellSessionScope.maybeOf(context)?.locked,
  );
  if (payload == null || bloc.isClosed) return;
  bloc.add(
    CreateVaultEntry(
      title: payload.title,
      username: payload.username,
      password: payload.password,
      url: payload.url,
      notes: payload.notes,
      customFields: payload.customFields,
      attachmentPaths: payload.attachmentPaths,
      onResult: (saved) {
        if (saved) {
          coordinator.remove(code);
        } else if (!bloc.isClosed) {
          bloc.add(ReportPendingSaveFailed(_codeId(code)));
        }
      },
    ),
  );
}
