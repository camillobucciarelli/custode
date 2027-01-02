import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:loggy/loggy.dart';
import 'package:path/path.dart' as p;

import '../../data/datasources/local_data_source.dart';
import '../../data/datasources/secure_data_source.dart';
import '../../data/services/database_rename_transaction.dart';
import '../../data/services/vault_kdbx_service.dart';
import '../../domain/usecases/store_master_password.dart';
import '../../domain/entities/database_record.dart';
import '../../domain/entities/database_security_profile.dart';
import '../../domain/repositories/database_file_repository.dart';
import '../../domain/repositories/database_registry_repository.dart';
import '../../domain/repositories/database_security_repository.dart';
import '../../domain/repositories/database_sync_repository.dart';
import '../../domain/models/sync_merge_models.dart' show MergeDatabaseId;
import '../../../../core/utils/mobile_file_storage.dart';
import 'apple_autofill_v2_coordinator.dart';
import 'dated_backup_path.dart';
import 'session_secret_holder.dart';
import 'sync_merge_coordinator.dart';

class DatabaseSettingsUpdateRequest {
  const DatabaseSettingsUpdateRequest({
    required this.currentDatabasePath,
    required this.fileName,
    required this.keyFilePath,
    required this.biometricProtectionEnabled,
    required this.changePassword,
    required this.inactivityLockTimeoutSeconds,
    this.currentPassword,
    this.newPassword,
  });

  final String currentDatabasePath;
  final String fileName;
  final String? keyFilePath;
  final bool biometricProtectionEnabled;
  final bool changePassword;
  final int? inactivityLockTimeoutSeconds;
  final String? currentPassword;
  final String? newPassword;
}

class DatabaseSettingsUpdateResult {
  const DatabaseSettingsUpdateResult({
    required this.databasePath,
    required this.passwordChanged,
    this.passwordMayRemain = false,
  });

  /// The change stands, but a stored password that should be gone may not be.
  final bool passwordMayRemain;

  final String databasePath;
  final bool passwordChanged;
}

/// The database was closed, but not everything a close promises was done.
class DatabaseCloseException implements Exception {
  const DatabaseCloseException({
    required this.autofillCleared,
    required this.deselected,
  });

  /// False when published credentials may still be available to AutoFill.
  final bool autofillCleared;

  /// False when the registry may still hold the database as the active one.
  final bool deselected;
}

/// A password or key file change failed after the file took it and could not be
/// rolled back: the new credential is the one that opens the vault.
class CredentialKeptException implements Exception {
  const CredentialKeptException({this.passwordMayRemain = false});

  final bool passwordMayRemain;

  String get message =>
      'The new password or key file is in place: the change could not be '
      'rolled back. Some settings may not be saved.'
      '${passwordMayRemain ? ' ${const StoredPasswordMayRemainException().message}' : ''}';

  @override
  String toString() => message;
}

class VaultSessionCoordinator {
  VaultSessionCoordinator({
    required this.databaseFileRepository,
    required this.databaseRenameTransaction,
    required this.localDataSource,
    required this.databaseRegistryRepository,
    required this.databaseSecurityRepository,
    required this.secureDataSource,
    required this.databaseSyncRepository,
    required this.vaultKdbxService,
    required this.sessionSecretHolder,
    this.appleAutofillV2Coordinator = const NoopAppleAutofillV2Coordinator(),
    this.syncMergeCoordinator,
    this.onDatabaseClosed,
    this.settingsWait = settingsChangeWait,
  });

  /// How long a full lock waits for a settings change still running, so that a
  /// re-key cannot end under a session unlocked meanwhile. Bounded: a change
  /// that never ends must not keep the unlock screen away.
  static const settingsChangeWait = Duration(seconds: 30);
  final Duration settingsWait;

  /// What else must not outlive the open database; a lock keeps it.
  final Future<void> Function()? onDatabaseClosed;

  /// spec 008 T102: every database file mutation (rename, rollback rename,
  /// pre-rekey backup copy) goes through this domain port; the coordinator
  /// performs no direct `dart:io` mutation.
  final DatabaseFileRepository databaseFileRepository;

  /// spec 008 T106: forward rename + sync-mapping move happen atomically
  /// under one old+new path lock inside this transaction. The best-effort
  /// inverse restore in the failure path below stays sequential on purpose:
  /// today a failed mapping move-back must not prevent the file rename-back.
  final DatabaseRenameTransaction databaseRenameTransaction;
  final LocalDataSource localDataSource;
  final DatabaseRegistryRepository databaseRegistryRepository;
  final DatabaseSecurityRepository databaseSecurityRepository;
  final SecureDataSource secureDataSource;
  final DatabaseSyncRepository databaseSyncRepository;
  final VaultKdbxService vaultKdbxService;

  /// spec-011 FR-1/FR-2: in-memory session secret, cleared on lock, database
  /// switch and app termination. Keystore behaviour is unchanged in Slice 1.
  final SessionSecretHolder sessionSecretHolder;
  final AppleAutofillV2CoordinatorContract appleAutofillV2Coordinator;

  /// spec-008 T506: invalidated on lock or database switch, so the data side
  /// aborts a pre-boundary merge or finishes its durable bookkeeping. The
  /// session secret is already cleared by then.
  final SyncMergeCoordinator? syncMergeCoordinator;

  /// spec 014 FR-8: the per-database security profile is the only source of
  /// a key-file path. The selected key file is the active database's.
  Future<String?> getSelectedKeyFilePath() async {
    final activeId = await databaseRegistryRepository.getActive();
    if (activeId == null) {
      return null;
    }
    final profile = await databaseSecurityRepository.getProfile(activeId);
    return _sessionKeyFilePath(profile?.keyFilePath);
  }

  /// The active database: its id and where its file is registered now.
  Future<({String id, String path})?> getSelectedDatabase() async {
    final id = await databaseRegistryRepository.getActive();
    if (id == null) return null;
    final record = (await databaseRegistryRepository.list())
        .where((item) => item.databaseId == id)
        .firstOrNull;
    return record == null ? null : (id: id, path: record.canonicalPath);
  }

  /// The key file this session was unlocked with wins over a profile the
  /// unlock could not update (see `SessionSecretHolder.keyFileOverride`).
  String? _sessionKeyFilePath(String? profileKeyFilePath) {
    final override = sessionSecretHolder.keyFileOverride;
    return override == null ? profileKeyFilePath : override.path;
  }

  Future<String?> getPersistedKeyFilePath(String databasePath) async {
    final record = await _findRecordByPath(databasePath);
    if (record == null) {
      return null;
    }
    final profile = await databaseSecurityRepository.getProfile(
      record.databaseId,
    );
    return _sessionKeyFilePath(profile?.keyFilePath);
  }

  /// spec-011 Slice 2: switching database drops only session-scoped state.
  /// The per-database biometric credential is deliberately persistent
  /// (FR-4) and is removed solely by FR-5 (flag off, database removed).
  ///
  /// Every step runs even if another fails; [DatabaseCloseException] then says
  /// which one did.
  Future<void> changeDatabase({required String currentDatabasePath}) async {
    // First: nothing that can hang may keep it.
    sessionSecretHolder.clear();
    // Whatever removes something starts now, before any wait: started late,
    // after the screen gave up, it would take it from a newer session.
    final discarded = onDatabaseClosed?.call()?..ignore();
    final cleared = appleAutofillV2Coordinator.clearCredentials()..ignore();
    // Deselected before anything that can hang: ending late, it would
    // deselect the database opened since.
    var deselected = true;
    try {
      await databaseRegistryRepository.setActive(null);
    } catch (e, st) {
      logWarning('Unable to deselect the closed database.', e, st);
      deselected = false;
    }
    await _invalidateSyncMerge(currentDatabasePath);
    await discarded;
    var autofillCleared = true;
    try {
      await cleared;
    } catch (_) {
      // Already logged by the coordinator.
      autofillCleared = false;
    }
    await _waitForSettingsChanges();
    if (!autofillCleared || !deselected) {
      throw DatabaseCloseException(
        autofillCleared: autofillCleared,
        deselected: deselected,
      );
    }
  }

  /// spec-011 Slice 2: locking drops the in-memory session secret; the
  /// stored biometric credential (if any) stays so a biometric unlock of
  /// the same database keeps working. Throws [AutofillClearException], last,
  /// when the published credentials may not have been removed.
  Future<void> lockVault({required String currentDatabasePath}) async {
    sessionSecretHolder.clear();
    // Started before any wait, as in [changeDatabase].
    final cleared = appleAutofillV2Coordinator.clearCredentials()..ignore();
    try {
      await _invalidateSyncMerge(currentDatabasePath);
      await cleared;
    } finally {
      await _waitForSettingsChanges();
    }
  }

  /// One per settings change still running, and not yet given up on.
  final _settling = <Future<void>>{};

  /// Ends with the settings changes running now; null when there are none.
  /// During a re-key neither the session's secret nor the profile's key file
  /// is sure to open the file.
  Future<void>? get settingsChange =>
      _settling.isEmpty ? null : Future.wait([..._settling]).then<void>((_) {});

  Future<void> _waitForSettingsChanges() async {
    if (_settling.isEmpty) return;
    final running = [..._settling];
    await Future.wait(running)
        .then<void>((_) {})
        .timeout(
          settingsWait,
          // Given up on once: it must not delay every later lock too.
          onTimeout: () => _settling.removeAll(running),
        );
  }

  /// spec-011 FR-2: on `AppLifecycleState.detached` only the in-memory
  /// session secret is dropped. The keystore holds at most the per-database
  /// biometric credential, which must survive termination (AC-3).
  void handleAppDetached() {
    sessionSecretHolder.clear();
  }

  Future<bool> getBiometricProtectionEnabledForPath({
    required String databasePath,
  }) async {
    if (databasePath.trim().isEmpty) {
      return false;
    }

    final records = await databaseRegistryRepository.list();
    for (final record in records) {
      if (record.canonicalPath != databasePath) {
        continue;
      }
      final profile = await databaseSecurityRepository.getProfile(
        record.databaseId,
      );
      return profile?.biometricProtectionEnabled ?? false;
    }
    return false;
  }

  Future<int?> getInactivityLockTimeoutForPath({
    required String databasePath,
  }) async {
    if (databasePath.trim().isEmpty) {
      return null;
    }

    final records = await databaseRegistryRepository.list();
    for (final record in records) {
      if (record.canonicalPath != databasePath) {
        continue;
      }
      final profile = await databaseSecurityRepository.getProfile(
        record.databaseId,
      );
      return profile?.inactivityLockTimeoutSeconds;
    }
    return null;
  }

  Future<DatabaseSettingsUpdateResult> updateDatabaseSettings(
    DatabaseSettingsUpdateRequest request,
  ) {
    final change = _updateDatabaseSettings(request);
    final settled = change.then<void>((_) {}, onError: (_) {});
    _settling.add(settled);
    unawaited(settled.whenComplete(() => _settling.remove(settled)));
    return change;
  }

  /// Per database, the last change to queue for its metadata.
  final _metadataQueue = <String, Future<void>>{};

  /// One change at a time reads and writes a database's metadata. The wait is
  /// bounded, so a keystore prompt that never answers holds nobody for good.
  Future<void> _withMetadata(
    String databaseId,
    Future<void> Function() action,
  ) async {
    final previous = _metadataQueue[databaseId];
    final done = Completer<void>();
    _metadataQueue[databaseId] = done.future;
    try {
      await previous?.timeout(settingsWait, onTimeout: () {});
      await action();
    } finally {
      done.complete();
    }
  }

  /// Per database, how many re-keys have reached the file.
  final _rekeys = <String, int>{};

  Future<DatabaseSettingsUpdateResult> _updateDatabaseSettings(
    DatabaseSettingsUpdateRequest request,
  ) async {
    // A lock or close can land at any await below. The data is still written;
    // the session is then left alone.
    final session = sessionSecretHolder.endedSessions;
    bool ended() => sessionSecretHolder.endedSessions != session;
    final normalizedName = _normalizeFileName(request.fileName);
    final normalizedKeyFilePath = _normalizeKeyFilePath(request.keyFilePath);
    if (normalizedKeyFilePath != null &&
        !await _keyFileExists(normalizedKeyFilePath)) {
      throw Exception('Selected key file not found. Please choose it again.');
    }
    final persistedKeyFilePath = await _ensureManagedKeyFilePath(
      normalizedKeyFilePath,
    );
    final currentPath = request.currentDatabasePath;
    final parentDir = p.dirname(currentPath);
    // spec 014 FR-3: a database in managed storage rests under an opaque
    // identifier, so a rename there changes the registry name only —
    // renaming the file would write the human-readable name back onto disk,
    // which is what FR-3 forbids. Elsewhere (desktop, user-chosen paths) the
    // file name IS the name, so it is renamed as before.
    final atRestNameIsOpaque = MobileFileStorage.isOpaqueFileName(
      p.basename(currentPath),
    );
    final targetPath = atRestNameIsOpaque
        ? currentPath
        : p.join(parentDir, normalizedName);
    final records = await databaseRegistryRepository.list();
    final record = records
        .where((item) => item.canonicalPath == currentPath)
        .firstOrNull;
    if (record == null) {
      throw Exception('Current database is not registered.');
    }
    final existingProfile = await databaseSecurityRepository.getProfile(
      record.databaseId,
    );
    final currentKeyFilePath = _normalizeKeyFilePath(
      _sessionKeyFilePath(existingProfile?.keyFilePath),
    );
    final keyFileChanged = !_samePath(currentKeyFilePath, persistedKeyFilePath);

    if (!p.equals(targetPath, currentPath)) {
      final targetFile = File(targetPath);
      if (await targetFile.exists()) {
        throw Exception('A database file with this name already exists.');
      }
    }

    // spec-011: the session secret holder — not the keystore — is the
    // source of the current vault password.
    final storedPassword = sessionSecretHolder.hasSecret
        ? sessionSecretHolder.read()
        : null;
    var currentPassword = storedPassword;
    var newPassword = storedPassword;
    if (request.changePassword || keyFileChanged) {
      currentPassword = request.changePassword
          ? request.currentPassword ?? ''
          : storedPassword;
      newPassword = request.changePassword
          ? request.newPassword ?? ''
          : storedPassword;
      if (currentPassword == null || newPassword == null) {
        throw Exception('Current vault credentials are unavailable.');
      }
      if (request.changePassword && newPassword.isEmpty) {
        throw Exception('New password is required.');
      }
      if (newPassword.isEmpty && persistedKeyFilePath == null) {
        throw Exception('At least one unlock credential is required.');
      }
    }

    var effectivePath = currentPath;
    if (!p.equals(targetPath, currentPath)) {
      final currentFile = File(currentPath);
      if (!await currentFile.exists()) {
        throw Exception('Current database file not found.');
      }
      // spec 008 T106: rename + mapping move (and the rename-back when the
      // mapping move fails) run atomically under the old+new path lock.
      await databaseRenameTransaction.renameDatabase(
        sourcePath: currentPath,
        targetPath: targetPath,
      );
      effectivePath = targetPath;
    }

    final id = record.databaseId;
    final before = existingProfile ?? DatabaseSecurityProfile(databaseId: id);
    final rekeysBefore = _rekeys[id];
    int? rekey;

    // Several changes can be in flight. Path, key file and passwords follow
    // what the file really is; any other field is written only over the value
    // this change started from, so one saved meanwhile stays.
    //
    // [path] is where the file is, [newKey] whether it holds this change's
    // credentials, [done] whether the rest of the change stands.
    List<Future<void> Function()> writes({
      required String path,
      required bool newKey,
      required bool done,
    }) {
      bool latest() => _rekeys[id] == (rekey ?? rekeysBefore);
      Future<DatabaseSecurityProfile> stored() async =>
          await databaseSecurityRepository.getProfile(id) ?? before;
      // Null once the database has been removed from the list.
      Future<DatabaseRecord?> listed() async =>
          (await databaseRegistryRepository.list())
              .where((item) => item.databaseId == id)
              .firstOrNull;
      bool biometric(DatabaseSecurityProfile current) => _pick(
        current.biometricProtectionEnabled,
        before: before.biometricProtectionEnabled,
        mine: request.biometricProtectionEnabled,
        wanted: done
            ? request.biometricProtectionEnabled
            : before.biometricProtectionEnabled,
      );

      // spec-011 FR-3/FR-5: the keystore mirrors the biometric flag; the
      // password lives under the database's own key.
      Future<void> keystore() async {
        Future<void> clear() => secureDataSource.clearMasterPassword(id);
        if (!biometric(await stored())) {
          await clearStoredMasterPassword(clear);
          return;
        }
        String? password;
        if (!ended()) {
          // The session's is the one the file has now.
          if (sessionSecretHolder.hasSecret) {
            password = sessionSecretHolder.read();
          }
        } else if (latest() &&
            (rekey != null ||
                await secureDataSource.getMasterPassword(id) == null)) {
          password = rekey != null && newKey ? newPassword : storedPassword;
        }
        if (password != null) {
          final secret = password;
          await storeMasterPasswordIfAllowed(
            databaseId: id,
            registry: databaseRegistryRepository,
            security: databaseSecurityRepository,
            save: () => secureDataSource.saveMasterPassword(id, secret),
            clear: clear,
          );
        } else if (!done && !ended()) {
          await clearStoredMasterPassword(clear);
        }
      }

      Future<void> registry() async {
        final current = await listed();
        if (current == null) return;
        final now = done ? DateTime.now() : null;
        await databaseRegistryRepository.upsert(
          record.copyWith(
            canonicalPath: _pick(
              current.canonicalPath,
              before: currentPath,
              mine: effectivePath,
              wanted: path,
            ),
            // The name the user typed, never the at-rest file name: on
            // mobile that is an opaque identifier (spec 014 FR-3).
            displayName: _pick(
              current.displayName,
              before: record.displayName,
              mine: normalizedName,
              wanted: done || !p.equals(path, currentPath)
                  ? normalizedName
                  : record.displayName,
            ),
            updatedAt: now,
            lastOpenedAt: now,
          ),
        );
      }

      Future<void> security() async {
        final saved = await databaseSecurityRepository.getProfile(id);
        // Removed meanwhile: not to be brought back from the captured copy.
        if (await listed() == null ||
            (saved == null && existingProfile != null)) {
          return;
        }
        final current = saved ?? before;
        final keyFile = !latest()
            ? current.keyFilePath
            : _pick(
                current.keyFilePath,
                before: before.keyFilePath,
                mine: persistedKeyFilePath,
                wanted: newKey ? persistedKeyFilePath : before.keyFilePath,
              );
        final timeout = _pick(
          current.inactivityLockTimeoutSeconds,
          before: before.inactivityLockTimeoutSeconds,
          mine: request.inactivityLockTimeoutSeconds,
          wanted: done
              ? request.inactivityLockTimeoutSeconds
              : before.inactivityLockTimeoutSeconds,
        );
        final profile = current.copyWith(
          keyFilePath: keyFile,
          biometricProtectionEnabled: biometric(current),
          inactivityLockTimeoutSeconds: timeout,
          updatedAt: done ? DateTime.now() : before.updatedAt,
          clearKeyFilePath: keyFile == null,
          clearInactivityTimeout: timeout == null,
        );
        // There was no profile and nothing is left to keep in one.
        if (!done &&
            existingProfile == null &&
            keyFile == null &&
            timeout == null &&
            !profile.biometricProtectionEnabled &&
            !profile.biometricOfferAnswered) {
          await databaseSecurityRepository.removeProfile(id);
        } else {
          await databaseSecurityRepository.saveProfile(profile);
        }
      }

      // Ending up off, cleared before the flag is saved as well as after: a
      // crash in between must not leave a password behind a flag that is off.
      // A failure here is left to the clear in [keystore], which reports it.
      Future<void> clearBeforeFlag() async {
        try {
          if (!biometric(await stored())) {
            await secureDataSource.clearMasterPassword(id);
          }
        } catch (_) {}
      }

      // The flag is saved before a password is, so the check after the save
      // reads it. The registry comes first: it does not touch the keystore,
      // and a clear that hangs there must not leave a renamed file recorded
      // under its old name.
      return [registry, clearBeforeFlag, security, keystore];
    }

    KdbxCredentialChange? credentialChange;
    try {
      if (request.changePassword || keyFileChanged) {
        // spec-006 T3 / constitution VII: master-password (and key-file)
        // changes re-encrypt the whole file, so a dated local copy is kept
        // *in addition to* `beginCredentialChange`'s own transient rollback
        // `.bak` (which is deleted on success). This one is never deleted
        // automatically — it is the durable "you can always go back" copy.
        await _writeDatedPreRekeyBackup(effectivePath);
        credentialChange = await vaultKdbxService.beginCredentialChange(
          databasePath: effectivePath,
          currentPassword: currentPassword!,
          currentKeyFilePath: currentKeyFilePath,
          newPassword: newPassword!,
          newKeyFilePath: persistedKeyFilePath,
        );
        rekey = _rekeys[id] = (_rekeys[id] ?? 0) + 1;
      }

      if (request.changePassword && !ended()) {
        sessionSecretHolder.set(newPassword!);
      }
      var passwordMayRemain = false;
      await _withMetadata(id, () async {
        for (final write in writes(
          path: effectivePath,
          newKey: true,
          done: true,
        )) {
          try {
            await write();
          } on StoredPasswordMayRemainException {
            // The change itself is saved: not a reason to roll it back.
            passwordMayRemain = true;
          }
        }
      });
      if (!ended()) sessionSecretHolder.keyFileOverride = null;

      if (credentialChange != null) {
        try {
          await vaultKdbxService.finalizeCredentialChange(credentialChange);
        } catch (_) {
          // Vault and metadata are committed. Keep bounded backup for recovery.
        }
      }
      return DatabaseSettingsUpdateResult(
        databasePath: effectivePath,
        passwordChanged: request.changePassword,
        passwordMayRemain: passwordMayRemain,
      );
    } catch (_) {
      // Renamed again since: the file is no longer this change's to move.
      var movedTo = effectivePath;
      try {
        final registered = (await databaseRegistryRepository.list())
            .where((item) => item.databaseId == id)
            .firstOrNull
            ?.canonicalPath;
        if (registered != null && registered != currentPath) {
          movedTo = registered;
        }
      } catch (_) {}
      final movedSince = !p.equals(movedTo, effectivePath);

      var newKey = false;
      if (credentialChange != null) {
        var restored = false;
        if (!movedSince) {
          try {
            restored = await vaultKdbxService.rollbackCredentialChange(
              credentialChange,
            );
          } catch (_) {}
        }
        if (!restored) {
          // Ask the file which credentials it has.
          newKey = await _opens(movedTo, newPassword!, persistedKeyFilePath);
          if (!newKey &&
              !await _opens(movedTo, currentPassword!, currentKeyFilePath)) {
            // Neither: someone else's credentials, not to be written over.
            _rekeys[id] = _rekeys[id]! + 1;
          }
        }
      }
      if (!newKey && !movedSince && !p.equals(effectivePath, currentPath)) {
        try {
          if (await File(effectivePath).exists()) {
            await databaseFileRepository.renameFile(
              sourcePath: effectivePath,
              targetPath: currentPath,
            );
          }
        } catch (_) {}
        if (!await File(effectivePath).exists()) {
          try {
            await databaseSyncRepository.moveMappingPath(
              fromDatabasePath: effectivePath,
              toDatabasePath: currentPath,
            );
          } catch (_) {}
        }
      }
      // Only for the re-key the file still has: a newer one set its own.
      if (rekey != null && _rekeys[id] == rekey && !ended()) {
        final password = newKey ? newPassword : storedPassword;
        if (password == null) {
          sessionSecretHolder.clear();
        } else {
          sessionSecretHolder.set(password);
        }
      }
      final at = await File(currentPath).exists() ? currentPath : effectivePath;
      var passwordMayRemain = false;
      await _withMetadata(id, () async {
        for (final write in writes(path: at, newKey: newKey, done: newKey)) {
          try {
            await write();
          } on StoredPasswordMayRemainException {
            passwordMayRemain = true;
          } catch (_) {}
        }
      });
      if (newKey) {
        if (!ended()) sessionSecretHolder.keyFileOverride = null;
        throw CredentialKeptException(passwordMayRemain: passwordMayRemain);
      }
      if (passwordMayRemain) {
        throw const StoredPasswordMayRemainException(changeFailed: true);
      }
      rethrow;
    }
  }

  /// [wanted], unless the stored value is neither the one the change started
  /// from nor the one it wrote: then someone else saved it, and it stays.
  static T _pick<T>(
    T current, {
    required T before,
    required T mine,
    required T wanted,
  }) => current == before || current == mine ? wanted : current;

  Future<bool> _opens(
    String databasePath,
    String password,
    String? keyFilePath,
  ) async {
    try {
      await vaultKdbxService.loadVault(
        databasePath: databasePath,
        password: password,
        keyFilePath: keyFilePath,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  /// spec-006 T3 / constitution VII ("Destructive and irreversible
  /// operations ask first and back up"): writes a dated, kept-forever copy
  /// of the current `.kdbx` bytes next to the database before a
  /// master-password or key-file re-key, so the pre-change file is always
  /// recoverable even after the re-key succeeds. Same dated-suffix
  /// convention as spec-008's `.pre-merge.kdbx` backups
  /// (`<name>.<yyyyMMdd-HHmmss-ffffff>.pre-rekey.kdbx`). Best-effort: a
  /// failure here must not block the credential change itself, since the
  /// transient rollback `.bak` written by `beginCredentialChange` already
  /// covers crash-safety for the write.
  Future<void> _writeDatedPreRekeyBackup(String databasePath) async {
    try {
      final source = File(databasePath);
      if (!await source.exists()) {
        return;
      }
      final backupPath = datedBackupPath(databasePath, suffix: 'pre-rekey');
      await databaseFileRepository.copyFile(
        sourcePath: databasePath,
        targetPath: backupPath,
      );
    } catch (_) {
      // Best-effort — see doc comment.
    }
  }

  Future<void> _invalidateSyncMerge(String databasePath) async {
    final coordinator = syncMergeCoordinator;
    if (coordinator == null) return;
    try {
      final record = await _findRecordByPath(databasePath);
      if (record != null) {
        await coordinator.invalidate(MergeDatabaseId(record.databaseId));
      }
    } on Object {
      // The lock must clear credentials no matter what the merge side does.
    }
  }

  Future<DatabaseRecord?> _findRecordByPath(String databasePath) async {
    for (final record in await databaseRegistryRepository.list()) {
      if (p.equals(
        p.normalize(record.canonicalPath),
        p.normalize(databasePath),
      )) {
        return record;
      }
    }
    return null;
  }

  String _normalizeFileName(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      throw Exception('Database file name is required.');
    }
    if (trimmed.contains(RegExp(r'[\\/:*?"<>|]'))) {
      throw Exception('Invalid characters in file name.');
    }
    return trimmed.toLowerCase().endsWith('.kdbx') ? trimmed : '$trimmed.kdbx';
  }

  String? _normalizeKeyFilePath(String? value) {
    final trimmed = value?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      return null;
    }
    return trimmed;
  }

  bool _samePath(String? left, String? right) {
    if (left == null || right == null) {
      return left == right;
    }
    return p.equals(p.normalize(left), p.normalize(right));
  }

  Future<bool> _keyFileExists(String keyFilePath) async {
    try {
      return await File(keyFilePath).exists();
    } catch (_) {
      return false;
    }
  }

  Future<String?> _ensureManagedKeyFilePath(String? keyFilePath) async {
    final normalized = _normalizeKeyFilePath(keyFilePath);
    if (normalized == null) {
      return null;
    }
    try {
      final alreadyManaged = await MobileFileStorage.isPathInAppDirectory(
        filePath: normalized,
        subdirectory: 'keys',
      );
      if (alreadyManaged) {
        return normalized;
      }

      final keyBytes = await File(normalized).readAsBytes();
      return await MobileFileStorage.saveBytesToAppDirectory(
        bytes: Uint8List.fromList(keyBytes),
        fileName: p.basename(normalized),
        subdirectory: 'keys',
      );
    } catch (_) {
      return normalized;
    }
  }
}
