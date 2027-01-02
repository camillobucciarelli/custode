import 'dart:typed_data';

import '../../../../core/utils/display_text.dart';
import '../../data/services/passkey_generator.dart';
import '../../data/services/vault_kdbx_service.dart';
import '../../domain/errors/passkey_errors.dart';
import '../../domain/repositories/database_file_repository.dart';
import '../../domain/services/host_identity.dart' show isPlainHostname;
import 'dated_backup_path.dart';
import 'session_secret_holder.dart';

/// spec 023 — outcome of a passkey operation. Never carries a secret.
enum PasskeyOutcome { done, vaultLocked, notFound, alreadyExists, failed }

class PasskeyDeleteResult {
  const PasskeyDeleteResult(this.outcome, {this.backupPath});

  final PasskeyOutcome outcome;

  /// Where the pre-delete copy went. Set whenever the backup was written,
  /// including when the delete after it failed — a stray backup is
  /// recoverable, a deleted private key is not.
  final String? backupPath;

  @override
  String toString() => 'PasskeyDeleteResult($outcome, backupPath: $backupPath)';
}

/// spec 023 US3 — a passkey that was created and written, or the reason it
/// was not. Never carries the key: the caller gets the public half and the
/// attestation, which is what a relying party needs.
class PasskeyCreateResult {
  const PasskeyCreateResult(this.outcome, {this.created, this.backupPath});

  final PasskeyOutcome outcome;

  /// Set only on [PasskeyOutcome.done]. The private key inside it has already
  /// been written to the vault; nothing else may persist it.
  final GeneratedPasskey? created;

  final String? backupPath;

  @override
  String toString() => 'PasskeyCreateResult($outcome, backupPath: $backupPath)';
}

/// spec 023 T204 — sequencing for deleting a passkey (FR-010).
///
/// Mirrors `EntryHistoryCoordinator.clearHistory`: refuse on a locked
/// session, write the dated copy first, then the destructive call. The
/// confirmation is the caller's, so this stays callable from a test with no
/// UI (Constitution VIII).
class PasskeyCoordinator {
  PasskeyCoordinator({
    required this.vaultKdbxService,
    required this.sessionSecretHolder,
    required this.databaseFileRepository,
    PasskeyGenerator? generator,
  }) : generator = generator ?? PasskeyGenerator();

  final VaultKdbxService vaultKdbxService;
  final SessionSecretHolder sessionSecretHolder;
  final DatabaseFileRepository databaseFileRepository;
  final PasskeyGenerator generator;

  /// spec 023 US3 — create a passkey for [relyingPartyId] and write it to
  /// [entryId] (FR-018).
  ///
  /// All-or-nothing, and in this order for a reason (FR-020): the backup is
  /// written first, then the vault write completes, and only then does the
  /// caller have a [GeneratedPasskey] to answer the relying party with. A
  /// caller that reported success before this future resolved would leave the
  /// site believing in a credential the vault may not hold.
  ///
  /// [replaceExisting] is false by default, so a clash comes back as
  /// [PasskeyOutcome.alreadyExists] for the caller to warn about rather than
  /// overwriting a key silently (FR-019).
  ///
  /// [userVerified] goes into the attestation as the UV flag: true only when
  /// the system verified the user for this registration.
  ///
  /// A null [entryId] makes a new record for the site, in the root group, in
  /// the same write as its passkey.
  ///
  /// [isOpen] is asked right before the write, with the session itself: a
  /// passkey approved before a lock is not written after it, unlocked again or
  /// not.
  Future<PasskeyCreateResult> createPasskey({
    required String databasePath,
    String? keyFilePath,
    required String? entryId,
    required String relyingPartyId,
    required String username,
    Uint8List? userHandle,
    bool replaceExisting = false,
    bool userVerified = false,
    bool Function()? isOpen,
  }) async {
    final session = sessionSecretHolder.endedSessions;
    bool stillOpen() =>
        (isOpen?.call() ?? true) &&
        sessionSecretHolder.endedSessions == session;
    if (!sessionSecretHolder.hasSecret) {
      return const PasskeyCreateResult(PasskeyOutcome.vaultLocked);
    }
    if (!isPlainHostname(relyingPartyId)) {
      return const PasskeyCreateResult(PasskeyOutcome.failed);
    }
    username = siteFieldText(username);
    final backupPath = datedBackupPath(
      databasePath,
      suffix: 'pre-create-passkey',
    );
    try {
      await databaseFileRepository.copyFile(
        sourcePath: databasePath,
        targetPath: backupPath,
      );
    } catch (_) {
      return const PasskeyCreateResult(PasskeyOutcome.failed);
    }

    final created = generator.generate(
      relyingPartyId: relyingPartyId,
      username: username,
      userHandle: userHandle,
      createdAt: DateTime.now(),
      userVerified: userVerified,
    );
    try {
      if (entryId == null) {
        final snapshot = await vaultKdbxService.loadVault(
          databasePath: databasePath,
          password: sessionSecretHolder.read(),
          keyFilePath: keyFilePath,
        );
        await vaultKdbxService.createEntryWithPasskey(
          databasePath: databasePath,
          password: sessionSecretHolder.read(),
          keyFilePath: keyFilePath,
          groupId: snapshot.rootGroupId,
          title: relyingPartyId,
          username: username,
          url: 'https://$relyingPartyId',
          passkey: created.passkey,
          isOpen: stillOpen,
        );
      } else {
        await vaultKdbxService.createPasskey(
          databasePath: databasePath,
          password: sessionSecretHolder.read(),
          keyFilePath: keyFilePath,
          entryId: entryId,
          passkey: created.passkey,
          replaceExisting: replaceExisting,
          isOpen: stillOpen,
        );
      }
      return PasskeyCreateResult(
        PasskeyOutcome.done,
        created: created,
        backupPath: backupPath,
      );
    } on PasskeyAlreadyExists {
      return PasskeyCreateResult(
        PasskeyOutcome.alreadyExists,
        backupPath: backupPath,
      );
    } catch (_) {
      // The key exists only in this frame and is dropped with it: a failed
      // write must not leave a credential the site could be told about.
      return PasskeyCreateResult(
        stillOpen() ? PasskeyOutcome.failed : PasskeyOutcome.vaultLocked,
        backupPath: backupPath,
      );
    }
  }

  /// Named `deletePasskey`, not `delete`: spec 008 T102's architecture guard
  /// greps the presentation layer for a bare delete call on a receiver, to
  /// catch a `dart:io` mutation escaping the `DatabaseFileRepository` port.
  /// A one-word name here would read as exactly that — to the guard and to a
  /// reviewer.
  ///
  /// A backup that cannot be written stops the delete: a passkey has exactly
  /// one copy of its private key, and without the copy the destruction is
  /// unrecoverable — which is the whole point of Constitution VII here.
  Future<PasskeyDeleteResult> deletePasskey({
    required String databasePath,
    String? keyFilePath,
    required String entryId,
    required String relyingPartyId,
    required Uint8List credentialId,
  }) async {
    if (!sessionSecretHolder.hasSecret) {
      return const PasskeyDeleteResult(PasskeyOutcome.vaultLocked);
    }
    final backupPath = datedBackupPath(
      databasePath,
      suffix: 'pre-delete-passkey',
    );
    try {
      await databaseFileRepository.copyFile(
        sourcePath: databasePath,
        targetPath: backupPath,
      );
    } catch (_) {
      return const PasskeyDeleteResult(PasskeyOutcome.failed);
    }
    try {
      await vaultKdbxService.deletePasskey(
        databasePath: databasePath,
        password: sessionSecretHolder.read(),
        keyFilePath: keyFilePath,
        entryId: entryId,
        relyingPartyId: relyingPartyId,
        credentialId: credentialId,
      );
      return PasskeyDeleteResult(PasskeyOutcome.done, backupPath: backupPath);
    } on PasskeyNotFound {
      // The vault changed under the open record — synced, merged or edited
      // elsewhere. Nothing was written, but the backup stays: it is the only
      // copy of the file as the user last saw it.
      return PasskeyDeleteResult(
        PasskeyOutcome.notFound,
        backupPath: backupPath,
      );
    } catch (_) {
      return PasskeyDeleteResult(PasskeyOutcome.failed, backupPath: backupPath);
    }
  }
}
