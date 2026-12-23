import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../core/theme/app_glyph.dart';
import '../../../../core/theme/app_text_styles.dart';
import '../../../../core/theme/custode_colors.dart';
import '../../../../core/widgets/kv_bottom_sheet.dart';
import '../../../../core/widgets/kv_circle_icon_button.dart';
import '../../../../core/widgets/kv_field_decoration.dart';
import '../../../../core/widgets/kv_icon.dart';
import '../../../../core/widgets/kv_list_row.dart';
import '../../../../core/widgets/kv_pill_button.dart';
import '../../../../core/widgets/kv_switch.dart';
import '../../../../core/widgets/kv_tag.dart';
import '../../../../injection_container.dart' as di;
import '../../data/datasources/biometric_data_source.dart';
import '../../domain/models/create_database_step.dart';
import '../../domain/models/storage_account_summary.dart';
import '../../domain/models/vault_encryption.dart';
import '../../domain/utils/password_strength.dart';
import '../bloc/database_selection/database_selection_bloc.dart';
import '../bloc/database_selection/database_selection_event.dart';
import '../bloc/database_selection/database_selection_state.dart';
import '../coordinators/database_session_coordinator.dart';
import '../utils/sync_provider_presentation.dart';
import '../utils/vault_encryption_format.dart';
import '../widgets/database/database_source_sheet.dart';
import '../widgets/database/source_chip.dart';
import '../widgets/database/source_option_card.dart';
import '../widgets/entry/strength_strip.dart';
import '../widgets/key_file_picker.dart';
import '../widgets/sync/pending_sign_in.dart';

/// Spec 025 FR-C1..C8 create-database wizard, two steps: "Name and place" then
/// "Protect it". The screen owns ephemeral `TextEditingController`s (including
/// password: it never enters BLoC state) and the chosen source; step
/// position/advance policy is coordinator-owned via `DatabaseSelectionBloc`.
///
/// The wizard stays mounted across submission: it dispatches
/// `CreateNewDatabase` itself, disables its controls while creation runs and
/// keeps the draft intact on failure. It pops itself when the flow is
/// cancelled or ends in a decision; on success the selection screen replaces
/// it with the vault, so there is a single navigation.
class CreateDatabaseScreen extends StatefulWidget {
  const CreateDatabaseScreen({super.key});

  @override
  State<CreateDatabaseScreen> createState() => _CreateDatabaseScreenState();
}

/// spec 015 FR-4: the three exclusive key-file modes, presented as one row
/// plus a sheet.
enum KeyFileMode { none, select, generate }

const _generatedKeyLabel = 'New key file, created with the database';

class _CreateDatabaseScreenState extends State<CreateDatabaseScreen> {
  final _databaseNameCtrl = TextEditingController(text: 'new_database');
  final _passwordCtrl = TextEditingController();
  final _confirmCtrl = TextEditingController();
  late final DatabaseSessionCoordinator _coordinator;

  bool _passwordVisible = false;
  bool _confirmVisible = false;
  bool _biometricProtectionEnabled = false;
  bool _biometricAvailable = false;
  KeyFileMode _keyFileMode = KeyFileMode.none;
  String? _keyFilePath;
  String? _keyFileName;
  VaultEncryption _encryption = VaultEncryption.defaults;

  // Step 1: where the database lives. Ephemeral, never in BLoC state.
  DatabaseSource _source = (providerId: null);
  late final List<SyncProviderPresentation> _providers;
  final Map<String, StorageAccountSummary?> _accounts = {};
  String? _connectingId;
  bool _signInCancelled = false;
  String? _connectError;

  @override
  void initState() {
    super.initState();
    _coordinator = di.sl<DatabaseSessionCoordinator>();
    context.read<DatabaseSelectionBloc>().add(const StartCreateDatabaseFlow());
    _providers = offeredSyncProviders(
      _coordinator.databaseSyncRepository.availableProviderIds,
    );
    for (final SyncProviderPresentation(:id) in _providers) {
      _coordinator.connectedAccountOrNull(providerId: id).then((account) {
        // A slow answer must not replace the account of a sign-in since.
        if (mounted) setState(() => _accounts[id] ??= account);
      });
    }
    di.sl<BiometricDataSource>().isBiometricAvailable().then((available) {
      if (mounted) setState(() => _biometricAvailable = available);
    });
  }

  @override
  void dispose() {
    // Nobody is left to use a sign-in that ends after the wizard.
    if (_connectingId case final id?) _coordinator.cancelSignIn(id);
    _databaseNameCtrl.dispose();
    _passwordCtrl.dispose();
    _confirmCtrl.dispose();
    super.dispose();
  }

  Future<void> _connect(SyncProviderPresentation provider) async {
    _signInCancelled = false;
    setState(() {
      _connectingId = provider.id;
      _connectError = null;
    });
    final account = await _coordinator.connectRemoteAccount(
      providerId: provider.id,
    );
    if (!mounted) return;
    setState(() {
      _connectingId = null;
      _accounts[provider.id] = account;
      if (account != null) {
        _source = (providerId: provider.id);
      } else if (!_signInCancelled) {
        _connectError = 'Could not connect to ${provider.name}.';
      }
    });
  }

  void _cancelSignIn() {
    final id = _connectingId;
    if (id == null) return;
    _signInCancelled = true;
    _coordinator.cancelSignIn(id);
  }

  /// The empty row offers both ways to get a key; a filled row reopens the
  /// same sheet to change it.
  Future<void> _chooseKeyFile() async {
    final choice = await KvBottomSheet.show<KeyFileMode>(
      context: context,
      builder: (sheetContext) => const _KeyChoiceSheet(),
    );
    if (!mounted || choice == null) return;
    if (choice == KeyFileMode.generate) {
      setState(() {
        _keyFileMode = KeyFileMode.generate;
        _keyFilePath = null;
        _keyFileName = _generatedKeyLabel;
      });
      return;
    }
    final picked = await pickKeyFile(context, current: _keyFilePath);
    if (!mounted || picked == null) return;
    if (picked.isCleared) {
      _clearKeyFile();
      return;
    }
    setState(() {
      _keyFileMode = KeyFileMode.select;
      _keyFilePath = picked.path;
      _keyFileName = picked.name;
    });
  }

  Future<void> _chooseEncryption() async {
    final choice = await KvBottomSheet.show<VaultEncryption>(
      context: context,
      builder: (sheetContext) => _EncryptionChoiceSheet(initial: _encryption),
    );
    if (!mounted || choice == null || choice == _encryption) return;
    setState(() {
      _encryption = choice;
    });
  }

  void _clearKeyFile() => setState(() {
    _keyFileMode = KeyFileMode.none;
    _keyFilePath = null;
    _keyFileName = null;
  });

  /// spec 015 FR-8: an invalid character blocks advancing out of step 1 —
  /// no silent sanitisation.
  String? get _nameError {
    final trimmed = _databaseNameCtrl.text.trim();
    if (trimmed.isEmpty) return 'Enter a database name.';
    if (trimmed.contains(RegExp(r'[\\/:*?"<>|]'))) {
      return 'Invalid characters in the name.';
    }
    return null;
  }

  bool get _nameValid => _nameError == null;

  /// `Personal` and `Personal.kdbx` both mean the file `Personal.kdbx`.
  String get _fileName {
    final trimmed = _databaseNameCtrl.text.trim();
    return trimmed.toLowerCase().endsWith('.kdbx') ? trimmed : '$trimmed.kdbx';
  }

  bool get _hasPassword => _passwordCtrl.text.isNotEmpty;

  bool get _hasKeyFactor => switch (_keyFileMode) {
    KeyFileMode.none => false,
    KeyFileMode.select => _keyFilePath != null,
    KeyFileMode.generate => true,
  };

  /// spec 015 FR-3: the confirmation is mandatory only for a non-empty
  /// password.
  bool get _confirmationOk =>
      !_hasPassword || _confirmCtrl.text == _passwordCtrl.text;

  bool get _hasFactor => _hasPassword || _hasKeyFactor;

  /// spec 015 FR-2: why the submit control is inert, stated to the user.
  String? get _submitBlockReason {
    if (!_hasFactor) {
      return 'Set a master password or choose a key file to protect the '
          'database.';
    }
    if (!_confirmationOk) {
      return 'Confirm the master password to continue.';
    }
    return null;
  }

  void _advance(CreateDatabaseStep current, {required bool submitting}) {
    if (submitting) return;
    switch (current) {
      case CreateDatabaseStep.nameAndStorage:
        context.read<DatabaseSelectionBloc>().add(
          AdvanceCreateDatabaseStep(fieldsNonEmpty: _nameValid),
        );
      case CreateDatabaseStep.credentials:
        _submit();
    }
  }

  void _back(CreateDatabaseStep current, {required bool submitting}) {
    if (submitting) return;
    if (current == CreateDatabaseStep.nameAndStorage) {
      // The BlocConsumer listener owns the pop: cancelling emits a
      // non-create state, which pops this route exactly once.
      context.read<DatabaseSelectionBloc>().add(
        const CancelCreateDatabaseFlow(),
      );
      return;
    }
    context.read<DatabaseSelectionBloc>().add(const GoBackCreateDatabaseStep());
  }

  void _submit() {
    if (_submitBlockReason != null) return;
    context.read<DatabaseSelectionBloc>().add(
      CreateNewDatabase(
        databaseFileName: _fileName,
        password: _passwordCtrl.text,
        keyFilePath: _keyFileMode == KeyFileMode.select ? _keyFilePath : null,
        biometricProtectionEnabled: _biometricProtectionEnabled,
        generateKeyFile: _keyFileMode == KeyFileMode.generate,
        createOnProviderId: _accounts[_source.providerId] == null
            ? null
            : _source.providerId,
        encryption: _encryption,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<CustodeColors>()!;

    return BlocConsumer<DatabaseSelectionBloc, DatabaseSelectionState>(
      listenWhen: (previous, current) =>
          previous is DatabaseSelectionCreateStep &&
          current is! DatabaseSelectionCreateStep &&
          // Success is the selection screen's navigation (vault or unlock).
          current is! DatabaseSelectionSuccess,
      listener: (context, state) {
        // Cancelled or ended in a decision: the flow continues on the
        // selection screen underneath.
        if (Navigator.of(context).canPop()) {
          Navigator.of(context).pop();
        }
      },
      buildWhen: (previous, current) => current is DatabaseSelectionCreateStep,
      builder: (context, state) {
        final createState = state is DatabaseSelectionCreateStep ? state : null;
        final step = createState?.step ?? CreateDatabaseStep.nameAndStorage;
        final submitting = createState?.submitting ?? false;
        final errorMessage = createState?.errorMessage;
        final blockReason = step == CreateDatabaseStep.credentials
            ? _submitBlockReason
            : null;

        return PopScope(
          canPop: false,
          // Issue #276: system back is the on-screen back, one step at a
          // time; from the first step `_back` cancels and the listener
          // above performs the single pop.
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) _back(step, submitting: submitting);
          },
          child: Scaffold(
            backgroundColor: colors.ground,
            body: SafeArea(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 480),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _CreateHeader(
                          step: step,
                          onBack: submitting
                              ? null
                              : () => _back(step, submitting: submitting),
                        ),
                        const SizedBox(height: 18),
                        Expanded(
                          child: SingleChildScrollView(
                            child: switch (step) {
                              CreateDatabaseStep.nameAndStorage =>
                                StreamBuilder<String?>(
                                  stream: _coordinator.pendingSignInChanges,
                                  initialData: _coordinator.pendingSignIn,
                                  builder: (context, pending) => _NameStep(
                                    controller: _databaseNameCtrl,
                                    enabled: !submitting,
                                    error: _nameError,
                                    fileName: _fileName,
                                    source: _source,
                                    providers: _providers,
                                    accounts: _accounts,
                                    connectingId: _connectingId,
                                    pendingSignInId: pending.data,
                                    onOpenBrowserAgain: () => _coordinator
                                        .openSignInAgain('$_connectingId'),
                                    onCancelSignIn: _cancelSignIn,
                                    connectError: _connectError,
                                    onSelectDevice: () => setState(
                                      () => _source = (providerId: null),
                                    ),
                                    onSelectRemote: (provider) =>
                                        _accounts[provider.id] == null
                                        ? _connect(provider)
                                        : setState(
                                            () => _source = (
                                              providerId: provider.id,
                                            ),
                                          ),
                                    onChanged: () => setState(() {}),
                                  ),
                                ),
                              CreateDatabaseStep.credentials =>
                                _CredentialsStep(
                                  passwordCtrl: _passwordCtrl,
                                  confirmCtrl: _confirmCtrl,
                                  passwordVisible: _passwordVisible,
                                  confirmVisible: _confirmVisible,
                                  enabled: !submitting,
                                  onTogglePassword: () => setState(
                                    () => _passwordVisible = !_passwordVisible,
                                  ),
                                  onToggleConfirm: () => setState(
                                    () => _confirmVisible = !_confirmVisible,
                                  ),
                                  onChanged: () => setState(() {}),
                                  keyFileMode: _keyFileMode,
                                  keyFilePath: _keyFilePath,
                                  keyFileName: _keyFileName,
                                  onChooseKeyFile: _chooseKeyFile,
                                  onClearKeyFile: _clearKeyFile,
                                  biometricEnabled: _biometricProtectionEnabled,
                                  biometricUnavailable: !_biometricAvailable,
                                  onBiometricChanged: (value) => setState(
                                    () => _biometricProtectionEnabled = value,
                                  ),
                                  encryption: _encryption,
                                  onChooseEncryption: _chooseEncryption,
                                  errorMessage: errorMessage,
                                ),
                            },
                          ),
                        ),
                        const SizedBox(height: 16),
                        KvPillButton(
                          label: submitting
                              ? 'Creating $_fileName…'
                              : step == CreateDatabaseStep.credentials
                              ? 'Create database'
                              : 'Continue',
                          onPressed:
                              submitting ||
                                  blockReason != null ||
                                  (step == CreateDatabaseStep.nameAndStorage &&
                                      !_nameValid)
                              ? null
                              : () => _advance(step, submitting: submitting),
                        ),
                        if (step == CreateDatabaseStep.credentials) ...[
                          const SizedBox(height: 10),
                          // Disabled-button reason, announced when it
                          // changes; otherwise the outcome caption.
                          Semantics(
                            liveRegion: true,
                            child: Text(
                              blockReason ??
                                  'Opens right away, no need to type '
                                      'the password again.',
                              textAlign: TextAlign.center,
                              style: AppTextStyles.secondary.copyWith(
                                color: colors.textSecondary,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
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

class _CreateHeader extends StatelessWidget {
  const _CreateHeader({required this.step, required this.onBack});

  final CreateDatabaseStep step;
  final VoidCallback? onBack;

  static const _stepTitles = {
    CreateDatabaseStep.nameAndStorage: 'Name and place',
    CreateDatabaseStep.credentials: 'Protect it',
  };

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<CustodeColors>()!;
    final index = CreateDatabaseStep.values.indexOf(step);
    final label = 'Step ${index + 1} of 2';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: KvCircleIconButton(
            glyph: AppGlyph.back,
            tooltip: 'Back',
            size: 44,
            iconSize: 18,
            onPressed: onBack,
          ),
        ),
        const SizedBox(height: 14),
        Semantics(
          container: true,
          label: label,
          excludeSemantics: true,
          child: Row(
            children: List.generate(2, (i) {
              return Expanded(
                child: Container(
                  height: 5,
                  margin: EdgeInsets.only(right: i == 1 ? 0 : 6),
                  decoration: BoxDecoration(
                    color: i <= index ? colors.actionEmphasis : colors.divider,
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
              );
            }),
          ),
        ),
        const SizedBox(height: 14),
        Text(
          label,
          style: AppTextStyles.secondary.copyWith(color: colors.textSecondary),
        ),
        const SizedBox(height: 6),
        Semantics(
          header: true,
          child: Text(
            _stepTitles[step]!,
            style: AppTextStyles.screenTitle.copyWith(
              color: colors.textPrimary,
            ),
          ),
        ),
      ],
    );
  }
}

/// spec 025 FR-C2: where the database lives, then its name.
class _NameStep extends StatelessWidget {
  const _NameStep({
    required this.controller,
    required this.enabled,
    required this.error,
    required this.fileName,
    required this.source,
    required this.providers,
    required this.accounts,
    required this.connectingId,
    required this.pendingSignInId,
    required this.onOpenBrowserAgain,
    required this.onCancelSignIn,
    required this.connectError,
    required this.onSelectDevice,
    required this.onSelectRemote,
    required this.onChanged,
  });

  final TextEditingController controller;
  final bool enabled;
  final String? error;
  final String fileName;
  final DatabaseSource source;
  final List<SyncProviderPresentation> providers;
  final Map<String, StorageAccountSummary?> accounts;
  final String? connectingId;

  /// The one of [connectingId] whose sign-in waits for the user, if any: after
  /// it, only the account is read.
  final String? pendingSignInId;
  final VoidCallback onOpenBrowserAgain;
  final VoidCallback onCancelSignIn;
  final String? connectError;
  final VoidCallback onSelectDevice;
  final ValueChanged<SyncProviderPresentation> onSelectRemote;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<CustodeColors>()!;
    final selectable = enabled && connectingId == null;
    final check = KvIcon(
      glyph: AppGlyph.check,
      size: 18,
      color: colors.attentionText,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        kvFieldLabel('Where it lives', colors),
        KeepFocus(
          view: (connectingId, pendingSignInId),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SourceOptionCard(
                onSheet: false,
                glyph: databaseSourceGlyph(remote: false),
                title: 'This device',
                subtitle: "Stays in Custode's storage",
                selected: source.providerId == null,
                trailing: source.providerId == null ? check : const SizedBox(),
                onTap: selectable ? onSelectDevice : null,
              ),
              for (final provider in providers) ...[
                const SizedBox(height: 8),
                SourceOptionCard(
                  onSheet: false,
                  glyph: provider.glyph,
                  title: provider.name,
                  subtitle: connectingId == provider.id
                      ? 'Connecting…'
                      : syncAccountSubtitle(accounts[provider.id]),
                  note: providers.length > 1 ? provider.safetyLine : null,
                  selected: source.providerId == provider.id,
                  actionLabel: accounts[provider.id] == null ? 'Connect' : null,
                  trailing: accounts[provider.id] == null
                      ? null
                      : source.providerId == provider.id
                      ? check
                      : const SizedBox(),
                  onTap: selectable ? () => onSelectRemote(provider) : null,
                ),
                if (provider.canCancelSignIn &&
                    connectingId == provider.id &&
                    pendingSignInId == provider.id)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: PendingSignIn(
                      provider: provider,
                      onOpenAgain: onOpenBrowserAgain,
                      onCancel: onCancelSignIn,
                    ),
                  ),
              ],
            ],
          ),
        ),
        if (connectError != null) ...[
          const SizedBox(height: 8),
          Semantics(
            liveRegion: true,
            child: Text(
              connectError!,
              style: AppTextStyles.secondary.copyWith(
                color: colors.attentionText,
              ),
            ),
          ),
        ],
        const SizedBox(height: 22),
        kvFieldLabel('Database name', colors),
        TextFormField(
          controller: controller,
          enabled: enabled,
          autocorrect: false,
          onChanged: (_) => onChanged(),
          style: AppTextStyles.fieldValue.copyWith(color: colors.textPrimary),
          decoration: kvFieldDecoration(
            colors,
            hint: 'Database name',
            errorText: error,
          ),
        ),
        if (error == null) ...[
          const SizedBox(height: 7),
          Text(
            'Saved as $fileName',
            style: AppTextStyles.secondary.copyWith(
              color: colors.textSecondary,
            ),
          ),
        ],
      ],
    );
  }
}

/// spec 025 FR-C3: the single credentials step — optional password (015
/// FR-3), the key-file row (015 FR-4 as row plus sheet), biometrics.
class _CredentialsStep extends StatelessWidget {
  const _CredentialsStep({
    required this.passwordCtrl,
    required this.confirmCtrl,
    required this.passwordVisible,
    required this.confirmVisible,
    required this.enabled,
    required this.onTogglePassword,
    required this.onToggleConfirm,
    required this.onChanged,
    required this.keyFileMode,
    required this.keyFilePath,
    required this.keyFileName,
    required this.onChooseKeyFile,
    required this.onClearKeyFile,
    required this.biometricEnabled,
    required this.biometricUnavailable,
    required this.onBiometricChanged,
    required this.encryption,
    required this.onChooseEncryption,
    required this.errorMessage,
  });

  final TextEditingController passwordCtrl;
  final TextEditingController confirmCtrl;
  final bool passwordVisible;
  final bool confirmVisible;
  final bool enabled;
  final VoidCallback onTogglePassword;
  final VoidCallback onToggleConfirm;
  final VoidCallback onChanged;
  final KeyFileMode keyFileMode;
  final String? keyFilePath;
  final String? keyFileName;
  final VoidCallback onChooseKeyFile;
  final VoidCallback onClearKeyFile;
  final bool biometricEnabled;
  final bool biometricUnavailable;
  final ValueChanged<bool> onBiometricChanged;
  final VaultEncryption encryption;
  final VoidCallback onChooseEncryption;
  final String? errorMessage;

  Widget _visibilityToggle(bool visible, VoidCallback onPressed, String what) =>
      KvCircleIconButton(
        glyph: visible ? AppGlyph.eyeOff : AppGlyph.eye,
        tooltip: visible ? 'Hide $what' : 'Show $what',
        nested: true,
        size: 44,
        iconSize: 18,
        onPressed: enabled ? onPressed : null,
      );

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<CustodeColors>()!;
    final hasPassword = passwordCtrl.text.isNotEmpty;
    final mismatch =
        confirmCtrl.text.isNotEmpty && confirmCtrl.text != passwordCtrl.text;
    final biometricOn = biometricEnabled && !biometricUnavailable;
    final biometricTap = enabled && !biometricUnavailable
        ? () => onBiometricChanged(!biometricOn)
        : null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        kvFieldLabel('Master password', colors),
        TextFormField(
          controller: passwordCtrl,
          enabled: enabled,
          obscureText: !passwordVisible,
          autocorrect: false,
          enableSuggestions: false,
          style: AppTextStyles.secret.copyWith(color: colors.textPrimary),
          onChanged: (_) => onChanged(),
          decoration: kvFieldDecoration(
            colors,
            hint: 'Master password',
            suffixIcon: _visibilityToggle(
              passwordVisible,
              onTogglePassword,
              'password',
            ),
          ),
        ),
        // spec 015 FR-3: strength meter and confirmation only exist for a
        // non-empty password.
        if (hasPassword) ...[
          const SizedBox(height: 10),
          StrengthBar(assessment: evaluatePasswordStrength(passwordCtrl.text)),
          const SizedBox(height: 18),
          kvFieldLabel('Confirm password', colors),
          TextFormField(
            controller: confirmCtrl,
            enabled: enabled,
            obscureText: !confirmVisible,
            autocorrect: false,
            enableSuggestions: false,
            style: AppTextStyles.secret.copyWith(color: colors.textPrimary),
            onChanged: (_) => onChanged(),
            decoration: kvFieldDecoration(
              colors,
              hint: 'Confirm password',
              errorText: mismatch ? 'Passwords do not match.' : null,
              suffixIcon: _visibilityToggle(
                confirmVisible,
                onToggleConfirm,
                'confirmation',
              ),
            ),
          ),
        ],
        const SizedBox(height: 18),
        KeyFileRow(
          path: keyFilePath,
          name: keyFileName,
          emptySubtitle: 'Optional second factor',
          onPick: enabled ? onChooseKeyFile : () {},
          onClear: enabled ? onClearKeyFile : () {},
        ),
        if (keyFileMode == KeyFileMode.generate) ...[
          const SizedBox(height: 8),
          // spec 015 FR-13: permanent inline backup warning on the generated
          // key. No modal, no checkbox.
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            decoration: BoxDecoration(
              color: colors.attentionTint,
              borderRadius: BorderRadius.circular(20),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                KvIcon(
                  glyph: AppGlyph.warning,
                  size: 17,
                  color: colors.attentionText,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Back up the generated key file: losing it makes the '
                    'database inaccessible.',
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
        KvListRow(
          title: 'Unlock with biometrics',
          subtitle: biometricUnavailable
              ? 'Not available on this device'
              : null,
          radius: 22,
          leading: Container(
            width: 38,
            height: 38,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: colors.ground,
              shape: BoxShape.circle,
            ),
            child: KvIcon(
              glyph: AppGlyph.fingerprint,
              size: 18,
              color: colors.textSecondary,
            ),
          ),
          trailing: KvSwitch(
            value: biometricOn,
            semanticLabel: 'Unlock with biometrics',
            onChanged: biometricTap == null ? null : onBiometricChanged,
          ),
          onTap: biometricTap,
        ),
        const SizedBox(height: 8),
        KvListRow(
          title: 'Encryption',
          subtitle: encryption == VaultEncryption.defaults
              ? '${encryption.summary} (recommended)'
              : encryption.summary,
          leading: Container(
            width: 38,
            height: 38,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: colors.ground,
              shape: BoxShape.circle,
            ),
            child: KvIcon(
              glyph: AppGlyph.shieldCheck,
              size: 18,
              color: colors.textSecondary,
            ),
          ),
          onTap: enabled ? onChooseEncryption : null,
        ),
        if (errorMessage != null) ...[
          const SizedBox(height: 8),
          Semantics(
            liveRegion: true,
            child: Text(
              errorMessage!,
              style: AppTextStyles.secondary.copyWith(
                color: colors.attentionText,
              ),
            ),
          ),
        ],
      ],
    );
  }
}

/// The two ways to get a key file (spec 025 FR-C3).
class _KeyChoiceSheet extends StatelessWidget {
  const _KeyChoiceSheet();

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<CustodeColors>()!;
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 18, 18, 30),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Text(
              'Add a key file',
              style: AppTextStyles.sheetTitle.copyWith(
                color: colors.textPrimary,
              ),
            ),
          ),
          const SizedBox(height: 14),
          SourceOptionCard(
            glyph: AppGlyph.folderOpen,
            title: 'Choose a file',
            subtitle: 'Use a key file you already have',
            onTap: () => Navigator.of(context).pop(KeyFileMode.select),
          ),
          const SizedBox(height: 8),
          SourceOptionCard(
            glyph: AppGlyph.magic,
            title: 'Generate a new key file',
            subtitle: 'Created with the database',
            onTap: () => Navigator.of(context).pop(KeyFileMode.generate),
          ),
        ],
      ),
    );
  }
}

/// Cipher and key derivation for a new database. Pops the chosen
/// [VaultEncryption] on Done; dismissing keeps the previous choice.
class _EncryptionChoiceSheet extends StatefulWidget {
  const _EncryptionChoiceSheet({required this.initial});

  final VaultEncryption initial;

  @override
  State<_EncryptionChoiceSheet> createState() => _EncryptionChoiceSheetState();
}

class _EncryptionChoiceSheetState extends State<_EncryptionChoiceSheet> {
  late VaultCipher _cipher = widget.initial.cipher;
  late VaultKdf _kdf = widget.initial.kdf;

  static const _cipherHints = {
    VaultCipher.aes256: 'The standard. Hardware-accelerated on most devices.',
    VaultCipher.chaCha20: 'Fast on devices without AES acceleration.',
    // KeePass 2 core rejects Twofish ("unknown encryption algorithm");
    // KeePassXC opens it.
    VaultCipher.twofish:
        'An alternative block cipher.\nKeePass 2 needs a plugin to open it.',
  };

  static const _kdfHints = {
    VaultKdf.argon2id: 'Resists GPU and side-channel attacks.',
    VaultKdf.argon2d: "Strong against GPU attacks; KeePass's older default.",
    VaultKdf.aesKdf:
        'Compatible with old KeePass versions; weaker than Argon2.',
  };

  Widget _option({
    required AppGlyph glyph,
    required String title,
    required String hint,
    required bool selected,
    required bool recommended,
    required VoidCallback onTap,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: SourceOptionCard(
        glyph: glyph,
        title: title,
        subtitle: hint,
        selected: selected,
        onTap: onTap,
        // The selected recipe marks the choice; a check would squeeze the
        // hint onto a third line.
        trailing: recommended
            ? const KvTag(label: 'Recommended', variant: KvTagVariant.neutral)
            : const SizedBox.shrink(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<CustodeColors>()!;
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 18, 18, 30),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Encryption',
                  style: AppTextStyles.sheetTitle.copyWith(
                    color: colors.textPrimary,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  'The recommended setting suits almost everyone.',
                  style: AppTextStyles.secondary.copyWith(
                    color: colors.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          kvFieldLabel('CIPHER', colors),
          for (final cipher in VaultCipher.values)
            _option(
              glyph: AppGlyph.lock,
              title: cipher.label,
              hint: _cipherHints[cipher]!,
              selected: cipher == _cipher,
              recommended: cipher == VaultEncryption.defaults.cipher,
              onTap: () => setState(() => _cipher = cipher),
            ),
          const SizedBox(height: 10),
          kvFieldLabel('KEY DERIVATION', colors),
          for (final kdf in VaultKdf.values)
            _option(
              glyph: AppGlyph.key,
              title: kdf.label,
              hint: _kdfHints[kdf]!,
              selected: kdf == _kdf,
              recommended: kdf == VaultEncryption.defaults.kdf,
              onTap: () => setState(() => _kdf = kdf),
            ),
          const SizedBox(height: 8),
          KvPillButton(
            label: 'Done',
            // Cost fields stay null: the KDF's default cost applies.
            onPressed: () =>
                Navigator.of(context)
                    .pop(VaultEncryption(cipher: _cipher, kdf: _kdf)),
          ),
        ],
      ),
    );
  }
}
