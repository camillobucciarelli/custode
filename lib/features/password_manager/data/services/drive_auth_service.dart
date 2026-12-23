import 'dart:io';

import 'package:google_sign_in/google_sign_in.dart';
import 'package:loggy/loggy.dart';

import '../../domain/errors/google_authorization_required_exception.dart';
import '../../domain/models/cloud_storage_error.dart';
import '../../domain/models/storage_account_summary.dart';
import '../datasources/google_token_data_source.dart';
import 'desktop_oauth_pkce_service.dart';
import 'google_oauth_config.dart';
import 'google_sign_in_gateway.dart';

/// Owns the one Google session the app has on mobile.
///
/// Two invariants keep the sign-in sheet off the screen:
///
///  * **Silent first.** Nothing here presents UI while the device still holds
///    a restorable session whose Drive grant is intact — [connect] falls back
///    to the interactive flow only after the silent path has come up empty.
///    Every read-only question ([isConnected], [getConnectedAccountSummary],
///    [getValidAccessToken]) is silent by construction.
///  * **One probe at a time.** Session lookups are cached for
///    [_sessionCacheTtl] and concurrent lookups share one in-flight future, so
///    the half-dozen callers that run while a vault opens cost one platform
///    round trip rather than one each.
class DriveAuthService {
  DriveAuthService({
    required this._config,
    required this._googleTokenDataSource,
    required this._desktopOAuthPkceService,
    required GoogleSignInGateway googleSignInGateway,
    this._isDesktopOverride,
  }) : _gateway = googleSignInGateway;

  final GoogleOAuthConfig _config;
  final GoogleTokenDataSource _googleTokenDataSource;
  final DesktopOAuthPkceService _desktopOAuthPkceService;
  final GoogleSignInGateway _gateway;
  final bool? _isDesktopOverride;

  String? _cachedAccessToken;
  DateTime? _cachedAccessTokenAt;
  GoogleSessionUser? _cachedSession;
  DateTime? _cachedSessionAt;
  Future<GoogleSessionUser?>? _sessionProbeInFlight;

  /// Bumped every time the session this service speaks for changes: a
  /// disconnect, a silent lookup that came up empty, or a fresh sign-in. A
  /// probe started under an older generation no longer describes the current
  /// session, so its result is dropped instead of cached.
  int _sessionGeneration = 0;
  Future<void>? _connectInFlight;

  static const _requiredDriveScope = 'https://www.googleapis.com/auth/drive';
  static const _requiredDriveScopes = <String>[_requiredDriveScope];
  static const _mobileAccessTokenCacheTtl = Duration(minutes: 5);
  static const _sessionCacheTtl = Duration(minutes: 5);

  // `isDesktopOverride` lets tests set host platform independently of the
  // process host, matching the `platformOverride` convention already used by
  // BrowserSetupService.
  bool get _isDesktop =>
      _isDesktopOverride ??
      (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

  Future<void> _ensureGoogleSignInInitialized() {
    return _gateway.initialize(
      clientId: Platform.isIOS ? _config.mobileClientId : null,
      serverClientId: Platform.isAndroid ? _config.androidServerClientId : null,
    );
  }

  Future<void> connect() {
    final inFlight = _connectInFlight;
    if (inFlight != null) {
      return inFlight;
    }

    late final Future<void> operation;
    operation = Future.sync(_connect).whenComplete(() {
      if (identical(_connectInFlight, operation)) {
        _connectInFlight = null;
      }
    });
    _connectInFlight = operation;
    return operation;
  }

  Future<void> _connect() async {
    _clearCachedAccessToken();

    if (_isDesktop) {
      await _connectDesktop();
      return;
    }

    await _ensureGoogleSignInInitialized();

    // Silent path: an existing session that still holds the Drive grant is
    // already a connection. Authenticating here instead would present a
    // sign-in sheet for a connection that needs nothing.
    //
    // A stale credential makes the silent path *throw* rather than return
    // null: the iOS plugin propagates every restore failure but
    // `noAuthInKeychain`, and refreshing an authorization can fail the same
    // way. Connecting is the one call whose job is to repair that, and the
    // reconnect action in `DatabaseSessionCoordinator` reaches it without
    // disconnecting first, so a silent failure here must fall through to the
    // interactive flow rather than reach the caller as an error.
    try {
      final restored = await _currentSession(forceRefresh: true);
      if (restored != null) {
        final token = await _existingDriveScopeToken(restored);
        if (token != null && token.isNotEmpty) {
          _cacheAccessToken(token);
          return;
        }
      }
    } catch (_) {
      _clearCachedSession();
    }

    // Interactive path: no session, or the Drive grant is gone.
    final signedInUser = await _authenticateForDriveScopes();
    _cacheSession(signedInUser);
    _cacheAccessToken(await _ensureDriveScopeAuthorization(signedInUser));
  }

  Future<void> _connectDesktop() async {
    final clientId = _config.desktopClientId;
    final clientSecret = _config.desktopClientSecret;
    if (clientId == null || clientSecret == null) {
      throw _authenticationFailed(_desktopNotConfiguredHint);
    }

    final tokenSet = await _desktopOAuthPkceService.interactiveSignIn(
      clientId: clientId,
      clientSecret: clientSecret,
    );
    final hasRequiredScope = await _desktopOAuthPkceService.tokenContainsScope(
      accessToken: tokenSet.accessToken,
      requiredScope: _requiredDriveScope,
    );
    if (!hasRequiredScope) {
      await _googleTokenDataSource.clearDesktopCredentialsJson();
      // Token granted without the Drive scope: only a fresh consent fixes it.
      throw const CloudStorageException(
        CloudStorageErrorCode.authorizationRequired,
      );
    }
    await _googleTokenDataSource.saveDesktopCredentialsJson(tokenSet.toJson());
  }

  Future<void> disconnect() async {
    _clearCachedAccessToken();
    _clearCachedSession();
    await _googleTokenDataSource.clearDesktopCredentialsJson();
    // The stored credentials are the whole desktop connection, and the Google
    // Sign-In plugin has no Windows or Linux implementation to call.
    if (_isDesktop) {
      return;
    }

    await _ensureGoogleSignInInitialized();
    await _gateway.disconnect();
    // Again, and deliberately: a reader that began its probe while the lines
    // above were awaiting holds the session this call is signing out of, and
    // only a bump after the gateway has answered discards it.
    _clearCachedSession();
  }

  Future<bool> isConnected() async {
    if (_isDesktop) {
      return (await _googleTokenDataSource.getDesktopCredentialsJson()) != null;
    }

    await _ensureGoogleSignInInitialized();
    return (await _currentSession()) != null;
  }

  Future<String> getValidAccessToken({bool forceRefresh = false}) async {
    if (_isDesktop) {
      return _desktopAccessToken(forceRefresh: forceRefresh);
    }

    await _ensureGoogleSignInInitialized();

    if (!forceRefresh && _hasFreshCachedAccessToken()) {
      return _cachedAccessToken!;
    }

    final user = await _currentSession(forceRefresh: forceRefresh);
    if (user == null) {
      _clearCachedAccessToken();
      throw const CloudStorageException(
        CloudStorageErrorCode.authorizationRequired,
      );
    }

    final accessToken = await _existingDriveScopeToken(user);
    if (accessToken == null) {
      _clearCachedAccessToken();
      throw const CloudStorageException(
        CloudStorageErrorCode.authorizationRequired,
      );
    }
    if (accessToken.isEmpty) {
      _clearCachedAccessToken();
      throw _authenticationFailed('Google returned an empty access token.');
    }

    _cacheAccessToken(accessToken);
    return accessToken;
  }

  Future<String> _desktopAccessToken({required bool forceRefresh}) async {
    final clientId = _config.desktopClientId;
    final clientSecret = _config.desktopClientSecret;
    if (clientId == null || clientSecret == null) {
      throw _authenticationFailed(_desktopNotConfiguredHint);
    }

    final raw = await _googleTokenDataSource.getDesktopCredentialsJson();
    if (raw == null || raw.trim().isEmpty) {
      throw const CloudStorageException(
        CloudStorageErrorCode.authorizationRequired,
      );
    }

    var tokenSet = DesktopOAuthTokenSet.fromJson(raw);
    if (forceRefresh || DateTime.now().isAfter(tokenSet.expiresAt)) {
      try {
        tokenSet = await _desktopOAuthPkceService.refreshToken(
          clientId: clientId,
          clientSecret: clientSecret,
          refreshToken: tokenSet.refreshToken,
        );
      } on GoogleAuthorizationRequiredException {
        _clearCachedAccessToken();
        try {
          await _googleTokenDataSource.clearDesktopCredentialsJson();
        } catch (_) {}
        rethrow;
      }
    }

    final hasRequiredScope = await _desktopOAuthPkceService.tokenContainsScope(
      accessToken: tokenSet.accessToken,
      requiredScope: _requiredDriveScope,
    );
    if (!hasRequiredScope) {
      await _googleTokenDataSource.clearDesktopCredentialsJson();
      throw const CloudStorageException(
        CloudStorageErrorCode.authorizationRequired,
      );
    }

    await _googleTokenDataSource.saveDesktopCredentialsJson(tokenSet.toJson());

    return tokenSet.accessToken;
  }

  /// C-2: mobile reports the signed-in account's email. Desktop Drive-only
  /// OAuth cannot assert identity without widening the scope, so it returns
  /// the fixed fallback label — deliberately the Google product name, since
  /// Google Drive is the account the user connected.
  static const fallbackAccount = StorageAccountSummary(
    displayLabel: 'Google Drive account',
  );

  Future<StorageAccountSummary> getConnectedAccountSummary() async {
    if (_isDesktop) {
      return fallbackAccount;
    }

    await _ensureGoogleSignInInitialized();
    final user = await _currentSession();
    if (user == null || user.email.trim().isEmpty) {
      return fallbackAccount;
    }
    return StorageAccountSummary(displayLabel: user.email, email: user.email);
  }

  /// The one silent session lookup. Concurrent callers share a single probe
  /// and a fresh result is reused for [_sessionCacheTtl], so opening a vault
  /// no longer costs one platform round trip per question asked about Drive.
  Future<GoogleSessionUser?> _currentSession({bool forceRefresh = false}) {
    if (!forceRefresh && _hasFreshCachedSession()) {
      return Future.value(_cachedSession);
    }

    final inFlight = _sessionProbeInFlight;
    if (inFlight != null && !forceRefresh) {
      return inFlight;
    }

    // A probe speaks only for the session that was current when it started.
    // `disconnect()` clears the cache but cannot cancel a lookup already in
    // flight, and `switchRemoteAccount()` runs one connect right after a
    // disconnect, so without this check a probe that lands late would write
    // the signed-out account back over the new one and every read would
    // report it for the whole cache window.
    final generation = _sessionGeneration;
    late final Future<GoogleSessionUser?> probe;
    probe = Future.sync(_gateway.restoreSession)
        .then((user) {
          if (generation != _sessionGeneration) {
            return null;
          }
          if (user == null) {
            _clearCachedSession();
          } else {
            _cacheSession(user);
          }
          return user;
        })
        .whenComplete(() {
          if (identical(_sessionProbeInFlight, probe)) {
            _sessionProbeInFlight = null;
          }
        });
    _sessionProbeInFlight = probe;
    return probe;
  }

  /// Never presents UI: null means the grant is gone and only [connect] can
  /// bring it back.
  Future<String?> _existingDriveScopeToken(GoogleSessionUser user) async {
    try {
      return await _gateway.existingAuthorization(
        user,
        scopes: _requiredDriveScopes,
      );
    } on GoogleSignInException catch (e) {
      throw _mapGoogleSignInException(e);
    }
  }

  Future<GoogleSessionUser> _authenticateForDriveScopes() async {
    try {
      return await _gateway.authenticate(scopes: _requiredDriveScopes);
    } on GoogleSignInException catch (e) {
      if (e.code == GoogleSignInExceptionCode.canceled) {
        final user = await _gateway.restoreSession();
        if (user != null) {
          return user;
        }
      }
      throw _mapGoogleSignInException(e);
    }
  }

  Future<String> _ensureDriveScopeAuthorization(GoogleSessionUser user) async {
    try {
      final existing = await _gateway.existingAuthorization(
        user,
        scopes: _requiredDriveScopes,
      );
      if (existing != null) {
        return existing;
      }
      return await _gateway.authorize(user, scopes: _requiredDriveScopes);
    } on GoogleSignInException catch (e) {
      if (e.code == GoogleSignInExceptionCode.canceled) {
        final rehydratedUser = await _gateway.restoreSession();
        if (rehydratedUser != null) {
          final recovered = await _gateway.existingAuthorization(
            rehydratedUser,
            scopes: _requiredDriveScopes,
          );
          if (recovered != null) {
            return recovered;
          }
          // Signed in, but the Drive scope was declined on the consent
          // screen: access to the storage was denied by the user.
          throw const CloudStorageException(CloudStorageErrorCode.forbidden);
        }
      }
      throw _mapGoogleSignInException(e);
    }
  }

  bool _hasFreshCachedAccessToken() {
    final token = _cachedAccessToken;
    final issuedAt = _cachedAccessTokenAt;
    if (token == null || issuedAt == null || token.isEmpty) {
      return false;
    }

    return DateTime.now().difference(issuedAt) < _mobileAccessTokenCacheTtl;
  }

  void _cacheAccessToken(String token) {
    if (token.isEmpty) {
      _clearCachedAccessToken();
      return;
    }

    _cachedAccessToken = token;
    _cachedAccessTokenAt = DateTime.now();
  }

  void _clearCachedAccessToken() {
    _cachedAccessToken = null;
    _cachedAccessTokenAt = null;
  }

  bool _hasFreshCachedSession() {
    final session = _cachedSession;
    final readAt = _cachedSessionAt;
    if (session == null || readAt == null) {
      return false;
    }
    return DateTime.now().difference(readAt) < _sessionCacheTtl;
  }

  void _cacheSession(GoogleSessionUser user) {
    _cachedSession = user;
    _cachedSessionAt = DateTime.now();
    _sessionGeneration += 1;
  }

  void _clearCachedSession() {
    _cachedSession = null;
    _cachedSessionAt = null;
    _sessionGeneration += 1;
  }

  static const _desktopNotConfiguredHint =
      'Desktop OAuth is not configured. Set GOOGLE_DESKTOP_CLIENT_ID and GOOGLE_DESKTOP_CLIENT_SECRET.';

  /// spec 010 T203: configuration and sign-in failures surface as the fixed
  /// `authenticationFailed` error. The app-authored [hint] (never SDK text,
  /// never a credential) goes to the log so a misconfigured build is still
  /// diagnosable from the field.
  CloudStorageException _authenticationFailed(String hint) {
    logWarning('Google sign-in unavailable: $hint');
    return const CloudStorageException(
      CloudStorageErrorCode.authenticationFailed,
    );
  }

  CloudStorageException _mapGoogleSignInException(
    GoogleSignInException exception,
  ) {
    if (exception.code == GoogleSignInExceptionCode.canceled) {
      return const CloudStorageException(CloudStorageErrorCode.cancelled);
    }
    if (exception.code == GoogleSignInExceptionCode.clientConfigurationError) {
      if (Platform.isAndroid) {
        return _authenticationFailed(
          'Android Google Sign-In is not configured. Set GOOGLE_WEB_CLIENT_ID in --dart-define-from-file.',
        );
      }
      if (Platform.isIOS) {
        return _authenticationFailed(
          'iOS Google Sign-In is not configured. Set GOOGLE_IOS_CLIENT_ID in --dart-define-from-file.',
        );
      }
    }
    // Only the SDK's enum code is logged; the description is free text.
    return _authenticationFailed(
      'Google sign-in failed (${exception.code.name}).',
    );
  }
}
