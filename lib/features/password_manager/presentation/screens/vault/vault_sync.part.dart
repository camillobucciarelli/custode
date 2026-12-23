part of '../vault_screen.dart';

// FR-1..FR-3 / T5-T9: Sync destination — status hero (screen 1,2,4-7),
// remote file picker (screen 3), conflict sheet (screen 8). Replaces the
// dialog-based `_showLinkDatabaseDialog` combined create/pick flow: the
// hero now offers "Create a new file" and "Pick an existing .kdbx" as two
// independent one-tap actions, matching the mock.

class _VaultSyncDestination extends StatefulWidget {
  const _VaultSyncDestination();

  @override
  State<_VaultSyncDestination> createState() => _VaultSyncDestinationState();
}

class _VaultSyncDestinationState extends State<_VaultSyncDestination> {
  final _coordinator = di.sl<CloudReconnectCoordinator>();
  late final List<SyncProviderPresentation> _providers;
  bool _isReconnecting = false;
  Set<String> _connectedIds = const {};
  final Set<String> _disconnectingIds = {};

  /// Whether the vault has no provider of its own yet. Its mapping tells:
  /// `isDriveLinked` is false too for a linked vault that lost its access.
  bool _isUnlinked = false;
  int _accountLoads = 0;

  /// A Dropbox sign-in may end after the session that started it, because of
  /// a lock or a restart, and then no event tells this one.
  @override
  void initState() {
    super.initState();
    final bloc = context.read<VaultBloc>();
    if (bloc.state.activeProviderId != googleDriveProviderId &&
        !bloc.state.isDriveConnected) {
      bloc.add(const BackgroundDriveSync());
    }
    _providers = offeredSyncProviders(
      _coordinator.databaseSyncRepository.availableProviderIds,
    );
    _coordinator.pendingSignIns.addListener(_loadAccounts);
    _loadAccounts();
  }

  @override
  void dispose() {
    _coordinator.pendingSignIns.removeListener(_loadAccounts);
    super.dispose();
  }

  /// The accounts belong to the device and not to this vault's state.
  Future<void> _loadAccounts() async {
    final load = ++_accountLoads;
    final databasePath = context.read<VaultBloc>().state.databasePath;
    final connected = await _coordinator.connectedProviderIds();
    final mapping = await _coordinator.databaseSyncRepository.getMapping(
      databasePath,
    );
    if (!mounted || load != _accountLoads) return;
    setState(() {
      _connectedIds = connected;
      _isUnlinked = mapping == null;
      _disconnectingIds.removeWhere((id) => !connected.contains(id));
    });
  }

  Future<void> _disconnect(SyncProviderPresentation provider) async {
    final bloc = context.read<VaultBloc>();
    final name = provider.name;
    final others = _providers
        .where((it) => it.id != provider.id)
        .map((it) => ' ${it.name} is not affected.')
        .join();
    final confirmed = await showKvConfirmDialog(
      context,
      title: 'Disconnect $name?',
      body:
          'This signs this device out of $name for every vault. Your vault '
          'files stay on this device and in $name.$others',
      confirmLabel: 'Disconnect',
    );
    if (confirmed != true || !mounted || bloc.isClosed) return;
    setState(() => _disconnectingIds.add(provider.id));
    bloc.add(DisconnectCloudAccount(providerId: provider.id));
  }

  Future<void> _reconnectAndResume() async {
    if (_isReconnecting) return;
    setState(() => _isReconnecting = true);
    final bloc = context.read<VaultBloc>();
    await _coordinator.reconnect(
      owner: this,
      bloc: bloc,
      providerId: bloc.state.activeProviderId,
      continuation: CloudReconnectContinuation.resumeSync,
      isOwnerActive: () => mounted,
    );
    if (!mounted) return;
    setState(() => _isReconnecting = false);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<CustodeColors>()!;
    return BlocListener<VaultBloc, VaultState>(
      listenWhen: (previous, current) =>
          previous.syncProviderId != current.syncProviderId ||
          previous.isDriveConnected != current.isDriveConnected ||
          previous.isDriveLinked != current.isDriveLinked ||
          previous.infoMessage != current.infoMessage ||
          previous.errorMessage != current.errorMessage ||
          previous.syncError != current.syncError,
      listener: (context, state) {
        // The end of a disconnect that failed.
        if (state.errorMessage != null || state.syncError != null) {
          _disconnectingIds.clear();
        }
        _loadAccounts();
      },
      child: ValueListenableBuilder(
        valueListenable: _coordinator.pendingSignIns,
        builder: (context, pendingSignIns, _) =>
            _buildHero(context, colors, pendingSignIns),
      ),
    );
  }

  Widget _buildHero(
    BuildContext context,
    CustodeColors colors,
    Set<String> pendingSignIns,
  ) {
    return BlocBuilder<VaultBloc, VaultState>(
      buildWhen: _syncStatusStripBuildWhen,
      builder: (context, state) {
        final providerId = state.activeProviderId;
        final canChoose = _providers.length > 1;
        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Sync',
                style: AppTextStyles.screenTitle.copyWith(
                  color: colors.textPrimary,
                ),
              ),
              Text(
                state.databaseLabel,
                style: AppTextStyles.body.copyWith(color: colors.textSecondary),
              ),
              const SizedBox(height: 18),
              SyncStatusHero(
                status: state.syncStatus,
                providers: _providers,
                providerId: state.syncProviderId,
                connectedProviderIds: _connectedIds,
                isSignInPending:
                    syncProviderById(providerId).canCancelSignIn &&
                    (pendingSignIns.contains(providerId) ||
                        // Until the bloc has the result.
                        state.syncStatus == DatabaseSyncStatus.syncing &&
                            !state.isDriveConnected),
                isDriveConnected: state.isDriveConnected,
                isDriveLinked: state.isDriveLinked,
                linkedRemoteFileName: state.linkedRemoteFileName,
                lastSyncAt: state.lastSyncAt,
                localChecksum: state.lastSyncedLocalChecksum,
                autoSyncEnabled: state.autoSyncEnabled,
                syncError: state.syncError,
                syncFailure: state.syncFailure,
                reconnectRequired: state.driveReconnectRequired,
                isReconnecting: _isReconnecting,
                recentActivity: _recentActivity(state),
                isOffline: state.isOffline,
                onConnect: (id) {
                  final bloc = context.read<VaultBloc>();
                  unawaited(
                    canChoose
                        ? _coordinator.choose(bloc: bloc, providerId: id)
                        : _coordinator.connect(bloc: bloc, providerId: id),
                  );
                },
                onChangeProvider: canChoose && _isUnlinked
                    ? () => context.read<VaultBloc>().add(
                        const CloudProviderSelected(null),
                      )
                    : null,
                onOpenBrowserAgain: () => _coordinator.openAgain(providerId),
                onCancelSignIn: () => _coordinator.cancel(providerId).ignore(),
                onExportBackup: () => _exportDatabaseBackup(
                  context,
                  state.databasePath,
                  databaseLabel: state.databaseLabel,
                ),
                onCreateNewFile: state.syncStatus == DatabaseSyncStatus.syncing
                    ? null
                    : () => _createNewDriveFile(context, state),
                onPickExisting: () => _pickExistingDriveFile(context),
                onToggleAutoSync: (enabled) => context.read<VaultBloc>().add(
                  ToggleCurrentDatabaseAutoSync(enabled),
                ),
                onSyncNow: () => context.read<VaultBloc>().add(
                  const SyncCurrentDatabaseNow(),
                ),
                onUnlink: () => context.read<VaultBloc>().add(
                  const UnlinkCurrentDatabaseFromDrive(),
                ),
                onReconnect: _isReconnecting ? null : _reconnectAndResume,
                onRetryOffline: () => context.read<VaultBloc>().add(
                  const SyncCurrentDatabaseNow(),
                ),
                onOpenConflict: state.pendingSyncConflict == null
                    ? null
                    : () => _showSyncConflictDialog(
                        context,
                        state.pendingSyncConflict!,
                      ),
              ),
              for (final provider in _providers)
                if (_connectedIds.contains(provider.id)) ...[
                  const SizedBox(height: 12),
                  KvSecondaryPillButton(
                    label: _disconnectingIds.contains(provider.id)
                        ? 'Disconnecting ${provider.name}…'
                        : 'Disconnect ${provider.name}',
                    onPressed:
                        _disconnectingIds.contains(provider.id) ||
                            provider.id == providerId &&
                                state.syncStatus == DatabaseSyncStatus.syncing
                        ? null
                        : () => _disconnect(provider),
                  ),
                ],
            ],
          ),
        );
      },
    );
  }

  /// spec-005 FR-1 adopted proposal: the app does not persist a real sync
  /// history (only `lastSyncAt`), so this derives at most one row instead
  /// of fabricating one — see `SyncActivityItem` doc.
  List<SyncActivityItem> _recentActivity(VaultState state) {
    if (state.lastSyncAt == null || !state.isDriveLinked) {
      return const [];
    }
    return [
      SyncActivityItem(
        icon: AppGlyph.import,
        title:
            'Synced with '
            '${syncProviderById(state.activeProviderId).shortName}',
        meta: _formatSyncDateTime(state.lastSyncAt!),
      ),
    ];
  }
}

String _suggestedRemoteFileName(String databaseLabel) {
  final localName = databaseLabel;
  return localName.toLowerCase().endsWith('.kdbx')
      ? localName
      : '$localName.kdbx';
}

void _createNewDriveFile(BuildContext context, VaultState state) {
  context.read<VaultBloc>().add(
    LinkCurrentDatabaseToDrive(
      providerId: state.activeProviderId,
      remoteFileName: _suggestedRemoteFileName(state.databaseLabel),
    ),
  );
}

Future<void> _pickExistingDriveFile(BuildContext context) async {
  final bloc = context.read<VaultBloc>();
  final providerId = bloc.state.activeProviderId;
  bloc.add(LoadRemoteFiles(providerId: providerId));

  final result = await VaultShellRouterScope.of(context).open<DriveLinkResult>(
    context: context,
    surface: SyncLinkSurface<DriveLinkResult>(
      builder: (dialogContext) => BlocProvider.value(
        value: bloc,
        child: _RemoteFilePickerScreen(providerId: providerId),
      ),
    ),
  );

  // On desktop the picker is a pane that REPLACES this destination's body,
  // so `context` is unmounted by the time the await resolves — dispatch on
  // the captured bloc, never through the dead context (the "Link does
  // nothing" defect, 2026-08-31).
  if (result is ExistingDriveLinkResult && !bloc.isClosed) {
    bloc.add(
      LinkCurrentDatabaseToDrive(
        providerId: result.providerId,
        remoteFileId: result.remoteFileId,
      ),
    );
  }
}

class _RemoteFilePickerScreen extends StatefulWidget {
  const _RemoteFilePickerScreen({required this.providerId});

  final String providerId;

  @override
  State<_RemoteFilePickerScreen> createState() =>
      _RemoteFilePickerScreenState();
}

class _RemoteFilePickerScreenState extends State<_RemoteFilePickerScreen> {
  String? _selectedId;
  String _query = '';
  List<DatabaseSyncMapping> _otherMappings = const [];
  bool _isReconnecting = false;

  @override
  void initState() {
    super.initState();
    _loadOtherMappings();
  }

  Future<void> _loadOtherMappings() async {
    final databasePath = context.read<VaultBloc>().state.databasePath;
    final mappings = await di.sl<DatabaseSyncRepository>().getAllMappings();
    if (!mounted) return;
    setState(() {
      _otherMappings = mappings
          .where((mapping) => mapping.databasePath != databasePath)
          .toList(growable: false);
    });
  }

  /// spec 010 T105: remote identity is the `(providerId, id)` tuple — the
  /// same opaque id under another provider is not "already linked".
  bool _isLinkedElsewhere(RemoteFile file) {
    return _otherMappings.any(
      (mapping) =>
          mapping.providerId == file.providerId &&
          mapping.remoteFileId == file.id,
    );
  }

  void _completeSelectedLink() {
    final selectedId = _selectedId;
    final state = context.read<VaultBloc>().state;
    final selected = state.remoteFiles
        .where((file) => file.id == selectedId)
        .firstOrNull;
    if (selected == null ||
        !state.isDriveConnected ||
        state.isLoadingRemoteFiles ||
        state.remoteFilesError != null) {
      if (_selectedId != null) {
        setState(() => _selectedId = null);
      }
      return;
    }
    VaultOperationScope.of(context).complete(
      DriveLinkResult.existing(
        providerId: selected.providerId,
        remoteFileId: selected.id,
      ),
    );
  }

  Future<void> _reconnectAndReload() async {
    if (_isReconnecting) return;
    setState(() => _isReconnecting = true);
    final bloc = context.read<VaultBloc>();
    await di.sl<CloudReconnectCoordinator>().reconnect(
      owner: this,
      bloc: bloc,
      providerId: widget.providerId,
      continuation: CloudReconnectContinuation.reloadRemoteFiles,
      remoteFilesQuery: _query,
      isOwnerActive: () => mounted,
    );
    if (!mounted) return;
    setState(() => _isReconnecting = false);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<CustodeColors>()!;
    return Scaffold(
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
                    onPressed: () => VaultOperationScope.of(context).cancel(),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'Link to a '
                      '${syncProviderById(widget.providerId).shortName} file',
                      style: AppTextStyles.panelTitleLarge.copyWith(
                        fontSize: 17,
                        color: colors.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: BlocBuilder<VaultBloc, VaultState>(
                buildWhen: (p, n) =>
                    p.remoteFiles != n.remoteFiles ||
                    p.isLoadingRemoteFiles != n.isLoadingRemoteFiles ||
                    p.remoteFilesError != n.remoteFilesError ||
                    p.remoteFilesReconnectRequired !=
                        n.remoteFilesReconnectRequired,
                builder: (context, state) {
                  // If the list changed (e.g. the user filtered by typing) and
                  // the previously selected file is no longer in it, drop the
                  // stale selection instead of leaving "Link" enabled against
                  // an id no longer visible/valid, see spec-005 Copilot fix.
                  // MUST run for an empty list too: a filter that narrows the
                  // list to zero results is exactly the case where the
                  // selection needs clearing.
                  if (_selectedId != null &&
                      !state.remoteFiles.any(
                        (file) => file.id == _selectedId,
                      )) {
                    _selectedId = null;
                  }
                  final provider = syncProviderById(widget.providerId);
                  final coordinator = di.sl<CloudReconnectCoordinator>();
                  return ValueListenableBuilder(
                    valueListenable: coordinator.pendingSignIns,
                    builder: (context, pendingSignIns, _) {
                      final waiting =
                          provider.canCancelSignIn &&
                          pendingSignIns.contains(provider.id);
                      return KeepFocus(
                        view: waiting,
                        child: waiting
                            ? Center(
                                child: SingleChildScrollView(
                                  padding: const EdgeInsets.all(24),
                                  child: PendingSignIn(
                                    provider: provider,
                                    onOpenAgain: () =>
                                        coordinator.openAgain(provider.id),
                                    onCancel: () => coordinator
                                        .cancel(provider.id)
                                        .ignore(),
                                  ),
                                ),
                              )
                            : RemoteFileList(
                                provider: provider,
                                emptyMessage: _query.trim().isEmpty
                                    ? provider.emptyFolderHint
                                    : null,
                                files: state.remoteFiles,
                                isLoading: state.isLoadingRemoteFiles,
                                errorMessage: state.remoteFilesError,
                                reconnectRequired:
                                    state.remoteFilesReconnectRequired,
                                isReconnecting: _isReconnecting,
                                onReconnect: _reconnectAndReload,
                                onQueryChanged: (value) {
                                  _query = value;
                                  final bloc = context.read<VaultBloc>();
                                  final state = bloc.state;
                                  if (_isReconnecting ||
                                      state.remoteFilesError != null ||
                                      !state.isDriveConnected) {
                                    return;
                                  }
                                  bloc.add(
                                    LoadRemoteFiles(
                                      providerId: widget.providerId,
                                      query: value,
                                    ),
                                  );
                                },
                                rowBuilder: (context, file) => RemoteFileRow(
                                  file: file,
                                  selected: _selectedId == file.id,
                                  isLinkedElsewhere: _isLinkedElsewhere(file),
                                  onTap: () => setState(
                                    () => _selectedId = _selectedId == file.id
                                        ? null
                                        : file.id,
                                  ),
                                  onLink: _completeSelectedLink,
                                ),
                              ),
                      );
                    },
                  );
                },
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 14,
                ),
                decoration: BoxDecoration(
                  color: colors.surface,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Text(
                  'Linking replaces nothing right away: the next sync '
                  'compares checksums and asks you if they differ.',
                  style: AppTextStyles.secondary.copyWith(
                    color: colors.textSecondary,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

Future<void> _showSyncConflictDialog(
  BuildContext context,
  SyncConflict conflict,
) async {
  // Captured before the await: on desktop the conflict surface is a pane
  // that replaces this destination's body, unmounting `context` (same
  // defect as _pickExistingDriveFile).
  final bloc = context.read<VaultBloc>();
  // spec-008 T601: the merge review must open from a context that survives
  // the conflict pane — the shell's navigator, not this destination's body.
  final router = VaultShellRouterScope.of(context);
  final hostContext = Navigator.of(context).context;
  final width = MediaQuery.sizeOf(context).width;
  final resolution = await router.open<SyncConflictRouteResult>(
    context: context,
    surface: SyncConflictSurface<SyncConflictRouteResult>(
      builder: (dialogContext) => _SyncConflictSheet(
        conflict: conflict,
        provider: syncProviderById(bloc.state.activeProviderId),
      ),
    ),
  );

  if (bloc.isClosed) {
    return;
  }

  bloc.add(const ClearVaultSyncFeedback());

  if (resolution != null && resolution.openMerge && hostContext.mounted) {
    await _openSyncMergeReview(
      router: router,
      hostContext: hostContext,
      width: width,
      bloc: bloc,
    );
    return;
  }

  if (resolution == null ||
      resolution.resolution == SyncConflictResolution.cancel) {
    return;
  }

  bloc.add(
    SyncCurrentDatabaseNow(
      resolution: resolution.resolution,
      shownConflict: conflict,
    ),
  );
}

/// spec-008 T601: opens the per-field review as a full-screen route. The
/// review starts when the route opens and any session still open when the
/// route closes is cancelled, so no review outlives its screen.
Future<void> _openSyncMergeReview({
  required VaultShellRouter router,
  required BuildContext hostContext,
  required double width,
  required VaultBloc bloc,
}) async {
  if (!hostContext.mounted) return;
  bloc.add(const StartSyncMergeReview());
  final loadFieldDisplay = di.sl<LoadSyncMergeFieldDisplayUseCase>();
  await router.open<VaultDone>(
    context: hostContext,
    width: width,
    surface: SyncMergeSurface<VaultDone>(
      builder: (dialogContext) => BlocProvider.value(
        value: bloc,
        child: Builder(
          builder: (screenContext) => SyncMergeScreen(
            loadFieldDisplay: loadFieldDisplay,
            onClose: () =>
                VaultOperationScope.of(screenContext)
                    .complete(const VaultDone()),
          ),
        ),
      ),
    ),
  );
  if (bloc.isClosed) return;
  if (bloc.state.mergeReview != null) bloc.add(const CancelSyncMerge());
  bloc.add(const ClearSyncMergeOutcome());
}

/// T9: two version cards radius 20 padding 14/16 with a 40 square, checksum
/// mono 11, `remoteModifiedTime`; Keep local / Use remote / Cancel with
/// which-side labels. `SyncConflictResolution` semantics unchanged.
class _SyncConflictSheet extends StatelessWidget {
  const _SyncConflictSheet({required this.conflict, required this.provider});

  final SyncConflict conflict;
  final SyncProviderPresentation provider;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<CustodeColors>()!;
    // On wide layouts this surface is a pane, not a sheet — no drag handle,
    // and it needs its own back affordance (same fix as the generator).
    final isPane = _VaultPaneScope.of(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(18, 20, 18, 26),
      decoration: BoxDecoration(
        color: colors.ground,
        borderRadius: isPane
            ? null
            : const BorderRadius.vertical(top: Radius.circular(AppRadii.sheet)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (isPane)
            Row(
              children: [
                KvCircleIconButton(
                  glyph: AppGlyph.back,
                  tooltip: 'Back',
                  onPressed: () => VaultOperationScope.of(context).cancel(),
                ),
              ],
            ),
          const SizedBox(height: 14),
          Text(
            'Both versions changed',
            style: AppTextStyles.sheetTitleLarge.copyWith(
              color: colors.textPrimary,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            // Only Google Drive is known to keep the version not picked.
            provider.id == googleDriveProviderId
                ? 'This device and "${conflict.remoteFileName}" on Drive were '
                      'both edited since the last sync. Pick which one to keep '
                      '— the other is not deleted, it stays as a Drive '
                      'revision.'
                : 'This device and "${conflict.remoteFileName}" on '
                      '${provider.shortName} were both edited since the last '
                      'sync. Pick which one to keep, or review them field by '
                      'field.',
            style: AppTextStyles.body.copyWith(color: colors.textSecondary),
          ),
          const SizedBox(height: 14),
          _VersionCard(
            label: 'This device',
            meta: _shortChecksum(conflict.localChecksum),
            background: colors.attentionTint,
            foreground: colors.attentionText,
          ),
          const SizedBox(height: 9),
          _VersionCard(
            label: provider.shortName,
            meta: _shortChecksum(conflict.remoteChecksum),
            secondaryMeta: conflict.remoteModifiedTime == null
                ? null
                : 'Modified ${_formatSyncDateTime(conflict.remoteModifiedTime!)}',
            background: colors.surface,
            foreground: colors.textSecondary,
          ),
          const SizedBox(height: 10),
          // Material ancestor of its own: `ListTile` (inside
          // `ExpansionTile`) paints ink/background on the nearest
          // Material, and the sheet's own rounded-top DecoratedBox would
          // otherwise hide it (Flutter's own debug assertion catches this).
          Material(
            type: MaterialType.transparency,
            child: ExpansionTile(
              tilePadding: EdgeInsets.zero,
              childrenPadding: EdgeInsets.zero,
              title: Text(
                'Technical details',
                style: AppTextStyles.secondary.copyWith(
                  color: colors.textSecondary,
                ),
              ),
              children: [
                _syncConflictDetailRow(
                  'Local checksum',
                  _shortChecksum(conflict.localChecksum),
                ),
                _syncConflictDetailRow(
                  'Remote checksum',
                  _shortChecksum(conflict.remoteChecksum),
                ),
                _syncConflictDetailRow(
                  'Previous local checksum',
                  _shortChecksumOrDash(conflict.previousLocalChecksum),
                ),
                _syncConflictDetailRow(
                  'Previous remote checksum',
                  _shortChecksumOrDash(conflict.previousRemoteChecksum),
                ),
                _syncConflictDetailRow(
                  'Remote modified',
                  conflict.remoteModifiedTime == null
                      ? '-'
                      : _formatSyncDateTime(conflict.remoteModifiedTime!),
                ),
                _syncConflictDetailRow(
                  'Local changed',
                  _boolLabel(conflict.localChanged),
                ),
                _syncConflictDetailRow(
                  'Remote changed',
                  _boolLabel(conflict.remoteChanged),
                ),
                _syncConflictDetailRow(
                  'First sync no baseline',
                  _boolLabel(conflict.firstSyncWithoutBaseline),
                ),
                _syncConflictDetailRow(
                  'Remote checksum source',
                  conflict.remoteChecksumComputedFromDownload == true
                      ? 'download-fallback'
                      : provider.checksumSource,
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          KvPillButton(
            label: 'Keep local',
            onPressed: () => VaultOperationScope.of(context).complete(
              const SyncConflictRouteResult(SyncConflictResolution.keepLocal),
            ),
          ),
          const SizedBox(height: 9),
          KvSecondaryPillButton(
            label: 'Use remote',
            onPressed: () => VaultOperationScope.of(context).complete(
              const SyncConflictRouteResult(SyncConflictResolution.useRemote),
            ),
          ),
          const SizedBox(height: 9),
          KvSecondaryPillButton(
            label: 'Review field by field',
            onPressed: () => VaultOperationScope.of(context).complete(
              const SyncConflictRouteResult(
                SyncConflictResolution.cancel,
                openMerge: true,
              ),
            ),
          ),
          const SizedBox(height: 9),
          Center(
            child: TextButton(
              onPressed: () => VaultOperationScope.of(context).complete(
                const SyncConflictRouteResult(SyncConflictResolution.cancel),
              ),
              child: Text(
                'Cancel',
                style: AppTextStyles.body.copyWith(color: colors.textSecondary),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _VersionCard extends StatelessWidget {
  const _VersionCard({
    required this.label,
    required this.meta,
    required this.background,
    required this.foreground,
    this.secondaryMeta,
  });

  final String label;
  final String meta;
  final String? secondaryMeta;
  final Color background;
  final Color foreground;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<CustodeColors>()!;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: colors.ground,
              borderRadius: BorderRadius.circular(AppRadii.iconSquare),
            ),
            alignment: Alignment.center,
            child: KvIcon(
              glyph: label == 'This device' ? AppGlyph.desktop : AppGlyph.cloud,
              size: 18,
              color: foreground,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  label,
                  style: AppTextStyles.rowTitle.copyWith(
                    color: colors.textPrimary,
                  ),
                ),
                if (secondaryMeta != null)
                  Text(
                    secondaryMeta!,
                    style: AppTextStyles.meta.copyWith(color: foreground),
                  ),
                Text(
                  meta,
                  style: AppTextStyles.secret.copyWith(
                    fontSize: 11,
                    color: foreground,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

Widget _syncConflictDetailRow(String label, String value) {
  return Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(width: 168, child: Text('$label:')),
        Expanded(child: SelectableText(value)),
      ],
    ),
  );
}

String _shortChecksum(String checksum) {
  if (checksum.length <= 12) {
    return checksum;
  }
  return '${checksum.substring(0, 12)}...';
}

String _shortChecksumOrDash(String? checksum) {
  if (checksum == null || checksum.isEmpty) {
    return '-';
  }
  return _shortChecksum(checksum);
}

String _boolLabel(bool? value) {
  if (value == null) {
    return '-';
  }
  return value ? 'true' : 'false';
}
