import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:loggy/loggy.dart';

import '../../data/services/desktop_browser_autofill_cache.dart';
import '../../data/services/desktop_browser_autofill_reveal_bridge_service.dart';
import '../../data/services/desktop_browser_pending_generation_service.dart';
import '../../data/services/desktop_browser_save_service.dart';
import '../../data/services/desktop_passkey_approval_service.dart';
import '../../data/services/vault_kdbx_service.dart';
import '../../domain/models/apple_autofill_v2_models.dart';
import '../../domain/models/vault_entry.dart';
import 'apple_autofill_v2_coordinator.dart';
import 'passkey_coordinator.dart';
import 'session_secret_holder.dart';

class DesktopBrowserAutofillCoordinator
    implements AppleAutofillV2CoordinatorContract {
  DesktopBrowserAutofillCoordinator({
    required this.store,
    required this.mapper,
    required this.revealBridge,
    this.pendingGeneration,
    this.passkeyCoordinator,
    this.passkeyApprovals,
    this.saveService,
    this.vaultKdbxService,
    this.sessionSecretHolder,
    this.currentKeyFilePath,
    this.settingsChange,
    this.openDatabase,
    this.settingsWait = const Duration(seconds: 10),
    this.refreshNativeHost,
  });

  final DesktopBrowserAutofillCacheStore store;
  final DesktopBrowserAutofillMetadataMapper mapper;
  final DesktopBrowserAutofillRevealBridgeService revealBridge;

  /// 009 / B004 — in-memory pending generated secrets. Lock and vault close
  /// route through [clearCredentials]; a database switch is caught by
  /// [publishVault]. A republish of the same vault keeps them.
  final DesktopBrowserPendingGenerationService? pendingGeneration;

  /// spec 023 US3 — writes a created passkey to the open vault. Null in a host
  /// that cannot write one, and then the bridge never advertises
  /// `passkeyCreateV1`.
  final PasskeyCoordinator? passkeyCoordinator;

  /// spec 023 — where the bridge's confirmations are answered.
  final DesktopPasskeyApprovalService? passkeyApprovals;

  /// Logins submitted in the browser, offered for saving. It works on the open
  /// vault through [vaultKdbxService] with the secret of the session; without
  /// either, the bridge never advertises `saveCredentialV1`.
  final DesktopBrowserSaveService? saveService;
  final VaultKdbxService? vaultKdbxService;
  final SessionSecretHolder? sessionSecretHolder;

  /// spec 014 FR-8: the active database's key-file path, read from its
  /// security profile at write time — the same source `VaultBloc` reads.
  ///
  /// Resolved per write rather than captured at publish: the publish contract
  /// carries only the path and the entries, and a key file that is added or
  /// changed mid-session would make a captured copy wrong. Without it a
  /// key-file-protected vault cannot be opened, so the write fails after the
  /// user has already confirmed.
  final Future<String?> Function()? currentKeyFilePath;

  /// A settings change under way, null when there is none. A login saved during
  /// a re-key waits for it, for [settingsWait] at most at each of its two steps:
  /// under the native host's 30 s, so the browser still hears how it ended.
  final Future<void>? Function()? settingsChange;
  final Duration settingsWait;

  /// The open database: its registry id, which a rename keeps, and where its
  /// file is now.
  final Future<({String id, String path})?> Function()? openDatabase;

  /// Brings the installed native host up to this app's version. It never
  /// throws, and it runs once per app start, at the first publish.
  final Future<bool> Function()? refreshNativeHost;
  bool _nativeHostRefreshed = false;

  /// Counts the clears, so that a publish one overtook stops there instead of
  /// touching what a newer session has published.
  int _clears = 0;

  /// The vault of the last publish: pending generated secrets belong to it.
  String? _publishedDatabasePath;

  @override
  Future<void> publishVault({
    required String databasePath,
    required List<VaultEntry> entries,
  }) async {
    // Every vault reload republishes; only another vault drops the secrets.
    if (databasePath != _publishedDatabasePath) pendingGeneration?.clearAll();
    _publishedDatabasePath = databasePath;
    if (store.directory == null) {
      return;
    }
    if (!_nativeHostRefreshed) {
      _nativeHostRefreshed = true;
      if (refreshNativeHost case final refresh?) unawaited(refresh());
    }
    final clears = _clears;
    var metadataPublished = false;
    try {
      await store.writeMetadataCache(
        mapper.mapVault(databasePath: databasePath, entries: entries),
      );
      // That clear was queued behind the write, and removed it.
      if (clears != _clears) return;
      metadataPublished = true;
      ({String id, String path})? open;
      try {
        open = await openDatabase?.call();
      } catch (e, st) {
        // Without it a rename is not followed; the rest works.
        logWarning('Desktop browser Autofill database lookup failed.', e, st);
      }
      if (clears != _clears) return;
      final vaultId = open?.path == databasePath ? open?.id : null;
      // spec 023: the bridge's passkey hooks are bound per session, because
      // both need the path of the vault that is open right now. Rebinding on
      // every publish is what keeps a write from landing in the vault the user
      // just switched away from.
      _bindPasskeyHooks(databasePath, vaultId);
      _bindSaves(databasePath, vaultId, entries);
      await revealBridge.start(databasePath: databasePath, entries: entries);
    } catch (e, st) {
      if (clears != _clears) return;
      await _cleanupAfterPublishFailure(metadataPublished: metadataPublished);
      logWarning('Desktop browser Autofill cache publish failed.', e, st);
    }
  }

  Future<void> _cleanupAfterPublishFailure({
    required bool metadataPublished,
  }) async {
    try {
      pendingGeneration?.clearAll();
      _unbindPasskeyHooks();
      saveService?.unbind();
      await revealBridge.stop();
      if (!metadataPublished) {
        await store.clearCredentials();
      }
    } catch (e, st) {
      logWarning('Desktop browser Autofill cache cleanup failed.', e, st);
    }
  }

  /// spec 023 — the two callbacks `/passkey-assert` and `/passkey-create` need.
  ///
  /// Both are cleared by [_unbindPasskeyHooks] on teardown, so a bridge that
  /// outlived its vault answers nothing rather than writing to a path that is
  /// no longer open.
  void _bindPasskeyHooks(String databasePath, String? vaultId) {
    final filePath = _filePath(databasePath, vaultId);
    final approvals = passkeyApprovals;
    final coordinator = passkeyCoordinator;
    revealBridge.confirmPasskeyAssertion = approvals?.request;
    revealBridge.cancelPasskeyPrompt = approvals?.cancel;
    if (approvals == null || coordinator == null) {
      revealBridge.confirmPasskeyCreation = null;
      revealBridge.writePasskey = null;
      return;
    }
    revealBridge.confirmPasskeyCreation = approvals.requestCreation;
    revealBridge.writePasskey =
        ({
          required String? entryId,
          required String relyingPartyId,
          required String username,
          required Uint8List? userHandle,
          required bool replaceExisting,
          required bool userVerified,
          bool Function()? isAnswerable,
        }) async {
          // The bridge has checked the lock right before this call.
          final locks = revealBridge.lockCount?.call();
          final ended = sessionSecretHolder?.endedSessions;
          final keyFilePath = await _settledKeyFilePath();
          final result = await coordinator.createPasskey(
            databasePath: await filePath(),
            keyFilePath: keyFilePath,
            entryId: entryId,
            relyingPartyId: relyingPartyId,
            username: username,
            userHandle: userHandle,
            replaceExisting: replaceExisting,
            userVerified: userVerified,
            isOpen: () =>
                // The session may have ended during the wait above.
                sessionSecretHolder?.endedSessions == ended &&
                (isAnswerable?.call() ?? true) &&
                !(revealBridge.isLocked?.call() ?? false) &&
                revealBridge.lockCount?.call() == locks,
          );
          final created = result.created;
          if (created == null) {
            return PasskeyCreationOutcome(
              reason: switch (result.outcome) {
                PasskeyOutcome.vaultLocked => 'vault_locked',
                PasskeyOutcome.alreadyExists => 'already_exists',
                PasskeyOutcome.notFound => 'no_credential',
                PasskeyOutcome.failed || PasskeyOutcome.done => 'write_failed',
              },
            );
          }
          // The vault on disk now holds a passkey this session's caches do
          // not. Until they are rebuilt, `_findPasskeys` cannot see the new
          // credential and the bridge may not even advertise
          // `passkeyAssertV1`, so signing in right after registering would
          // fall through to the browser. The app window republishes on the
          // reload this asks for.
          approvals.notePasskeyWritten();
          return PasskeyCreationOutcome(
            reason: null,
            credentialId: _base64UrlUnpadded(created.passkey.credentialId),
            attestationObject: _base64UrlUnpadded(created.attestationObject),
            publicKeyCose: _base64UrlUnpadded(created.publicKeyCose),
          );
        };
  }

  void _bindSaves(
    String databasePath,
    String? vaultId,
    List<VaultEntry> entries,
  ) {
    final filePath = _filePath(databasePath, vaultId);
    final vault = vaultKdbxService;
    final session = sessionSecretHolder;
    if (vault == null || session == null) return;
    saveService?.bind(
      databasePath: databasePath,
      vaultId: vaultId,
      vault: (
        entries: entries,
        loadEntries: () async {
          final keyFilePath = await _settledKeyFilePath();
          return vault.loadAllEntries(
            databasePath: await filePath(),
            password: session.read(),
            keyFilePath: keyFilePath,
          );
        },
        write:
            ({
              required String? entryId,
              required String origin,
              required String username,
              required String password,
              required bool Function(List<VaultEntry> now) isAgreed,
              required bool Function() isOpen,
            }) async {
              final keyFilePath = await _settledKeyFilePath();
              final path = await filePath();
              final written = entryId == null
                  ? await vault.createEntryIf(
                      databasePath: path,
                      password: session.read(),
                      keyFilePath: keyFilePath,
                      title: Uri.parse(origin).host,
                      username: username,
                      entryPassword: password,
                      url: origin,
                      onlyIf: isAgreed,
                      isOpen: isOpen,
                    )
                  : await vault.patchEntry(
                      databasePath: path,
                      password: session.read(),
                      keyFilePath: keyFilePath,
                      entryId: entryId,
                      onlyIf: isAgreed,
                      isOpen: isOpen,
                      change: (_) =>
                          (password: password, url: null, customFields: null),
                    );
              if (!written) return false;
              // As after a passkey: the app window reloads, republishes and
              // syncs.
              passkeyApprovals?.notePasskeyWritten();
              return true;
            },
      ),
    );
  }

  /// Where the file of the vault bound now is when asked: a rename moves it.
  /// Only for that vault, and in the session that bound it.
  Future<String> Function() _filePath(String databasePath, String? vaultId) {
    final ended = sessionSecretHolder?.endedSessions;
    return () async {
      if (vaultId == null) return databasePath;
      final open = await openDatabase?.call();
      return open?.id == vaultId && sessionSecretHolder?.endedSessions == ended
          ? open!.path
          : databasePath;
    };
  }

  /// The key file once no re-key is under way; the session's secret is right
  /// then too. One that starts later queues behind the caller's own access.
  Future<String?> _settledKeyFilePath() async {
    final waited = Stopwatch()..start();
    while (true) {
      await settingsChange?.call()?.timeout(
        settingsWait - waited.elapsed,
        onTimeout: () {},
      );
      final path = await currentKeyFilePath?.call();
      if (settingsChange?.call() == null || waited.elapsed >= settingsWait) {
        return path;
      }
    }
  }

  void _unbindPasskeyHooks() {
    revealBridge.confirmPasskeyAssertion = null;
    revealBridge.cancelPasskeyPrompt = null;
    revealBridge.confirmPasskeyCreation = null;
    revealBridge.writePasskey = null;
    passkeyApprovals?.declineAll();
  }

  static String _base64UrlUnpadded(Uint8List bytes) =>
      base64Url.encode(bytes).replaceAll('=', '');

  @override
  Future<void> clearCredentials({String? databasePath}) async {
    _clears++;
    _publishedDatabasePath = null;
    pendingGeneration?.clearAll();
    _unbindPasskeyHooks();
    saveService?.unbind();
    try {
      // Queued together: a delete that waited for the bridge could remove what
      // a newer session has published meanwhile.
      await Future.wait([
        revealBridge.stop(),
        if (store.directory != null) store.clearCredentials(),
      ]);
    } catch (e, st) {
      logWarning('Desktop browser Autofill cache clear failed.', e, st);
      throw const AutofillClearException();
    }
  }

  /// 009 / B005 — hands a pending generated secret to the app's normal
  /// new-entry/save flow, exactly once. The app owns the vault mutation;
  /// the page/extension never reach this path and cannot auto-save.
  /// Slice B1/B2 (native `generatePendingEntry` + Generate UI) call this.
  PendingGeneratedNewEntryDraft? consumePendingGenerationForNewEntry({
    required String id,
    required String origin,
  }) {
    return pendingGeneration?.consume(id, origin: origin);
  }

  @override
  Future<List<AppleAutofillV2PendingAssociation>> readPendingAssociations({
    String? databasePath,
  }) async {
    final databaseId = databasePath == null || databasePath.trim().isEmpty
        ? null
        : DesktopBrowserAutofillMetadataMapper.databaseIdForPath(databasePath);
    if (databaseId == null) {
      return const [];
    }
    if (store.directory == null) {
      return const [];
    }

    try {
      final pending = await store.readPendingAssociations();
      return pending
          .where((association) => association.databaseId == databaseId)
          .map(
            (association) => AppleAutofillV2PendingAssociation(
              id: association.id,
              databaseId: association.databaseId,
              entryId: association.entryId,
              serviceIdentifierType: association.serviceIdentifierType,
              serviceIdentifierValue: association.serviceIdentifierValue,
              displayService: association.displayService,
              createdAtEpochMs: association.createdAtEpochMs,
              platform: association.platform,
            ),
          )
          .toList(growable: false);
    } catch (e, st) {
      logWarning('Desktop browser Autofill pending read failed.', e, st);
      return const [];
    }
  }

  @override
  Future<void> clearPendingAssociations({List<String>? ids}) async {
    if (store.directory == null) {
      return;
    }
    try {
      await store.clearPendingAssociations(ids: ids);
    } catch (e, st) {
      logWarning('Desktop browser Autofill pending clear failed.', e, st);
    }
  }
}

class CompositeAutofillV2Coordinator
    implements AppleAutofillV2CoordinatorContract {
  CompositeAutofillV2Coordinator(this.coordinators);

  final List<AppleAutofillV2CoordinatorContract> coordinators;

  /// Bumped by every clear, so a publish it overtook can tell.
  int _clears = 0;

  /// The last publish since the last clear: what should be published now.
  ({String databasePath, List<VaultEntry> entries})? _latest;

  @override
  Future<void> publishVault({
    required String databasePath,
    required List<VaultEntry> entries,
  }) async {
    final clears = _clears;
    _latest = (databasePath: databasePath, entries: entries);
    for (final coordinator in coordinators) {
      await coordinator.publishVault(
        databasePath: databasePath,
        entries: entries,
      );
      // A lock does not wait for a publish (it could be stuck): the publish
      // undoes whatever it wrote after the clear instead.
      if (clears != _clears) return _undoOvertaken();
    }
  }

  /// Clears what an overtaken publish wrote. If a newer one has started
  /// since, that one is written again instead, over the late write. The
  /// desktop coordinator stops by itself, and touching it here would drop the
  /// logins waiting in the newer session.
  Future<void> _undoOvertaken() async {
    while (true) {
      final clears = _clears;
      final latest = _latest;
      if (latest == null) {
        try {
          await _clearAll(null, overtaken: true);
        } on AutofillClearException {
          // Best effort, and already logged: publishing never throws.
        }
      } else {
        for (final coordinator in coordinators) {
          if (coordinator is DesktopBrowserAutofillCoordinator) continue;
          await coordinator.publishVault(
            databasePath: latest.databasePath,
            entries: latest.entries,
          );
          if (clears != _clears) break;
        }
      }
      if (clears == _clears && latest == _latest) return;
    }
  }

  @override
  Future<void> clearCredentials({String? databasePath}) {
    _clears++;
    _latest = null;
    return _clearAll(databasePath);
  }

  /// [overtaken]: undoes a publish. The desktop one stops by itself, and its
  /// clear would drop the logins waiting in a newer session.
  Future<void> _clearAll(String? databasePath, {bool overtaken = false}) async {
    var failed = false;
    // Started together: a clear that hangs must not leave the others to run
    // late, over what a newer session published.
    await Future.wait([
      for (final coordinator in coordinators)
        if (!overtaken || coordinator is! DesktopBrowserAutofillCoordinator)
          () async {
            try {
              await coordinator.clearCredentials(databasePath: databasePath);
            } catch (_) {
              failed = true;
            }
          }(),
    ]);
    if (failed) throw const AutofillClearException();
  }

  @override
  Future<List<AppleAutofillV2PendingAssociation>> readPendingAssociations({
    String? databasePath,
  }) async {
    final result = <AppleAutofillV2PendingAssociation>[];
    final seen = <String>{};
    for (final coordinator in coordinators) {
      final pending = await coordinator.readPendingAssociations(
        databasePath: databasePath,
      );
      for (final association in pending) {
        if (seen.add(association.id)) {
          result.add(association);
        }
      }
    }
    result.sort((a, b) => a.createdAtEpochMs.compareTo(b.createdAtEpochMs));
    return result;
  }

  @override
  Future<void> clearPendingAssociations({List<String>? ids}) async {
    for (final coordinator in coordinators) {
      await coordinator.clearPendingAssociations(ids: ids);
    }
  }
}
