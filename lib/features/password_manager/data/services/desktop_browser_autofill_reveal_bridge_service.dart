import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../../../../core/utils/display_text.dart';
import '../../../../core/utils/public_suffix_list.dart';
import '../../domain/models/vault_entry.dart';
import '../../domain/repositories/password_generator_settings_repository.dart';
import '../../domain/services/password_generator_service.dart';
import '../../domain/models/vault_passkey.dart';
import 'browser_exact_origin.dart';
import 'desktop_browser_autofill_cache.dart';
import 'desktop_browser_pending_generation_service.dart';
import 'desktop_browser_save_service.dart';
import 'desktop_passkey_signer.dart';
import 'passkey_rp_id.dart';

const _maxRevealRequestBytes = 4096;

/// A passkey request may carry [_maxPasskeyCredentialIds] ids of
/// [_maxPasskeyCredentialIdLength] characters each.
const _maxPasskeyRequestBytes = 32 * 1024;
const _maxPasskeyCredentialIds = 32;
const _maxPasskeyCredentialIdLength = 512;

bool _isSameSite(String a, String b) {
  if (a == b) return true;
  final left = Uri.parse(a);
  final right = Uri.parse(b);
  final site = registrableDomain(left.host);
  return left.scheme == right.scheme &&
      site != null &&
      site == registrableDomain(right.host);
}

/// Who a passkey question is from: the asking origin, and the top page when
/// that is another site. Only the same source may replace its own question.
typedef PasskeyPromptSource = ({String origin, String? topOrigin});

/// A newer request from the same [PasskeyPromptSource] took the prompt over.
class PasskeyPromptSuperseded implements Exception {
  const PasskeyPromptSuperseded();
}

String _requesterOf(PasskeyPromptSource source) => source.topOrigin == null
    ? source.origin
    : '${source.origin} (inside a page of ${source.topOrigin})';

/// spec 023 FR-015 — what the in-app confirmation is allowed to say about a
/// sign-in the page has asked for. Site, record and account: enough to tell
/// two passkeys apart, and nothing about the key.
class PasskeyAssertionPrompt {
  const PasskeyAssertionPrompt({
    required this.relyingPartyId,
    required this.origin,
    required this.accounts,
    this.topOrigin,
    this.sequence,
  });

  final String relyingPartyId;
  final String origin;

  /// The page the asking site is embedded in, when that is another site.
  final String? topOrigin;

  /// The browser's order of this request among the others, when it says.
  final int? sequence;

  PasskeyPromptSource get source => (origin: origin, topOrigin: topOrigin);

  /// The source in the words of the confirmation.
  String get requester => _requesterOf(source);

  /// Every passkey the page may use, never empty. The answer is an index into
  /// this list.
  final List<PasskeyAssertionAccount> accounts;

  @override
  String toString() =>
      'PasskeyAssertionPrompt(relyingPartyId: $relyingPartyId, '
      'origin: $origin, accounts: ${accounts.length})';
}

/// One passkey of a [PasskeyAssertionPrompt], as the user tells it apart.
class PasskeyAssertionAccount {
  const PasskeyAssertionAccount({
    required this.entryTitle,
    required this.username,
  });

  final String entryTitle;
  final String username;
}

/// spec 023 US3 — what the vault write answered: the public half to report to
/// the relying party, or the reason there is nothing to report.
class PasskeyCreationOutcome {
  const PasskeyCreationOutcome({
    required this.reason,
    this.credentialId,
    this.attestationObject,
    this.publicKeyCose,
  });

  /// Null on success; otherwise the coarse reason the extension passes on.
  final String? reason;

  /// base64url, unpadded.
  final String? credentialId;
  final String? attestationObject;
  final String? publicKeyCose;

  bool get ok => reason == null;
}

/// spec 023 US3 FR-018/FR-019 — what the in-app confirmation says about a
/// passkey a site wants to create, and what it must answer.
class PasskeyCreationPrompt {
  const PasskeyCreationPrompt({
    required this.relyingPartyId,
    required this.origin,
    required this.username,
    required this.candidateEntries,
    this.topOrigin,
    this.sequence,
    this.excludedBy,
  });

  final String relyingPartyId;
  final String origin;

  /// As [PasskeyAssertionPrompt.topOrigin].
  final String? topOrigin;

  /// The browser's order of this request among the others, when it says.
  final int? sequence;

  PasskeyPromptSource get source => (origin: origin, topOrigin: topOrigin);

  String get requester => _requesterOf(source);

  /// Title of the record holding a passkey the site listed in
  /// `excludeCredentials`, or null when there is none.
  ///
  /// When set there is nothing to create. The question is whether the site may
  /// be told that the passkey is here; any decision but null is a yes.
  final String? excludedBy;
  final String username;

  /// Entries whose site already matches, so the user can attach the new
  /// credential to a record they already have rather than growing a duplicate
  /// (FR-018, acceptance scenario 2). Id and label only — no secret.
  final List<PasskeyCreationCandidate> candidateEntries;

  @override
  String toString() =>
      'PasskeyCreationPrompt(relyingPartyId: $relyingPartyId, '
      'origin: $origin, candidates: ${candidateEntries.length})';
}

class PasskeyCreationCandidate {
  const PasskeyCreationCandidate({
    required this.entryId,
    required this.title,
    required this.username,
    required this.holdsPasskeyForThisSite,
  });

  final String entryId;
  final String title;
  final String username;

  /// True when this entry already holds a passkey for the requesting site, so
  /// the confirmation can say what would be replaced before anything is
  /// (FR-019).
  final bool holdsPasskeyForThisSite;
}

/// What the user decided. `null` means they declined.
class PasskeyCreationDecision {
  const PasskeyCreationDecision({
    required this.entryId,
    this.replaceExisting = false,
  });

  /// The record the passkey goes on, or null for a new one made with it.
  final String? entryId;
  final bool replaceExisting;
}

class DesktopBrowserAutofillRevealBridgeService {
  DesktopBrowserAutofillRevealBridgeService({
    required this.store,
    required this.mapper,
    this.settingsRepository,
    this.passwordGenerator,
    this.pendingGeneration,
    this.saveService,
    this.confirmPasskeyAssertion,
    this.confirmPasskeyCreation,
    this.writePasskey,
    this.canVerifyUser,
    this.verifyUser,
    this.passkeyRequestBudget = const Duration(seconds: 85),
  });

  /// 009 / B006 — anti-grinding bound: fixed one-minute window per bridge
  /// session. Generation is a user-gesture path (one click, one password),
  /// so a tight ceiling costs nothing legitimate.
  // ponytail: fixed window; sliding window if a real client ever hits this.
  static const maxGenerateRequestsPerMinute = 10;

  final DesktopBrowserAutofillCacheStore store;
  final DesktopBrowserAutofillMetadataMapper mapper;

  /// 009 / B006 — generation dependencies. All three must be present for the
  /// `/generate-pending` endpoint to exist; otherwise the bridge behaves
  /// exactly like a pre-B1 app: the route answers `not_found` and the
  /// descriptor advertises no `generatePendingEntryV1` capability. Settings
  /// are read from [settingsRepository] only — the request cannot carry them.
  final PasswordGeneratorSettingsRepository? settingsRepository;
  final PasswordGeneratorService? passwordGenerator;
  final DesktopBrowserPendingGenerationService? pendingGeneration;

  /// Judges and holds the logins submitted in the browser. Null, or not bound
  /// to an open vault, and the `/save-*` endpoints do not exist.
  final DesktopBrowserSaveService? saveService;

  /// spec 023 FR-015 — asks the user, in the app, to authorise one signature.
  ///
  /// Null in a host that has no UI to ask with, and then `/passkey-assert`
  /// declines everything and the capability is never advertised: the same
  /// fail-closed shape as `generatePendingEntryV1` (009 / B007). A signature
  /// nobody approved is a signature nobody asked for.
  ///
  /// Answers the index of the chosen account, or null for a decline.
  Future<int?> Function(PasskeyAssertionPrompt prompt)? confirmPasskeyAssertion;

  /// spec 023 US3 — asks the user where a newly created passkey should go, and
  /// whether to replace one that is already there.
  ///
  /// Null in a host with no UI, and then `/passkey-create` refuses everything
  /// and `passkeyCreateV1` is never advertised, so the extension leaves
  /// `navigator.credentials.create` to the browser.
  Future<PasskeyCreationDecision?> Function(PasskeyCreationPrompt prompt)?
  confirmPasskeyCreation;

  /// spec 023 US3 — writes the credential and reports what to tell the site.
  ///
  /// Injected rather than called directly: the write belongs to the
  /// coordinator, which owns the dated backup, the mutex and the
  /// all-or-nothing guarantee, and this data service must not reach into the
  /// presentation layer to get it.
  ///
  /// A null `entryId` makes the record and its passkey in one vault write.
  Future<PasskeyCreationOutcome> Function({
    required String? entryId,
    required String relyingPartyId,
    required String username,
    required Uint8List? userHandle,
    required bool replaceExisting,
    required bool userVerified,

    /// False once the site can no longer be told: the bridge the request
    /// came to is gone, or it has waited too long.
    bool Function()? isAnswerable,
  })?
  writePasskey;

  /// Whether the app is locked over a running bridge. Every route that gives
  /// out a credential or says the vault is open then answers as if the app
  /// were closed. The passkey routes ask in the app, which declines while
  /// locked.
  bool Function()? isLocked;

  /// How many locks there have been: one lifted again before [isLocked] is
  /// asked still counts.
  int Function()? lockCount;

  /// A credential has just left for the browser: the user is using the vault.
  void Function()? onCredentialFilled;

  bool get _locked => isLocked?.call() ?? false;
  int get _locks => lockCount?.call() ?? 0;

  /// Whether the app is locked, or was since [approvedAt]: the system check is
  /// answered in the system's own dialog, which the app's lock does not reach.
  bool _lockedSince(int approvedAt) => _locked || _locks != approvedAt;

  Future<void> _writeLocked(HttpRequest request) =>
      _writeError(request, HttpStatus.locked, 'app_bridge_unavailable');

  /// Whether this system can check who the user is: Touch ID or the login
  /// password on a Mac, Windows Hello. Null, or false, on a system that cannot.
  final Future<bool> Function()? canVerifyUser;

  /// Runs that check, showing [reason] in the system's own dialog. True only
  /// when it succeeded.
  final Future<bool> Function(String reason)? verifyUser;

  /// Time from a passkey request to the end of its system check, and for a
  /// new one to its file write. Under the native host's 90 s: past that the
  /// site has been told no, and a passkey written then would be one it never
  /// heard about.
  final Duration passkeyRequestBudget;

  /// True while the system's dialog is open. It cannot be closed from here, so
  /// no other request may ask anything beside it.
  bool _verifying = false;

  /// Takes an open prompt off the screen: its page aborted or went away.
  void Function(Object prompt)? cancelPasskeyPrompt;

  /// Open prompts and early cancels, by [_passkeyRequestKey].
  ///
  /// Each native message is its own host process, so a cancel can overtake the
  /// request it belongs to. It is remembered, and the request then declines
  /// without asking.
  final Map<String, Object> _openPasskeyPrompts = {};
  final Set<String> _cancelledPasskeyRequests = {};
  static const _maxCancelledPasskeyRequests = 64;

  bool get _generationAvailable =>
      settingsRepository != null &&
      passwordGenerator != null &&
      pendingGeneration != null;

  HttpServer? _server;
  String? _databaseId;
  String? _cacheGeneration;
  String? _bridgeGeneration;
  String? _token;
  Map<String, _DesktopBrowserRevealCredential> _credentials = const {};

  /// SR-4 — one monotonic session epoch per running bridge.
  ///
  /// The overlay reveal path reads it once before the credential lookup and
  /// compares it again immediately before writing the response, so a vault
  /// switch that lands mid-request cannot have its secret answered under the
  /// previous session's binding.
  int _sessionEpoch = 0;

  /// Test seam for the SR-4 "check again before response" requirement.
  ///
  /// Awaited between the credential lookup and the response write, which is the
  /// exact window the second check exists to close. Production never sets it.
  @visibleForTesting
  Future<void> Function()? debugBeforeOverlayRevealResponse;

  /// Same seam for `/generate-pending`: awaited between the pending-record
  /// creation and the response write. Production never sets it.
  @visibleForTesting
  Future<void> Function()? debugBeforeGeneratePendingResponse;

  int _generateWindowStartMs = 0;
  int _generateWindowCount = 0;

  /// Whether a native host has reached this app since it started. Not cleared
  /// by [stop]: it says the browser is set up, and a lock does not change that.
  bool _browserSeen = false;

  /// Browser writes under way, each done once its answer is sent.
  final _answering = <Future<void>>{};

  /// Completed, and replaced, by every [stop].
  Completer<void> _stopped = Completer<void>();

  /// Counts the starts and stops, so that a start that waited can tell it was
  /// overtaken.
  int _calls = 0;

  /// A restart waits for [writeAndAnswer], so that a site is not cut off from
  /// hearing about what is already in the vault. [stop] never waits, and ends
  /// the wait of a restart under way.
  Future<void> _heldFromRestart(Future<void> Function() writeAndAnswer) {
    final answered = writeAndAnswer();
    final done = answered.then<void>((_) {}, onError: (_) {});
    _answering.add(done);
    unawaited(done.whenComplete(() => _answering.remove(done)));
    return answered;
  }

  Future<void> start({
    required String databasePath,
    required List<VaultEntry> entries,
  }) async {
    if (store.directory == null) {
      return;
    }

    final call = ++_calls;
    if (_answering.isNotEmpty) {
      await Future.any([
        Future.wait([..._answering])
            .then<void>((_) {})
            .timeout(passkeyRequestBudget, onTimeout: () {}),
        _stopped.future,
      ]);
      if (call != _calls) return;
    }

    final stopped = _shutDown();
    // Any later stop, or start, takes this one's place.
    final epoch = _sessionEpoch;
    await stopped;

    // Migration (fix/macos-autofill-store-location): the store moved out of
    // the shared app group container; delete the old macOS store so its
    // bridge.json bearer never stays orphaned there. Best-effort, no-op off
    // macOS or when already gone.
    await store.cleanupLegacyStore();

    final databaseId = DesktopBrowserAutofillMetadataMapper.databaseIdForPath(
      databasePath,
    );
    // The cache generation is read from the cache the coordinator has just
    // published rather than minted here, so the descriptor and the metadata can
    // never disagree. A missing/stale cache leaves it empty, which makes every
    // overlay request fail closed while the popup path keeps working.
    final publishedCache = await store.readMetadataCache();
    final cacheGeneration =
        publishedCache != null && publishedCache.databaseId == databaseId
        ? publishedCache.cacheGeneration
        : '';
    final bridgeGeneration = newDesktopBrowserAutofillGeneration();
    final credentials = _credentialsFromEntries(entries);
    final token = _newBridgeToken();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    if (epoch != _sessionEpoch) {
      await server.close(force: true);
      return;
    }

    _server = server;
    _databaseId = databaseId;
    _cacheGeneration = cacheGeneration;
    _bridgeGeneration = bridgeGeneration;
    _token = token;
    _credentials = credentials;
    _sessionEpoch += 1;
    _generateWindowStartMs = 0;
    _generateWindowCount = 0;

    try {
      await store.writeBridgeDescriptor(
        DesktopBrowserAutofillBridgeDescriptor(
          version: desktopBrowserAutofillBridgeDescriptorVersion,
          port: server.port,
          token: token,
          databaseId: databaseId,
          cacheGeneration: cacheGeneration,
          bridgeGeneration: bridgeGeneration,
          createdAtEpochMs: DateTime.now().millisecondsSinceEpoch,
          // B007: the capability is advertised only when the endpoint truly
          // exists on this running bridge — the two can never disagree.
          appCapabilities: [
            if (_generationAvailable) desktopBrowserGeneratePendingCapability,
            // B007's reasoning, applied to passkeys: the capability appears
            // only when this running bridge actually holds one, so the
            // extension never wraps `navigator.credentials.get` for a vault
            // that has no passkey to answer with.
            if (confirmPasskeyAssertion != null &&
                credentials.values.any((c) => c.passkeys.isNotEmpty))
              desktopBrowserPasskeyAssertCapability,
            // spec 023 US3: creation needs both a way to ask the user and a
            // way to write the vault. Either missing and the capability is
            // absent, so the extension never wraps a `create` nothing can
            // answer.
            if (confirmPasskeyCreation != null && writePasskey != null)
              desktopBrowserPasskeyCreateCapability,
            if (saveService?.isBound ?? false)
              desktopBrowserSaveCredentialCapability,
          ],
        ),
      );
    } catch (_) {
      if (identical(_server, server)) await stop();
      rethrow;
    }

    unawaited(_serve(server));
  }

  Future<void> stop() {
    _calls++;
    // The session is over: a waiting restart lets go of its entries now, and
    // no later one waits for a write of this session.
    _answering.clear();
    _stopped.complete();
    _stopped = Completer<void>();
    return _shutDown();
  }

  /// Takes the running bridge down; [start] does only this.
  Future<void> _shutDown() async {
    final server = _server;
    _server = null;
    _databaseId = null;
    _cacheGeneration = null;
    _bridgeGeneration = null;
    _token = null;
    _credentials = const {};
    _cancelledPasskeyRequests.clear();
    _sessionEpoch += 1;
    _generateWindowStartMs = 0;
    _generateWindowCount = 0;

    // Queued before the wait, so it cannot remove a newer bridge's descriptor.
    final removed = store.clearBridgeDescriptor()..ignore();
    if (server != null) {
      try {
        await server.close(force: true);
      } catch (_) {}
    }
    await removed;
  }

  Map<String, _DesktopBrowserRevealCredential> _credentialsFromEntries(
    List<VaultEntry> entries,
  ) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final result = <String, _DesktopBrowserRevealCredential>{};
    for (final entry in entries) {
      final credential = _DesktopBrowserRevealCredential.fromEntry(
        entry,
        mapper: mapper,
        updatedAtEpochMs: now,
      );
      if (credential != null) {
        result[credential.id] = credential;
      }
    }
    return Map<String, _DesktopBrowserRevealCredential>.unmodifiable(result);
  }

  Future<void> _serve(HttpServer server) async {
    try {
      await for (final request in server) {
        unawaited(_handleRequest(request));
      }
    } catch (_) {}
  }

  Future<void> _handleRequest(HttpRequest request) async {
    request.response.headers.contentType = ContentType.json;
    request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');

    try {
      if (request.method != 'POST' ||
          (request.uri.path != '/reveal' &&
              request.uri.path != '/overlay-reveal' &&
              request.uri.path != '/generate-pending' &&
              request.uri.path != '/passkey-assert' &&
              request.uri.path != '/passkey-create' &&
              request.uri.path != '/passkey-cancel' &&
              request.uri.path != '/save-capture' &&
              request.uri.path != '/save-offer' &&
              request.uri.path != '/save-answer' &&
              request.uri.path != '/status')) {
        await _writeError(request, HttpStatus.notFound, 'not_found');
        return;
      }

      final remoteAddress = request.connectionInfo?.remoteAddress;
      if (remoteAddress == null || !remoteAddress.isLoopback) {
        await _writeError(request, HttpStatus.forbidden, 'forbidden');
        return;
      }

      if (!_isAuthorized(
        request.headers.value(HttpHeaders.authorizationHeader),
      )) {
        await _writeError(request, HttpStatus.unauthorized, 'unauthorized');
        return;
      }

      if (request.headers.value(desktopBrowserAppProbeHeader) == null) {
        _browserSeen = true;
      }

      final passkeyRoute = request.uri.path.startsWith('/passkey-');
      if (!passkeyRoute && _locked) {
        await _writeLocked(request);
        return;
      }

      if (request.uri.path == '/status') {
        await _writeJson(request, HttpStatus.ok, {
          'ok': true,
          'data': {'databaseId': _databaseId, 'browserSeen': _browserSeen},
        });
        return;
      }

      final payload = await _readJsonPayload(
        request,
        maxBytes:
            request.uri.path.startsWith('/passkey-') ||
                request.uri.path.startsWith('/save-')
            ? _maxPasskeyRequestBytes
            : _maxRevealRequestBytes,
      );
      if (payload == null) {
        await _writeError(request, HttpStatus.badRequest, 'invalid_request');
        return;
      }
      // Reading the body took time.
      if (!passkeyRoute && _locked) {
        await _writeLocked(request);
        return;
      }

      if (request.uri.path == '/overlay-reveal') {
        await _handleOverlayReveal(request, payload);
        return;
      }

      if (request.uri.path == '/generate-pending') {
        await _handleGeneratePending(request, payload);
        return;
      }

      if (request.uri.path == '/passkey-assert') {
        await _handlePasskeyAssert(request, payload);
        return;
      }

      if (request.uri.path == '/passkey-create') {
        await _handlePasskeyCreate(request, payload);
        return;
      }

      if (request.uri.path == '/passkey-cancel') {
        await _handlePasskeyCancel(request, payload);
        return;
      }

      if (request.uri.path == '/save-answer') {
        await _heldFromRestart(() => _handleSave(request, payload));
        return;
      }

      if (request.uri.path.startsWith('/save-')) {
        await _handleSave(request, payload);
        return;
      }

      final databaseId = _safeString(payload['databaseId'], maxLength: 128);
      if (databaseId == null || databaseId != _databaseId) {
        await _writeError(request, HttpStatus.conflict, 'database_mismatch');
        return;
      }

      final entryId = _safeString(payload['entryId'], maxLength: 256);
      final origin = _canonicalBrowserOrigin(payload['origin']);
      if (entryId == null || origin == null) {
        await _writeError(request, HttpStatus.badRequest, 'invalid_request');
        return;
      }

      final credential = _credentials[entryId];
      // spec 023: a passkey-only entry is held for signing, not for filling.
      // Answering `/reveal` for it would hand the popup an empty password as
      // though it were the record's secret.
      if (credential == null || credential.password.isEmpty) {
        await _writeError(
          request,
          HttpStatus.notFound,
          'credential_unavailable',
        );
        return;
      }

      if (!_isExactBrowserMatch(credential, origin)) {
        await _writeError(
          request,
          HttpStatus.forbidden,
          'strong_match_required',
        );
        return;
      }

      onCredentialFilled?.call();
      await _writeJson(request, HttpStatus.ok, {
        'ok': true,
        'data': {
          'entryId': credential.id,
          'username': credential.username,
          'password': credential.password,
        },
      });
    } catch (_) {
      await _writeError(
        request,
        HttpStatus.internalServerError,
        'bridge_error',
      );
    }
  }

  /// 009 / A012 — the origin-bound overlay reveal.
  ///
  /// A separate endpoint from `/reveal` on purpose, and the separation is a
  /// security property, not tidiness. The native host and this app are
  /// installed and updated independently, so a new host can meet an old app.
  /// Had the strict policy been a new *field* on `/reveal`, an old app would
  /// have ignored the field and answered under the lenient popup rule — a
  /// fail-open downgrade. An old app has no `/overlay-reveal`, so it answers
  /// `not_found` and the overlay path fails closed.
  ///
  /// `/reveal` keeps the popup policy from the reveal-authorization fix
  /// unchanged: domain identifiers, the `http` -> `https` upgrade and the
  /// non-WebPKI allowance all still apply *there*. They apply nowhere here.
  Future<void> _handleOverlayReveal(
    HttpRequest request,
    Map<String, Object?> payload,
  ) async {
    // Read the whole session under one epoch, before anything is looked up.
    final epochAtEntry = _sessionEpoch;
    final databaseId = _safeString(payload['databaseId'], maxLength: 128);
    final cacheGeneration = _safeString(
      payload['cacheGeneration'],
      maxLength: 128,
    );
    final bridgeGeneration = _safeString(
      payload['bridgeGeneration'],
      maxLength: 128,
    );
    final entryId = _safeString(payload['entryId'], maxLength: 256);
    final origin = browserExactOriginOrNull(payload['origin']);
    final matchPolicy = _safeString(payload['matchPolicy'], maxLength: 32);

    if (entryId == null ||
        origin == null ||
        matchPolicy != overlayMatchPolicy) {
      await _writeError(request, HttpStatus.badRequest, 'invalid_request');
      return;
    }
    if (!_matchesCurrentBinding(
      epoch: epochAtEntry,
      databaseId: databaseId,
      cacheGeneration: cacheGeneration,
      bridgeGeneration: bridgeGeneration,
    )) {
      await _writeError(request, HttpStatus.conflict, 'stale_session');
      return;
    }

    final credential = _credentials[entryId];
    // An unknown entry and an unauthorized origin answer identically: the
    // refusal must not disclose which rule rejected it, nor whether the entry
    // exists in this vault at all.
    if (credential == null ||
        credential.password.isEmpty ||
        overlayOriginMatch(
              serviceIdentifiers: credential.serviceIdentifiers,
              origin: origin,
            ) ==
            null) {
      await _writeError(request, HttpStatus.forbidden, 'forbidden');
      return;
    }

    final beforeResponse = debugBeforeOverlayRevealResponse;
    if (beforeResponse != null) {
      await beforeResponse();
    }

    // SR-4: check again immediately before the secret is written, this time
    // against the durable descriptor as well as the in-memory session. A vault
    // switch or a coordinator teardown that landed while this request was in
    // flight invalidates it here, after every earlier check had passed.
    final durable = await store.readBridgeDescriptor();
    if (!_matchesCurrentBinding(
          epoch: epochAtEntry,
          databaseId: databaseId,
          cacheGeneration: cacheGeneration,
          bridgeGeneration: bridgeGeneration,
        ) ||
        durable == null ||
        durable.databaseId != databaseId ||
        durable.cacheGeneration != cacheGeneration ||
        durable.bridgeGeneration != bridgeGeneration) {
      await _writeError(request, HttpStatus.conflict, 'stale_session');
      return;
    }

    // No await between this check and the write.
    if (_locked) {
      await _writeLocked(request);
      return;
    }
    onCredentialFilled?.call();
    await _writeJson(request, HttpStatus.ok, {
      'ok': true,
      'data': {
        'entryId': credential.id,
        'matchPolicy': overlayMatchPolicy,
        'origin': origin,
        'databaseId': databaseId,
        'cacheGeneration': cacheGeneration,
        'bridgeGeneration': bridgeGeneration,
        'username': credential.username,
        'password': credential.password,
      },
    });
  }

  /// spec 023 T502 — sign a WebAuthn assertion for the page, in this process.
  ///
  /// FR-013a is the whole shape of this endpoint: the browser extension and
  /// the native host never see the private key. They send a challenge and an
  /// origin; they get back a signature. The PEM is read out of
  /// [_credentials], handed to [DesktopPasskeySigner], and never written to
  /// the response, the descriptor, the metadata cache or a log.
  ///
  /// Every refusal answers with a `reason` rather than an HTTP error so the
  /// page can fall through to the browser's own authenticator, and the
  /// reasons are deliberately coarse: they must not tell a hostile page
  /// whether this vault holds a passkey for the site it is asking about.
  Future<void> _handlePasskeyAssert(
    HttpRequest request,
    Map<String, Object?> payload,
  ) async {
    final epochAtEntry = _sessionEpoch;
    final elapsed = Stopwatch()..start();
    final confirm = confirmPasskeyAssertion;
    if (confirm == null) {
      await _writePasskeyRefusal(request, 'declined');
      return;
    }

    final databaseId = _safeString(payload['databaseId'], maxLength: 128);
    final rpId = _safeString(
      payload['rpId'],
      maxLength: 253,
    )?.trim().toLowerCase();
    final origin = browserExactOriginOrNull(payload['origin']);
    final challenge = _safeString(payload['challenge'], maxLength: 2048);
    final frame = _passkeyFrame(payload, origin: origin);
    // An empty list means "any passkey for this site", so a list that cannot
    // be honoured in full is refused, never shortened.
    final allowCredentials = _credentialIdsOrNull(payload['allowCredentials']);
    if (databaseId == null ||
        databaseId != _databaseId ||
        rpId == null ||
        rpId.isEmpty ||
        origin == null ||
        challenge == null ||
        challenge.isEmpty ||
        frame == null ||
        allowCredentials == null) {
      await _writeError(request, HttpStatus.badRequest, 'invalid_request');
      return;
    }

    // FR-014: a passkey for one site is never offered to another. The rp id
    // must be the page's own host or a parent of it, which is the WebAuthn
    // rule; a bare suffix match would let `evil-example.com` claim
    // `example.com`.
    if (!_isRelyingPartyOfOrigin(rpId: rpId, origin: origin)) {
      await _writePasskeyRefusal(request, 'rp_mismatch');
      return;
    }

    final matches = _findPasskeys(
      rpId: rpId,
      allowCredentials: allowCredentials,
    );
    if (matches.isEmpty) {
      await _writePasskeyRefusal(request, 'no_credential');
      return;
    }
    // FR-015: the user authorises this signature, every time, in the app —
    // the page asked, the app asks back. Awaited outside every lookup so a
    // vault switch during the prompt is caught by the binding check below.
    final needsVerification = await _needsVerification(payload);
    if (needsVerification == null) {
      await _writePasskeyRefusal(request, 'verification_unavailable');
      return;
    }
    final requestKey = _passkeyRequestKey(payload, origin: origin);
    final prompt = PasskeyAssertionPrompt(
      relyingPartyId: rpId,
      origin: origin,
      topOrigin: frame.promptTopOrigin,
      sequence: _sequence(payload),
      accounts: [
        for (final (credential, passkey) in matches)
          PasskeyAssertionAccount(
            entryTitle: credential.title,
            username: passkey.username.trim().isEmpty
                ? credential.username
                : passkey.username,
          ),
      ],
    );
    final int? chosen;
    try {
      chosen = await _askPasskey(requestKey, prompt, () => confirm(prompt));
    } on PasskeyPromptSuperseded {
      await _writePasskeyRefusal(request, 'superseded');
      return;
    }
    if (chosen == null || chosen < 0 || chosen >= matches.length) {
      await _writePasskeyRefusal(request, 'declined');
      return;
    }
    final (_, passkey) = matches[chosen];
    final approvedAt = _locks;

    final userVerified = needsVerification;
    if (userVerified &&
        !await _verifyUser(
          key: requestKey,
          reason: 'sign in to $rpId with your passkey',
          elapsed: elapsed.elapsed,
        )) {
      await _writePasskeyRefusal(request, 'not_verified');
      return;
    }

    // SR-4, as the overlay reveal does it: a lock, a vault switch or a
    // republish that landed while the prompt was open invalidates this
    // request, however it was answered.
    final durable = await store.readBridgeDescriptor();
    if (_sessionEpoch != epochAtEntry ||
        _databaseId != databaseId ||
        durable == null ||
        durable.databaseId != databaseId ||
        durable.bridgeGeneration != _bridgeGeneration) {
      await _writeError(request, HttpStatus.conflict, 'stale_session');
      return;
    }

    // Nothing is awaited from here to the signature.
    if (_lockedSince(approvedAt)) {
      await _writePasskeyRefusal(request, 'declined');
      return;
    }

    final DesktopPasskeyAssertion assertion;
    try {
      assertion = const DesktopPasskeySigner().sign(
        passkey: passkey,
        challenge: challenge,
        origin: origin,
        userVerified: userVerified,
        crossOrigin: frame.crossOrigin,
        topOrigin: frame.topOrigin,
      );
    } on DesktopPasskeySignException {
      // A key that will not parse cannot sign; the page falls through to the
      // browser rather than seeing an error it cannot act on.
      await _writePasskeyRefusal(request, 'unsupported_algorithm');
      return;
    }

    await _writeJson(request, HttpStatus.ok, {
      'ok': true,
      'data': {
        'credentialId': _base64UrlUnpadded(assertion.credentialId),
        'authenticatorData': _base64UrlUnpadded(assertion.authenticatorData),
        'signature': _base64UrlUnpadded(assertion.signature),
        'clientDataJSON': _base64UrlUnpadded(assertion.clientDataJson),
        'userHandle': assertion.userHandle == null
            ? null
            : _base64UrlUnpadded(assertion.userHandle!),
      },
    });
  }

  /// spec 023 US3 — create a passkey for the page and write it to the vault.
  ///
  /// The order is the contract (FR-020): ask the user, write the vault, and
  /// only then answer the site. A response that went out before the write
  /// completed would leave the relying party believing in a credential the
  /// vault does not hold, which is the one failure mode that cannot be
  /// recovered from — the site would have deleted the user's password.
  Future<void> _handlePasskeyCreate(
    HttpRequest request,
    Map<String, Object?> payload,
  ) async {
    final epochAtEntry = _sessionEpoch;
    final elapsed = Stopwatch()..start();
    final confirm = confirmPasskeyCreation;
    final write = writePasskey;
    if (confirm == null || write == null) {
      await _writePasskeyRefusal(request, 'declined');
      return;
    }

    final databaseId = _safeString(payload['databaseId'], maxLength: 128);
    final rpId = _safeString(
      payload['rpId'],
      maxLength: 253,
    )?.trim().toLowerCase();
    final origin = browserExactOriginOrNull(payload['origin']);
    final challenge = _safeString(payload['challenge'], maxLength: 2048);
    final username = _safeString(payload['username'], maxLength: 512) ?? '';
    // The relying party's own account identifier, as the page gave it. A
    // value that is not base64url is treated as absent rather than as a bad
    // request: the site still gets a working credential, with a handle of our
    // own, which is what a registration with no `user.id` gets anyway.
    final userHandle = _base64UrlBytesOrNull(
      _safeString(payload['userHandle'], maxLength: 88),
    );
    final frame = _passkeyFrame(payload, origin: origin);
    final excludeCredentials = _credentialIdsOrNull(
      payload['excludeCredentials'],
    );
    if (databaseId == null ||
        databaseId != _databaseId ||
        rpId == null ||
        rpId.isEmpty ||
        origin == null ||
        challenge == null ||
        challenge.isEmpty ||
        frame == null ||
        excludeCredentials == null) {
      await _writeError(request, HttpStatus.badRequest, 'invalid_request');
      return;
    }

    // FR-014's rule applies to creation too: a page may only create a
    // credential for its own registrable domain or a parent of it.
    if (!_isRelyingPartyOfOrigin(rpId: rpId, origin: origin)) {
      await _writePasskeyRefusal(request, 'rp_mismatch');
      return;
    }

    final excluded = excludeCredentials.isEmpty
        ? null
        : _findPasskeys(
            rpId: rpId,
            allowCredentials: excludeCredentials,
          ).firstOrNull?.$1;
    final needsVerification = await _needsVerification(payload);
    if (needsVerification == null) {
      await _writePasskeyRefusal(request, 'verification_unavailable');
      return;
    }
    final requestKey = _passkeyRequestKey(payload, origin: origin);
    final prompt = PasskeyCreationPrompt(
      relyingPartyId: rpId,
      origin: origin,
      topOrigin: frame.promptTopOrigin,
      sequence: _sequence(payload),
      username: username,
      candidateEntries: _creationCandidates(rpId: rpId, origin: origin),
      excludedBy: excluded?.title,
    );
    final PasskeyCreationDecision? decision;
    try {
      decision = await _askPasskey(requestKey, prompt, () => confirm(prompt));
    } on PasskeyPromptSuperseded {
      await _writePasskeyRefusal(request, 'superseded');
      return;
    }
    if (decision == null) {
      await _writePasskeyRefusal(request, 'declined');
      return;
    }

    final approvedAt = _locks;
    // Nothing is created for an excluded passkey, so there is nothing to
    // verify.
    final userVerified = excluded == null && needsVerification;
    if (userVerified &&
        !await _verifyUser(
          key: requestKey,
          reason: 'create a passkey for $rpId',
          elapsed: elapsed.elapsed,
        )) {
      await _writePasskeyRefusal(request, 'not_verified');
      return;
    }

    // The same SR-4 check the assertion path makes: a lock, a vault switch or
    // a republish during the prompt invalidates this request.
    final durable = await store.readBridgeDescriptor();
    if (_sessionEpoch != epochAtEntry ||
        _databaseId != databaseId ||
        durable == null ||
        durable.databaseId != databaseId ||
        durable.bridgeGeneration != _bridgeGeneration) {
      await _writeError(request, HttpStatus.conflict, 'stale_session');
      return;
    }

    // Before either answer below, with nothing awaited up to the write.
    if (_lockedSince(approvedAt)) {
      await _writePasskeyRefusal(request, 'declined');
      return;
    }

    // Told only now, after the user agreed: before that, any page could probe
    // which accounts this vault holds.
    if (excluded != null) {
      await _writePasskeyRefusal(request, 'excluded');
      return;
    }

    final agreed = decision;
    await _heldFromRestart(() async {
      final outcome = await write(
        entryId: agreed.entryId,
        relyingPartyId: rpId,
        username: username,
        userHandle: userHandle,
        replaceExisting: agreed.replaceExisting,
        userVerified: userVerified,
        isAnswerable: () =>
            _sessionEpoch == epochAtEntry &&
            elapsed.elapsed < passkeyRequestBudget,
      );
      if (!outcome.ok) {
        await _writePasskeyRefusal(request, outcome.reason!);
        return;
      }

      await _writeJson(request, HttpStatus.ok, {
        'ok': true,
        'data': {
          'credentialId': outcome.credentialId,
          'attestationObject': outcome.attestationObject,
          'publicKeyCose': outcome.publicKeyCose,
          'clientDataJSON': _base64UrlUnpadded(
            DesktopPasskeySigner.clientDataJson(
              challenge: challenge,
              origin: origin,
              type: 'webauthn.create',
              crossOrigin: frame.crossOrigin,
              topOrigin: frame.topOrigin,
            ),
          ),
        },
      });
    });
  }

  /// Withdraws the prompt one page opened. Whether there was one is not said.
  Future<void> _handlePasskeyCancel(
    HttpRequest request,
    Map<String, Object?> payload,
  ) async {
    final databaseId = _safeString(payload['databaseId'], maxLength: 128);
    final origin = browserExactOriginOrNull(payload['origin']);
    final key = origin == null
        ? null
        : _passkeyRequestKey(payload, origin: origin);
    if (databaseId == null || databaseId != _databaseId || key == null) {
      await _writeError(request, HttpStatus.badRequest, 'invalid_request');
      return;
    }
    final prompt = _openPasskeyPrompts[key];
    if (prompt != null) {
      cancelPasskeyPrompt?.call(prompt);
    } else {
      _cancelledPasskeyRequests.add(key);
      if (_cancelledPasskeyRequests.length > _maxCancelledPasskeyRequests) {
        _cancelledPasskeyRequests.remove(_cancelledPasskeyRequests.first);
      }
    }
    await _writeJson(request, HttpStatus.ok, {
      'ok': true,
      'data': const <String, Object?>{},
    });
  }

  /// Whether [payload] gets the system check, or null when it cannot be
  /// answered: a site that requires user verification goes to the browser when
  /// this system has no way to do it.
  ///
  /// "preferred" is checked wherever that is possible, and otherwise signed as
  /// not verified. So is a request that does not say, from an extension or a
  /// host that predates the field: "preferred" is WebAuthn's own default, and
  /// the signed flag is true either way.
  Future<bool?> _needsVerification(Map<String, Object?> payload) async {
    final asked = payload['userVerification'];
    if (asked == 'discouraged') return false;
    if (verifyUser != null && (await canVerifyUser?.call() ?? false)) {
      return true;
    }
    return asked == 'required' ? null : false;
  }

  /// The system check for one request, after the user chose the credential.
  ///
  /// The answer belongs to this call: it is returned to the handler holding the
  /// request, its origin and the chosen credential, and is stored nowhere, so
  /// there is nothing another request could pick up.
  Future<bool> _verifyUser({
    required String? key,
    required String reason,
    required Duration elapsed,
  }) async {
    final remaining = passkeyRequestBudget - elapsed;
    if (_verifying || remaining <= Duration.zero) return false;
    _verifying = true;
    final check = _runVerification(reason);
    final verified = await check.timeout(remaining, onTimeout: () => false);
    // The page may have aborted while the dialog was open.
    return !_cancelledPasskeyRequests.remove(key) && verified;
  }

  Future<bool> _runVerification(String reason) async {
    try {
      return await verifyUser!(reason);
    } catch (_) {
      return false;
    } finally {
      _verifying = false;
    }
  }

  /// Runs [ask] so that a cancel for [key] can reach [prompt].
  ///
  /// [key] is null for an extension that sends no request id: its prompts
  /// cannot be cancelled, only answered, replaced or left to expire.
  Future<T?> _askPasskey<T>(
    String? key,
    Object prompt,
    Future<T?> Function() ask,
  ) async {
    if (_verifying) return null;
    if (key == null) return ask();
    if (_cancelledPasskeyRequests.remove(key)) return null;
    _openPasskeyPrompts[key] = prompt;
    try {
      return await ask();
    } finally {
      if (identical(_openPasskeyPrompts[key], prompt)) {
        _openPasskeyPrompts.remove(key);
      }
    }
  }

  /// Records that belong to the relying party, so the user can attach the new
  /// credential to one instead of growing a duplicate.
  ///
  /// Wider than any fill rule, and only for this: it decides which records the
  /// user may pick to *store* a passkey on, and gives the page nothing. A
  /// relying party covers its whole domain, so a record for
  /// `login.example.com`, or for a bare `example.com` with no scheme, is a
  /// place for a passkey of `example.com`.
  List<PasskeyCreationCandidate> _creationCandidates({
    required String rpId,
    required String origin,
  }) {
    final candidates = <PasskeyCreationCandidate>[];
    for (final credential in _credentials.values) {
      final matchesSite =
          isExactOriginAuthorized(
            serviceIdentifiers: credential.serviceIdentifiers,
            origin: origin,
          ) ||
          credential.hosts.any((host) => _isHostWithin(host, rpId)) ||
          credential.passkeys.any(
            (passkey) => passkey.relyingPartyId.toLowerCase() == rpId,
          );
      if (!matchesSite) continue;
      candidates.add(
        PasskeyCreationCandidate(
          entryId: credential.id,
          title: credential.title,
          username: credential.username,
          holdsPasskeyForThisSite: credential.passkeys.any(
            (passkey) => passkey.relyingPartyId.toLowerCase() == rpId,
          ),
        ),
      );
    }
    return candidates;
  }

  /// Every usable passkey for [rpId] that [allowCredentials] permits.
  ///
  /// An empty `allowCredentials` means "any credential for this site", which
  /// is what a discoverable-credential sign-in sends.
  List<(_DesktopBrowserRevealCredential, VaultPasskey)> _findPasskeys({
    required String rpId,
    required List<String> allowCredentials,
  }) {
    final matches = <(_DesktopBrowserRevealCredential, VaultPasskey)>[];
    for (final credential in _credentials.values) {
      for (final passkey in credential.passkeys) {
        if (passkey.relyingPartyId.toLowerCase() != rpId) continue;
        if (allowCredentials.isNotEmpty &&
            !allowCredentials.contains(
              _base64UrlUnpadded(passkey.credentialId),
            )) {
          continue;
        }
        matches.add((credential, passkey));
      }
    }
    return matches;
  }

  Future<void> _writePasskeyRefusal(HttpRequest request, String reason) =>
      _writeJson(request, HttpStatus.ok, {
        'ok': false,
        'data': {'reason': reason},
      });

  /// The three steps of "save this account?": a submitted login comes in, the
  /// banner asks what to show, the user's answer comes back.
  ///
  /// The password travels inward only. Nothing here sends one out, and the
  /// username goes out only for a proposal there is something to ask about.
  Future<void> _handleSave(
    HttpRequest request,
    Map<String, Object?> payload,
  ) async {
    final saves = saveService;
    if (saves == null || !saves.isBound) {
      await _writeError(request, HttpStatus.notFound, 'not_found');
      return;
    }
    if (saves.isLocked) {
      // To the browser a locked app looks like a closed one.
      await _writeError(request, HttpStatus.locked, 'app_bridge_unavailable');
      return;
    }
    if (_safeString(payload['databaseId'], maxLength: 128) != _databaseId) {
      await _writeError(request, HttpStatus.conflict, 'database_mismatch');
      return;
    }
    final origin = browserExactOriginOrNull(payload['origin']);
    final proposalId = _safeString(payload['proposalId'], maxLength: 64);
    if (origin == null || !origin.startsWith('https://')) {
      await _writeError(request, HttpStatus.badRequest, 'invalid_request');
      return;
    }

    if (request.uri.path == '/save-capture') {
      final username = payload['username'];
      // Never trimmed: a space can be part of a password.
      final password = payload['submittedPassword'];
      if (username is! String ||
          username.length > maxSavedUsernameLength ||
          password is! String ||
          password.isEmpty ||
          password.length > maxSavedPasswordLength) {
        await _writeError(request, HttpStatus.badRequest, 'invalid_request');
        return;
      }
      final id = saves.capture(
        origin: origin,
        username: username.trim(),
        password: password,
        isNewPassword: payload['isNewPassword'] == true,
        replaces: proposalId,
      );
      await _writeJson(request, HttpStatus.ok, {
        'ok': true,
        'data': {'proposalId': ?id},
      });
      return;
    }

    if (proposalId == null) {
      await _writeError(request, HttpStatus.badRequest, 'invalid_request');
      return;
    }
    if (request.uri.path == '/save-offer') {
      // A login often ends on another host of the same site, and only there
      // may the page that follows it show the question.
      final page = browserExactOriginOrNull(payload['pageOrigin']);
      if (page == null || !_isSameSite(page, origin)) {
        await _writeError(request, HttpStatus.forbidden, 'forbidden');
        return;
      }
      final offer = saves.offer(proposalId, origin: origin);
      await _writeJson(request, HttpStatus.ok, {
        'ok': true,
        'data': {
          if (offer != null) ...{
            'kind': offer.kind.name,
            'username': displayText(offer.username),
          },
        },
      });
      return;
    }

    final BrowserSaveResult result;
    switch (payload['answer']) {
      case 'save' || 'update':
        result = await saves.accept(
          proposalId,
          origin: origin,
          kind: BrowserSaveKind.values.byName(payload['answer']! as String),
        );
      case 'never':
        result = await saves.never(proposalId, origin: origin);
      case 'dismiss' || 'drop':
        saves.dismiss(
          proposalId,
          origin: origin,
          byUser: payload['answer'] == 'dismiss',
        );
        result = BrowserSaveResult.dismissed;
      default:
        await _writeError(request, HttpStatus.badRequest, 'invalid_request');
        return;
    }
    await _writeJson(request, HttpStatus.ok, {
      'ok': true,
      'data': {'result': result.name},
    });
  }

  /// 009 / B006 — one-shot app-owned password generation.
  ///
  /// The secret exists in exactly three places: this response, the in-memory
  /// pending record, and the native host's one-shot response. It never touches
  /// the metadata cache, the bridge descriptor, `pending_associations.json`,
  /// or a log. Settings come exclusively from the app repository's last
  /// committed snapshot: a request that even *mentions* settings is
  /// `invalid_request` — rejected, not ignored — via the strict key allowlist.
  Future<void> _handleGeneratePending(
    HttpRequest request,
    Map<String, Object?> payload,
  ) async {
    final settingsRepository = this.settingsRepository;
    final passwordGenerator = this.passwordGenerator;
    final pendingGeneration = this.pendingGeneration;
    if (settingsRepository == null ||
        passwordGenerator == null ||
        pendingGeneration == null) {
      // Same shape a pre-B1 app produces: the endpoint does not exist.
      await _writeError(request, HttpStatus.notFound, 'not_found');
      return;
    }

    // Read the whole session under one epoch, before anything else.
    final epochAtEntry = _sessionEpoch;

    // Strict allowlist: any unknown key — a smuggled `settings` object, a
    // `length` override, anything — invalidates the whole request.
    const allowedKeys = {
      'version',
      'origin',
      'databaseId',
      'cacheGeneration',
      'bridgeGeneration',
    };
    if (payload.keys.any((key) => !allowedKeys.contains(key))) {
      await _writeError(request, HttpStatus.badRequest, 'invalid_request');
      return;
    }

    final origin = browserExactOriginOrNull(payload['origin']);
    final databaseId = _safeString(payload['databaseId'], maxLength: 128);
    final cacheGeneration = _safeString(
      payload['cacheGeneration'],
      maxLength: 128,
    );
    final bridgeGeneration = _safeString(
      payload['bridgeGeneration'],
      maxLength: 128,
    );
    if (origin == null) {
      await _writeError(request, HttpStatus.badRequest, 'invalid_request');
      return;
    }
    if (!_matchesCurrentBinding(
      epoch: epochAtEntry,
      databaseId: databaseId,
      cacheGeneration: cacheGeneration,
      bridgeGeneration: bridgeGeneration,
    )) {
      // The bridge only runs while the vault is unlocked, so a locked or
      // switched database can never satisfy the current binding.
      await _writeError(request, HttpStatus.conflict, 'stale_session');
      return;
    }

    // B006 rate bound — checked only after the request proved authentic and
    // current, so garbage cannot burn the window of a legitimate caller.
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (nowMs - _generateWindowStartMs >= 60000) {
      _generateWindowStartMs = nowMs;
      _generateWindowCount = 0;
    }
    if (_generateWindowCount >= maxGenerateRequestsPerMinute) {
      await _writeError(request, HttpStatus.tooManyRequests, 'rate_limited');
      return;
    }
    _generateWindowCount += 1;

    // Latest *committed* app settings — never anything from the caller.
    final settings = await settingsRepository.read();
    if (_locked) {
      await _writeLocked(request);
      return;
    }
    final password = passwordGenerator.generate(settings.toOptions());
    final pending = pendingGeneration.create(
      databaseId: databaseId!,
      cacheGeneration: cacheGeneration!,
      bridgeGeneration: bridgeGeneration!,
      settingsRevision: settings.revision,
      origin: origin,
      password: password,
    );

    final beforeResponse = debugBeforeGeneratePendingResponse;
    if (beforeResponse != null) {
      await beforeResponse();
    }

    // SR-4: re-check against the in-memory session and the durable descriptor
    // immediately before the secret is written. A lock/switch that landed
    // mid-request already cleared the pending set via the coordinator; the
    // explicit reject below covers the durable-only divergence.
    final durable = await store.readBridgeDescriptor();
    if (!_matchesCurrentBinding(
          epoch: epochAtEntry,
          databaseId: databaseId,
          cacheGeneration: cacheGeneration,
          bridgeGeneration: bridgeGeneration,
        ) ||
        durable == null ||
        durable.databaseId != databaseId ||
        durable.cacheGeneration != cacheGeneration ||
        durable.bridgeGeneration != bridgeGeneration) {
      pendingGeneration.reject(pending.id);
      await _writeError(request, HttpStatus.conflict, 'stale_session');
      return;
    }
    if (_locked) {
      pendingGeneration.reject(pending.id);
      await _writeLocked(request);
      return;
    }

    await _writeJson(request, HttpStatus.ok, {
      'ok': true,
      'data': {
        'pendingGenerationId': pending.id,
        'expiresAtEpochMs': pending.expiresAtEpochMs,
        'databaseId': databaseId,
        'cacheGeneration': cacheGeneration,
        'bridgeGeneration': bridgeGeneration,
        'settingsRevision': settings.revision,
        'password': password,
      },
    });
  }

  bool _matchesCurrentBinding({
    required int epoch,
    required String? databaseId,
    required String? cacheGeneration,
    required String? bridgeGeneration,
  }) {
    return epoch == _sessionEpoch &&
        _server != null &&
        databaseId != null &&
        cacheGeneration != null &&
        bridgeGeneration != null &&
        databaseId == _databaseId &&
        cacheGeneration == _cacheGeneration &&
        bridgeGeneration == _bridgeGeneration;
  }

  bool _isAuthorized(String? header) {
    final token = _token;
    if (token == null || header == null || !header.startsWith('Bearer ')) {
      return false;
    }
    return _constantTimeEquals(header.substring(7), token);
  }

  Future<Map<String, Object?>?> _readJsonPayload(
    HttpRequest request, {
    required int maxBytes,
  }) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in request) {
      builder.add(chunk);
      if (builder.length > maxBytes) {
        return null;
      }
    }
    final bytes = builder.takeBytes();
    if (bytes.isEmpty) {
      return null;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } catch (_) {
      return null;
    }
    if (decoded is! Map) {
      return null;
    }
    final result = <String, Object?>{};
    for (final entry in decoded.entries) {
      final key = entry.key;
      if (key is! String) {
        return null;
      }
      result[key] = entry.value as Object?;
    }
    return result;
  }

  Future<void> _writeError(
    HttpRequest request,
    int statusCode,
    String code,
  ) async {
    await _writeJson(request, statusCode, {
      'ok': false,
      'error': {'code': code, 'message': _publicErrorMessage(code)},
    });
  }

  Future<void> _writeJson(
    HttpRequest request,
    int statusCode,
    Map<String, Object?> body,
  ) async {
    request.response.statusCode = statusCode;
    request.response.write(jsonEncode(body));
    await request.response.close();
  }
}

class _DesktopBrowserRevealCredential {
  const _DesktopBrowserRevealCredential({
    required this.id,
    required this.username,
    required this.password,
    required this.title,
    required this.serviceIdentifiers,
    this.hosts = const {},
    this.passkeys = const [],
  });

  static _DesktopBrowserRevealCredential? fromEntry(
    VaultEntry entry, {
    required DesktopBrowserAutofillMetadataMapper mapper,
    required int updatedAtEpochMs,
  }) {
    // spec 023 T502: a passkey-only entry has no password to fill but a key
    // to sign with, so the bridge keeps it even though the metadata cache
    // does not. An entry with neither is still nothing to hold.
    final passkeys = [
      for (final passkey in entry.passkeys)
        if (passkey.usable && passkey.relyingPartyId.isNotEmpty) passkey,
    ];
    final metadata = mapper.mapEntry(
      entry,
      updatedAtEpochMs: updatedAtEpochMs,
      requirePassword: passkeys.isEmpty,
    );
    if (metadata == null) {
      return null;
    }
    return _DesktopBrowserRevealCredential(
      id: metadata.id,
      username: entry.username,
      password: entry.password,
      title: metadata.title,
      serviceIdentifiers: metadata.serviceIdentifiers,
      hosts: {
        // The website as written: the identifiers drop a leading `www.`.
        ?DesktopBrowserAutofillMetadataMapper.normalizedHost(
          entry.url,
          stripPrefixes: false,
        ),
        for (final identifier in metadata.serviceIdentifiers)
          ?DesktopBrowserAutofillMetadataMapper.normalizedHost(
            identifier.value,
            stripPrefixes: false,
          ),
      },
      passkeys: passkeys,
    );
  }

  final String id;
  final String username;
  final String password;
  final String title;
  final List<DesktopBrowserAutofillServiceIdentifier> serviceIdentifiers;

  /// Every host the record names, whatever scheme or port it was written with.
  /// For choosing where a new passkey goes, never for filling.
  final Set<String> hosts;

  /// spec 023 — usable passkeys only. The PEM lives here, in this process,
  /// and leaves it only as a signature (FR-013a).
  final List<VaultPasskey> passkeys;
}

bool _isExactBrowserMatch(
  _DesktopBrowserRevealCredential credential,
  String origin,
) {
  return DesktopBrowserAutofillMetadataMapper.isRevealAuthorizedOrigin(
    serviceIdentifiers: credential.serviceIdentifiers,
    origin: origin,
  );
}

String? _canonicalBrowserOrigin(Object? rawValue) {
  if (rawValue is! String ||
      rawValue.trim().isEmpty ||
      rawValue.length > 4096) {
    return null;
  }
  final uri = Uri.tryParse(rawValue.trim());
  if (uri == null ||
      uri.host.isEmpty ||
      (uri.scheme != 'http' && uri.scheme != 'https')) {
    return null;
  }
  // Keep the host as the browser served it: the reveal policy re-normalizes it
  // for matching, but it also has to ask whether *this* name can obtain a
  // WebPKI certificate, and collapsing `m.`/`www.`/`mobile.` here would hand it
  // a single-label name (`m.me` -> `me`) that would pass as non-public.
  final host = DesktopBrowserAutofillMetadataMapper.normalizedHost(
    uri.host,
    stripPrefixes: false,
  );
  if (host == null) {
    return null;
  }
  return Uri(
    scheme: uri.scheme.toLowerCase(),
    host: host,
    port: uri.hasPort ? uri.port : null,
  ).toString();
}

/// The credential ids of an untrusted payload, or null when the list cannot be
/// taken whole. An absent list is an empty one, as WebAuthn defines it.
List<String>? _credentialIdsOrNull(Object? value) {
  if (value == null) return const [];
  if (value is! List || value.length > _maxPasskeyCredentialIds) return null;
  final ids = <String>[];
  for (final item in value) {
    if (item is! String ||
        item.isEmpty ||
        item.length > _maxPasskeyCredentialIdLength) {
      return null;
    }
    ids.add(item);
  }
  return ids;
}

/// Names one request of one page, or null when the extension sent no id.
String? _passkeyRequestKey(
  Map<String, Object?> payload, {
  required String origin,
}) {
  final id = payload['requestId'];
  return id is String && id.isNotEmpty && id.length <= 64
      ? '$origin $id'
      : null;
}

int? _sequence(Map<String, Object?> payload) {
  final value = payload['sequence'];
  return value is int ? value : null;
}

typedef _PasskeyFrame = ({
  bool crossOrigin,
  String? topOrigin,
  String? promptTopOrigin,
});

/// Where the asking frame sits, from what the browser told the extension.
///
/// An extension that predates the fields sends neither, and its requests are
/// signed as before. Null when the fields are there and make no sense.
_PasskeyFrame? _passkeyFrame(
  Map<String, Object?> payload, {
  required String? origin,
}) {
  final rawTopOrigin = payload['topOrigin'];
  if (rawTopOrigin == null) {
    return payload['crossOrigin'] == true
        ? null
        : (crossOrigin: false, topOrigin: null, promptTopOrigin: null);
  }
  final topOrigin = browserExactOriginOrNull(rawTopOrigin);
  if (topOrigin == null) return null;
  return (
    crossOrigin: topOrigin != origin || payload['crossOrigin'] == true,
    topOrigin: topOrigin,
    promptTopOrigin: topOrigin == origin ? null : topOrigin,
  );
}

String _base64UrlUnpadded(Uint8List bytes) =>
    base64Url.encode(bytes).replaceAll('=', '');

/// The inverse, for the one value that travels *into* the app: a relying
/// party's user handle. Null for anything that is absent, empty or not
/// base64url — the caller then lets the app pick a handle instead of failing a
/// registration over a malformed field.
Uint8List? _base64UrlBytesOrNull(String? value) {
  if (value == null || value.isEmpty) return null;
  final padded = value.padRight((value.length + 3) & ~3, '=');
  try {
    final bytes = base64Url.decode(padded);
    return bytes.isEmpty ? null : Uint8List.fromList(bytes);
  } catch (_) {
    return null;
  }
}

/// WebAuthn's relying-party rule: the id is the page's own registrable
/// domain or a parent of it.
///
/// A parent that is a public suffix (`co.uk`, `github.io`) is nobody's domain,
/// so `evil.github.io` may not claim it. The page's own full host always may
/// be the id, as in the browser, even when it is on that list. An IP address
/// has no parent.
bool _isRelyingPartyOfOrigin({required String rpId, required String origin}) {
  final host = Uri.tryParse(origin)?.host.toLowerCase();
  if (host == null || host.isEmpty) return false;
  return host == rpId ||
      (InternetAddress.tryParse(host) == null &&
          _isHostWithin(host, rpId) &&
          !isPublicSuffixRpId(rpId));
}

/// Whether [host] is [domain] or below it. The `.` is what keeps
/// `notexample.com` out of `example.com`.
bool _isHostWithin(String host, String domain) =>
    host == domain || host.endsWith('.$domain');

String? _safeString(Object? value, {required int maxLength}) {
  if (value is! String) {
    return null;
  }
  final trimmed = value.trim();
  if (trimmed.isEmpty || trimmed.length > maxLength) {
    return null;
  }
  return trimmed;
}

String _newBridgeToken() {
  final random = Random.secure();
  final bytes = Uint8List.fromList(
    List<int>.generate(32, (_) => random.nextInt(256)),
  );
  return base64Url.encode(bytes).replaceAll('=', '');
}

bool _constantTimeEquals(String left, String right) {
  final leftUnits = left.codeUnits;
  final rightUnits = right.codeUnits;
  var diff = leftUnits.length ^ rightUnits.length;
  final maxLength = max(leftUnits.length, rightUnits.length);
  for (var i = 0; i < maxLength; i += 1) {
    final leftCode = i < leftUnits.length ? leftUnits[i] : 0;
    final rightCode = i < rightUnits.length ? rightUnits[i] : 0;
    diff |= leftCode ^ rightCode;
  }
  return diff == 0;
}

String _publicErrorMessage(String code) {
  return switch (code) {
    'unauthorized' => 'Reveal bridge authentication failed.',
    'database_mismatch' => 'Custode database changed. Query again.',
    'credential_unavailable' => 'Requested credential is unavailable.',
    'strong_match_required' =>
      'Credential is not an exact match for this site.',
    'invalid_request' => 'Reveal bridge request is invalid.',
    // Overlay refusals are deliberately uniform: neither message says whether
    // the entry exists, nor which part of the origin failed to match.
    'stale_session' => 'Reveal bridge session is no longer current.',
    'forbidden' => 'Reveal bridge rejected the request.',
    'rate_limited' => 'Too many generation requests. Try again shortly.',
    _ => 'Reveal bridge request failed.',
  };
}
