import 'dart:async';

import 'package:equatable/equatable.dart';
import 'package:loggy/loggy.dart';

import '../../../../core/utils/display_text.dart';
import '../../data/services/vault_kdbx_service.dart';
import '../../domain/models/apple_autofill_v2_models.dart';
import '../../domain/models/vault_entry.dart';
import '../../domain/repositories/autofill_ports.dart';
import '../../domain/services/apple_autofill_v2_payload_mapper.dart';
import 'session_secret_holder.dart';

/// Whether a captured credential becomes a new entry or updates an existing
/// one. Stated to the user before anything is written (FR-008).
enum AndroidAutofillSaveKind { create, update }

/// A capture waiting for the user's decision.
class AndroidAutofillPendingSave extends Equatable {
  const AndroidAutofillPendingSave({
    required this.capture,
    required this.kind,
    this.existingEntry,
  });

  final AndroidAutofillCapture capture;
  final AndroidAutofillSaveKind kind;

  /// The entry the capture updates. Always set when [kind] is
  /// [AndroidAutofillSaveKind.update].
  final VaultEntry? existingEntry;

  /// What the new entry is called, or what the updated one is already called.
  String get displayTitle {
    final existingTitle = existingEntry?.title.trim();
    if (existingTitle != null && existingTitle.isNotEmpty) {
      return existingTitle;
    }
    return capture.association ?? siteFieldText(capture.username);
  }

  /// The username the entry has, or gets: what the question must show.
  String get displayUsername =>
      existingEntry?.username ?? siteFieldText(capture.username);

  @override
  List<Object?> get props => [capture, kind, existingEntry];
}

/// A held capture, with the vault it was offered to.
typedef _Held = ({AndroidAutofillCapture capture, String? vault, Timer expiry});

/// A capture the app was launched for that the native side no longer holds:
/// it outlived its five minutes, or the process that held it died.
class AndroidAutofillCaptureExpired implements Exception {
  const AndroidAutofillCaptureExpired();
}

/// What happened to a capture. [failed] and [entryGone] keep it waiting.
///
/// [entryGone]: the entry to update is no longer in the vault. Nothing was
/// written and the capture still waits.
///
/// [refused]: another KeePass app would replace part of the password, so it
/// would not be the password there. Nothing was written and it is dropped.
enum AndroidAutofillSaveStatus {
  created,
  updated,
  notSaved,
  failed,
  entryGone,
  refused,
}

class AndroidAutofillSaveResult extends Equatable {
  const AndroidAutofillSaveResult(this.status, {this.entryTitle});

  final AndroidAutofillSaveStatus status;
  final String? entryTitle;

  @override
  List<Object?> get props => [status, entryTitle];
}

/// Turns a credential submitted to another app into a vault entry.
///
/// Sequencing only: the write goes through [VaultKdbxService], so it inherits
/// the existing backup, safe-writer and `DatabasePathMutex` protections
/// (FR-009), and the previous password lands in the entry's history because
/// that is what the KDBX writer already does on every edit.
///
/// The submitted password stays here and nowhere else on this side: the pending
/// save handed out carries none. It is dropped when the user answers, when the
/// vault is closed or the unlock screen is left, and at the latest [captureLifetime] after submission. A
/// failed write keeps it until then, to be asked about again.
class AndroidAutofillSaveCoordinator {
  AndroidAutofillSaveCoordinator({
    required this.client,
    required this.mapper,
    required this.vaultKdbxService,
    required this.sessionSecretHolder,
    this.activeDatabaseId,
  });

  /// Which vault a held capture was offered to. Null in hosts with only one.
  final Future<String?> Function()? activeDatabaseId;

  final AppleAutofillV2Client client;
  final AppleAutofillV2PayloadMapper mapper;
  final VaultKdbxService vaultKdbxService;
  final SessionSecretHolder sessionSecretHolder;

  /// The token of a capture the app was launched for, once claimed from the
  /// native side. Held here because the native side hands it over exactly once,
  /// and the vault may still be locked when that happens.
  String? _heldToken;

  /// Every capture waiting for an answer, oldest first. The native side hands
  /// each password over once, so a second ask has to come from here.
  final Map<String, _Held> _captures = {};
  String? _writingToken;

  final _dropped = StreamController<String>.broadcast();

  /// Tokens of captures dropped without the user answering: expired, or their
  /// vault closed. Whatever lists one must let it go.
  Stream<String> get dropped => _dropped.stream;

  /// `DEFAULT_TTL_MS` of the native capture holder.
  static const captureLifetime = Duration(minutes: 5);

  /// Whether a capture has already been claimed, answered without waiting.
  ///
  /// Claiming happens once at startup, so anything built afterwards — the
  /// unlock prompt's wording included — can ask without a channel round-trip.
  bool get hasClaimedCapture => _heldToken != null;

  /// The captures an unlock would offer, and leaving the unlock screen drops,
  /// counted without waiting. Reads no vault and nothing on disk.
  int get waitingCaptureCount =>
      (_heldToken == null ? 0 : 1) +
      _captures.keys.toList().where(holds).length;

  /// Whether [token] is still the capture waiting for an answer.
  bool holds(String token) => _liveCapture(token) != null;

  /// Whether a capture is waiting for a vault that is not open yet.
  ///
  /// Claims the token from the native side on the first call so the unlock
  /// screen can say why it is asking, and keeps it for [takePendingSave].
  Future<bool> hasPendingCapture() async {
    if (!client.isSupported) {
      return false;
    }
    if (_heldToken != null) {
      return true;
    }
    _heldToken = await _claimToken();
    return _heldToken != null;
  }

  /// The user walked away from the unlock screen. Drop every capture now
  /// instead of leaving submitted passwords in memory until they expire.
  Future<void> abandonPendingCapture() async {
    final token = _heldToken;
    _heldToken = null;
    if (token != null) {
      await _resolve(token, AndroidAutofillCaptureOutcome.cancelled);
    }
    await discardCapture();
  }

  /// Picks up what the app was launched for and returns every capture that
  /// waits for an answer, oldest first. The one being written is left out.
  ///
  /// Empty when nothing is pending or on any platform without save capture.
  /// Throws [AndroidAutofillCaptureExpired] when there was a new capture and it
  /// is already gone.
  Future<List<AndroidAutofillPendingSave>> takePendingSave({
    required List<VaultEntry> entries,
  }) async {
    if (!client.isSupported) {
      return const [];
    }

    // One claimed for the unlock screen may have been followed by another.
    final held = _heldToken;
    _heldToken = null;
    final claimed = await _claimToken();
    var expired = false;
    for (final token in {?held, ?claimed}) {
      final AndroidAutofillCapture? capture;
      try {
        capture = await client.readPendingCapture(token);
      } on UnsupportedError {
        return const [];
      } catch (e, st) {
        logWarning('Android autofill capture read failed.', e, st);
        await _resolve(token, AndroidAutofillCaptureOutcome.failed);
        continue;
      }
      if (capture == null) {
        expired = true;
        continue;
      }
      _hold(capture, await activeDatabaseId?.call());
    }

    final vault = await activeDatabaseId?.call();
    final offers = <AndroidAutofillPendingSave>[];
    for (final token in _captures.keys.toList()) {
      if (_captures[token]?.vault != vault) {
        await _cancelCapture(token);
        continue;
      }
      final capture = _liveCapture(token);
      if (capture != null && token != _writingToken) {
        offers.add(_offer(capture, entries));
      }
    }
    if (expired && offers.isEmpty) {
      throw const AndroidAutofillCaptureExpired();
    }
    return offers;
  }

  AndroidAutofillPendingSave _offer(
    AndroidAutofillCapture capture,
    List<VaultEntry> entries,
  ) => decide(
    capture: AndroidAutofillCapture(
      token: capture.token,
      username: capture.username,
      password: '',
      packageName: capture.packageName,
      webDomain: capture.webDomain,
      capturedAtEpochMs: capture.capturedAtEpochMs,
    ),
    entries: entries,
  );

  /// Drops every held password, here and natively: the vault is being closed
  /// and no capture must follow the user into another one.
  Future<void> discardCapture() async {
    for (final token in _captures.keys.toList()) {
      await _cancelCapture(token);
    }
  }

  Future<void> _cancelCapture(String token) async {
    if (!_captures.containsKey(token)) return;
    _drop(token);
    await _resolve(token, AndroidAutofillCaptureOutcome.cancelled);
  }

  /// New-vs-update: an entry the vault already publishes for this association,
  /// under this username, is the one being changed. Everything else is new.
  AndroidAutofillPendingSave decide({
    required AndroidAutofillCapture capture,
    required List<VaultEntry> entries,
  }) {
    final association = capture.association?.trim().toLowerCase();
    // As submitted, then as a new entry stores it: with a record for each,
    // the exact name is the account.
    final usernames = {
      for (final name in [capture.username, siteFieldText(capture.username)])
        name.trim().toLowerCase(),
    };
    // A site that is no hostname matches nothing, not even by its app.
    final refusedSite =
        capture.site == null && (capture.webDomain?.trim() ?? '').isNotEmpty;
    if (association == null || association.isEmpty || refusedSite) {
      return AndroidAutofillPendingSave(
        capture: capture,
        kind: AndroidAutofillSaveKind.create,
      );
    }

    for (final username in usernames) {
      for (final entry in entries) {
        if (entry.username.trim().toLowerCase() != username) continue;
        final credential = mapper.mapEntry(entry);
        if (credential == null) continue;
        final matches = credential.serviceIdentifiers.any(
          (identifier) => identifier.value.trim().toLowerCase() == association,
        );
        if (matches) {
          return AndroidAutofillPendingSave(
            capture: capture,
            kind: AndroidAutofillSaveKind.update,
            existingEntry: entry,
          );
        }
      }
    }

    return AndroidAutofillPendingSave(
      capture: capture,
      kind: AndroidAutofillSaveKind.create,
    );
  }

  /// Whether the vault would still have the old password after [confirm], for
  /// the question to say so. False when it cannot tell: never a promise.
  Future<bool> keepsPrevious(
    AndroidAutofillPendingSave pending, {
    required String databasePath,
    String? keyFilePath,
  }) async {
    final capture = _liveCapture(pending.capture.token);
    final existing = pending.existingEntry;
    if (capture == null || existing == null) return false;
    try {
      return await vaultKdbxService.keepsReplacedPassword(
        databasePath: databasePath,
        password: sessionSecretHolder.read(),
        keyFilePath: keyFilePath,
        entryId: existing.id,
        newPassword: capture.password,
      );
    } catch (e, st) {
      logWarning('Android autofill history check failed.', e, st);
      return false;
    }
  }

  /// Writes the confirmed capture and resolves its token.
  Future<AndroidAutofillSaveResult> confirm({
    required AndroidAutofillPendingSave pending,
    required String databasePath,
    String? keyFilePath,
    required String groupId,
  }) async {
    final capture = _liveCapture(pending.capture.token);
    if (capture == null) {
      // Expired while the prompt was up.
      await _resolve(
        pending.capture.token,
        AndroidAutofillCaptureOutcome.cancelled,
      );
      return const AndroidAutofillSaveResult(
        AndroidAutofillSaveStatus.notSaved,
      );
    }
    if (!sessionSecretHolder.hasSecret) {
      // The vault locked between the prompt and the confirmation: a lock keeps
      // what waits for an answer.
      return const AndroidAutofillSaveResult(AndroidAutofillSaveStatus.failed);
    }

    if (hasFieldPlaceholder(capture.password)) {
      _forget(capture.token);
      await _resolve(capture.token, AndroidAutofillCaptureOutcome.cancelled);
      return const AndroidAutofillSaveResult(AndroidAutofillSaveStatus.refused);
    }

    _writingToken = capture.token;
    final password = sessionSecretHolder.read();
    try {
      final existing = pending.existingEntry;
      if (pending.kind == AndroidAutofillSaveKind.update && existing != null) {
        // [existing] is from when the capture was listed, and the entry may
        // have been edited since: only the password is this capture's.
        final found = await vaultKdbxService.patchEntry(
          databasePath: databasePath,
          password: password,
          keyFilePath: keyFilePath,
          entryId: existing.id,
          change: (_) =>
              (password: capture.password, url: null, customFields: null),
        );
        if (!found) {
          return const AndroidAutofillSaveResult(
            AndroidAutofillSaveStatus.entryGone,
          );
        }
        _forget(capture.token);
        await _resolve(capture.token, AndroidAutofillCaptureOutcome.updated);
        return AndroidAutofillSaveResult(
          AndroidAutofillSaveStatus.updated,
          entryTitle: pending.displayTitle,
        );
      }

      await vaultKdbxService.createEntry(
        databasePath: databasePath,
        password: password,
        keyFilePath: keyFilePath,
        groupId: groupId,
        title: pending.displayTitle,
        username: siteFieldText(capture.username),
        entryPassword: capture.password,
        // An app capture has no URL to record, and its package stays out of it.
        url: capture.site == null ? '' : 'https://${capture.site}',
        notes: '',
      );
      _forget(capture.token);
      await _resolve(capture.token, AndroidAutofillCaptureOutcome.saved);
      return AndroidAutofillSaveResult(
        AndroidAutofillSaveStatus.created,
        entryTitle: pending.displayTitle,
      );
    } catch (e, st) {
      logError('Android autofill capture write failed.', e, st);
      return const AndroidAutofillSaveResult(AndroidAutofillSaveStatus.failed);
    } finally {
      _writingToken = null;
    }
  }

  /// The user said no. The native side remembers it so the same submission is
  /// not offered again (FR-011).
  Future<AndroidAutofillSaveResult> decline(
    AndroidAutofillPendingSave pending,
  ) async {
    _forget(pending.capture.token);
    await _resolve(
      pending.capture.token,
      AndroidAutofillCaptureOutcome.declined,
    );
    return const AndroidAutofillSaveResult(AndroidAutofillSaveStatus.notSaved);
  }

  /// The user dismissed the confirmation without answering, or the vault could
  /// not be reached. Nothing is remembered; the same submission may prompt
  /// again.
  Future<AndroidAutofillSaveResult> cancel(
    AndroidAutofillPendingSave pending,
  ) async {
    _forget(pending.capture.token);
    await _resolve(
      pending.capture.token,
      AndroidAutofillCaptureOutcome.cancelled,
    );
    return const AndroidAutofillSaveResult(AndroidAutofillSaveStatus.notSaved);
  }

  void _hold(AndroidAutofillCapture capture, String? vault) {
    _forget(capture.token);
    _captures[capture.token] = (
      capture: capture,
      vault: vault,
      expiry: Timer(_timeLeft(capture), () => _drop(capture.token)),
    );
  }

  /// A suspended device stalls timers, so the age is checked on use too.
  AndroidAutofillCapture? _liveCapture(String token) {
    final capture = _captures[token]?.capture;
    if (capture != null && _timeLeft(capture) <= Duration.zero) {
      _drop(token);
    }
    return _captures[token]?.capture;
  }

  Duration _timeLeft(AndroidAutofillCapture capture) =>
      captureLifetime -
      DateTime.now().difference(
        DateTime.fromMillisecondsSinceEpoch(capture.capturedAtEpochMs),
      );

  /// Forgets a held capture and says so.
  void _drop(String token) {
    if (_captures.containsKey(token)) _dropped.add(token);
    _forget(token);
  }

  void _forget(String token) => _captures.remove(token)?.expiry.cancel();

  /// The native side yields the token once; `null` means nothing is pending.
  Future<String?> _claimToken() async {
    final String? token;
    try {
      token = await client.takePendingCaptureToken();
    } on UnsupportedError {
      return null;
    } catch (e, st) {
      logWarning('Android autofill capture token read failed.', e, st);
      return null;
    }
    return token == null || token.trim().isEmpty ? null : token;
  }

  Future<void> _resolve(
    String token,
    AndroidAutofillCaptureOutcome outcome,
  ) async {
    try {
      await client.resolvePendingCapture(token: token, outcome: outcome);
    } on UnsupportedError {
      return;
    } catch (e, st) {
      logWarning('Android autofill capture resolve failed.', e, st);
    }
  }
}
