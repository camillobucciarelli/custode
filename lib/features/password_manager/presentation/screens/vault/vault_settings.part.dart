part of '../vault_screen.dart';

// Settings-owned surfaces move here as they are migrated from legacy dialogs.
//
// spec-006 T1/T2 (FR-1): `VaultDestination.settings` used to alias to the
// Backups destination (a spec-005 stopgap — see the comment that used to
// live on that switch arm). This file gives it its own screen: two
// `labelUpper` groups (Database / App) of `KvListRow`-style rows, matching
// mock screen 1 ("Impostazioni database") in
// `10-12 Sicurezza, autofill, estensione.dc.html`. Biometric / inactivity /
// key-file changes reuse `VaultSessionCoordinator.updateDatabaseSettings`
// (the same method the legacy dialog called) with `changePassword: false`,
// so no new re-key path is introduced here — only `ChangeMasterPasswordScreen`
// (T3) sets `changePassword: true`.

class _VaultSettingsDestination extends StatefulWidget {
  const _VaultSettingsDestination({
    required this.onCloseDatabase,
    this.onSecurityChanged,
  });

  /// Notifies the shell that the security profile changed, so it reloads the
  /// auto-lock timeout and the Settings attention badge.
  final VoidCallback? onSecurityChanged;

  /// Reuses `_VaultViewState._closeCurrentDatabaseAndSelectAnother` — same
  /// confirm dialog + `VaultSessionCoordinator.changeDatabase` + navigation
  /// the legacy sync-strip overflow menu's "Close database" action used.
  final Future<void> Function() onCloseDatabase;

  @override
  State<_VaultSettingsDestination> createState() =>
      _VaultSettingsDestinationState();
}

class _VaultSettingsDestinationState extends State<_VaultSettingsDestination>
    with WidgetsBindingObserver {
  bool _biometricEnabled = false;
  int? _inactivityTimeoutSeconds;
  String? _keyFilePath;
  bool _busy = false;
  String? _loadedForPath;
  String? _loadingForPath;
  String? _autofillStatusSubtitle;

  /// spec 023 T405 — what the passkey row says on Android. Null while unknown
  /// (the row is then hidden); other platforms use [_staticPasskeySubtitle].
  String? _passkeyProviderSubtitle;

  /// Android 14+: the system credential provider screen exists to open.
  bool _passkeyProviderAvailable = false;

  /// T015: passkeys queued by the system provider and not yet in the vault.
  int _waitingPasskeys = 0;

  static const _passkeyKeptOnDevice =
      'A passkey created outside the app is kept on this device and added to '
      'the vault when Custode is next opened and unlocked; until then it '
      'exists only on this device.';

  /// Passkeys-all-platforms T015 / FR-13: per-platform truth, with the reason.
  /// Null on Android, which asks the platform channel instead.
  static String? _staticPasskeySubtitle() {
    return switch (defaultTargetPlatform) {
      TargetPlatform.iOS || TargetPlatform.macOS =>
        'Sign in and create passkeys through AutoFill. $_passkeyKeptOnDevice',
      TargetPlatform.windows || TargetPlatform.linux =>
        'Passkeys work in browsers through the Custode extension only: '
            'there is no system-level passkey provider on this platform',
      _ => null,
    };
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_loadAutofillStatus());
    unawaited(_loadPasskeyProviderStatus());
    unawaited(_loadWaitingPasskeys());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// Back from Android's system settings: the user may have just turned
  /// Custode on, so ask again.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        defaultTargetPlatform == TargetPlatform.android) {
      unawaited(_loadAutofillStatus());
      unawaited(_loadPasskeyProviderStatus());
    }
  }

  Future<void> _loadWaitingPasskeys() async {
    final count =
        await context
            .read<VaultBloc>()
            .pendingPasskeyAdoptionCoordinator
            ?.waitingCount() ??
        0;
    if (!mounted) return;
    setState(() => _waitingPasskeys = count);
  }

  /// spec 023 T405 / FR-013 — an Android below API 34 has no credential
  /// provider to register with, so the row states that plainly rather than
  /// offering a switch that would do nothing.
  Future<void> _reviewWaitingPasskeys(BuildContext context) async {
    context.read<VaultBloc>().add(const AdoptPendingPasskeys());
    await _openWaiting(context);
    if (mounted) await _loadWaitingPasskeys();
  }

  Future<void> _loadPasskeyProviderStatus() async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    String? label;
    var available = false;
    try {
      final availability = await di
          .sl<AppleAutofillV2Client>()
          .getPasskeyProviderAvailability();
      available = availability.available;
      label = availability.available
          ? 'Sign in and create passkeys through Android\u2019s system '
                'credential provider: turn Custode on in Android\u2019s '
                'passkey settings. $_passkeyKeptOnDevice'
          : 'Not available: the system provider API needs Android 14 or '
                'later (this device runs API ${availability.apiLevel})';
    } catch (_) {
      label = null;
    }
    if (!mounted) return;
    setState(() {
      _passkeyProviderSubtitle = label;
      _passkeyProviderAvailable = available;
    });
  }

  /// One line of truth on the row instead of a generic tagline: the Apple
  /// Credential Provider state on iOS, the browser-bridge state on desktop.
  Future<void> _loadAutofillStatus() async {
    String? label;
    try {
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        final enabled = await di
            .sl<AppleAutofillV2Client>()
            .getExtensionEnabled();
        label = switch (enabled) {
          true => 'Autofill enabled',
          false => 'Autofill not enabled yet',
          null => null,
        };
      } else if (defaultTargetPlatform == TargetPlatform.android) {
        final enabled = await di
            .sl<AppleAutofillV2Client>()
            .getAutofillServiceEnabled();
        label = enabled ? 'Autofill enabled' : 'Autofill not enabled yet';
      } else if (BrowserSetupScreen.shouldShow) {
        final bridge = await BrowserSetupService().checkBridgeConnection();
        label = switch (bridge) {
          BridgeCheckResult.browserConnected => 'Browser extension connected',
          BridgeCheckResult.connected => 'Ready, no browser connected yet',
          BridgeCheckResult.noConfig => 'Browser extension not set up',
          BridgeCheckResult.notRunning ||
          BridgeCheckResult.v2AppBridgeUnavailable =>
            'Browser helper not reachable',
        };
      }
    } catch (_) {
      label = null; // Fall back to the generic tagline.
    }
    if (!mounted) return;
    setState(() => _autofillStatusSubtitle = label);
  }

  Future<void> _ensureLoaded(String databasePath) async {
    if (_loadedForPath == databasePath ||
        _loadingForPath == databasePath ||
        databasePath.trim().isEmpty) {
      return;
    }
    _loadingForPath = databasePath;
    final coordinator = di.sl<VaultSessionCoordinator>();
    try {
      final biometricEnabled = await coordinator
          .getBiometricProtectionEnabledForPath(databasePath: databasePath);
      final inactivityTimeoutSeconds = await coordinator
          .getInactivityLockTimeoutForPath(databasePath: databasePath);
      final keyFilePath = await coordinator.getPersistedKeyFilePath(
        databasePath,
      );
      // Guard against a stale result: the vault's active path may have
      // moved on while these awaits were in flight (e.g. a concurrent
      // `_ensureLoaded` for a different path completed first).
      if (!mounted ||
          context.read<VaultBloc>().state.databasePath != databasePath) {
        return;
      }
      setState(() {
        _biometricEnabled = biometricEnabled;
        _inactivityTimeoutSeconds = inactivityTimeoutSeconds;
        _keyFilePath = keyFilePath;
        _loadedForPath = databasePath;
      });
    } catch (_) {
      // Silent: `_loadedForPath` stays unset for this path, so the next
      // `build()` retries. No UI is needed for a background settings load.
    } finally {
      // Only clear the guard for the in-flight path this call owns — a
      // concurrent `_ensureLoaded` for a different path may have already
      // overwritten `_loadingForPath` with its own value.
      if (_loadingForPath == databasePath) {
        _loadingForPath = null;
      }
    }
  }

  void _say(String message) =>
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));

  Future<bool> _persist(String databasePath) async {
    // spec 014 FR-3: the registry name, never the at-rest file name — on
    // mobile the latter is an opaque identifier, and passing it here would
    // overwrite the database's name with it.
    final currentName = context.read<VaultBloc>().state.databaseLabel;
    setState(() => _busy = true);
    try {
      final result = await di
          .sl<VaultSessionCoordinator>()
          .updateDatabaseSettings(
            DatabaseSettingsUpdateRequest(
              currentDatabasePath: databasePath,
              fileName: currentName,
              keyFilePath: _keyFilePath,
              biometricProtectionEnabled: _biometricEnabled,
              changePassword: false,
              inactivityLockTimeoutSeconds: _inactivityTimeoutSeconds,
            ),
          );
      if (result.passwordMayRemain && mounted) {
        _say(const StoredPasswordMayRemainException().message);
      }
      return true;
    } on StoredPasswordMayRemainException catch (e) {
      if (mounted) _say(e.message);
      return false;
    } on CredentialKeptException catch (e) {
      // The new key file is in force: reload as after a success.
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.message)));
      }
      return true;
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Unable to update database settings.')),
        );
      }
      return false;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _setBiometricEnabled(String databasePath, bool value) async {
    if (_busy) return;
    final previous = _biometricEnabled;
    setState(() => _biometricEnabled = value);
    if (!await _persist(databasePath) && mounted) {
      setState(() => _biometricEnabled = previous);
    }
  }

  Future<void> _pickInactivityTimeout(String databasePath) async {
    if (_busy) return;
    final selected = await KvBottomSheet.show<Object?>(
      context: context,
      builder: (sheetContext) =>
          _InactivityTimeoutSheet(current: _inactivityTimeoutSeconds),
    );
    // Dismissing the sheet without picking (back gesture / tap outside)
    // resolves the `showModalBottomSheet` future with `null` — distinct
    // from an actual "Never" pick, which the sheet returns as the
    // `_kInactivityNever` sentinel (see `_InactivityTimeoutSheet`).
    if (selected == null || !mounted) {
      return;
    }
    final seconds = selected == _kInactivityNever ? null : selected as int;
    final previous = _inactivityTimeoutSeconds;
    setState(() => _inactivityTimeoutSeconds = seconds);
    if (!await _persist(databasePath) && mounted) {
      setState(() => _inactivityTimeoutSeconds = previous);
      return;
    }
    widget.onSecurityChanged?.call();
  }

  Future<void> _pickKeyFile(String databasePath) async {
    if (_busy) return;
    // Spec 025 FR-X5: the shared picker owns the device-auth gate and the
    // key manager.
    final picked = await pickKeyFile(context, current: _keyFilePath);
    if (picked == null) return;
    await _applyKeyFile(databasePath, picked.path);
  }

  Future<void> _removeKeyFile(String databasePath) async {
    if (_busy) return;
    // One tap would re-key the database with one factor fewer: ask first.
    final confirmed = await showKvConfirmDialog(
      context,
      title: 'Remove key file?',
      body:
          'This database will then open with the master password alone. '
          'The key file itself stays in Custode.',
      confirmLabel: 'Remove',
    );
    if (confirmed != true) return;
    await _applyKeyFile(databasePath, null);
  }

  /// Re-keys through `updateDatabaseSettings`, which refuses to leave the
  /// database with no credential; a refusal restores the row.
  Future<void> _applyKeyFile(String databasePath, String? keyFilePath) async {
    if (!mounted) return;
    final previous = _keyFilePath;
    setState(() => _keyFilePath = keyFilePath);
    final changed = await _persist(databasePath);
    if (!mounted) return;
    if (changed) {
      _reopenWithNewCredentials();
    } else {
      setState(() => _keyFilePath = previous);
    }
  }

  /// The bloc took its credentials when the vault opened. After a re-key they
  /// no longer open the file, so every read and write (an entry's history
  /// included) would fail until the next unlock.
  void _reopenWithNewCredentials() =>
      context.read<VaultBloc>().add(const InitializeVault());

  /// 2026-08-31: the one capability the retired "Database settings" dialog
  /// had that no inline row covered — renaming the .kdbx file. Same
  /// `updateDatabaseSettings` path (rename branch), then the shell is
  /// replaced so every consumer sees the new path.
  Future<void> _renameDatabase(
    BuildContext context,
    String databasePath,
  ) async {
    if (_busy) return;
    final messenger = ScaffoldMessenger.of(context);
    final currentName = context.read<VaultBloc>().state.databaseLabel;
    // No controller: disposing one here breaks the dialog still animating out.
    var typed = path.basenameWithoutExtension(currentName);
    final formKey = GlobalKey<FormState>();
    final newName = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Rename database'),
        content: Form(
          key: formKey,
          child: TextFormField(
            initialValue: typed,
            onChanged: (value) => typed = value,
            autofocus: true,
            decoration: const InputDecoration(
              labelText: 'Database file name',
              helperText: 'The .kdbx extension is added automatically.',
            ),
            validator: (value) {
              final raw = value?.trim() ?? '';
              if (raw.isEmpty) {
                return 'Database file name is required.';
              }
              if (raw.contains(RegExp(r'[\\/:*?"<>|]'))) {
                return 'Invalid characters in file name.';
              }
              return null;
            },
            onFieldSubmitted: (_) {
              if (formKey.currentState?.validate() ?? false) {
                Navigator.of(dialogContext).pop(typed);
              }
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              if (formKey.currentState?.validate() ?? false) {
                Navigator.of(dialogContext).pop(typed);
              }
            },
            child: const Text('Rename'),
          ),
        ],
      ),
    );
    if (newName == null || !mounted) return;
    final normalized = _normalizeDatabaseFileName(newName);
    if (normalized == currentName) return;

    setState(() => _busy = true);
    try {
      // The shell navigates: only it knows whether a lock landed meanwhile.
      await VaultShellSessionScope.of(this.context).followRename(
        di
            .sl<VaultSessionCoordinator>()
            .updateDatabaseSettings(
              DatabaseSettingsUpdateRequest(
                currentDatabasePath: databasePath,
                fileName: normalized,
                keyFilePath: _keyFilePath,
                biometricProtectionEnabled: _biometricEnabled,
                changePassword: false,
                inactivityLockTimeoutSeconds: _inactivityTimeoutSeconds,
              ),
            )
            .then((result) {
              if (result.passwordMayRemain) {
                messenger.showSnackBar(
                  SnackBar(
                    content: Text(
                      const StoredPasswordMayRemainException().message,
                    ),
                  ),
                );
              }
              return result.databasePath;
            }),
      );
    } on StoredPasswordMayRemainException catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(e.message)));
    } catch (_) {
      messenger.showSnackBar(
        const SnackBar(content: Text('Unable to rename the database.')),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openAutofillSettings(BuildContext context) async {
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      final entryCount = context.read<VaultBloc>().state.allEntries.length;
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => AutofillEnablementScreen(
            entryCount: entryCount,
            statusLoader: di.sl<AppleAutofillV2Client>().getExtensionEnabled,
          ),
        ),
      );
      unawaited(_loadAutofillStatus());
    } else if (BrowserSetupScreen.shouldShow) {
      await _openBrowserAutofillSettings(context);
      unawaited(_loadAutofillStatus());
    } else if (defaultTargetPlatform == TargetPlatform.android) {
      await _openAndroidSettings(
        context,
        di.sl<AppleAutofillV2Client>().openAutofillSettings,
      );
    }
  }

  /// The Passkeys row on Android: below API 34 there is no screen to open, so
  /// say so instead of launching something unrelated.
  Future<void> _openPasskeySettings(BuildContext context) {
    if (!_passkeyProviderAvailable) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Passkey providers need Android 14 or later.'),
        ),
      );
      return Future.value();
    }
    return _openAndroidSettings(
      context,
      di.sl<AppleAutofillV2Client>().openPasskeyProviderSettings,
    );
  }

  Future<void> _openAndroidSettings(
    BuildContext context,
    Future<bool> Function() launch,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    var launched = false;
    try {
      launched = await launch();
    } catch (error) {
      debugPrint('Opening Android settings failed: $error');
    }
    if (launched) return;
    messenger.showSnackBar(
      const SnackBar(
        content: Text(
          'Could not open Android Settings. Enable Custode there manually.',
        ),
      ),
    );
  }

  Future<void> _openBackups(BuildContext context) async {
    // Routes pushed on the app's shared Navigator are siblings of
    // `VaultScreen`'s own content, not descendants of it — the
    // `BlocProvider<VaultBloc>` created inside `VaultScreen.build()` is
    // otherwise invisible here (same rationale as `VaultShellRouterScope`
    // re-provisioning in `vault_shell_router.dart`'s `_defaultRouteHost`).
    final vaultBloc = context.read<VaultBloc>();
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => BlocProvider<VaultBloc>.value(
          value: vaultBloc,
          child: Scaffold(
            appBar: AppBar(title: const Text('Backups & import')),
            body: const _VaultBackupsDestination(),
          ),
        ),
      ),
    );
  }

  /// 2026-08-31: `showLicensePage` pushed the stock Material page — white
  /// scaffold, default app bar, nothing of the app's chrome. Same
  /// `LicensePage` content, themed to the app's ground/surface palette.
  void _openLicences(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.extension<CustodeColors>()!;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => Theme(
          data: theme.copyWith(
            scaffoldBackgroundColor: colors.ground,
            cardColor: colors.surface,
            appBarTheme: theme.appBarTheme.copyWith(
              backgroundColor: colors.ground,
              foregroundColor: colors.textPrimary,
              elevation: 0,
              scrolledUnderElevation: 0,
            ),
          ),
          child: const LicensePage(
            applicationName: _kApplicationName,
            applicationVersion: kRunningVersion,
            applicationLegalese: _kApplicationLegalese,
          ),
        ),
      ),
    );
  }

  Future<void> _openExternal(BuildContext context, String url) async {
    var opened = false;
    try {
      opened = await launchUrl(
        Uri.parse(url),
        mode: LaunchMode.externalApplication,
      );
    } catch (_) {
      opened = false;
    }
    if (!opened && context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Unable to open $url')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<CustodeColors>()!;
    final updateCheck = context.read<UpdateCheckCubit>();
    final updateState = context.watch<UpdateCheckCubit>().state;
    return BlocBuilder<VaultBloc, VaultState>(
      buildWhen: (previous, current) =>
          previous.databasePath != current.databasePath,
      builder: (context, state) {
        final databasePath = state.databasePath;
        if (databasePath.trim().isEmpty) {
          return const SizedBox.shrink();
        }
        unawaited(_ensureLoaded(databasePath));

        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Settings',
                style: AppTextStyles.screenTitle.copyWith(
                  color: colors.textPrimary,
                ),
              ),
              const SizedBox(height: 18),
              // 2026-08-31 reorg (user-directed): one Database group for
              // everything scoped to the open .kdbx — security, file ops,
              // lock and close.
              Row(
                children: [
                  const Expanded(child: _SettingsGroupLabel('Database')),
                  // Whole-vault actions live beside the group label as icon
                  // buttons (2026-08-31, user-directed), not as list rows.
                  KvCircleIconButton(
                    glyph: AppGlyph.lock,
                    tooltip: 'Lock vault',
                    onPressed: _busy
                        ? null
                        : () => unawaited(_lockVaultNow(context, databasePath)),
                  ),
                  const SizedBox(width: 8),
                  KvCircleIconButton(
                    glyph: AppGlyph.logout,
                    tooltip: 'Close database',
                    onPressed: () => unawaited(widget.onCloseDatabase()),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              _SettingsSwitchRow(
                glyph: AppGlyph.fingerprint,
                iconBackground: colors.positiveTint,
                iconColor: colors.positiveText,
                title: 'Biometric protection',
                subtitle: 'Unlock requires biometrics when available',
                value: _biometricEnabled,
                onChanged: _busy
                    ? null
                    : (value) => _setBiometricEnabled(databasePath, value),
              ),
              const SizedBox(height: 8),
              _SettingsRow(
                glyph: AppGlyph.clock,
                title: 'Lock on inactivity',
                subtitle: _inactivityTimeoutLabel(_inactivityTimeoutSeconds),
                onTap: _busy
                    ? null
                    : () => _pickInactivityTimeout(databasePath),
              ),
              // 2026-08-31: auto-lock only runs when configured, so an
              // unset vault says so where it can be fixed (the rail badge
              // points here).
              if (_inactivityTimeoutSeconds == null) ...[
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 12,
                  ),
                  decoration: BoxDecoration(
                    color: colors.attentionTint,
                    border: Border.all(color: colors.actionFill),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Row(
                    children: [
                      KvIcon(
                        glyph: AppGlyph.lock,
                        size: 17,
                        color: colors.attentionText,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'Auto-lock is off. Enable it so the vault locks '
                          'itself when you step away.',
                          style: AppTextStyles.secondary.copyWith(
                            color: colors.attentionText,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 8),
              _SettingsRow(
                glyph: AppGlyph.lock,
                title: 'Change master password',
                subtitle: 'Re-encrypts the whole file',
                onTap: () async {
                  final changed = await Navigator.of(context).push(
                    MaterialPageRoute<bool>(
                      builder: (_) => ChangeMasterPasswordScreen(
                        databasePath: databasePath,
                        databaseName: context
                            .read<VaultBloc>()
                            .state
                            .databaseLabel,
                        providerId: context
                            .read<VaultBloc>()
                            .state
                            .activeProviderId,
                      ),
                    ),
                  );
                  _loadedForPath = null;
                  if (!mounted) return;
                  setState(() {});
                  if (changed ?? false) _reopenWithNewCredentials();
                },
              ),
              const SizedBox(height: 8),
              // Spec 025 FR-X5: the same key-file slot as unlock and create.
              KeyFileRow(
                path: _keyFilePath,
                emptySubtitle: 'Optional second factor',
                onPick: () => _pickKeyFile(databasePath),
                onClear: () => _removeKeyFile(databasePath),
              ),
              const SizedBox(height: 8),
              // Read-only: a database keeps the encryption it was created
              // with. Hidden until the open vault reports it.
              if (context.watch<VaultBloc>().state.encryption
                  case final encryption?) ...[
                _SettingsRow(
                  glyph: AppGlyph.shieldCheck,
                  title: 'Encryption',
                  subtitle: encryption.summary,
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => EncryptionDetailsScreen(
                        encryption: encryption,
                        databaseName: context
                            .read<VaultBloc>()
                            .state
                            .databaseLabel,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
              ],
              // Recycle bin and Manage duplicates left this screen
              // (2026-08-31, user-directed): both are already reachable
              // from their own destinations — two entry points for the
              // same surface is one too many.
              _SettingsRow(
                glyph: AppGlyph.edit,
                title: 'Rename database',
                subtitle: context.watch<VaultBloc>().state.databaseLabel,
                onTap: _busy
                    ? null
                    : () => unawaited(_renameDatabase(context, databasePath)),
              ),
              // Desktop reaches both from the folder column's hygiene
              // shortcuts — there these rows are a duplicate path
              // (2026-08-31, user-directed). The phone has no folder
              // column, so they stay its only entry point.
              if (!VaultLayoutClass.fromWidth(MediaQuery.sizeOf(context).width)
                  .hasFolderPane) ...[
                const SizedBox(height: 8),
                _SettingsRow(
                  glyph: AppGlyph.delete,
                  title: 'Recycle bin',
                  subtitle: 'View and restore deleted records',
                  onTap: () => unawaited(_showRecycleBinDialog(context)),
                ),
                const SizedBox(height: 8),
                _SettingsRow(
                  glyph: AppGlyph.duplicates,
                  title: 'Manage duplicates',
                  subtitle: 'Merge or remove duplicate entries',
                  onTap: () => unawaited(_showDuplicatesDialog(context)),
                ),
              ],
              const SizedBox(height: 8),
              _SettingsRow(
                glyph: AppGlyph.export,
                title: 'Backups & import',
                subtitle: 'Export the database or import records',
                onTap: () => _openBackups(context),
              ),
              const SizedBox(height: 18),
              _SettingsGroupLabel('App'),
              const SizedBox(height: 8),
              const _AppearanceCard(),
              const SizedBox(height: 8),
              _SettingsRow(
                glyph: AppGlyph.desktop,
                title: 'Autofill & browsers',
                subtitle:
                    _autofillStatusSubtitle ??
                    'Biometric keyboard, desktop helper',
                onTap: () => _openAutofillSettings(context),
              ),
              // spec 023 T405 / passkeys-all-platforms T015: the one place that
              // says whether passkey sign-in and creation work on this device.
              if (_staticPasskeySubtitle() ?? _passkeyProviderSubtitle
                  case final passkeySubtitle?) ...[
                const SizedBox(height: 8),
                _SettingsRow(
                  glyph: AppGlyph.fingerprint,
                  title: 'Passkeys',
                  subtitle: passkeySubtitle,
                  onTap: defaultTargetPlatform == TargetPlatform.android
                      ? () => _openPasskeySettings(context)
                      : null,
                ),
              ],
              // T015: passkeys created outside the app and still queued on
              // this device. ponytail: a count only (waitingCount); the queue
              // has no list in state, so no per-site names here.
              if (_waitingPasskeys > 0) ...[
                const SizedBox(height: 8),
                _SettingsRow(
                  glyph: AppGlyph.fingerprint,
                  title: 'Passkeys waiting',
                  subtitle:
                      '$_waitingPasskeys on this device, added to the vault '
                      'when Custode is next opened and unlocked',
                  onTap: () => unawaited(_reviewWaitingPasskeys(context)),
                ),
              ],
              const SizedBox(height: 8),
              _SettingsRow(
                glyph: AppGlyph.magic,
                title: 'Password generator',
                subtitle: 'Generate and copy a strong password',
                onTap: () => unawaited(
                  _showPasswordGeneratorSheet(context, standalone: true),
                ),
              ),
              const SizedBox(height: 18),
              _SettingsGroupLabel('About'),
              const SizedBox(height: 8),
              _SettingsRow(
                glyph: AppGlyph.info,
                title: 'Version',
                subtitle: kRunningVersion,
                onTap: null,
              ),
              if (updateCheck.supported) ...[
                const SizedBox(height: 8),
                _SettingsSwitchRow(
                  glyph: AppGlyph.linkSimple,
                  iconBackground: colors.positiveTint,
                  iconColor: colors.positiveText,
                  title: 'Check automatically',
                  subtitle:
                      'Contacts custode.camillobucciarelli.dev once a day',
                  value: updateState.enabled,
                  onChanged: (value) => unawaited(
                    context.read<UpdateCheckCubit>().setEnabled(value),
                  ),
                ),
                const SizedBox(height: 8),
                // Live: the screen reader hears what the check found.
                Semantics(
                  liveRegion: true,
                  child: _SettingsRow(
                    glyph: AppGlyph.linkSimple,
                    title: 'Check for updates',
                    subtitle: updateState.checking
                        ? 'Checking...'
                        : switch (updateState.outcome) {
                            UpdateCheckOutcome.upToDate => 'Up to date',
                            UpdateCheckOutcome.available =>
                              'Version ${updateState.availableVersion} available',
                            UpdateCheckOutcome.failed =>
                              'Could not check for updates',
                            null => 'Check now',
                          },
                    onTap: updateState.checking
                        ? null
                        : () => unawaited(
                            context.read<UpdateCheckCubit>().checkNow(),
                          ),
                  ),
                ),
                if (updateState.availableVersion != null) ...[
                  const SizedBox(height: 8),
                  _SettingsRow(
                    glyph: AppGlyph.info,
                    title: 'Version ${updateState.availableVersion} available',
                    subtitle: null,
                    onTap: () => _openExternal(context, kDownloadPageUrl),
                  ),
                ],
              ],
              const SizedBox(height: 8),
              _SettingsRow(
                glyph: AppGlyph.fileText,
                title: 'Open source licences',
                subtitle: 'Third-party notices bundled with this build',
                onTap: () => _openLicences(context),
              ),
              const SizedBox(height: 8),
              _SettingsRow(
                glyph: AppGlyph.shieldCheck,
                title: 'Privacy policy',
                subtitle: null,
                onTap: () => _openExternal(context, _kPrivacyPolicyUrl),
              ),
              const SizedBox(height: 8),
              _SettingsRow(
                glyph: AppGlyph.linkSimple,
                title: 'App licence',
                subtitle: 'AGPL-3.0',
                onTap: () => _openExternal(context, _kAppLicenceUrl),
              ),
            ],
          ),
        );
      },
    );
  }
}

const _kApplicationName = 'Custode';

const _kApplicationLegalese =
    'Copyright (C) 2026 Camillo Bucciarelli - AGPL-3.0';

const _kPrivacyPolicyUrl =
    'https://github.com/camillobucciarelli/key-vault-password-manager/blob/main/PRIVACY.md';

const _kAppLicenceUrl =
    'https://github.com/camillobucciarelli/custode/blob/main/LICENSE';

/// `Lock vault`, verbatim from the retired overflow sheet: drop the session
/// and land on the unlock screen for the same file.
Future<void> _lockVaultNow(BuildContext context, String databasePath) async {
  if (databasePath.trim().isEmpty) {
    return;
  }
  await VaultShellSessionScope.of(context).lockAndReauthenticate(databasePath);
}

String _inactivityTimeoutLabel(int? seconds) {
  if (seconds == null) return 'Never';
  if (seconds < 60) return 'After $seconds seconds';
  final minutes = seconds ~/ 60;
  return 'After $minutes minute${minutes == 1 ? '' : 's'}';
}

const _kInactivityNever = Object();

class _InactivityTimeoutSheet extends StatelessWidget {
  const _InactivityTimeoutSheet({required this.current});

  final int? current;

  static const _options = <int?>[null, 10, 20, 30, 60, 120, 300];

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<CustodeColors>()!;
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 20, 18, 26),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Lock on inactivity',
            style: AppTextStyles.sheetTitle.copyWith(color: colors.textPrimary),
          ),
          const SizedBox(height: 14),
          for (final option in _options) ...[
            KvListRow(
              title: _inactivityTimeoutLabel(option),
              trailing: option == current
                  ? KvIcon(
                      glyph: AppGlyph.check,
                      size: 18,
                      color: colors.actionEmphasis,
                    )
                  : const SizedBox.shrink(),
              onTap: () =>
                  Navigator.of(context).pop(option ?? _kInactivityNever),
            ),
            const SizedBox(height: 8),
          ],
        ],
      ),
    );
  }
}

class _SettingsGroupLabel extends StatelessWidget {
  const _SettingsGroupLabel(this.label);

  final String label;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<CustodeColors>()!;
    return Text(
      label,
      style: AppTextStyles.labelUpper.copyWith(color: colors.textSecondary),
    );
  }
}

/// FR-1 `.frow`: radius 22, padding 13/16, gap 12, 40-square leading glyph,
/// title 14.5/600, subtitle 12/400, chevron trailing when [onTap] is set.
class _SettingsRow extends StatelessWidget {
  const _SettingsRow({
    required this.glyph,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final AppGlyph glyph;
  final String title;
  final String? subtitle;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<CustodeColors>()!;
    final resolvedTrailing = onTap == null
        ? null
        : KvIcon(
            glyph: AppGlyph.chevronRight,
            size: 17,
            color: colors.textTertiary,
          );

    final content = Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(22),
      ),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: colors.surfaceNested,
              borderRadius: BorderRadius.circular(14),
            ),
            child: KvIcon(glyph: glyph, size: 19, color: colors.iconNeutral),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontFamily: AppTextStyles.bodyFamily,
                    fontWeight: FontWeight.w600,
                    fontSize: 14.5,
                  ).copyWith(color: colors.textPrimary),
                ),
                if (subtitle != null) ...[
                  const SizedBox(height: 2),
                  Text(
                    subtitle!,
                    style: AppTextStyles.metaLarge.copyWith(
                      color: colors.textSecondary,
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (resolvedTrailing != null) ...[
            const SizedBox(width: 8),
            resolvedTrailing,
          ],
        ],
      ),
    );

    return onTap == null
        ? content
        : Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: onTap,
              borderRadius: BorderRadius.circular(22),
              child: content,
            ),
          );
  }
}

/// FR-1: the biometric-protection row, same geometry as [_SettingsRow] but
/// with a `KvSwitch` trailing instead of a chevron and an
/// `align-items: flex-start` leading icon tint (mock uses `accent-2` here).
class _SettingsSwitchRow extends StatelessWidget {
  const _SettingsSwitchRow({
    required this.glyph,
    required this.iconBackground,
    required this.iconColor,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final AppGlyph glyph;
  final Color iconBackground;
  final Color iconColor;
  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<CustodeColors>()!;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(22),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 40,
            height: 40,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: iconBackground,
              borderRadius: BorderRadius.circular(14),
            ),
            child: KvIcon(glyph: glyph, size: 19, color: iconColor),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontFamily: AppTextStyles.bodyFamily,
                    fontWeight: FontWeight.w600,
                    fontSize: 14.5,
                  ).copyWith(color: colors.textPrimary),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: AppTextStyles.metaLarge.copyWith(
                    color: colors.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          KvSwitch(value: value, onChanged: onChanged, semanticLabel: title),
        ],
      ),
    );
  }
}

/// FR-1/T2/AC4: three equal pills mapped 1:1 to `ThemeMode.values`
/// (`system`, `light`, `dark` — Flutter's enum has exactly three members,
/// so iterating it can never produce a fourth option).
class _ThemeSelector extends StatelessWidget {
  const _ThemeSelector();

  static String _label(ThemeMode mode) => switch (mode) {
    ThemeMode.light => 'Light',
    ThemeMode.dark => 'Dark',
    ThemeMode.system => 'System',
  };

  @override
  Widget build(BuildContext context) {
    final current = context.watch<ThemeCubit>().state;

    return Row(
      children: [
        for (final mode in ThemeMode.values) ...[
          if (mode != ThemeMode.values.first) const SizedBox(width: 8),
          Expanded(
            child: _ThemePill(
              label: _label(mode),
              selected: mode == current,
              onTap: () => context.read<ThemeCubit>().setTheme(mode),
            ),
          ),
        ],
      ],
    );
  }
}

class _ThemePill extends StatelessWidget {
  const _ThemePill({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<CustodeColors>()!;
    return Material(
      color: selected ? colors.actionFill : Colors.transparent,
      borderRadius: BorderRadius.circular(999),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 9),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            border: selected ? null : Border.all(color: colors.divider),
          ),
          child: Text(
            label,
            style:
                const TextStyle(
                  fontFamily: AppTextStyles.headingFamily,
                  fontSize: 13.5,
                ).copyWith(
                  color: selected ? colors.actionText : colors.textPrimary,
                ),
          ),
        ),
      ),
    );
  }
}

/// FR-1: "Close database" secondary pill, `linkText` colour, `pills` border.
/// One card for the theme choice: the dead "Appearance" header row and the
/// detached selector merged (2026-08-31 reorg).
/// Icon-square + title header inside a settings card (the action-inventory
/// scan pins card titles through this widget's `title:` argument).
class _SettingsCardHeader extends StatelessWidget {
  const _SettingsCardHeader({required this.glyph, required this.title});

  final AppGlyph glyph;
  final String title;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<CustodeColors>()!;
    return Row(
      children: [
        Container(
          width: 40,
          height: 40,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: colors.surfaceNested,
            borderRadius: BorderRadius.circular(14),
          ),
          child: KvIcon(glyph: glyph, size: 19, color: colors.iconNeutral),
        ),
        const SizedBox(width: 12),
        Text(
          title,
          style: const TextStyle(
            fontSize: 14.5,
            fontWeight: FontWeight.w600,
          ).copyWith(color: colors.textPrimary),
        ),
      ],
    );
  }
}

class _AppearanceCard extends StatelessWidget {
  const _AppearanceCard();

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<CustodeColors>()!;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(22),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _SettingsCardHeader(glyph: AppGlyph.sun, title: 'Appearance'),
          const SizedBox(height: 12),
          const _ThemeSelector(),
        ],
      ),
    );
  }
}

String _normalizeDatabaseFileName(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) {
    return '';
  }
  return trimmed.toLowerCase().endsWith('.kdbx') ? trimmed : '$trimmed.kdbx';
}
