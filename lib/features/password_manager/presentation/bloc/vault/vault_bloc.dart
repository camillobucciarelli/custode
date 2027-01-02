import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:io' show SocketException;

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:loggy/loggy.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:stream_transform/stream_transform.dart';

import '../../../../../core/utils/display_text.dart';
import '../../../data/services/vault_csv_import_service.dart';
import '../../../data/services/vault_duplicate_service.dart';
import '../../../data/services/vault_kdbx_service.dart';
import '../../../domain/errors/newer_password_lost.dart';
import '../../../domain/models/cloud_storage_error.dart';
import '../../../domain/models/database_sync_mapping.dart';
import '../../../domain/models/database_sync_status.dart';
import '../../../domain/models/sync_conflict.dart';
import '../../../domain/models/sync_merge_models.dart';
import '../../../domain/repositories/sync_merge_repository.dart'
    show SyncMergeFailure;
import '../../../domain/models/vault_custom_field.dart';
import '../../../domain/repositories/database_sync_repository.dart';
import '../../../domain/models/vault_entry.dart';
import '../../../domain/models/vault_group.dart';
import '../../../domain/models/vault_snapshot.dart';
import '../../../domain/services/url_field_keys.dart';
import '../../../domain/services/vault_health_service.dart';
import '../../../domain/usecases/link_database_to_remote_usecase.dart';
import '../../../domain/usecases/sync_database_now_usecase.dart';
import '../../coordinators/android_autofill_save_coordinator.dart';
import '../../coordinators/apple_autofill_v2_coordinator.dart';
import '../../coordinators/duplicate_merge_coordinator.dart';
import '../../coordinators/entry_history_coordinator.dart';
import '../../coordinators/passkey_coordinator.dart';
import '../../coordinators/pending_passkey_adoption_coordinator.dart';
import '../../coordinators/session_secret_holder.dart';
import '../../coordinators/sync_merge_coordinator.dart';
import '../../utils/cloud_storage_error_presentation.dart';
import '../../utils/sync_provider_presentation.dart';
import 'vault_event.dart';
import 'vault_state.dart';

/// Appended to a duplicated record's title.
///
/// A suffix rather than a `Copy of ` prefix so the copy sorts next to its
/// original in a title-ordered list, which is where the user is looking when
/// they duplicate something.
const kDuplicateTitleSuffix = ' copy';

/// Shown on a waiting item, and as a message, when its answer could not be
/// written.
const kPendingSaveFailed = "Couldn't save. Nothing was changed.";
const kAnswerRefusedWhileSaving =
    'Another change is being saved. Try again in a moment.';
const _kCaptureDiscarded = 'Not saved. The credential was discarded.';
const _kCaptureRefused =
    'Not saved. This password contains text in braces, such as {TITLE}, that '
    'KeePass apps replace when they copy or type it. Choose another password '
    'on the site, then save it.';
const _kCaptureEntryGone =
    'That record is no longer in your vault. Nothing was changed: the login '
    'is still waiting, to save as a new one.';

String _authorizationRequiredMessage(String providerId) =>
    _providerErrorMessage(
      providerId,
      const CloudStorageException(CloudStorageErrorCode.authorizationRequired),
      google:
          'Google authorization expired. Reconnect Google Drive to continue.',
    );

/// [google] for Google Drive (and for an unknown provider, which shows as
/// Google Drive), else what [cloudErrorMessage] says.
String _providerErrorMessage(
  String providerId,
  Object error, {
  required String google,
  bool creating = false,
}) {
  final provider = syncProviderById(providerId);
  return provider.id == googleDriveProviderId
      ? google
      : cloudErrorMessage(error, provider, creating: creating);
}

class VaultBloc extends Bloc<VaultEvent, VaultState> {
  VaultBloc({
    required String databasePath,
    required this.getSelectedKeyFilePath,
    required this.sessionSecretHolder,
    required this.vaultKdbxService,
    required this.vaultCsvImportService,
    required this.vaultDuplicateService,
    required this.databaseSyncRepository,
    required this.linkDatabaseToRemote,
    required this.syncDatabaseNow,
    this.appleAutofillV2Coordinator = const NoopAppleAutofillV2Coordinator(),
    this.androidAutofillSaveCoordinator,
    this.vaultHealthService = const VaultHealthService(),
    this.folderExpansionPreferences,
    this.syncMergeCoordinator,
    this.entryHistoryCoordinator,
    this.duplicateMergeCoordinator,
    this.passkeyCoordinator,
    this.pendingPasskeyAdoptionCoordinator,
    this.resolveDatabaseId,
    this.resolveDisplayName,
    this.now = DateTime.now,
  }) : super(VaultState.initial(databasePath: databasePath)) {
    on<InitializeVault>(_onInitializeVault);
    on<RefreshVault>(_onRefreshVault);
    on<UpdateVaultSearchQuery>(
      _onUpdateVaultSearchQuery,
      transformer: (events, mapper) => events
          .debounce(const Duration(milliseconds: 300))
          .distinct((previous, next) => previous.query == next.query)
          .switchMap(mapper),
    );
    on<ClearVaultSearchQuery>(_onClearVaultSearchQuery);
    on<SetVaultSort>(_onSetVaultSort);
    on<LoadRecycleBinEntries>(_onLoadRecycleBinEntries);
    on<OpenGroup>(_onOpenGroup);
    on<SelectVaultFolder>(_onSelectVaultFolder);
    on<SetVaultFolderExpanded>(_onSetVaultFolderExpanded);
    on<OpenParentGroup>(_onOpenParentGroup);
    on<CreateVaultEntry>(_onCreateVaultEntry);
    on<UpdateVaultEntry>(_onUpdateVaultEntry);
    on<DeleteVaultEntry>(_onDeleteVaultEntry);
    on<MoveVaultEntry>(_onMoveVaultEntry);
    on<DuplicateVaultEntry>(_onDuplicateVaultEntry);
    on<CreateVaultGroup>(_onCreateVaultGroup);
    on<RenameVaultGroup>(_onRenameVaultGroup);
    on<DeleteVaultGroup>(_onDeleteVaultGroup);
    on<MoveVaultGroup>(_onMoveVaultGroup);
    on<OpenRecycleBin>(_onOpenRecycleBin);
    on<CloseRecycleBin>(_onCloseRecycleBin);
    on<RestoreVaultEntry>(_onRestoreVaultEntry);
    on<RestoreVaultGroup>(_onRestoreVaultGroup);
    on<DeleteVaultEntryPermanently>(_onDeleteVaultEntryPermanently);
    on<DeleteVaultGroupPermanently>(_onDeleteVaultGroupPermanently);
    on<EmptyRecycleBin>(_onEmptyRecycleBin);
    on<ReportVaultActionAbandoned>(_onReportVaultActionAbandoned);
    on<ClearVaultError>(_onClearVaultError);
    on<ExportVaultAttachment>(_onExportVaultAttachment);
    on<ImportVaultEntriesFromCsv>(_onImportVaultEntriesFromCsv);
    on<ClearVaultInfo>(_onClearVaultInfo);
    on<CloudConnectStarted>(_onCloudConnectStarted);
    on<CloudConnectSucceeded>(_onCloudConnectSucceeded);
    on<CloudConnectFailed>(_onCloudConnectFailed);
    on<CloudReconnectSucceeded>(_onCloudReconnectSucceeded);
    on<CloudReconnectFailed>(_onCloudReconnectFailed);
    on<CloudProviderSelected>(_onCloudProviderSelected);
    on<DisconnectCloudAccount>(_onDisconnectCloudAccount);
    on<LinkCurrentDatabaseToDrive>(_onLinkCurrentDatabaseToDrive);
    on<SyncCurrentDatabaseNow>(_onSyncCurrentDatabaseNow);
    on<ToggleCurrentDatabaseAutoSync>(_onToggleCurrentDatabaseAutoSync);
    on<ClearVaultSyncFeedback>(_onClearVaultSyncFeedback);
    on<BackgroundDriveSync>(_onBackgroundDriveSync);
    on<StartSyncMergeReview>(_onStartSyncMergeReview);
    on<UpdateSyncMergeDecision>(_onUpdateSyncMergeDecision);
    on<ApplySyncMergeShortcut>(_onApplySyncMergeShortcut);
    on<CommitSyncMerge>(_onCommitSyncMerge);
    on<CancelSyncMerge>(_onCancelSyncMerge);
    on<ClearSyncMergeOutcome>(_onClearSyncMergeOutcome);
    on<RefreshAppleAutofillPendingAssociations>(
      _onRefreshAppleAutofillPendingAssociations,
    );
    on<ConfirmAppleAutofillPendingAssociation>(
      _onConfirmAppleAutofillPendingAssociation,
    );
    on<RejectAppleAutofillPendingAssociation>(
      _onRejectAppleAutofillPendingAssociation,
    );
    on<CheckAndroidAutofillCapture>(_onCheckAndroidAutofillCapture);
    on<ConfirmAndroidAutofillCapture>(_onConfirmAndroidAutofillCapture);
    on<DeclineAndroidAutofillCapture>(_onDeclineAndroidAutofillCapture);
    on<DropAndroidAutofillCapture>(_onDropAndroidAutofillCapture);
    _droppedCaptures = androidAutofillSaveCoordinator?.dropped.listen((token) {
      if (!isClosed) add(DropAndroidAutofillCapture(token));
    });
    on<ReportPendingSaveFailed>((event, emit) => _markFailed(emit, event.id));
    on<LoadEntryHistory>(_onLoadEntryHistory);
    on<ClearEntryHistory>(_onClearEntryHistory);
    on<RestoreEntryRevision>(_onRestoreEntryRevision);
    on<DeleteEntryRevision>(_onDeleteEntryRevision);
    on<ClearEntryHistoryInFile>(_onClearEntryHistoryInFile);
    on<DeletePasskey>(_onDeletePasskey);
    on<AdoptPendingPasskeys>(_onAdoptPendingPasskeys);
    on<ResolvePasskeyClash>(_onResolvePasskeyClash);
    on<MovePendingPasskeyToThisVault>(_onMovePendingPasskey);
    on<DiscardPendingPasskey>(_onDiscardPendingPasskey);
    on<LoadDuplicates>(_onLoadDuplicates);
    on<DeleteDuplicateEntry>(_onDeleteDuplicateEntry);
    on<MergeDuplicateEntries>(_onMergeDuplicateEntries);
    on<ClearCsvImportOutcome>(_onClearCsvImportOutcome);
    on<UnlinkCurrentDatabaseFromDrive>(_onUnlinkCurrentDatabaseFromDrive);
    on<LoadRemoteFiles>(
      _onLoadRemoteFiles,
      transformer: (events, mapper) => events
          .debounce(const Duration(milliseconds: 300))
          // Not only the previous event's provider: the list may have been
          // cleared since, by the choice of another one.
          .distinct(
            (previous, next) =>
                previous.query?.trim() == next.query?.trim() &&
                next.providerId == _listedProviderId,
          )
          .switchMap(mapper),
    );
  }

  final Future<String?> Function() getSelectedKeyFilePath;

  /// spec-011 FR-1: the session secret comes from the coordinator-owned
  /// in-memory holder, never from `SecureDataSource`. Not part of any
  /// state/props and never logged (constitution principle I).
  final SessionSecretHolder sessionSecretHolder;
  final VaultKdbxService vaultKdbxService;

  /// spec-016 US3. Absent on every platform but Android, where nothing ever
  /// captures a submitted credential.
  final AndroidAutofillSaveCoordinator? androidAutofillSaveCoordinator;
  final VaultCsvImportService vaultCsvImportService;
  final VaultDuplicateService vaultDuplicateService;
  final DatabaseSyncRepository databaseSyncRepository;
  final LinkDatabaseToRemoteUseCase linkDatabaseToRemote;
  final SyncDatabaseNowUseCase syncDatabaseNow;

  /// spec-008 T505: every merge command is forwarded here. Null in hosts and
  /// tests that never merge — the events then report a precondition failure.
  final SyncMergeCoordinator? syncMergeCoordinator;

  /// spec 017: restore and clear sequencing. Null only in tests that never
  /// touch the history.
  final EntryHistoryCoordinator? entryHistoryCoordinator;

  /// spec 023 T207 — writes the pre-merge backup before a duplicate merge.
  final DuplicateMergeCoordinator? duplicateMergeCoordinator;

  /// spec 023: dated backup + delete sequencing for passkeys. Null only in
  /// tests that never delete one.
  final PasskeyCoordinator? passkeyCoordinator;

  /// Passkeys-all-platforms T014: adopts passkeys queued by an autofill
  /// surface. Null where the queue does not exist (and in tests that never
  /// adopt): every adoption event is then a no-op.
  final PendingPasskeyAdoptionCoordinator? pendingPasskeyAdoptionCoordinator;

  // In-memory, per bloc (one unlocked session): records whose queue copy
  // could not be removed, reported once.
  final Set<String> _reportedPasskeyResolveFailures = {};

  /// Maps the open database path to its registry id, the only identity the
  /// merge port accepts. Kept as a callback so this BLoC holds no registry.
  final Future<String?> Function(String databasePath)? resolveDatabaseId;

  /// spec 014 FR-3: maps the open database path to the human-readable name
  /// held in the registry — the file on disk is an opaque identifier on
  /// mobile. A callback for the same reason as [resolveDatabaseId]: this
  /// BLoC holds no registry.
  final Future<String?> Function(String databasePath)? resolveDisplayName;
  final AppleAutofillV2CoordinatorContract appleAutofillV2Coordinator;
  final VaultHealthService vaultHealthService;

  /// spec-019 FR-006g — where the folder expansion set is remembered between
  /// unlocks. Null in tests and in any host that has no preferences: expansion
  /// then behaves exactly as it did before spec 019, in memory only.
  final SharedPreferences? folderExpansionPreferences;

  /// Injected clock (spec-005 non-negotiable): the health report's "old"
  /// category must never call `DateTime.now()` directly, so tests can pass
  /// a fixed `now` and get a deterministic score.
  final DateTime Function() now;

  // Cached copy of the session secret: it survives a holder clear and is
  // only safe because lock/switch dispose this bloc (spec-011 tester note).
  String _password = '';
  StreamSubscription<String>? _droppedCaptures;

  /// A listed capture went away unanswered: an answer still on screen is told.
  /// Captures that expired while their prompt or card was up.
  final Set<String> _droppedCaptureTokens = {};
  String? _keyFilePath;
  String? _lastRegularGroupId;
  Timer? _autoSyncDebounce;

  /// The provider of the last [LoadRemoteFiles], null once another is active.
  String? _listedProviderId;

  bool _sessionEnded = false;
  int _runningHandlers = 0;

  /// The handlers with a write under way. [_safeEmit] keeps `isSaving` true
  /// until the last of them clears it: nobody ends another one's write.
  final Set<Emitter<VaultState>> _savers = {};

  bool _saving(Emitter<VaultState> emit) {
    _savers.add(emit);
    return true;
  }

  /// An answer given while another write runs is not taken: says so, and the
  /// item keeps waiting.
  bool _refusedWhileSaving(Emitter<VaultState> emit) {
    if (!state.isSaving) return false;
    _safeEmit(emit, state.copyWith(infoMessage: kAnswerRefusedWhileSaving));
    return true;
  }

  /// A capture check asked for during a write, to repeat when it ends.
  bool _captureCheckDeferred = false;

  /// Lock or close: no event is handled and nothing is published from here on.
  ///
  /// `close` cannot do this: the shell stays mounted while the macOS window is
  /// hidden, and `add` on a closed bloc throws. A handler already running
  /// finishes (a save must not be cut in half, nor see a blank password), and
  /// the secrets and the decrypted state are dropped when the last one does.
  void endSession() {
    _sessionEnded = true;
    _autoSyncDebounce?.cancel();
    _dropSessionIfIdle();
  }

  void _dropSessionIfIdle() {
    if (!_sessionEnded || _runningHandlers > 0) return;
    _password = '';
    _keyFilePath = null;
    if (isClosed) return;
    // Outside a handler there is no `Emitter`; `initial` carries no vault data.
    // ignore: invalid_use_of_visible_for_testing_member
    emit(VaultState.initial(databasePath: state.databasePath));
  }

  /// Every handler is counted here, so [endSession] has one gate for all of
  /// them.
  @override
  void on<E extends VaultEvent>(
    EventHandler<E, VaultState> handler, {
    EventTransformer<E>? transformer,
  }) {
    super.on<E>((event, emit) async {
      if (_sessionEnded) return;
      _runningHandlers++;
      try {
        await handler(event, emit);
      } finally {
        _runningHandlers--;
        // An uncaught error: nothing else would end its write.
        if (_savers.remove(emit)) {
          _safeEmit(emit, state.copyWith(isSaving: false));
        }
        _dropSessionIfIdle();
      }
    }, transformer: transformer);
  }

  Future<void> _preloadDriveStateFromLocalMapping(
    Emitter<VaultState> emit,
  ) async {
    final mapping = await databaseSyncRepository.getMapping(state.databasePath);
    if (mapping != null) {
      _safeEmit(
        emit,
        _withProvider(mapping.providerId).copyWith(
          isDriveLinked: true,
          linkedRemoteFileName: mapping.remoteFileName,
          autoSyncEnabled: mapping.autoSyncEnabled,
          lastSyncAt: mapping.lastSyncAt,
          lastSyncedLocalChecksum: mapping.lastSyncedLocalChecksum,
          syncStatus: DatabaseSyncStatus.idle,
        ),
      );
    }
  }

  Future<void> _onInitializeVault(
    InitializeVault event,
    Emitter<VaultState> emit,
  ) async {
    _safeEmit(emit, state.copyWith(isLoading: true, clearError: true));
    try {
      // spec-011 FR-2: an absent session secret throws
      // (SessionSecretMissingError) and lands in the locked-state error
      // below — never a silent empty-string fallback.
      _password = sessionSecretHolder.read();
      _keyFilePath = await getSelectedKeyFilePath();
      await _loadDisplayName(emit);
      _restoreExpandedGroupIds(emit);
      await _preloadDriveStateFromLocalMapping(emit);
      await _reload(emit);
      await _loadRecycleBinEntries(emit, isInitialLoad: true);
      _computeDuplicates(emit);
      _computeHealth(emit);
      add(const BackgroundDriveSync());
      add(const AdoptPendingPasskeys());
    } catch (e, st) {
      logError('Failed to initialize vault.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          isLoading: false,
          errorMessage: 'Unable to load vault credentials.',
        ),
      );
    }
  }

  /// Best-effort: an unresolvable name leaves the state's basename fallback
  /// in place rather than failing the whole vault load.
  Future<void> _loadDisplayName(Emitter<VaultState> emit) async {
    final resolve = resolveDisplayName;
    if (resolve == null) return;
    try {
      final name = await resolve(state.databasePath);
      if (name != null && name.trim().isNotEmpty) {
        _safeEmit(emit, state.copyWith(displayName: name));
      }
    } catch (e, st) {
      logError('Failed resolving the database display name.', e, st);
    }
  }

  Future<void> _onRefreshVault(
    RefreshVault event,
    Emitter<VaultState> emit,
  ) async {
    _safeEmit(emit, state.copyWith(isLoading: true, clearError: true));
    await _reload(
      emit,
      currentGroupId: state.currentGroupId,
      keepLoadingFlag: false,
    );
    _scheduleAutoSync();
    await _loadRecycleBinEntries(emit, isInitialLoad: true);
    _computeDuplicates(emit);
    _computeHealth(emit);
  }

  Future<void> _onOpenRecycleBin(
    OpenRecycleBin event,
    Emitter<VaultState> emit,
  ) async {
    _safeEmit(emit, state.copyWith(isLoading: true, clearError: true));
    try {
      if (!state.isRecycleBinView) {
        _lastRegularGroupId = state.currentGroupId ?? state.rootGroupId;
      }

      final recycleBinGroupId = await vaultKdbxService.getRecycleBinGroupId(
        databasePath: state.databasePath,
        password: _password,
        keyFilePath: _keyFilePath,
      );

      if (recycleBinGroupId == null) {
        _safeEmit(
          emit,
          state.copyWith(
            isLoading: false,
            errorMessage: 'Recycle bin is empty and not created yet.',
          ),
        );
        return;
      }

      await _reload(
        emit,
        currentGroupId: recycleBinGroupId,
        keepLoadingFlag: false,
      );
      _safeEmit(emit, state.copyWith(isRecycleBinView: true, clearError: true));
    } catch (e, st) {
      logError('Failed opening recycle bin.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          isLoading: false,
          errorMessage: 'Unable to open recycle bin.',
        ),
      );
    }
  }

  void _onUpdateVaultSearchQuery(
    UpdateVaultSearchQuery event,
    Emitter<VaultState> emit,
  ) {
    final query = event.query;
    _safeEmit(
      emit,
      state.copyWith(
        searchQuery: query,
        visibleEntries: _computeVisibleEntries(
          entries: state.allEntries,
          searchQuery: query,
          sortBy: state.sortBy,
          folderIds: _folderFilterIds(
            state.currentGroupId,
            state.folderDescendantIds,
          ),
        ),
      ),
    );
  }

  void _onClearVaultSearchQuery(
    ClearVaultSearchQuery event,
    Emitter<VaultState> emit,
  ) {
    _safeEmit(
      emit,
      state.copyWith(
        searchQuery: '',
        visibleEntries: _computeVisibleEntries(
          entries: state.allEntries,
          searchQuery: '',
          sortBy: state.sortBy,
          folderIds: _folderFilterIds(
            state.currentGroupId,
            state.folderDescendantIds,
          ),
        ),
      ),
    );
  }

  void _onSetVaultSort(SetVaultSort event, Emitter<VaultState> emit) {
    _safeEmit(
      emit,
      state.copyWith(
        sortBy: event.sortBy,
        visibleEntries: _computeVisibleEntries(
          entries: state.allEntries,
          searchQuery: state.searchQuery,
          sortBy: event.sortBy,
          folderIds: _folderFilterIds(
            state.currentGroupId,
            state.folderDescendantIds,
          ),
        ),
      ),
    );
  }

  Future<void> _onLoadRecycleBinEntries(
    LoadRecycleBinEntries event,
    Emitter<VaultState> emit,
  ) async {
    await _loadRecycleBinEntries(emit);
  }

  Future<void> _onCloseRecycleBin(
    CloseRecycleBin event,
    Emitter<VaultState> emit,
  ) async {
    final fallback = _lastRegularGroupId ?? state.rootGroupId;
    _safeEmit(emit, state.copyWith(isLoading: true, clearError: true));
    await _reload(emit, currentGroupId: fallback, keepLoadingFlag: false);
    _safeEmit(emit, state.copyWith(isRecycleBinView: false, clearError: true));
  }

  Future<void> _onOpenGroup(OpenGroup event, Emitter<VaultState> emit) async {
    final normalizedExpanded = _normalizeExpandedGroupIds(
      groups: state.groups,
      rootGroupId: state.rootGroupId ?? '',
      currentGroupId: event.groupId,
      previousExpanded: state.expandedGroupIds,
    );

    _safeEmit(
      emit,
      state.copyWith(
        currentGroupId: event.groupId,
        expandedGroupIds: normalizedExpanded,
        visibleEntries: _computeVisibleEntries(
          entries: state.allEntries,
          searchQuery: state.searchQuery,
          sortBy: state.sortBy,
          folderIds: _folderFilterIds(event.groupId, state.folderDescendantIds),
        ),
        clearError: true,
      ),
    );
  }

  Future<void> _onOpenParentGroup(
    OpenParentGroup event,
    Emitter<VaultState> emit,
  ) async {
    final current = state.currentGroup;
    if (current?.parentId == null) {
      return;
    }

    final normalizedExpanded = _normalizeExpandedGroupIds(
      groups: state.groups,
      rootGroupId: state.rootGroupId ?? '',
      currentGroupId: current!.parentId!,
      previousExpanded: state.expandedGroupIds,
    );

    _safeEmit(
      emit,
      state.copyWith(
        currentGroupId: current.parentId,
        expandedGroupIds: normalizedExpanded,
        visibleEntries: _computeVisibleEntries(
          entries: state.allEntries,
          searchQuery: state.searchQuery,
          sortBy: state.sortBy,
          folderIds: _folderFilterIds(
            current.parentId,
            state.folderDescendantIds,
          ),
        ),
        clearError: true,
      ),
    );
  }

  /// spec-019 T009 — select a folder without navigating into it.
  ///
  /// Deliberately does not touch `expandedGroupIds`: in model 1a the chevron
  /// and the row are two different controls, and clicking a folder's name must
  /// not fold or unfold anything (FR-006f).
  void _onSelectVaultFolder(SelectVaultFolder event, Emitter<VaultState> emit) {
    final existingIds = state.groups.map((group) => group.id).toSet();
    if (!existingIds.contains(event.groupId)) {
      return;
    }

    _safeEmit(
      emit,
      state.copyWith(
        currentGroupId: event.groupId,
        visibleEntries: _computeVisibleEntries(
          entries: state.allEntries,
          searchQuery: state.searchQuery,
          sortBy: state.sortBy,
          folderIds: _folderFilterIds(event.groupId, state.folderDescendantIds),
        ),
        clearError: true,
      ),
    );
  }

  /// spec-019 T012 — set one folder's expansion and remember it.
  void _onSetVaultFolderExpanded(
    SetVaultFolderExpanded event,
    Emitter<VaultState> emit,
  ) {
    final existingIds = state.groups.map((group) => group.id).toSet();
    if (!existingIds.contains(event.groupId)) {
      return;
    }

    final expanded = state.expandedGroupIds.toSet();
    final changed = event.expanded
        ? expanded.add(event.groupId)
        : expanded.remove(event.groupId);
    if (!changed) {
      return;
    }

    final ids = expanded.toList()..sort();
    _safeEmit(emit, state.copyWith(expandedGroupIds: ids));
    unawaited(_persistExpandedGroupIds(ids));
  }

  /// The preferences key for this database.
  ///
  /// Hashed rather than the path itself: the key survives in plain text in the
  /// preferences store, and a vault's location on disk says more about its
  /// owner than a folder layout should. The hash is stable, which is all the
  /// key needs to be.
  String get _expandedGroupIdsKey =>
      'vault.folders.expanded.'
      '${sha256.convert(utf8.encode(state.databasePath))}';

  Future<void> _persistExpandedGroupIds(List<String> ids) async {
    final preferences = folderExpansionPreferences;
    if (preferences == null) {
      return;
    }
    try {
      await preferences.setStringList(_expandedGroupIdsKey, ids);
    } catch (e, st) {
      // A folder that forgets it was open is not worth failing an unlock over.
      logError('Failed to persist folder expansion.', e, st);
    }
  }

  /// spec-019 FR-006g — restore the folder shape this database was left in.
  ///
  /// Runs before the first load so the reload's own normalisation sees the
  /// restored set rather than an empty one.
  void _restoreExpandedGroupIds(Emitter<VaultState> emit) {
    final preferences = folderExpansionPreferences;
    if (preferences == null) {
      return;
    }
    final stored = preferences.getStringList(_expandedGroupIdsKey);
    if (stored == null || stored.isEmpty) {
      return;
    }
    _safeEmit(emit, state.copyWith(expandedGroupIds: List<String>.of(stored)));
  }

  Future<void> _onCreateVaultEntry(
    CreateVaultEntry event,
    Emitter<VaultState> emit,
  ) async {
    final currentGroupId = state.currentGroupId;
    if (currentGroupId == null) {
      event.onResult?.call(false);
      return;
    }

    _safeEmit(emit, state.copyWith(isSaving: _saving(emit), clearError: true));
    var written = false;
    try {
      final createdEntryId = await vaultKdbxService.createEntry(
        databasePath: state.databasePath,
        password: _password,
        keyFilePath: _keyFilePath,
        groupId: currentGroupId,
        title: event.title,
        username: event.username,
        entryPassword: event.password,
        url: event.url,
        notes: event.notes,
        customFields: event.customFields,
      );
      written = true;
      event.onResult?.call(true);
      for (final attachmentPath in event.attachmentPaths) {
        await vaultKdbxService.addAttachment(
          databasePath: state.databasePath,
          password: _password,
          keyFilePath: _keyFilePath,
          entryId: createdEntryId,
          filePath: attachmentPath,
        );
      }
      await _reload(
        emit,
        currentGroupId: currentGroupId,
        keepLoadingFlag: false,
      );
      _scheduleAutoSync();
    } catch (e, st) {
      logError('Failed creating vault entry.', e, st);
      if (!written) event.onResult?.call(false);
      _safeEmit(
        emit,
        state.copyWith(
          isSaving: false,
          errorMessage: 'Unable to create entry.',
        ),
      );
    }
  }

  Future<void> _onUpdateVaultEntry(
    UpdateVaultEntry event,
    Emitter<VaultState> emit,
  ) async {
    final question = state.pendingOverwrite;
    final isAnswer = event.answersOverwrite;
    var dropped = const <String>[];
    _safeEmit(
      emit,
      state.copyWith(
        isSaving: _saving(emit),
        clearError: true,
        clearPendingOverwrite: isAnswer,
      ),
    );
    var written = false;
    try {
      final replacedNewer = await vaultKdbxService.updateEntry(
        databasePath: state.databasePath,
        password: _password,
        keyFilePath: _keyFilePath,
        entryId: event.entryId,
        title: event.title,
        username: event.username,
        entryPassword: event.password,
        openedPassword: event.openedPassword,
        url: event.url,
        notes: event.notes,
        customFields: event.customFields,
        // The editor stages attachment changes; they land in the same write
        // as the fields, so a save is all or nothing.
        addedAttachmentPaths: event.attachmentPaths,
        removedAttachmentKeys: event.removedAttachmentKeys,
        rebase: !isAnswer
            ? null
            : (now) {
                final moved = event.rebasedOn(now);
                dropped = moved.dropped;
                return moved.fields;
              },
      );
      written = true;
      await _reload(
        emit,
        currentGroupId: state.currentGroupId,
        keepLoadingFlag: false,
      );
      await _loadRecycleBinEntries(emit, isInitialLoad: true);
      _scheduleAutoSync();
      if (replacedNewer || dropped.isNotEmpty) {
        _safeEmit(
          emit,
          state.copyWith(
            infoMessage: [
              if (replacedNewer)
                'The password had changed while you were editing. Yours is '
                    'saved, the other one is in the history.',
              if (dropped.isNotEmpty)
                'This entry was changed again before you answered. The later '
                    'changes were kept, and these from your first edit were '
                    'not saved: ${dropped.join(', ')}.',
            ].join(' '),
          ),
        );
      }
    } on NewerPasswordLost catch (e) {
      _safeEmit(
        emit,
        state.copyWith(
          isSaving: false,
          infoMessage: question == null || isAnswer
              ? null
              : 'An earlier edit was still waiting for your answer about its '
                    'password. This one takes its place, and the earlier one '
                    'was not saved.',
          pendingOverwrite: event.withPassword(
            event.password,
            opened: e.newerPassword,
            base:
                event.base ??
                state.allEntries
                    .where((entry) => entry.id == event.entryId)
                    .firstOrNull,
            removedFiles: event.base == null ? e.removedFiles : null,
          ),
        ),
      );
    } catch (e, st) {
      logError('Failed updating vault entry.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          isSaving: false,
          errorMessage: 'Unable to update entry.',
          // The question again, not the answer: "Keep" carries no typed
          // password.
          pendingOverwrite: isAnswer && !written ? question : null,
        ),
      );
    }
  }

  /// spec-019 C-04-05 — `Duplicate`.
  ///
  /// The copy lands in the source's own group, so it appears in the list the
  /// user is looking at, whatever folder that is.
  Future<void> _onDuplicateVaultEntry(
    DuplicateVaultEntry event,
    Emitter<VaultState> emit,
  ) async {
    _safeEmit(emit, state.copyWith(isSaving: _saving(emit), clearError: true));
    try {
      await vaultKdbxService.duplicateEntry(
        databasePath: state.databasePath,
        password: _password,
        keyFilePath: _keyFilePath,
        entryId: event.entryId,
        titleSuffix: kDuplicateTitleSuffix,
      );
      await _reload(
        emit,
        currentGroupId: state.currentGroupId,
        keepLoadingFlag: false,
      );
      _scheduleAutoSync();
    } catch (e, st) {
      logError('Failed duplicating vault entry.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          isSaving: false,
          errorMessage: 'Unable to duplicate record.',
        ),
      );
    }
  }

  Future<void> _onDeleteVaultEntry(
    DeleteVaultEntry event,
    Emitter<VaultState> emit,
  ) async {
    _safeEmit(emit, state.copyWith(isSaving: _saving(emit), clearError: true));
    try {
      await vaultKdbxService.deleteEntry(
        databasePath: state.databasePath,
        password: _password,
        keyFilePath: _keyFilePath,
        entryId: event.entryId,
      );
      await _reload(
        emit,
        currentGroupId: state.currentGroupId,
        keepLoadingFlag: false,
      );
      await _loadRecycleBinEntries(emit, isInitialLoad: true);
      _scheduleAutoSync();
    } catch (e, st) {
      logError('Failed deleting vault entry.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          isSaving: false,
          errorMessage: 'Unable to delete entry.',
        ),
      );
    }
  }

  Future<void> _onMoveVaultEntry(
    MoveVaultEntry event,
    Emitter<VaultState> emit,
  ) async {
    _safeEmit(emit, state.copyWith(isSaving: _saving(emit), clearError: true));
    try {
      await vaultKdbxService.moveEntry(
        databasePath: state.databasePath,
        password: _password,
        keyFilePath: _keyFilePath,
        entryId: event.entryId,
        targetGroupId: event.targetGroupId,
      );
      await _reload(
        emit,
        currentGroupId: state.currentGroupId,
        keepLoadingFlag: false,
      );
      _scheduleAutoSync();
    } catch (e, st) {
      logError('Failed moving vault entry.', e, st);
      _safeEmit(
        emit,
        state.copyWith(isSaving: false, errorMessage: 'Unable to move entry.'),
      );
    }
  }

  Future<void> _onCreateVaultGroup(
    CreateVaultGroup event,
    Emitter<VaultState> emit,
  ) async {
    final parentGroupId = event.parentGroupId ?? state.currentGroupId;
    if (parentGroupId == null) {
      return;
    }

    _safeEmit(emit, state.copyWith(isSaving: _saving(emit), clearError: true));
    try {
      await vaultKdbxService.createGroup(
        databasePath: state.databasePath,
        password: _password,
        keyFilePath: _keyFilePath,
        parentGroupId: parentGroupId,
        name: event.name,
      );
      await _reload(
        emit,
        currentGroupId: parentGroupId,
        keepLoadingFlag: false,
      );
      _scheduleAutoSync();
    } catch (e, st) {
      logError('Failed creating vault group.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          isSaving: false,
          errorMessage: 'Unable to create group.',
        ),
      );
    }
  }

  Future<void> _onRenameVaultGroup(
    RenameVaultGroup event,
    Emitter<VaultState> emit,
  ) async {
    _safeEmit(emit, state.copyWith(isSaving: _saving(emit), clearError: true));
    try {
      await vaultKdbxService.renameGroup(
        databasePath: state.databasePath,
        password: _password,
        keyFilePath: _keyFilePath,
        groupId: event.groupId,
        newName: event.newName,
      );
      await _reload(
        emit,
        currentGroupId: state.currentGroupId,
        keepLoadingFlag: false,
      );
      _scheduleAutoSync();
    } catch (e, st) {
      logError('Failed renaming vault group.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          isSaving: false,
          errorMessage: 'Unable to rename group.',
        ),
      );
    }
  }

  Future<void> _onDeleteVaultGroup(
    DeleteVaultGroup event,
    Emitter<VaultState> emit,
  ) async {
    _safeEmit(emit, state.copyWith(isSaving: _saving(emit), clearError: true));
    try {
      final deletedGroup = state.groups
          .where((group) => group.id == event.groupId)
          .firstOrNull;

      final isGroupEmpty = await vaultKdbxService.isGroupEmpty(
        databasePath: state.databasePath,
        password: _password,
        keyFilePath: _keyFilePath,
        groupId: event.groupId,
      );

      if (!isGroupEmpty) {
        _safeEmit(
          emit,
          state.copyWith(
            isSaving: false,
            errorMessage: 'Unable to delete: folder is not empty.',
          ),
        );
        return;
      }

      await vaultKdbxService.deleteGroup(
        databasePath: state.databasePath,
        password: _password,
        keyFilePath: _keyFilePath,
        groupId: event.groupId,
        permanently: true,
      );

      final fallbackGroupId = state.currentGroupId == event.groupId
          ? deletedGroup?.parentId ?? state.rootGroupId
          : state.currentGroupId;

      await _reload(
        emit,
        currentGroupId: fallbackGroupId,
        keepLoadingFlag: false,
      );
      _scheduleAutoSync();
    } catch (e, st) {
      logError('Failed deleting vault group.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          isSaving: false,
          errorMessage: 'Unable to delete group.',
        ),
      );
    }
  }

  Future<void> _onMoveVaultGroup(
    MoveVaultGroup event,
    Emitter<VaultState> emit,
  ) async {
    _safeEmit(emit, state.copyWith(isSaving: _saving(emit), clearError: true));
    try {
      await vaultKdbxService.moveGroup(
        databasePath: state.databasePath,
        password: _password,
        keyFilePath: _keyFilePath,
        groupId: event.groupId,
        targetGroupId: event.targetGroupId,
      );
      await _reload(
        emit,
        currentGroupId: state.currentGroupId,
        keepLoadingFlag: false,
      );
      await _loadRecycleBinEntries(emit, isInitialLoad: true);
      _scheduleAutoSync();
    } catch (e, st) {
      logError('Failed moving vault group.', e, st);
      _safeEmit(
        emit,
        state.copyWith(isSaving: false, errorMessage: 'Unable to move group.'),
      );
    }
  }

  Future<void> _onRestoreVaultEntry(
    RestoreVaultEntry event,
    Emitter<VaultState> emit,
  ) async {
    _safeEmit(emit, state.copyWith(isSaving: _saving(emit), clearError: true));
    try {
      await vaultKdbxService.restoreEntryFromRecycleBin(
        databasePath: state.databasePath,
        password: _password,
        keyFilePath: _keyFilePath,
        entryId: event.entryId,
      );
      await _reload(
        emit,
        currentGroupId: state.currentGroupId,
        keepLoadingFlag: false,
      );
      await _loadRecycleBinEntries(emit, isInitialLoad: true);
      _scheduleAutoSync();
    } catch (e, st) {
      logError('Failed restoring vault entry from recycle bin.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          isSaving: false,
          errorMessage: 'Unable to restore record.',
        ),
      );
    }
  }

  Future<void> _onRestoreVaultGroup(
    RestoreVaultGroup event,
    Emitter<VaultState> emit,
  ) async {
    _safeEmit(emit, state.copyWith(isSaving: _saving(emit), clearError: true));
    try {
      await vaultKdbxService.restoreGroupFromRecycleBin(
        databasePath: state.databasePath,
        password: _password,
        keyFilePath: _keyFilePath,
        groupId: event.groupId,
      );
      await _reload(
        emit,
        currentGroupId: state.currentGroupId,
        keepLoadingFlag: false,
      );
      await _loadRecycleBinEntries(emit, isInitialLoad: true);
      _scheduleAutoSync();
    } catch (e, st) {
      logError('Failed restoring vault group from recycle bin.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          isSaving: false,
          errorMessage: 'Unable to restore folder.',
        ),
      );
    }
  }

  Future<void> _onDeleteVaultEntryPermanently(
    DeleteVaultEntryPermanently event,
    Emitter<VaultState> emit,
  ) async {
    _safeEmit(emit, state.copyWith(isSaving: _saving(emit), clearError: true));
    try {
      await vaultKdbxService.deleteEntryPermanently(
        databasePath: state.databasePath,
        password: _password,
        keyFilePath: _keyFilePath,
        entryId: event.entryId,
      );
      await _reload(
        emit,
        currentGroupId: state.currentGroupId,
        keepLoadingFlag: false,
      );
      await _loadRecycleBinEntries(emit, isInitialLoad: true);
      _scheduleAutoSync();
    } catch (e, st) {
      logError('Failed permanently deleting vault entry.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          isSaving: false,
          errorMessage: 'Unable to permanently delete record.',
        ),
      );
    }
  }

  Future<void> _onDeleteVaultGroupPermanently(
    DeleteVaultGroupPermanently event,
    Emitter<VaultState> emit,
  ) async {
    _safeEmit(emit, state.copyWith(isSaving: _saving(emit), clearError: true));
    try {
      await vaultKdbxService.deleteGroupPermanently(
        databasePath: state.databasePath,
        password: _password,
        keyFilePath: _keyFilePath,
        groupId: event.groupId,
      );
      await _reload(
        emit,
        currentGroupId: state.currentGroupId,
        keepLoadingFlag: false,
      );
      await _loadRecycleBinEntries(emit, isInitialLoad: true);
      _scheduleAutoSync();
    } catch (e, st) {
      logError('Failed permanently deleting vault group.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          isSaving: false,
          errorMessage: 'Unable to permanently delete folder.',
        ),
      );
    }
  }

  Future<void> _onEmptyRecycleBin(
    EmptyRecycleBin event,
    Emitter<VaultState> emit,
  ) async {
    _safeEmit(emit, state.copyWith(isSaving: _saving(emit), clearError: true));
    try {
      await vaultKdbxService.emptyRecycleBin(
        databasePath: state.databasePath,
        password: _password,
        keyFilePath: _keyFilePath,
      );
      await _reload(
        emit,
        currentGroupId: state.currentGroupId,
        keepLoadingFlag: false,
      );
      await _loadRecycleBinEntries(emit, isInitialLoad: true);
      _scheduleAutoSync();
    } catch (e, st) {
      logError('Failed emptying recycle bin.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          isSaving: false,
          errorMessage: 'Unable to empty recycle bin.',
        ),
      );
    }
  }

  Future<void> _reload(
    Emitter<VaultState> emit, {
    String? currentGroupId,
    bool keepLoadingFlag = true,
  }) async {
    if (_sessionEnded) return;
    try {
      final VaultSnapshot snapshot = await vaultKdbxService.loadVault(
        databasePath: state.databasePath,
        password: _password,
        keyFilePath: _keyFilePath,
        currentGroupId: currentGroupId ?? state.currentGroupId,
      );
      // Locked while reading: publishing now would undo the lock's clear.
      if (_sessionEnded) return;

      final normalizedExpanded = _normalizeExpandedGroupIds(
        groups: snapshot.groups,
        rootGroupId: snapshot.rootGroupId,
        currentGroupId: snapshot.currentGroupId,
        previousExpanded: state.expandedGroupIds,
      );

      // spec-019 T007: the one place `allEntries` and `groups` change is the
      // one place the folder aggregates are recomputed.
      final aggregates = _computeFolderAggregates(
        groups: snapshot.groups,
        allEntries: snapshot.allEntries,
      );

      _safeEmit(
        emit,
        state.copyWith(
          isLoading: false,
          isSaving: false,
          rootGroupId: snapshot.rootGroupId,
          currentGroupId: snapshot.currentGroupId,
          groups: snapshot.groups,
          entries: snapshot.entries,
          allEntries: snapshot.allEntries,
          encryption: snapshot.encryption,
          visibleEntries: _computeVisibleEntries(
            entries: snapshot.allEntries,
            searchQuery: state.searchQuery,
            sortBy: state.sortBy,
            folderIds: _folderFilterIds(
              snapshot.currentGroupId,
              aggregates.descendants,
            ),
          ),
          expandedGroupIds: normalizedExpanded,
          folderCounts: aggregates.counts,
          folderDescendantIds: aggregates.descendants,
          clearSyncReloadPending: true,
          clearError: true,
          clearInfo: true,
        ),
      );
      await appleAutofillV2Coordinator.publishVault(
        databasePath: state.databasePath,
        entries: snapshot.allEntries,
      );
      await _refreshAppleAutofillPendingAssociations(emit);
    } catch (e, st) {
      logError('Failed loading vault data.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          isLoading: false,
          isSaving: false,
          errorMessage: 'Unable to load vault content.',
        ),
      );
    }

    if (!keepLoadingFlag && state.isLoading) {
      _safeEmit(emit, state.copyWith(isLoading: false));
    }
  }

  Future<void> _onCheckAndroidAutofillCapture(
    CheckAndroidAutofillCapture event,
    Emitter<VaultState> emit,
  ) async {
    final coordinator = androidAutofillSaveCoordinator;
    if (coordinator == null) return;
    // Never mid-write: [_safeEmit] asks again when it ends.
    if (state.isSaving) {
      _captureCheckDeferred = true;
      return;
    }

    final List<AndroidAutofillPendingSave> pending;
    try {
      pending = await coordinator.takePendingSave(entries: state.allEntries);
    } on AndroidAutofillCaptureExpired {
      _safeEmit(
        emit,
        state.copyWith(
          pendingAndroidAutofillSaves: const [],
          infoMessage:
              'The password to save has expired. Submit the form again to '
              'save it.',
          clearError: true,
        ),
      );
      return;
    }
    _safeEmit(
      emit,
      state.copyWith(
        // Answered or expired while this one was reading.
        pendingAndroidAutofillSaves: [
          for (final save in pending)
            if (coordinator.holds(save.capture.token)) save,
        ],
      ),
    );
  }

  List<AndroidAutofillPendingSave> _withoutCapture(String token) => [
    for (final save in state.pendingAndroidAutofillSaves)
      if (save.capture.token != token) save,
  ];

  AndroidAutofillPendingSave? _pendingCapture(String token) => state
      .pendingAndroidAutofillSaves
      .where((save) => save.capture.token == token)
      .firstOrNull;

  void _onDropAndroidAutofillCapture(
    DropAndroidAutofillCapture event,
    Emitter<VaultState> emit,
  ) {
    // Mid-write the capture is not in state; the write reports for itself.
    if (_pendingCapture(event.token) == null) return;
    _droppedCaptureTokens.add(event.token);
    _safeEmit(
      emit,
      state.copyWith(pendingAndroidAutofillSaves: _withoutCapture(event.token)),
    );
  }

  void _markFailed(Emitter<VaultState> emit, String id) {
    _safeEmit(
      emit,
      state.copyWith(pendingFailedIds: {...state.pendingFailedIds, id}),
    );
  }

  Set<String> _withoutFailed(String id) => {
    for (final failed in state.pendingFailedIds)
      if (failed != id) failed,
  };

  Future<void> _onConfirmAndroidAutofillCapture(
    ConfirmAndroidAutofillCapture event,
    Emitter<VaultState> emit,
  ) async {
    final coordinator = androidAutofillSaveCoordinator;
    final pending = _pendingCapture(event.token);
    if (coordinator == null || _refusedWhileSaving(emit)) return;
    if (pending == null) {
      // Expired while its prompt was up.
      if (_droppedCaptureTokens.remove(event.token)) {
        _safeEmit(emit, state.copyWith(errorMessage: _kCaptureDiscarded));
      }
      return;
    }

    // The pending save is cleared here, before the write, not after it: the
    // reload below emits intermediate states, and any one of them still holding
    // a pending save re-opens the confirmation the user just answered.
    _safeEmit(
      emit,
      state.copyWith(
        isSaving: _saving(emit),
        pendingAndroidAutofillSaves: _withoutCapture(event.token),
        clearError: true,
        clearInfo: true,
        pendingFailedIds: _withoutFailed(pending.capture.token),
      ),
    );
    final result = await coordinator.confirm(
      pending: pending,
      databasePath: state.databasePath,
      keyFilePath: _keyFilePath,
      groupId: state.rootGroupId ?? state.currentGroupId ?? '',
    );

    switch (result.status) {
      case AndroidAutofillSaveStatus.created:
      case AndroidAutofillSaveStatus.updated:
        await _reload(
          emit,
          currentGroupId: state.currentGroupId,
          keepLoadingFlag: false,
        );
        _scheduleAutoSync();
        _safeEmit(
          emit,
          state.copyWith(
            isSaving: false,
            infoMessage: result.status == AndroidAutofillSaveStatus.created
                ? 'Saved to your vault.'
                : 'Password updated in your vault.',
            clearError: true,
          ),
        );
      case AndroidAutofillSaveStatus.entryGone:
        // The check below offers it again, as a new login: that needs the
        // entries as they are now.
        await _reload(
          emit,
          currentGroupId: state.currentGroupId,
          keepLoadingFlag: false,
        );
        _safeEmit(
          emit,
          state.copyWith(isSaving: false, errorMessage: _kCaptureEntryGone),
        );
      case AndroidAutofillSaveStatus.failed
          when !coordinator.holds(pending.capture.token):
        _safeEmit(
          emit,
          state.copyWith(isSaving: false, errorMessage: _kCaptureDiscarded),
        );
      case AndroidAutofillSaveStatus.failed:
        // Still waiting.
        _safeEmit(
          emit,
          state.copyWith(
            isSaving: false,
            pendingAndroidAutofillSaves: [
              pending,
              ..._withoutCapture(pending.capture.token),
            ],
            pendingFailedIds: {
              ...state.pendingFailedIds,
              pending.capture.token,
            },
            errorMessage: kPendingSaveFailed,
          ),
        );
      case AndroidAutofillSaveStatus.refused:
        _safeEmit(
          emit,
          state.copyWith(isSaving: false, errorMessage: _kCaptureRefused),
        );
      case AndroidAutofillSaveStatus.notSaved:
        _safeEmit(
          emit,
          state.copyWith(isSaving: false, errorMessage: _kCaptureDiscarded),
        );
    }
    if (!isClosed) add(const CheckAndroidAutofillCapture());
  }

  /// The user's explicit "Discard": remembered, so the same submission is not
  /// offered again (FR-011).
  Future<void> _onDeclineAndroidAutofillCapture(
    DeclineAndroidAutofillCapture event,
    Emitter<VaultState> emit,
  ) async {
    final coordinator = androidAutofillSaveCoordinator;
    final pending = _pendingCapture(event.token);
    if (coordinator == null || pending == null || _refusedWhileSaving(emit)) {
      return;
    }

    // Cleared first, for the same reason as the confirm path.
    _safeEmit(
      emit,
      state.copyWith(
        pendingAndroidAutofillSaves: _withoutCapture(event.token),
        clearError: true,
      ),
    );
    await coordinator.decline(pending);
    add(const CheckAndroidAutofillCapture());
  }

  Future<void> _onRefreshAppleAutofillPendingAssociations(
    RefreshAppleAutofillPendingAssociations event,
    Emitter<VaultState> emit,
  ) async {
    await _refreshAppleAutofillPendingAssociations(emit);
  }

  Future<void> _onConfirmAppleAutofillPendingAssociation(
    ConfirmAppleAutofillPendingAssociation event,
    Emitter<VaultState> emit,
  ) async {
    // One write at a time: two links on one record would each be built from
    // the record as it was, and the second would drop the first.
    if (_refusedWhileSaving(emit)) return;
    final pending = state.pendingAppleAutofillAssociations
        .where((association) => association.id == event.id)
        .firstOrNull;
    if (pending == null) {
      await _refreshAppleAutofillPendingAssociations(emit);
      return;
    }

    final entry = state.allEntries
        .where((candidate) => candidate.id == pending.entryId)
        .firstOrNull;
    if (entry == null) {
      await appleAutofillV2Coordinator.clearPendingAssociations(
        ids: [event.id],
      );
      await _refreshAppleAutofillPendingAssociations(emit);
      _safeEmit(
        emit,
        state.copyWith(
          infoMessage: 'AutoFill association skipped.',
          clearError: true,
        ),
      );
      return;
    }

    final target = _normalizeAppleAutofillAssociationTarget(
      type: pending.serviceIdentifierType,
      value: pending.serviceIdentifierValue,
    );
    if (target == null) {
      _safeEmit(
        emit,
        state.copyWith(
          errorMessage: kPendingSaveFailed,
          pendingFailedIds: {...state.pendingFailedIds, event.id},
        ),
      );
      return;
    }

    _safeEmit(
      emit,
      state.copyWith(
        isSaving: _saving(emit),
        clearError: true,
        clearInfo: true,
        pendingFailedIds: _withoutFailed(event.id),
      ),
    );
    try {
      // Built from the entry in the file, not the one on screen: that one may
      // be behind a sync or another write.
      var alreadyLinked = false;
      final found = await vaultKdbxService.patchEntry(
        databasePath: state.databasePath,
        password: _password,
        keyFilePath: _keyFilePath,
        entryId: entry.id,
        change: (current) {
          final update = _buildAppleAutofillAssociationUpdate(
            entry: current,
            target: target,
          );
          alreadyLinked = !update.needsUpdate;
          return alreadyLinked
              ? null
              : (
                  password: null,
                  url: update.url,
                  customFields: update.customFields,
                );
        },
      );
      await appleAutofillV2Coordinator.clearPendingAssociations(
        ids: [event.id],
      );
      await _reload(
        emit,
        currentGroupId: state.currentGroupId,
        keepLoadingFlag: false,
      );
      await _loadRecycleBinEntries(emit, isInitialLoad: true);
      if (found && !alreadyLinked) _scheduleAutoSync();
      _safeEmit(
        emit,
        state.copyWith(
          infoMessage: !found
              ? 'AutoFill association skipped.'
              : alreadyLinked
              ? 'AutoFill association already exists.'
              : 'AutoFill association added.',
          clearError: true,
        ),
      );
    } catch (e, st) {
      logError('Failed confirming AutoFill association.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          isSaving: false,
          errorMessage: kPendingSaveFailed,
          pendingFailedIds: {...state.pendingFailedIds, event.id},
        ),
      );
    }
  }

  Future<void> _onRejectAppleAutofillPendingAssociation(
    RejectAppleAutofillPendingAssociation event,
    Emitter<VaultState> emit,
  ) async {
    if (_refusedWhileSaving(emit)) return;
    await appleAutofillV2Coordinator.clearPendingAssociations(ids: [event.id]);
    await _refreshAppleAutofillPendingAssociations(emit);
  }

  Future<void> _refreshAppleAutofillPendingAssociations(
    Emitter<VaultState> emit,
  ) async {
    var pending = await appleAutofillV2Coordinator.readPendingAssociations(
      databasePath: state.databasePath,
    );
    // Queued for an entry that has since gone: nothing to link it to. Only a
    // loaded vault can tell.
    if (state.rootGroupId != null && pending.isNotEmpty) {
      final entryIds = {for (final entry in state.allEntries) entry.id};
      final orphaned = [
        for (final association in pending)
          if (!entryIds.contains(association.entryId)) association.id,
      ];
      if (orphaned.isNotEmpty) {
        await appleAutofillV2Coordinator.clearPendingAssociations(
          ids: orphaned,
        );
        pending = pending
            .where((association) => entryIds.contains(association.entryId))
            .toList(growable: false);
      }
    }
    _safeEmit(emit, state.copyWith(pendingAppleAutofillAssociations: pending));
  }

  Future<void> _loadRecycleBinEntries(
    Emitter<VaultState> emit, {
    bool isInitialLoad = false,
  }) async {
    if (!isInitialLoad) {
      _safeEmit(
        emit,
        state.copyWith(isRecycleBinLoading: true, clearError: true),
      );
    }

    try {
      final recycleBinEntries = await vaultKdbxService.loadRecycleBinEntries(
        databasePath: state.databasePath,
        password: _password,
        keyFilePath: _keyFilePath,
      );
      _safeEmit(
        emit,
        state.copyWith(
          recycleBinEntries: recycleBinEntries,
          isRecycleBinLoading: false,
          clearError: true,
        ),
      );
    } catch (e, st) {
      logError('Failed loading recycle bin entries.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          isRecycleBinLoading: false,
          errorMessage: 'Unable to load recycle bin.',
        ),
      );
    }
  }

  void _onReportVaultActionAbandoned(
    ReportVaultActionAbandoned event,
    Emitter<VaultState> emit,
  ) {
    _safeEmit(
      emit,
      state.copyWith(
        errorMessage: 'That record is no longer available. Nothing changed.',
      ),
    );
  }

  void _onClearVaultError(ClearVaultError event, Emitter<VaultState> emit) {
    _safeEmit(emit, state.copyWith(clearError: true));
  }

  Future<void> _onExportVaultAttachment(
    ExportVaultAttachment event,
    Emitter<VaultState> emit,
  ) async {
    _safeEmit(
      emit,
      state.copyWith(
        isSaving: _saving(emit),
        clearError: true,
        clearInfo: true,
      ),
    );
    try {
      final exportedPath = await vaultKdbxService.exportAttachment(
        databasePath: state.databasePath,
        password: _password,
        keyFilePath: _keyFilePath,
        entryId: event.entryId,
        attachmentKey: event.attachmentKey,
        destinationDirectory: event.destinationDirectory,
      );

      _safeEmit(
        emit,
        state.copyWith(
          isSaving: false,
          infoMessage: 'Attachment exported: $exportedPath',
        ),
      );
    } catch (e, st) {
      logError('Failed exporting attachment.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          isSaving: false,
          errorMessage: 'Unable to export attachment.',
        ),
      );
    }
  }

  Future<void> _onImportVaultEntriesFromCsv(
    ImportVaultEntriesFromCsv event,
    Emitter<VaultState> emit,
  ) async {
    final targetGroupId = state.currentGroupId;
    if (targetGroupId == null) {
      _safeEmit(
        emit,
        state.copyWith(
          errorMessage: 'Unable to import: no target folder selected.',
        ),
      );
      return;
    }

    _safeEmit(
      emit,
      state.copyWith(
        isSaving: _saving(emit),
        clearError: true,
        clearInfo: true,
      ),
    );

    try {
      final parsed = await vaultCsvImportService.parseFile(event.filePath);
      if (parsed.items.isEmpty) {
        _safeEmit(
          emit,
          state.copyWith(
            isSaving: false,
            errorMessage: 'No valid records found in CSV.',
          ),
        );
        return;
      }

      var importedCount = 0;
      var duplicateCount = 0;
      // spec-005 AC8: every skipped row carries a reason, not just a count.
      final skippedRows = <SkippedRow>[...parsed.skippedRowDetails];
      final existingEntryKeys = event.avoidDuplicates
          ? _buildDuplicateKeys(state.allEntries)
          : <String>{};
      for (final item in parsed.items) {
        final duplicateKey = _entryDuplicateKey(
          title: item.title,
          username: item.username,
          url: item.url,
        );
        if (event.avoidDuplicates && existingEntryKeys.contains(duplicateKey)) {
          duplicateCount += 1;
          skippedRows.add(
            SkippedRow(
              index: item.rowIndex,
              reason: 'Duplicate of a record already in this vault.',
            ),
          );
          continue;
        }

        try {
          await vaultKdbxService.createEntry(
            databasePath: state.databasePath,
            password: _password,
            keyFilePath: _keyFilePath,
            groupId: targetGroupId,
            title: item.title,
            username: item.username,
            entryPassword: item.password,
            url: item.url,
            notes: item.notes,
            customFields: item.customFields,
          );
          if (event.avoidDuplicates) {
            existingEntryKeys.add(duplicateKey);
          }
          importedCount += 1;
        } catch (_) {
          skippedRows.add(
            SkippedRow(index: item.rowIndex, reason: 'Could not be saved.'),
          );
        }
      }

      await _reload(
        emit,
        currentGroupId: targetGroupId,
        keepLoadingFlag: false,
      );
      _computeDuplicates(emit);
      _computeHealth(emit);
      _scheduleAutoSync();

      skippedRows.sort((a, b) => a.index.compareTo(b.index));
      _safeEmit(
        emit,
        state.copyWith(
          isSaving: false,
          infoMessage: _buildCsvImportMessage(
            importedCount: importedCount,
            skippedTotal: skippedRows.length,
            duplicateCount: duplicateCount,
          ),
          lastCsvImportOutcome: CsvImportOutcome(
            importedCount: importedCount,
            duplicateSkippedCount: duplicateCount,
            skippedRows: skippedRows,
            // spec 023 T208 — reserved passkey columns the parser refused.
            ignoredColumns: parsed.ignoredColumns,
          ),
        ),
      );
    } catch (e, st) {
      logError('Failed importing CSV entries.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          isSaving: false,
          errorMessage: 'Unable to import CSV file.',
        ),
      );
    }
  }

  void _onClearVaultInfo(ClearVaultInfo event, Emitter<VaultState> emit) {
    _safeEmit(emit, state.copyWith(clearInfo: true));
  }

  void _computeDuplicates(Emitter<VaultState> emit) {
    final recycleBinGroupIds = _recycleBinGroupIds(state.groups);
    final recycleBinEntryIds = state.recycleBinEntries
        .map((entry) => entry.id)
        .toSet();
    final activeEntries = state.allEntries
        .where((entry) => !recycleBinGroupIds.contains(entry.groupId))
        .where((entry) => !recycleBinEntryIds.contains(entry.id))
        .toList(growable: false);
    final groups = vaultDuplicateService.findDuplicates(activeEntries);
    _safeEmit(
      emit,
      state.copyWith(duplicateGroups: groups, isDuplicatesLoading: false),
    );
  }

  /// spec-019 FR-006h — [groupId] plus its whole subtree, or null when there
  /// is no folder to filter by.
  ///
  /// Takes the descendants map explicitly: during a reload the new map is not
  /// on `state` yet, and using the stale one would filter the fresh records
  /// through the previous vault's shape.
  Set<String>? _folderFilterIds(
    String? groupId,
    Map<String, Set<String>> descendants,
  ) {
    if (groupId == null) {
      return null;
    }
    return <String>{groupId, ...?descendants[groupId]};
  }

  /// spec-019 T007 / FR-006i — one post-order walk producing both folder
  /// aggregates.
  ///
  /// Counts are **inclusive of descendants**, which is the number the design's
  /// folder column shows. Recycle-bin groups are excluded from both results, so
  /// the root's count is the same vault `All items` claims to hold (FR-002a).
  ///
  /// Cost is O(groups + entries) once per reload. The alternative — asking a
  /// folder for its count while building its row — is that same walk once per
  /// row, which is why this is computed and stored rather than derived on
  /// demand (plan Performance Goals).
  ({Map<String, int> counts, Map<String, Set<String>> descendants})
  _computeFolderAggregates({
    required List<VaultGroup> groups,
    required List<VaultEntry> allEntries,
  }) {
    final excluded = _recycleBinGroupIds(groups);
    final live = groups
        .where((group) => !excluded.contains(group.id))
        .toList(growable: false);

    final liveIds = live.map((group) => group.id).toSet();
    final children = <String, List<String>>{};
    for (final group in live) {
      final parentId = group.parentId;
      if (parentId != null && liveIds.contains(parentId)) {
        (children[parentId] ??= <String>[]).add(group.id);
      }
    }

    final direct = <String, int>{};
    for (final entry in allEntries) {
      if (excluded.contains(entry.groupId)) {
        continue;
      }
      direct[entry.groupId] = (direct[entry.groupId] ?? 0) + 1;
    }

    final counts = <String, int>{};
    final descendants = <String, Set<String>>{};

    // Iterative post-order: a `.kdbx` group tree is user-authored and can be
    // arbitrarily deep, and a recursive walk would put that depth on the
    // stack. `visited` also makes a malformed cycle terminate instead of
    // hanging the vault.
    // A root here is anything with no live parent — the real root, and also
    // any group orphaned by a parent that is gone or in the bin. Rooting the
    // orphans too is what keeps their records inside a count somewhere.
    final stack = <String>[
      for (final group in live)
        if (group.parentId == null || !liveIds.contains(group.parentId))
          group.id,
    ];
    final expanded = <String>{};
    while (stack.isNotEmpty) {
      final id = stack.last;
      if (expanded.add(id)) {
        for (final child in children[id] ?? const <String>[]) {
          if (!expanded.contains(child)) {
            stack.add(child);
          }
        }
        continue;
      }
      stack.removeLast();
      if (counts.containsKey(id)) {
        continue;
      }
      var total = direct[id] ?? 0;
      final subtree = <String>{};
      for (final child in children[id] ?? const <String>[]) {
        total += counts[child] ?? 0;
        subtree.add(child);
        subtree.addAll(descendants[child] ?? const <String>{});
      }
      counts[id] = total;
      descendants[id] = subtree;
    }

    return (counts: counts, descendants: descendants);
  }

  Set<String> _recycleBinGroupIds(List<VaultGroup> groups) {
    final ids = groups
        .where((group) => group.isRecycleBin)
        .map((group) => group.id)
        .toSet();
    if (ids.isEmpty) {
      return ids;
    }

    var added = true;
    while (added) {
      added = false;
      for (final group in groups) {
        if (group.parentId != null &&
            ids.contains(group.parentId) &&
            ids.add(group.id)) {
          added = true;
        }
      }
    }
    return ids;
  }

  /// spec 017 T201 / FR-015 — one read, on demand, for one entry.
  ///
  /// Thin by construction (Constitution II): the service returns revisions and
  /// retention from a single open, so there is nothing to sequence here.
  Future<void> _onLoadEntryHistory(
    LoadEntryHistory event,
    Emitter<VaultState> emit,
  ) async {
    _safeEmit(
      emit,
      state.copyWith(
        entryHistoryEntryId: event.entryId,
        isEntryHistoryLoading: true,
        clearEntryHistoryError: true,
      ),
    );
    try {
      final history = await vaultKdbxService.loadEntryHistory(
        databasePath: state.databasePath,
        password: _password,
        keyFilePath: _keyFilePath,
        entryId: event.entryId,
      );
      // The view moved on (closed, or opened another entry) while the file
      // was being read: its revisions are not this surface's to show.
      if (state.entryHistoryEntryId != event.entryId) {
        return;
      }
      _safeEmit(
        emit,
        state.copyWith(entryHistory: history, isEntryHistoryLoading: false),
      );
    } catch (e, st) {
      logError('Failed loading entry history.', e, st);
      if (state.entryHistoryEntryId != event.entryId) {
        return;
      }
      _safeEmit(
        emit,
        state.copyWith(
          isEntryHistoryLoading: false,
          entryHistoryError: 'Unable to read this record\u2019s history.',
        ),
      );
    }
  }

  void _onClearEntryHistory(ClearEntryHistory event, Emitter<VaultState> emit) {
    _safeEmit(emit, state.copyWith(clearEntryHistory: true));
  }

  /// spec 017 T304 — translate and delegate: the coordinator sequences the
  /// restore, this reloads and tells the user (Constitution II).
  Future<void> _onRestoreEntryRevision(
    RestoreEntryRevision event,
    Emitter<VaultState> emit,
  ) async {
    final coordinator = entryHistoryCoordinator;
    if (coordinator == null) {
      _safeEmit(
        emit,
        state.copyWith(errorMessage: 'Unable to restore this version.'),
      );
      return;
    }
    _safeEmit(emit, state.copyWith(isSaving: _saving(emit), clearError: true));
    final result = await coordinator.restore(
      databasePath: state.databasePath,
      keyFilePath: _keyFilePath,
      entryId: event.entryId,
      replacedAt: event.replacedAt,
      ordinal: event.ordinal,
    );
    switch (result.outcome) {
      case EntryHistoryOutcome.done:
        await _afterHistoryWrite(
          emit,
          entryId: event.entryId,
          info: 'Previous version restored.',
        );
      case EntryHistoryOutcome.vaultLocked:
        _safeEmit(
          emit,
          state.copyWith(
            isSaving: false,
            errorMessage: 'The vault is locked. Nothing was changed.',
          ),
        );
      case EntryHistoryOutcome.failed:
        _safeEmit(
          emit,
          state.copyWith(
            isSaving: false,
            errorMessage: 'Unable to restore this version.',
          ),
        );
    }
  }

  /// spec 017 T403 / FR-009 — one service call, no backup (the confirmation
  /// is the safeguard, by design), so nothing to sequence in a coordinator.
  Future<void> _onDeleteEntryRevision(
    DeleteEntryRevision event,
    Emitter<VaultState> emit,
  ) async {
    // The same refusal the coordinator gives restore and clear: the vault
    // locked between the confirmation and the act.
    if (!sessionSecretHolder.hasSecret) {
      _safeEmit(
        emit,
        state.copyWith(
          errorMessage: 'The vault is locked. Nothing was changed.',
        ),
      );
      return;
    }
    _safeEmit(emit, state.copyWith(isSaving: _saving(emit), clearError: true));
    try {
      await vaultKdbxService.deleteEntryRevision(
        databasePath: state.databasePath,
        password: sessionSecretHolder.read(),
        keyFilePath: _keyFilePath,
        entryId: event.entryId,
        replacedAt: event.replacedAt,
        ordinal: event.ordinal,
      );
    } catch (e, st) {
      logError('Failed deleting entry revision.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          isSaving: false,
          errorMessage: 'Unable to delete this version.',
        ),
      );
      return;
    }
    await _afterHistoryWrite(
      emit,
      entryId: event.entryId,
      info: 'Previous version deleted.',
    );
  }

  /// spec 017 T403 / FR-010 — the coordinator writes the dated backup first.
  Future<void> _onClearEntryHistoryInFile(
    ClearEntryHistoryInFile event,
    Emitter<VaultState> emit,
  ) async {
    final coordinator = entryHistoryCoordinator;
    if (coordinator == null) {
      _safeEmit(
        emit,
        state.copyWith(errorMessage: 'Unable to clear this history.'),
      );
      return;
    }
    _safeEmit(emit, state.copyWith(isSaving: _saving(emit), clearError: true));
    final result = await coordinator.clearHistory(
      databasePath: state.databasePath,
      keyFilePath: _keyFilePath,
      entryId: event.entryId,
    );
    final backup = result.backupPath;
    switch (result.outcome) {
      case EntryHistoryOutcome.done:
        await _afterHistoryWrite(
          emit,
          entryId: event.entryId,
          info:
              'History cleared. A backup was saved as ${p.basename(backup!)}.',
        );
      case EntryHistoryOutcome.vaultLocked:
        _safeEmit(
          emit,
          state.copyWith(
            isSaving: false,
            errorMessage: 'The vault is locked. Nothing was changed.',
          ),
        );
      case EntryHistoryOutcome.failed:
        _safeEmit(
          emit,
          state.copyWith(
            isSaving: false,
            errorMessage: backup == null
                ? 'Unable to clear this history. Nothing was changed.'
                : 'Unable to clear this history. The backup '
                      '${p.basename(backup)} was kept.',
          ),
        );
    }
  }

  /// spec 023 T205 / FR-010 — translate and delegate: the coordinator writes
  /// the dated backup and then the delete, this reloads and tells the user
  /// (Constitution II).
  Future<void> _onDeletePasskey(
    DeletePasskey event,
    Emitter<VaultState> emit,
  ) async {
    final coordinator = passkeyCoordinator;
    if (coordinator == null) {
      _safeEmit(
        emit,
        state.copyWith(errorMessage: 'Unable to delete this passkey.'),
      );
      return;
    }
    _safeEmit(emit, state.copyWith(isSaving: _saving(emit), clearError: true));
    final result = await coordinator.deletePasskey(
      databasePath: state.databasePath,
      keyFilePath: _keyFilePath,
      entryId: event.entryId,
      relyingPartyId: event.relyingPartyId,
      credentialId: event.credentialId,
    );
    final backup = result.backupPath;
    switch (result.outcome) {
      case PasskeyOutcome.done:
        await _afterHistoryWrite(
          emit,
          entryId: event.entryId,
          info:
              'Passkey deleted. A backup was saved as ${p.basename(backup!)}.',
        );
      case PasskeyOutcome.vaultLocked:
        _safeEmit(
          emit,
          state.copyWith(
            isSaving: false,
            errorMessage: 'The vault is locked. Nothing was changed.',
          ),
        );
      case PasskeyOutcome.notFound:
        // Not an error the user caused: the record on screen is stale, so
        // reload rather than leave them looking at a passkey that is gone.
        await _afterHistoryWrite(
          emit,
          entryId: event.entryId,
          info: 'That passkey is no longer on this record.',
        );
      case PasskeyOutcome.alreadyExists:
        // Unreachable on a delete: only `createPasskey` refuses this way.
        _safeEmit(
          emit,
          state.copyWith(
            isSaving: false,
            errorMessage: 'Unable to delete this passkey. Nothing was changed.',
          ),
        );
      case PasskeyOutcome.failed:
        _safeEmit(
          emit,
          state.copyWith(
            isSaving: false,
            errorMessage: backup == null
                ? 'Unable to delete this passkey. Nothing was changed.'
                : 'Unable to delete this passkey. The backup '
                      '${p.basename(backup)} was kept.',
          ),
        );
    }
  }

  // -- Passkeys-all-platforms T014: adoption (FR-8, FR-9) -------------------
  // Translate and delegate: the coordinator sequences backup, write, verify
  // and delete; this only maps results to state and messages.

  Future<void> _onAdoptPendingPasskeys(
    AdoptPendingPasskeys event,
    Emitter<VaultState> emit,
  ) async {
    final coordinator = pendingPasskeyAdoptionCoordinator;
    if (coordinator == null) return;
    final result = await coordinator.adoptPending(
      databasePath: state.databasePath,
      keyFilePath: _keyFilePath,
    );
    // The automatic run re-reads the whole queue, so it replaces the waiting
    // items; a locked vault there is not worth a message.
    if (result.status == PendingPasskeyAdoptionStatus.vaultLocked) return;
    await _applyAdoption(emit, result);
  }

  Future<void> _onResolvePasskeyClash(
    ResolvePasskeyClash event,
    Emitter<VaultState> emit,
  ) async {
    final coordinator = pendingPasskeyAdoptionCoordinator;
    if (coordinator == null || _refusedWhileSaving(emit)) return;
    _safeEmit(
      emit,
      state.copyWith(
        isSaving: _saving(emit),
        clearError: true,
        pendingFailedIds: _withoutFailed(event.recordId),
      ),
    );
    final result = await coordinator.applyClashDecision(
      databasePath: state.databasePath,
      keyFilePath: _keyFilePath,
      recordId: event.recordId,
      decision: event.decision,
      replaceEntryId: event.replaceEntryId,
    );
    await _applyAdoption(emit, result, handledRecordId: event.recordId);
  }

  Future<void> _onMovePendingPasskey(
    MovePendingPasskeyToThisVault event,
    Emitter<VaultState> emit,
  ) async {
    final coordinator = pendingPasskeyAdoptionCoordinator;
    if (coordinator == null || _refusedWhileSaving(emit)) return;
    _safeEmit(
      emit,
      state.copyWith(
        isSaving: _saving(emit),
        clearError: true,
        pendingFailedIds: _withoutFailed(event.recordId),
      ),
    );
    final result = await coordinator.moveToOpenVault(
      databasePath: state.databasePath,
      keyFilePath: _keyFilePath,
      recordId: event.recordId,
    );
    await _applyAdoption(emit, result, handledRecordId: event.recordId);
  }

  Future<void> _onDiscardPendingPasskey(
    DiscardPendingPasskey event,
    Emitter<VaultState> emit,
  ) async {
    final coordinator = pendingPasskeyAdoptionCoordinator;
    if (coordinator == null || _refusedWhileSaving(emit)) return;
    PendingPasskeyOtherVault? target;
    for (final item in state.passkeyOtherVault) {
      if (item.recordId == event.recordId) target = item;
    }
    _safeEmit(
      emit,
      state.copyWith(
        isSaving: _saving(emit),
        pendingFailedIds: _withoutFailed(event.recordId),
      ),
    );
    try {
      final removed = await coordinator.discard(event.recordId);
      _safeEmit(
        emit,
        state.copyWith(
          isSaving: false,
          passkeyOtherVault: _withoutRecord(
            state.passkeyOtherVault,
            event.recordId,
          ),
          infoMessage: removed
              ? 'The waiting passkey${_forSite(target)} was discarded.'
              : 'That passkey is no longer waiting.',
        ),
      );
    } catch (e, st) {
      // Type only: a platform message must never be echoed (SR-1).
      logError(
        'Failed discarding a waiting passkey (${e.runtimeType}).',
        null,
        st,
      );
      _safeEmit(
        emit,
        state.copyWith(
          isSaving: false,
          pendingFailedIds: {...state.pendingFailedIds, event.recordId},
          errorMessage:
              'Unable to discard this passkey. It is still waiting and '
              'nothing was deleted.',
        ),
      );
    }
  }

  List<T> _withoutRecord<T extends PendingPasskeyRef>(
    List<T> items,
    String recordId,
  ) => items.where((i) => i.recordId != recordId).toList(growable: false);

  String _forSite(PendingPasskeyRef? ref) =>
      ref == null ? '' : ' for ${ref.rpId}';

  String _passkeyLabel(PendingPasskeyRef ref) {
    final user = displayText(ref.username);
    final site = displayText(ref.rpId);
    return user.isEmpty ? site : '$site ($user)';
  }

  /// Folds an adoption result into state: reload when something was written
  /// (which also republishes the autofill cache, FR-8 g), then the open
  /// questions and the messages.
  Future<void> _applyAdoption(
    Emitter<VaultState> emit,
    PendingPasskeyAdoptionResult result, {
    String? handledRecordId,
  }) async {
    if (result.status != PendingPasskeyAdoptionStatus.done) {
      _safeEmit(
        emit,
        state.copyWith(
          isSaving: false,
          errorMessage:
              result.status == PendingPasskeyAdoptionStatus.vaultLocked
              ? 'The vault is locked. Nothing was changed.'
              : 'Unable to read the waiting passkeys. Nothing was changed.',
        ),
      );
      return;
    }
    if (result.adopted.isNotEmpty || result.alreadyHeld.isNotEmpty) {
      try {
        await _reload(
          emit,
          currentGroupId: state.currentGroupId,
          keepLoadingFlag: false,
        );
        await _loadRecycleBinEntries(emit, isInitialLoad: true);
        _computeDuplicates(emit);
        _computeHealth(emit);
        _scheduleAutoSync();
      } catch (e, st) {
        logError('Failed reloading after adopting passkeys.', e, st);
      }
    }
    // A resolve failure means the vault holds the credential: say that once
    // per record and session, not the "added" line as well.
    final resolveFailed = {
      for (final f in result.failures)
        if (f.stage == PendingPasskeyFailureStage.resolve) f.recordId,
    };
    final info = <String>[
      for (final a in result.adopted)
        if (!resolveFailed.contains(a.recordId))
          'Passkey for ${_passkeyLabel(a)} was added to your vault. '
              'A backup was saved as ${p.basename(a.backupPath)}.',
    ];
    final errors = <String>[
      for (final f in result.failures)
        if (f.stage == PendingPasskeyFailureStage.resolve &&
            _reportedPasskeyResolveFailures.add(f.recordId))
          'The passkey for ${_passkeyLabel(f)} is in your vault; its '
              'waiting copy on this device could not be removed.',
    ];
    final failures = [
      for (final f in result.failures)
        if (f.stage != PendingPasskeyFailureStage.resolve) f,
    ];

    // An automatic run re-reads the queue and replaces the waiting items; an
    // answer to one record only retires that record and adds what came back.
    // A record whose answer could not be written stays where it was.
    var clashes = result.clashes;
    var otherVault = result.otherVault;
    var waitingFailures = failures;
    var unreadable = result.unreadableCount;
    var failedIds = state.pendingFailedIds;
    if (handledRecordId != null) {
      final failed = failures.any((f) => f.recordId == handledRecordId);
      List<T> keep<T extends PendingPasskeyRef>(List<T> items) =>
          failed ? items : _withoutRecord(items, handledRecordId);
      clashes = [...keep(state.passkeyClashes), ...result.clashes];
      otherVault = keep(state.passkeyOtherVault);
      waitingFailures = _withoutRecord(state.passkeyFailures, handledRecordId);
      unreadable = state.passkeyUnreadableCount;
      if (failed) {
        failedIds = {...failedIds, handledRecordId};
        errors.add(kPendingSaveFailed);
        // Neither question: the row offering another try.
        if (![
          ...clashes,
          ...otherVault,
        ].any((i) => i.recordId == handledRecordId)) {
          waitingFailures = [...waitingFailures, ...failures];
        }
      }
    }
    _safeEmit(
      emit,
      state.copyWith(
        isSaving: false,
        passkeyClashes: List.unmodifiable(clashes),
        passkeyOtherVault: List.unmodifiable(otherVault),
        passkeyFailures: List.unmodifiable(waitingFailures),
        passkeyUnreadableCount: unreadable,
        pendingFailedIds: failedIds,
        infoMessage: info.isEmpty ? null : info.join('\n'),
        errorMessage: errors.isEmpty ? null : errors.join('\n'),
      ),
    );
  }

  /// Reload, tell the user, and re-read the history if its view is still
  /// open on this entry.
  Future<void> _afterHistoryWrite(
    Emitter<VaultState> emit, {
    required String entryId,
    required String info,
  }) async {
    try {
      await _reload(
        emit,
        currentGroupId: state.currentGroupId,
        keepLoadingFlag: false,
      );
      await _loadRecycleBinEntries(emit, isInitialLoad: true);
      _scheduleAutoSync();
    } catch (e, st) {
      logError('Failed reloading after a history write.', e, st);
    }
    _safeEmit(emit, state.copyWith(isSaving: false, infoMessage: info));
    if (state.entryHistoryEntryId == entryId) {
      add(LoadEntryHistory(entryId));
    }
  }

  void _onLoadDuplicates(LoadDuplicates event, Emitter<VaultState> emit) {
    _safeEmit(emit, state.copyWith(isDuplicatesLoading: true));
    _computeDuplicates(emit);
    _computeHealth(emit);
  }

  void _onClearCsvImportOutcome(
    ClearCsvImportOutcome event,
    Emitter<VaultState> emit,
  ) {
    _safeEmit(emit, state.copyWith(clearCsvImportOutcome: true));
  }

  /// spec-005 T3: recomputed on unlock and after every write, alongside
  /// `_computeDuplicates` (same call sites — duplicates feed one of the
  /// five categories). Never per keystroke/rebuild.
  void _computeHealth(Emitter<VaultState> emit) {
    final recycleBinGroupIds = _recycleBinGroupIds(state.groups);
    final recycleBinEntryIds = state.recycleBinEntries
        .map((entry) => entry.id)
        .toSet();
    final activeEntries = state.allEntries
        .where((entry) => !recycleBinGroupIds.contains(entry.groupId))
        .where((entry) => !recycleBinEntryIds.contains(entry.id))
        .toList(growable: false);
    final report = vaultHealthService.buildReport(
      activeEntries: activeEntries,
      duplicateGroups: state.duplicateGroups,
      now: now(),
    );
    _safeEmit(emit, state.copyWith(healthReport: report));
  }

  Future<void> _onDeleteDuplicateEntry(
    DeleteDuplicateEntry event,
    Emitter<VaultState> emit,
  ) async {
    _safeEmit(emit, state.copyWith(isSaving: _saving(emit), clearError: true));
    try {
      await vaultKdbxService.deleteEntry(
        databasePath: state.databasePath,
        password: _password,
        keyFilePath: _keyFilePath,
        entryId: event.entryId,
      );
      await _reload(
        emit,
        currentGroupId: state.currentGroupId,
        keepLoadingFlag: false,
      );
      await _loadRecycleBinEntries(emit, isInitialLoad: true);
      _computeDuplicates(emit);
      _computeHealth(emit);
      _scheduleAutoSync();
    } catch (e, st) {
      logError('Failed deleting duplicate entry.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          isSaving: false,
          errorMessage: 'Unable to delete duplicate.',
        ),
      );
    }
  }

  /// spec 023 T207 — translate and delegate: the coordinator writes the dated
  /// backup and then the merge, this reloads and tells the user.
  Future<void> _onMergeDuplicateEntries(
    MergeDuplicateEntries event,
    Emitter<VaultState> emit,
  ) async {
    final coordinator = duplicateMergeCoordinator;
    if (coordinator == null) {
      _safeEmit(emit, state.copyWith(errorMessage: 'Unable to merge entries.'));
      return;
    }
    _safeEmit(emit, state.copyWith(isSaving: _saving(emit), clearError: true));
    final result = await coordinator.merge(
      databasePath: state.databasePath,
      keyFilePath: _keyFilePath,
      primaryId: event.primaryId,
      secondaryIds: event.secondaryIds,
    );
    final backup = result.backupPath;
    switch (result.outcome) {
      case DuplicateMergeOutcome.done:
        await _reload(
          emit,
          currentGroupId: state.currentGroupId,
          keepLoadingFlag: false,
        );
        await _loadRecycleBinEntries(emit, isInitialLoad: true);
        _computeDuplicates(emit);
        _computeHealth(emit);
        _scheduleAutoSync();
        _safeEmit(
          emit,
          state.copyWith(
            isSaving: false,
            infoMessage:
                'Records merged. A backup was saved as '
                '${p.basename(backup!)}.',
          ),
        );
      case DuplicateMergeOutcome.vaultLocked:
        _safeEmit(
          emit,
          state.copyWith(
            isSaving: false,
            errorMessage: 'The vault is locked. Nothing was changed.',
          ),
        );
      case DuplicateMergeOutcome.passkeyConflict:
        _safeEmit(
          emit,
          state.copyWith(
            isSaving: false,
            errorMessage:
                'These records hold two different passkeys for '
                '${result.relyingPartyId ?? 'the same site'}. Only the site '
                'knows which one it still accepts, so nothing was merged. '
                'Delete the passkey you no longer use, then merge.',
          ),
        );
      case DuplicateMergeOutcome.failed:
        _safeEmit(
          emit,
          state.copyWith(
            isSaving: false,
            errorMessage: backup == null
                ? 'Unable to merge entries. Nothing was changed.'
                : 'Unable to merge entries. The backup '
                      '${p.basename(backup)} was kept.',
          ),
        );
    }
  }

  bool _isActiveProvider(String providerId) =>
      providerId == state.activeProviderId;

  /// The state with [providerId] as the vault's provider. What it said about
  /// another one goes, including a sign-in still waiting for it.
  VaultState _withProvider(String providerId) {
    if (_isActiveProvider(providerId)) {
      return state.copyWith(syncProviderId: providerId);
    }
    _listedProviderId = null;
    return state.copyWith(
      syncProviderId: providerId,
      isDriveConnected: false,
      driveReconnectRequired: false,
      isOffline: false,
      syncStatus: DatabaseSyncStatus.idle,
      remoteFiles: const [],
      isLoadingRemoteFiles: false,
      clearSyncError: true,
      clearRemoteFilesError: true,
      clearSyncConflict: true,
    );
  }

  /// The state before a provider was chosen.
  VaultState _withoutProvider() => _withProvider(googleDriveProviderId)
      .copyWith(
        clearSyncProviderId: true,
        driveReconnectRequired: false,
        clearSyncError: true,
      );

  Future<void> _onCloudProviderSelected(
    CloudProviderSelected event,
    Emitter<VaultState> emit,
  ) async {
    if (await databaseSyncRepository.getMapping(state.databasePath) == null) {
      final providerId = event.providerId;
      _safeEmit(
        emit,
        providerId == null ? _withoutProvider() : _withProvider(providerId),
      );
    }
    await _refreshSyncState(emit);
  }

  void _onCloudConnectStarted(
    CloudConnectStarted event,
    Emitter<VaultState> emit,
  ) {
    _safeEmit(
      emit,
      _withProvider(event.providerId).copyWith(
        syncStatus: DatabaseSyncStatus.syncing,
        clearSyncError: true,
        driveReconnectRequired: false,
      ),
    );
  }

  Future<void> _onCloudConnectSucceeded(
    CloudConnectSucceeded event,
    Emitter<VaultState> emit,
  ) async {
    if (!_isActiveProvider(event.providerId)) return;
    try {
      await _refreshSyncState(emit);
      if (!_isActiveProvider(event.providerId)) return;
      _safeEmit(
        emit,
        state.copyWith(
          syncStatus: DatabaseSyncStatus.success,
          infoMessage: '${syncProviderById(event.providerId).name} connected.',
          driveReconnectRequired: false,
        ),
      );
    } catch (e, st) {
      _emitConnectFailure(emit, e, st);
    }
  }

  Future<void> _onCloudConnectFailed(
    CloudConnectFailed event,
    Emitter<VaultState> emit,
  ) async {
    if (!_isActiveProvider(event.providerId)) return;
    if (_isQuietCancel(event.providerId, event.error)) {
      _safeEmit(emit, _withoutProvider());
      await _refreshSyncState(emit);
      return;
    }
    _emitConnectFailure(emit, event.error, event.stackTrace);
  }

  void _emitConnectFailure(
    Emitter<VaultState> emit,
    Object error,
    StackTrace stackTrace,
  ) {
    logError('Cloud storage connect failed.', error, stackTrace);
    _safeEmit(
      emit,
      state.copyWith(
        syncStatus: DatabaseSyncStatus.error,
        syncError: _providerErrorMessage(
          state.activeProviderId,
          error,
          google: _buildDriveConnectErrorMessage(error),
        ),
        driveReconnectRequired: false,
      ),
    );
  }

  /// The user gave up the sign-in from the app, so there is nothing to tell.
  /// Google's is given up in its own sheet, and keeps its message.
  static bool _isQuietCancel(String providerId, Object error) =>
      providerId != googleDriveProviderId &&
      error is CloudStorageException &&
      error.code == CloudStorageErrorCode.cancelled;

  void _onCloudReconnectSucceeded(
    CloudReconnectSucceeded event,
    Emitter<VaultState> emit,
  ) {
    if (!_isActiveProvider(event.providerId)) return;
    _safeEmit(
      emit,
      state.copyWith(
        isDriveConnected: true,
        syncStatus: DatabaseSyncStatus.success,
        driveReconnectRequired: false,
        remoteFiles: event.remoteFiles,
        isLoadingRemoteFiles: false,
        clearSyncError: true,
        clearRemoteFilesError: event.remoteFiles != null,
      ),
    );
  }

  void _onCloudReconnectFailed(
    CloudReconnectFailed event,
    Emitter<VaultState> emit,
  ) {
    if (!_isActiveProvider(event.providerId) ||
        _isQuietCancel(event.providerId, event.error)) {
      return;
    }
    logError('Cloud storage reconnect failed.', null, event.stackTrace);
    final authorizationRequired = _requiresDrivePermissionReauth(event.error);
    final message = authorizationRequired
        ? _authorizationRequiredMessage(event.providerId)
        : _providerErrorMessage(
            event.providerId,
            event.error,
            google: event.duringRemoteLoad
                ? 'Unable to load remote Drive files.'
                : _buildDriveConnectErrorMessage(event.error),
          );
    if (event.remoteFiles) {
      _safeEmit(
        emit,
        state.copyWith(
          isDriveConnected: authorizationRequired
              ? false
              : state.isDriveConnected,
          isLoadingRemoteFiles: false,
          remoteFilesError: message,
          remoteFilesReconnectRequired: authorizationRequired,
          syncStatus: DatabaseSyncStatus.error,
          clearSyncError: true,
        ),
      );
      return;
    }
    _safeEmit(
      emit,
      state.copyWith(
        isDriveConnected: false,
        syncStatus: DatabaseSyncStatus.error,
        syncError: message,
        driveReconnectRequired: true,
        isOffline: false,
        clearSyncConflict: true,
      ),
    );
  }

  Future<void> _onBackgroundDriveSync(
    BackgroundDriveSync event,
    Emitter<VaultState> emit,
  ) async {
    // A write already under way defers the reload; one that starts during the
    // awaits below cancels this attempt.
    final wasSaving = state.isSaving;
    // Silently refresh Drive state without touching syncStatus (no UI flash).
    final mapping = await databaseSyncRepository.getMapping(state.databasePath);
    final providerId = mapping?.providerId ?? state.activeProviderId;
    final connected = await _isProviderConnected(providerId);
    // Another provider was chosen meanwhile: its own events tell its state.
    if (mapping == null && !_isActiveProvider(providerId)) return;
    _safeEmit(
      emit,
      (mapping == null ? state : _withProvider(providerId)).copyWith(
        isDriveConnected: connected,
        isDriveLinked: mapping != null,
        linkedRemoteFileName: mapping?.remoteFileName,
        autoSyncEnabled: mapping?.autoSyncEnabled ?? true,
        lastSyncAt: mapping?.lastSyncAt,
        lastSyncedLocalChecksum: mapping?.lastSyncedLocalChecksum,
      ),
    );

    if (!connected || mapping == null || !state.autoSyncEnabled) {
      return;
    }

    // Checked after the awaits above, so two events cannot both pass, and
    // because a conflict, a merge or a write may have started meanwhile.
    if (state.isSyncing ||
        state.syncStatus == DatabaseSyncStatus.syncing ||
        state.syncStatus == DatabaseSyncStatus.conflict ||
        state.isMergeBusy ||
        state.mergeReview != null ||
        (state.isSaving && !wasSaving) ||
        state.driveReconnectRequired) {
      return;
    }
    _safeEmit(emit, state.copyWith(isSyncing: true));
    try {
      await _performSync(
        emit,
        silentIfConflict: true,
        emitSyncingStatus: false,
      );

      if (state.syncStatus != DatabaseSyncStatus.conflict) {
        if (!state.isSaving) {
          await _reload(
            emit,
            currentGroupId: state.currentGroupId,
            keepLoadingFlag: false,
          );
        } else {
          _safeEmit(emit, state.copyWith(isSyncReloadPending: true));
        }
      }
    } catch (e, st) {
      if (isCloudAuthorizationRequired(e)) {
        _emitDriveAuthorizationRequired(emit, providerId);
      } else {
        logError('Background Drive sync failed.', e, st);
        if (_isActiveProvider(providerId)) {
          _safeEmit(emit, state.copyWith(isDriveConnected: false));
        }
      }
    } finally {
      _safeEmit(emit, state.copyWith(isSyncing: false));
    }
  }

  /// The account belongs to every vault, but the state here only to this one:
  /// it changes only when the vault uses that provider.
  Future<void> _onDisconnectCloudAccount(
    DisconnectCloudAccount event,
    Emitter<VaultState> emit,
  ) async {
    final name = syncProviderById(event.providerId).name;
    // Without a connection, `syncing` is a sign-in that waits.
    if (_isActiveProvider(event.providerId) && state.isDriveConnected) {
      _safeEmit(emit, state.copyWith(syncStatus: DatabaseSyncStatus.syncing));
    }
    try {
      await databaseSyncRepository.disconnect(providerId: event.providerId);
      if (_isActiveProvider(event.providerId)) {
        // The vault keeps its mapping, and is still linked.
        await _refreshSyncState(emit);
      }
      final disconnected = state.copyWith(infoMessage: '$name disconnected.');
      _safeEmit(
        emit,
        _isActiveProvider(event.providerId)
            ? disconnected.copyWith(
                syncStatus: DatabaseSyncStatus.disconnected,
                driveReconnectRequired: false,
                clearSyncConflict: true,
              )
            : disconnected,
      );
    } catch (e, st) {
      logError('Cloud storage disconnect failed.', e, st);
      final message = 'Unable to disconnect $name.';
      _safeEmit(
        emit,
        _isActiveProvider(event.providerId)
            ? state.copyWith(
                syncStatus: DatabaseSyncStatus.error,
                syncError: message,
              )
            : state.copyWith(errorMessage: message),
      );
    }
  }

  Future<void> _onLinkCurrentDatabaseToDrive(
    LinkCurrentDatabaseToDrive event,
    Emitter<VaultState> emit,
  ) async {
    // Re-entrancy guard: a fast double-tap on "Create a new file" (or a
    // second event already queued before the UI reflects `syncing`) must
    // not fire a second createFile — Drive doesn't enforce name uniqueness,
    // so two calls create two orphaned remote files for one local database.
    if (state.syncStatus == DatabaseSyncStatus.syncing) {
      return;
    }

    if (!_isActiveProvider(event.providerId) || !state.isDriveConnected) {
      _safeEmit(
        emit,
        state.copyWith(
          syncStatus: DatabaseSyncStatus.error,
          syncError:
              'Connect ${syncProviderById(event.providerId).name} first.',
        ),
      );
      return;
    }

    _safeEmit(
      emit,
      state.copyWith(
        syncStatus: DatabaseSyncStatus.syncing,
        clearSyncError: true,
      ),
    );
    try {
      final mapping = await linkDatabaseToRemote(
        databasePath: state.databasePath,
        providerId: event.providerId,
        remoteFileId: event.remoteFileId,
        remoteFileName: event.remoteFileName,
      );
      _safeEmit(
        emit,
        _withProvider(mapping.providerId).copyWith(
          isDriveLinked: true,
          linkedRemoteFileName: mapping.remoteFileName,
          autoSyncEnabled: mapping.autoSyncEnabled,
          lastSyncAt: mapping.lastSyncAt,
          lastSyncedLocalChecksum: mapping.lastSyncedLocalChecksum,
          syncStatus: DatabaseSyncStatus.success,
          infoMessage: 'Database linked to ${mapping.remoteFileName}.',
        ),
      );
    } catch (e, st) {
      if (isCloudAuthorizationRequired(e)) {
        _emitDriveAuthorizationRequired(emit, event.providerId);
        return;
      }
      logError('Link database to Drive failed.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          syncStatus: DatabaseSyncStatus.error,
          syncError: _providerErrorMessage(
            event.providerId,
            e,
            google: 'Unable to link current database.',
            creating: event.remoteFileId == null,
          ),
        ),
      );
    }
  }

  Future<void> _onSyncCurrentDatabaseNow(
    SyncCurrentDatabaseNow event,
    Emitter<VaultState> emit,
  ) async {
    await _performSync(
      emit,
      resolution: event.resolution,
      shownConflict: event.shownConflict,
      silentIfConflict: event.silentIfConflict,
    );
    await _reload(
      emit,
      currentGroupId: state.currentGroupId,
      keepLoadingFlag: false,
    );
  }

  Future<void> _onToggleCurrentDatabaseAutoSync(
    ToggleCurrentDatabaseAutoSync event,
    Emitter<VaultState> emit,
  ) async {
    try {
      await databaseSyncRepository.setAutoSync(
        state.databasePath,
        event.enabled,
      );
      _safeEmit(
        emit,
        state.copyWith(
          autoSyncEnabled: event.enabled,
          infoMessage: event.enabled
              ? 'Auto-sync enabled.'
              : 'Auto-sync disabled.',
        ),
      );
    } catch (e, st) {
      logError('Toggle auto-sync failed.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          syncStatus: DatabaseSyncStatus.error,
          syncError: 'Unable to update auto-sync setting.',
        ),
      );
    }
  }

  Future<void> _onUnlinkCurrentDatabaseFromDrive(
    UnlinkCurrentDatabaseFromDrive event,
    Emitter<VaultState> emit,
  ) async {
    try {
      await databaseSyncRepository.removeMapping(state.databasePath);
      _safeEmit(
        emit,
        state.copyWith(
          isDriveLinked: false,
          linkedRemoteFileName: null,
          lastSyncAt: null,
          syncStatus: DatabaseSyncStatus.idle,
          infoMessage:
              'Database unlinked from '
              '${syncProviderById(state.activeProviderId).shortName}.',
          clearSyncError: true,
        ),
      );
    } catch (e, st) {
      logError('Unlink database from Drive failed.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          syncStatus: DatabaseSyncStatus.error,
          syncError: 'Unable to unlink database.',
        ),
      );
    }
  }

  void _onClearVaultSyncFeedback(
    ClearVaultSyncFeedback event,
    Emitter<VaultState> emit,
  ) {
    if (state.driveReconnectRequired) {
      _safeEmit(emit, state.copyWith(clearSyncConflict: true));
      return;
    }
    _safeEmit(
      emit,
      state.copyWith(clearSyncError: true, clearSyncConflict: true),
    );
  }

  Future<void> _onLoadRemoteFiles(
    LoadRemoteFiles event,
    Emitter<VaultState> emit,
  ) async {
    final providerId = event.providerId;
    if (!_isActiveProvider(providerId)) {
      final mapping = await databaseSyncRepository.getMapping(
        state.databasePath,
      );
      // A linked vault changes provider only by unlinking it first.
      if (mapping != null && mapping.providerId != providerId) return;
      _safeEmit(emit, _withProvider(providerId));
      final connected = await _isProviderConnected(providerId);
      if (!_isActiveProvider(providerId)) return;
      _safeEmit(emit, state.copyWith(isDriveConnected: connected));
    }
    _listedProviderId = providerId;
    if (!state.isDriveConnected) {
      _safeEmit(
        emit,
        state.copyWith(
          remoteFiles: const [],
          isLoadingRemoteFiles: false,
          clearRemoteFilesError: true,
        ),
      );
      return;
    }

    _safeEmit(
      emit,
      state.copyWith(
        syncProviderId: providerId,
        isLoadingRemoteFiles: true,
        clearSyncError: true,
        clearRemoteFilesError: true,
      ),
    );
    try {
      final files = await databaseSyncRepository.listRemoteFiles(
        providerId: providerId,
        query: event.query,
      );
      if (!_isActiveProvider(providerId)) return;
      _safeEmit(
        emit,
        state.copyWith(
          remoteFiles: files,
          isLoadingRemoteFiles: false,
          clearSyncError: true,
          clearRemoteFilesError: true,
        ),
      );
    } catch (e, st) {
      if (!_isActiveProvider(providerId)) return;
      if (_requiresDrivePermissionReauth(e)) {
        _safeEmit(
          emit,
          state.copyWith(
            isDriveConnected: false,
            isDriveLinked: false,
            isLoadingRemoteFiles: false,
            remoteFilesError: _authorizationRequiredMessage(providerId),
            remoteFilesReconnectRequired: true,
            syncStatus: DatabaseSyncStatus.error,
            isOffline: false,
            clearSyncError: true,
            clearSyncConflict: true,
          ),
        );
        return;
      }

      logError('Unable to load Drive files.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          isLoadingRemoteFiles: false,
          remoteFilesError: _providerErrorMessage(
            providerId,
            e,
            google: 'Unable to load remote Drive files.',
          ),
          remoteFilesReconnectRequired: false,
          syncStatus: DatabaseSyncStatus.error,
          clearSyncError: true,
        ),
      );
    }
  }

  bool _requiresDrivePermissionReauth(Object error) {
    if (isCloudAuthorizationRequired(error)) {
      return true;
    }
    final message = error.toString().toLowerCase();
    return message.contains('authorization is outdated') ||
        message.contains('authorization needs to be renewed') ||
        message.contains('full drive access') ||
        message.contains('google account not connected');
  }

  /// [providerId] is the one that refused.
  void _emitDriveAuthorizationRequired(
    Emitter<VaultState> emit,
    String providerId,
  ) {
    if (!_isActiveProvider(providerId)) return;
    _safeEmit(
      emit,
      state.copyWith(
        isDriveConnected: false,
        isDriveLinked: false,
        isLoadingRemoteFiles: false,
        syncError: _authorizationRequiredMessage(providerId),
        driveReconnectRequired: true,
        syncStatus: DatabaseSyncStatus.error,
        isOffline: false,
        clearSyncConflict: true,
      ),
    );
  }

  String _buildDriveConnectErrorMessage(Object error) {
    // spec 010: typed provider failures map by code and never render
    // `toString()`; the substring branches below serve untyped exceptions.
    if (error is CloudStorageException) {
      return switch (error.code) {
        CloudStorageErrorCode.cancelled => 'Google sign-in cancelled.',
        CloudStorageErrorCode.forbidden =>
          'Google Drive permission not granted.',
        CloudStorageErrorCode.authorizationRequired =>
          'Google account not connected. Reconnect Google Drive.',
        _ => error.safeMessage,
      };
    }
    final message = error.toString().toLowerCase();
    if (message.contains('google sign-in cancelled')) {
      return 'Google sign-in cancelled.';
    }
    if (message.contains('android google sign-in is not configured') ||
        message.contains('ios google sign-in is not configured')) {
      return error.toString();
    }
    if (message.contains('authorization was not granted')) {
      return 'Google Drive permission not granted.';
    }
    if (message.contains(
      'google account selected, but drive permission was not granted',
    )) {
      return 'Google account selected, but Drive permission not granted.';
    }
    if (message.contains('google account not connected')) {
      return 'Google account not connected. Reconnect Google Drive.';
    }
    if (message.contains('google sign-in failed')) {
      return 'Unable to connect Google Drive. ${_withoutExceptionPrefix(error)}';
    }
    return 'Unable to connect Google Drive.';
  }

  /// Unrecognized Google failures carry the platform code and description,
  /// which is the only thing that tells connect failures apart in the field.
  static String _withoutExceptionPrefix(Object error) =>
      error.toString().replaceFirst(RegExp(r'^Exception:\s*'), '');

  Future<bool> _isProviderConnected(String providerId) async {
    try {
      return await databaseSyncRepository.isConnected(providerId: providerId);
    } on CloudStorageException catch (error) {
      if (error.code != CloudStorageErrorCode.unsupportedProvider) rethrow;
      // Not a disconnected account: signing in cannot help. The sync that
      // follows refuses the mapping, and that error is what the user sees.
      return true;
    }
  }

  Future<void> _refreshSyncState(Emitter<VaultState> emit) async {
    final mapping = await databaseSyncRepository.getMapping(state.databasePath);
    final providerId = mapping?.providerId ?? state.activeProviderId;
    final connected = await _isProviderConnected(providerId);
    // Another provider was chosen meanwhile: its own events tell its state.
    if (mapping == null && !_isActiveProvider(providerId)) return;
    _safeEmit(
      emit,
      (mapping == null ? state : _withProvider(providerId)).copyWith(
        isDriveConnected: connected,
        isDriveLinked: mapping != null,
        linkedRemoteFileName: mapping?.remoteFileName,
        autoSyncEnabled: mapping?.autoSyncEnabled ?? true,
        lastSyncAt: mapping?.lastSyncAt,
        lastSyncedLocalChecksum: mapping?.lastSyncedLocalChecksum,
        syncStatus: connected
            ? DatabaseSyncStatus.idle
            : DatabaseSyncStatus.disconnected,
        clearSyncError: true,
      ),
    );
  }

  /// Debounced auto-sync after a vault mutation. The timer outlives the
  /// handler that armed it, so it must NOT capture that handler's emitter
  /// (it is done by then — the old `emit.isDone` guard made auto-sync a
  /// silent no-op). It enqueues a sync event instead, which runs with a
  /// live emitter and shows the non-blocking syncing indicator.
  void _scheduleAutoSync() {
    if (_sessionEnded || !state.isDriveLinked || !state.autoSyncEnabled) {
      return;
    }

    _autoSyncDebounce?.cancel();
    _autoSyncDebounce = Timer(const Duration(seconds: 2), () {
      if (isClosed) {
        return;
      }
      // "Disconnected" may only mean the provider was unreachable when last
      // asked: ask again rather than drop the sync.
      add(
        state.isDriveConnected
            ? const SyncCurrentDatabaseNow(silentIfConflict: true)
            : const BackgroundDriveSync(),
      );
    });
  }

  void _safeEmit(Emitter<VaultState> emit, VaultState nextState) {
    if (isClosed || emit.isDone) {
      return;
    }
    if (!nextState.isSaving) _savers.remove(emit);
    final saving = _savers.isNotEmpty;
    emit(
      nextState.isSaving == saving
          ? nextState
          : nextState.copyWith(isSaving: saving),
    );
    if (!saving && _captureCheckDeferred) {
      _captureCheckDeferred = false;
      add(const CheckAndroidAutofillCapture());
    }
  }

  _AppleAutofillAssociationUpdate _buildAppleAutofillAssociationUpdate({
    required VaultEntry entry,
    required _AppleAutofillAssociationTarget target,
  }) {
    if (target.isWeb) {
      if (entry.url.trim().isEmpty) {
        return _AppleAutofillAssociationUpdate(
          url: target.value,
          customFields: entry.customFields,
          needsUpdate: true,
        );
      }

      if (_entryContainsAppleAutofillWebTarget(entry, target)) {
        return _AppleAutofillAssociationUpdate(
          url: entry.url,
          customFields: entry.customFields,
          needsUpdate: false,
        );
      }

      final customFields = List<VaultCustomField>.of(entry.customFields)
        ..add(
          VaultCustomField(
            key: _nextAppleAutofillCustomFieldKey(
              entry.customFields,
              target.customFieldBaseKey,
            ),
            value: target.value,
          ),
        );
      return _AppleAutofillAssociationUpdate(
        url: entry.url,
        customFields: customFields,
        needsUpdate: true,
      );
    }

    final containsAppTarget = target.isAndroidPackage
        ? _customFieldsContainAppleAutofillAndroidPackageTarget(
            entry.customFields,
            target.value,
          )
        : _customFieldsContainAppleAutofillBundleTarget(
            entry.customFields,
            target.value,
          );

    if (containsAppTarget) {
      return _AppleAutofillAssociationUpdate(
        url: entry.url,
        customFields: entry.customFields,
        needsUpdate: false,
      );
    }

    final customFields = List<VaultCustomField>.of(entry.customFields)
      ..add(
        VaultCustomField(
          key: _nextAppleAutofillCustomFieldKey(
            entry.customFields,
            target.customFieldBaseKey,
          ),
          value: target.value,
        ),
      );
    return _AppleAutofillAssociationUpdate(
      url: entry.url,
      customFields: customFields,
      needsUpdate: true,
    );
  }

  _AppleAutofillAssociationTarget? _normalizeAppleAutofillAssociationTarget({
    required String type,
    required String value,
  }) {
    final normalizedType = type.trim().toLowerCase().replaceAll(
      RegExp(r'[\s_-]+'),
      '',
    );

    if (normalizedType == 'androidpackage' ||
        normalizedType == 'packagename' ||
        normalizedType == 'androidapp') {
      final normalized = _normalizeAppleAutofillAndroidPackageComparisonValue(
        value,
      );
      if (normalized == null) {
        return null;
      }
      return _AppleAutofillAssociationTarget.androidPackage(normalized);
    }

    if (normalizedType == 'bundleid' ||
        normalizedType == 'iosbundle' ||
        normalizedType == 'iosbundleid') {
      final normalized = _normalizeAppleAutofillBundleComparisonValue(value);
      if (normalized == null) {
        return null;
      }
      return _AppleAutofillAssociationTarget.bundleId(normalized);
    }

    if (normalizedType == 'domain') {
      final target = _normalizeAppleAutofillDomainTarget(value);
      if (target == null) {
        return null;
      }
      return _AppleAutofillAssociationTarget.web(
        target,
        compareAsOrigin: false,
      );
    }

    if (normalizedType == 'url') {
      final target = _normalizeAppleAutofillUrlTarget(value);
      if (target == null) {
        return null;
      }
      return _AppleAutofillAssociationTarget.web(
        target,
        compareAsOrigin: value.trim().contains('://'),
      );
    }

    return null;
  }

  bool _entryContainsAppleAutofillWebTarget(
    VaultEntry entry,
    _AppleAutofillAssociationTarget target,
  ) {
    if (_appleAutofillWebValueMatchesTarget(entry.url, target)) {
      return true;
    }

    for (final field in entry.customFields) {
      if (!_isAppleAutofillWebFieldKey(field.key)) {
        continue;
      }
      for (final value in _splitAppleAutofillCustomFieldValues(field.value)) {
        if (_appleAutofillWebValueMatchesTarget(value, target)) {
          return true;
        }
      }
    }
    return false;
  }

  bool _customFieldsContainAppleAutofillBundleTarget(
    List<VaultCustomField> customFields,
    String target,
  ) {
    final normalizedTarget = _normalizeAppleAutofillBundleComparisonValue(
      target,
    );
    if (normalizedTarget == null) {
      return false;
    }

    for (final field in customFields) {
      if (!_isAppleAutofillBundleFieldKey(field.key)) {
        continue;
      }
      for (final value in _splitAppleAutofillCustomFieldValues(field.value)) {
        if (_normalizeAppleAutofillBundleComparisonValue(value) ==
            normalizedTarget) {
          return true;
        }
      }
    }
    return false;
  }

  bool _customFieldsContainAppleAutofillAndroidPackageTarget(
    List<VaultCustomField> customFields,
    String target,
  ) {
    final normalizedTarget =
        _normalizeAppleAutofillAndroidPackageComparisonValue(target);
    if (normalizedTarget == null) {
      return false;
    }

    for (final field in customFields) {
      if (!_isAppleAutofillAndroidPackageFieldKey(field.key)) {
        continue;
      }
      for (final value in _splitAppleAutofillCustomFieldValues(field.value)) {
        if (_normalizeAppleAutofillAndroidPackageComparisonValue(value) ==
            normalizedTarget) {
          return true;
        }
      }
    }
    return false;
  }

  bool _appleAutofillWebValueMatchesTarget(
    String value,
    _AppleAutofillAssociationTarget target,
  ) {
    final normalized = target.compareWebAsOrigin
        ? _normalizeAppleAutofillUrlTarget(value)
        : _normalizeAppleAutofillDomainTarget(value);
    return normalized != null && normalized == target.value;
  }

  String? _normalizeAppleAutofillUrlTarget(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      return null;
    }

    if (trimmed.contains('://')) {
      final uri = Uri.tryParse(trimmed);
      if (uri == null || uri.host.isEmpty) {
        return null;
      }

      final scheme = uri.scheme.toLowerCase();
      if (scheme != 'http' && scheme != 'https') {
        return null;
      }

      final host = _cleanAppleAutofillHost(uri.host);
      if (host == null) {
        return null;
      }

      return Uri(
        scheme: scheme,
        host: host,
        port: uri.hasPort ? uri.port : null,
      ).toString();
    }

    return _normalizeAppleAutofillRawHost(trimmed);
  }

  String? _normalizeAppleAutofillDomainTarget(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      return null;
    }

    if (trimmed.contains('://')) {
      final uri = Uri.tryParse(trimmed);
      if (uri == null || uri.host.isEmpty) {
        return null;
      }
      return _cleanAppleAutofillHost(uri.host);
    }

    return _normalizeAppleAutofillRawHost(trimmed);
  }

  String? _normalizeAppleAutofillRawHost(String rawValue) {
    var value = rawValue.trim();
    if (value.startsWith('//')) {
      value = value.substring(2);
    }

    final delimiterIndex = _firstAppleAutofillDelimiterIndex(value);
    if (delimiterIndex >= 0) {
      value = value.substring(0, delimiterIndex);
    }
    value = value.trim();
    if (value.isEmpty || value.contains('@')) {
      return null;
    }

    try {
      final uri = Uri.tryParse('https://$value');
      if (uri == null || uri.host.isEmpty) {
        return null;
      }
      return _cleanAppleAutofillHost(uri.host);
    } on FormatException {
      return null;
    }
  }

  String? _cleanAppleAutofillHost(String rawHost) {
    var host = rawHost.trim().toLowerCase();
    while (host.endsWith('.')) {
      host = host.substring(0, host.length - 1);
    }
    if (host.isEmpty ||
        host.length > 253 ||
        host.contains(RegExp(r'[\s/@:]'))) {
      return null;
    }
    return host;
  }

  int _firstAppleAutofillDelimiterIndex(String value) {
    var result = -1;
    for (final delimiter in const ['/', '?', '#']) {
      final index = value.indexOf(delimiter);
      if (index >= 0 && (result == -1 || index < result)) {
        result = index;
      }
    }
    return result;
  }

  String _nextAppleAutofillCustomFieldKey(
    List<VaultCustomField> customFields,
    String baseKey,
  ) {
    final existingKeys = customFields
        .map((field) => _normalizeAppleAutofillFieldKey(field.key))
        .toSet();
    final normalizedBaseKey = _normalizeAppleAutofillFieldKey(baseKey);
    if (!existingKeys.contains(normalizedBaseKey)) {
      return baseKey;
    }

    var suffix = 2;
    while (existingKeys.contains(
      _normalizeAppleAutofillFieldKey('$baseKey $suffix'),
    )) {
      suffix += 1;
    }
    return '$baseKey $suffix';
  }

  bool _isAppleAutofillWebFieldKey(String key) {
    return _isAppleAutofillUrlFieldKey(key) ||
        _isAppleAutofillDomainFieldKey(key);
  }

  bool _isAppleAutofillUrlFieldKey(String key) => isUrlFieldKey(key);

  bool _isAppleAutofillDomainFieldKey(String key) {
    final normalized = _normalizeAppleAutofillFieldKey(key);
    return normalized == 'domain' ||
        normalized == 'domains' ||
        normalized == 'webdomain' ||
        normalized == 'hostname' ||
        normalized == 'host' ||
        normalized == 'kph:domain' ||
        normalized == 'kph:webdomain' ||
        RegExp(r'^kph:domain\d+$').hasMatch(normalized) ||
        RegExp(r'^kph:webdomain\d+$').hasMatch(normalized);
  }

  bool _isAppleAutofillBundleFieldKey(String key) {
    final normalized = _normalizeAppleAutofillFieldKey(key);
    return normalized == 'iosbundle' ||
        normalized == 'iosbundleid' ||
        normalized == 'bundleid' ||
        normalized == 'applebundleid' ||
        normalized == 'kph:iosbundle' ||
        normalized == 'kph:iosbundleid' ||
        normalized == 'kph:bundleid' ||
        RegExp(r'^kph:iosbundle\d+$').hasMatch(normalized) ||
        RegExp(r'^kph:iosbundleid\d+$').hasMatch(normalized) ||
        RegExp(r'^kph:bundleid\d+$').hasMatch(normalized);
  }

  bool _isAppleAutofillAndroidPackageFieldKey(String key) {
    final normalized = _normalizeAppleAutofillFieldKey(key);
    return normalized == 'androidpackage' ||
        normalized == 'androidpackageid' ||
        normalized == 'packagename' ||
        normalized == 'androidappid' ||
        normalized == 'kph:androidpackage' ||
        normalized == 'kph:androidpackageid' ||
        normalized == 'kph:packagename' ||
        normalized == 'kph:androidappid' ||
        RegExp(r'^kph:androidpackage\d+$').hasMatch(normalized) ||
        RegExp(r'^kph:androidpackageid\d+$').hasMatch(normalized) ||
        RegExp(r'^kph:packagename\d+$').hasMatch(normalized) ||
        RegExp(r'^kph:androidappid\d+$').hasMatch(normalized);
  }

  String _normalizeAppleAutofillFieldKey(String value) {
    return value.trim().toLowerCase().replaceAll(RegExp(r'[\s_-]+'), '');
  }

  Iterable<String> _splitAppleAutofillCustomFieldValues(String value) sync* {
    for (final token in value.split(RegExp(r'[,;\s]+'))) {
      final trimmed = token.trim();
      if (trimmed.isNotEmpty) {
        yield trimmed;
      }
    }
  }

  String? _normalizeAppleAutofillBundleComparisonValue(String value) {
    var normalized = value.trim().toLowerCase();
    if (normalized.isEmpty) {
      return null;
    }
    if (normalized.startsWith('iosbundleid:')) {
      normalized = normalized.substring('iosbundleid:'.length);
    }
    normalized = normalized.replaceAll(RegExp(r'^/+'), '');
    final delimiterIndex = _firstAppleAutofillDelimiterIndex(normalized);
    if (delimiterIndex >= 0) {
      normalized = normalized.substring(0, delimiterIndex);
    }
    normalized = normalized.replaceAll(RegExp(r'/+$'), '');
    if (normalized.isEmpty || normalized.length > 255) {
      return null;
    }
    if (!RegExp(r'^[a-z0-9.-]+$').hasMatch(normalized)) {
      return null;
    }
    return normalized;
  }

  String? _normalizeAppleAutofillAndroidPackageComparisonValue(String value) {
    var normalized = value.trim().toLowerCase();
    if (normalized.isEmpty) {
      return null;
    }
    if (normalized.startsWith('androidapp:')) {
      normalized = normalized.substring('androidapp:'.length);
    }
    normalized = normalized.replaceAll(RegExp(r'^/+'), '');
    final delimiterIndex = _firstAppleAutofillDelimiterIndex(normalized);
    if (delimiterIndex >= 0) {
      normalized = normalized.substring(0, delimiterIndex);
    }
    normalized = normalized.replaceAll(RegExp(r'/+$'), '');
    if (normalized.isEmpty || normalized.length > 255) {
      return null;
    }
    if (!RegExp(r'^[a-z0-9._]+$').hasMatch(normalized)) {
      return null;
    }
    return normalized;
  }

  Future<void> _performSync(
    Emitter<VaultState> emit, {
    SyncConflictResolution? resolution,
    SyncConflict? shownConflict,
    bool silentIfConflict = false,
    bool emitSyncingStatus = true,
  }) async {
    if (!state.isDriveConnected || !state.isDriveLinked) {
      return;
    }

    if (emitSyncingStatus) {
      _safeEmit(
        emit,
        state.copyWith(
          syncStatus: DatabaseSyncStatus.syncing,
          clearSyncError: true,
        ),
      );
    }

    final providerId = state.activeProviderId;

    // spec-008 T507: an interrupted merge upload is triaged before any
    // ordinary sync touches the remote. The disposition is not surfaced
    // here — a stale or handed-off record simply lets `syncNow` find the
    // conflict and keep it as persistent status, never a modal.
    await _recoverPendingMergeUpload();

    try {
      final result = await syncDatabaseNow(
        state.databasePath,
        resolution: resolution,
        shownConflict: shownConflict,
      );
      if (!_isActiveProvider(providerId)) return;

      if (result is SyncNowConflict) {
        _safeEmit(
          emit,
          state.copyWith(
            syncStatus: DatabaseSyncStatus.conflict,
            pendingSyncConflict: result.conflict,
          ),
        );

        if (!silentIfConflict) {
          _safeEmit(
            emit,
            state.copyWith(
              syncError: 'Sync conflict detected. Choose how to proceed.',
            ),
          );
        }
        return;
      }

      final mapping = await databaseSyncRepository.getMapping(
        state.databasePath,
      );

      _safeEmit(
        emit,
        state.copyWith(
          syncStatus: DatabaseSyncStatus.success,
          linkedRemoteFileName: mapping?.remoteFileName,
          lastSyncAt: mapping?.lastSyncAt ?? DateTime.now(),
          lastSyncedLocalChecksum: mapping?.lastSyncedLocalChecksum,
          isOffline: false,
          clearSyncError: true,
          clearSyncConflict: true,
        ),
      );
    } catch (e, st) {
      if (!_isActiveProvider(providerId)) return;
      if (isCloudAuthorizationRequired(e)) {
        _emitDriveAuthorizationRequired(emit, providerId);
        return;
      }
      if (e is SocketException || _isNetworkUnavailable(e)) {
        // T7 non-negotiable: offline is derived ONLY from a connection-level
        // failure (SocketException, or the provider port's typed
        // `networkUnavailable` which wraps exactly that) — never from an
        // HTTP error status, which stays in the `error` branch below. A
        // transient 500 must not be mistaken for "you are offline". Also
        // reset syncStatus away from `syncing` (set just above, before the
        // failed await) — otherwise the UI is stuck showing an
        // indeterminate spinner forever while offline instead of the
        // dedicated offline card.
        logError('Drive sync failed: no connection.', e, st);
        _safeEmit(
          emit,
          state.copyWith(syncStatus: DatabaseSyncStatus.idle, isOffline: true),
        );
        return;
      }
      logError('Drive sync failed.', e, st);
      final message = _providerErrorMessage(
        providerId,
        e,
        google: 'Unable to sync with Google Drive.',
      );
      _safeEmit(
        emit,
        state.copyWith(
          syncStatus: DatabaseSyncStatus.error,
          syncError: message,
          syncFailure: message,
          isOffline: false,
        ),
      );
    }
  }

  static bool _isNetworkUnavailable(Object error) =>
      error is CloudStorageException &&
      error.code == CloudStorageErrorCode.networkUnavailable;

  // ---------------------------------------------------------------------
  // spec-008 T505 — merge commands. Forwarded to the coordinator; no
  // download/open/diff/write/upload workflow lives here.
  // ---------------------------------------------------------------------

  Future<MergeDatabaseId?> _mergeDatabaseId() async {
    final resolve = resolveDatabaseId;
    if (resolve == null) return null;
    final id = await resolve(state.databasePath);
    return id == null ? null : MergeDatabaseId(id);
  }

  Future<void> _recoverPendingMergeUpload() async {
    final coordinator = syncMergeCoordinator;
    if (coordinator == null) return;
    try {
      final databaseId = await _mergeDatabaseId();
      if (databaseId == null) return;
      await coordinator.recoverPending(databaseId);
    } catch (e, st) {
      // ponytail: recovery failing must not block the sync that follows —
      // the record stays on disk and is retried on the next sync.
      logError('Pending merge upload recovery failed.', e, st);
    }
  }

  Future<void> _runMergeCommand(
    Emitter<VaultState> emit,
    Future<void> Function(SyncMergeCoordinator coordinator) body,
  ) async {
    final coordinator = syncMergeCoordinator;
    if (coordinator == null) {
      _safeEmit(
        emit,
        state.copyWith(
          mergeFailureCode: MergeFailureCode.mergePreconditionFailed,
        ),
      );
      return;
    }
    _safeEmit(
      emit,
      state.copyWith(
        isMergeBusy: true,
        clearMergeFailureCode: true,
        clearMergeCommitOutcome: true,
      ),
    );
    try {
      await body(coordinator);
    } on SyncMergeFailure catch (failure) {
      _safeEmit(
        emit,
        state.copyWith(
          mergeFailureCode: failure.code,
          mergeReview: coordinator.currentReview,
          clearMergeReview: coordinator.currentReview == null,
        ),
      );
    } catch (e, st) {
      logError('Merge command failed.', e, st);
      _safeEmit(
        emit,
        state.copyWith(
          mergeFailureCode: MergeFailureCode.mergePreconditionFailed,
        ),
      );
    } finally {
      _safeEmit(emit, state.copyWith(isMergeBusy: false));
    }
  }

  Future<void> _onStartSyncMergeReview(
    StartSyncMergeReview event,
    Emitter<VaultState> emit,
  ) {
    return _runMergeCommand(emit, (coordinator) async {
      final databaseId = await _mergeDatabaseId();
      if (databaseId == null) {
        throw const SyncMergeFailure(MergeFailureCode.mergePreconditionFailed);
      }
      final summary = await coordinator.startReview(databaseId);
      _safeEmit(emit, state.copyWith(mergeReview: summary));
    });
  }

  Future<void> _onUpdateSyncMergeDecision(
    UpdateSyncMergeDecision event,
    Emitter<VaultState> emit,
  ) {
    return _runMergeCommand(emit, (coordinator) async {
      final summary = await coordinator.updateDecision(
        decisionId: event.decisionId,
        choice: event.choice,
      );
      _safeEmit(emit, state.copyWith(mergeReview: summary));
    });
  }

  Future<void> _onApplySyncMergeShortcut(
    ApplySyncMergeShortcut event,
    Emitter<VaultState> emit,
  ) {
    return _runMergeCommand(emit, (coordinator) async {
      final summary = await coordinator.applyShortcut(event.shortcut);
      _safeEmit(emit, state.copyWith(mergeReview: summary));
    });
  }

  Future<void> _onCommitSyncMerge(
    CommitSyncMerge event,
    Emitter<VaultState> emit,
  ) {
    return _runMergeCommand(emit, (coordinator) async {
      final outcome = await coordinator.commit();
      _safeEmit(
        emit,
        state.copyWith(
          mergeCommitOutcome: outcome,
          mergeReview: coordinator.currentReview,
          clearMergeReview: coordinator.currentReview == null,
        ),
      );
      final localChanged = switch (outcome) {
        MergeApplied() => true,
        MergeRejected(:final localCommitCompleted) => localCommitCompleted,
        MergeNeedsReview() => false,
      };
      if (localChanged) {
        if (state.isSaving) {
          _safeEmit(emit, state.copyWith(isSyncReloadPending: true));
        } else {
          await _reload(
            emit,
            currentGroupId: state.currentGroupId,
            keepLoadingFlag: false,
          );
        }
      }
      if (outcome is MergeApplied) {
        final mapping = await databaseSyncRepository.getMapping(
          state.databasePath,
        );
        _safeEmit(
          emit,
          state.copyWith(
            syncStatus: DatabaseSyncStatus.success,
            lastSyncAt: mapping?.lastSyncAt,
            lastSyncedLocalChecksum: mapping?.lastSyncedLocalChecksum,
            clearSyncError: true,
            clearSyncConflict: true,
          ),
        );
      }
    });
  }

  Future<void> _onCancelSyncMerge(
    CancelSyncMerge event,
    Emitter<VaultState> emit,
  ) {
    return _runMergeCommand(emit, (coordinator) async {
      await coordinator.cancel();
      _safeEmit(emit, state.copyWith(clearMergeReview: true));
    });
  }

  void _onClearSyncMergeOutcome(
    ClearSyncMergeOutcome event,
    Emitter<VaultState> emit,
  ) {
    _safeEmit(
      emit,
      state.copyWith(
        clearMergeCommitOutcome: true,
        clearMergeFailureCode: true,
      ),
    );
  }

  @override
  Future<void> close() {
    _autoSyncDebounce?.cancel();
    _droppedCaptures?.cancel();
    return super.close();
  }

  /// spec-019 T010 — the records the list shows: the selected folder's
  /// subtree, then the search, then the sort, in that order.
  ///
  /// [folderIds] is the selected folder **and every descendant** (FR-006h), or
  /// null for no folder filter at all. It is passed in rather than read from
  /// `state` because two callers change `currentGroupId` in the same
  /// `copyWith` that sets this list, so `state` still holds the old folder
  /// while this runs.
  List<VaultEntry> _computeVisibleEntries({
    required List<VaultEntry> entries,
    required String searchQuery,
    required VaultEntrySort sortBy,
    required Set<String>? folderIds,
  }) {
    final normalizedQuery = _normalizeSearchText(searchQuery);
    final compactQuery = normalizedQuery.replaceAll(' ', '');

    var filtered = entries
        .where((entry) {
          if (folderIds != null && !folderIds.contains(entry.groupId)) {
            return false;
          }

          if (normalizedQuery.isNotEmpty) {
            final inTitle = _matchesSearchValue(
              entry.title,
              normalizedQuery,
              compactQuery,
            );
            final inUser = _matchesSearchValue(
              entry.username,
              normalizedQuery,
              compactQuery,
            );
            final inUrl = _matchesSearchValue(
              entry.url,
              normalizedQuery,
              compactQuery,
            );
            final inNotes = _matchesSearchValue(
              entry.notes,
              normalizedQuery,
              compactQuery,
            );
            final inCustom = entry.customFields.any(
              (field) =>
                  _matchesSearchValue(
                    field.key,
                    normalizedQuery,
                    compactQuery,
                  ) ||
                  _matchesSearchValue(
                    field.value,
                    normalizedQuery,
                    compactQuery,
                  ),
            );
            if (!(inTitle || inUser || inUrl || inNotes || inCustom)) {
              return false;
            }
          }

          return true;
        })
        .toList(growable: false);

    filtered.sort((a, b) {
      switch (sortBy) {
        case VaultEntrySort.titleAsc:
          return a.title.toLowerCase().compareTo(b.title.toLowerCase());
        case VaultEntrySort.titleDesc:
          return b.title.toLowerCase().compareTo(a.title.toLowerCase());
        case VaultEntrySort.usernameAsc:
          return a.username.toLowerCase().compareTo(b.username.toLowerCase());
      }
    });

    return filtered;
  }

  bool _matchesSearchValue(
    String value,
    String normalizedQuery,
    String compactQuery,
  ) {
    final normalizedValue = _normalizeSearchText(value);
    if (normalizedValue.contains(normalizedQuery)) {
      return true;
    }

    if (compactQuery.isEmpty) {
      return false;
    }

    final compactValue = normalizedValue.replaceAll(' ', '');
    return compactValue.contains(compactQuery);
  }

  String _normalizeSearchText(String value) {
    final lowered = value.toLowerCase();
    final folded = _foldAccents(lowered);
    final normalized = folded
        .replaceAll(RegExp(r'[^a-z0-9]+'), ' ')
        .trim()
        .replaceAll(RegExp(r'\s+'), ' ');
    return normalized;
  }

  String _foldAccents(String value) {
    return value
        .replaceAll(RegExp(r'[àáâãäåāăą]'), 'a')
        .replaceAll(RegExp(r'[çćĉċč]'), 'c')
        .replaceAll(RegExp(r'[ďđ]'), 'd')
        .replaceAll(RegExp(r'[èéêëēĕėęě]'), 'e')
        .replaceAll(RegExp(r'[ĝğġģ]'), 'g')
        .replaceAll(RegExp(r'[ĥħ]'), 'h')
        .replaceAll(RegExp(r'[ìíîïĩīĭįı]'), 'i')
        .replaceAll(RegExp(r'[ĵ]'), 'j')
        .replaceAll(RegExp(r'[ķ]'), 'k')
        .replaceAll(RegExp(r'[ĺļľŀł]'), 'l')
        .replaceAll(RegExp(r'[ñńņňŉŋ]'), 'n')
        .replaceAll(RegExp(r'[òóôõöøōŏő]'), 'o')
        .replaceAll(RegExp(r'[ŕŗř]'), 'r')
        .replaceAll(RegExp(r'[śŝşš]'), 's')
        .replaceAll(RegExp(r'[ţťŧ]'), 't')
        .replaceAll(RegExp(r'[ùúûüũūŭůűų]'), 'u')
        .replaceAll(RegExp(r'[ŵ]'), 'w')
        .replaceAll(RegExp(r'[ýÿŷ]'), 'y')
        .replaceAll(RegExp(r'[źżž]'), 'z');
  }

  Set<String> _buildDuplicateKeys(List<VaultEntry> entries) {
    return entries
        .map(
          (entry) => _entryDuplicateKey(
            title: entry.title,
            username: entry.username,
            url: entry.url,
          ),
        )
        .toSet();
  }

  String _entryDuplicateKey({
    required String title,
    required String username,
    required String url,
  }) {
    String normalize(String value) {
      return value.trim().toLowerCase();
    }

    return '${normalize(title)}|${normalize(username)}|${normalize(url)}';
  }

  String _buildCsvImportMessage({
    required int importedCount,
    required int skippedTotal,
    required int duplicateCount,
  }) {
    if (skippedTotal == 0) {
      return 'Imported $importedCount records from CSV.';
    }
    if (duplicateCount == 0) {
      return 'Imported $importedCount records from CSV. Skipped $skippedTotal.';
    }
    return 'Imported $importedCount records from CSV. Skipped $skippedTotal ($duplicateCount duplicates).';
  }

  List<String> _normalizeExpandedGroupIds({
    required List<VaultGroup> groups,
    required String rootGroupId,
    required String currentGroupId,
    required List<String> previousExpanded,
  }) {
    final existingIds = groups.map((group) => group.id).toSet();
    final byId = {for (final group in groups) group.id: group};

    final expanded = <String>{
      for (final id in previousExpanded)
        if (existingIds.contains(id)) id,
      rootGroupId,
    };

    VaultGroup? cursor = byId[currentGroupId];
    while (cursor != null) {
      expanded.add(cursor.id);
      final parentId = cursor.parentId;
      cursor = parentId == null ? null : byId[parentId];
    }

    return expanded.toList()..sort();
  }
}

class _AppleAutofillAssociationTarget {
  const _AppleAutofillAssociationTarget._({
    required this.value,
    required this.customFieldBaseKey,
    required this.isWeb,
    this.isAndroidPackage = false,
    this.compareWebAsOrigin = false,
  });

  const _AppleAutofillAssociationTarget.web(
    String value, {
    required bool compareAsOrigin,
  }) : this._(
         value: value,
         customFieldBaseKey: 'KPH: URL',
         isWeb: true,
         compareWebAsOrigin: compareAsOrigin,
       );

  const _AppleAutofillAssociationTarget.bundleId(String value)
    : this._(value: value, customFieldBaseKey: 'KPH: iosBundle', isWeb: false);

  const _AppleAutofillAssociationTarget.androidPackage(String value)
    : this._(
        value: value,
        customFieldBaseKey: 'KPH: androidPackage',
        isWeb: false,
        isAndroidPackage: true,
      );

  final String value;
  final String customFieldBaseKey;
  final bool isWeb;
  final bool isAndroidPackage;
  final bool compareWebAsOrigin;
}

class _AppleAutofillAssociationUpdate {
  const _AppleAutofillAssociationUpdate({
    required this.url,
    required this.customFields,
    required this.needsUpdate,
  });

  final String url;
  final List<VaultCustomField> customFields;
  final bool needsUpdate;
}

extension<T> on Iterable<T> {
  T? get firstOrNull {
    if (isEmpty) {
      return null;
    }
    return first;
  }
}
