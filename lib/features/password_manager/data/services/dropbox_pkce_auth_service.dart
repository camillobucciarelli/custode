import 'package:flutter/foundation.dart' show protected;
import 'package:http/http.dart' as http;
import 'package:loggy/loggy.dart';

import '../../domain/errors/google_authorization_required_exception.dart';
import '../../domain/models/cloud_storage_error.dart';
import '../datasources/dropbox_token_data_source.dart';
import 'desktop_oauth_pkce_service.dart';
import 'dropbox_auth_service.dart';

/// The Dropbox session on every platform (issue #296): storage, refresh and
/// revocation. Only [signIn], the step in the browser, differs between
/// `DropboxDesktopAuthService` and `DropboxMobileAuthService`.
///
/// Raw transport failures leave this class as they are:
/// `DropboxStorageProvider` turns them into a `CloudStorageException`.
abstract class DropboxPkceAuthService implements DropboxAuthService {
  DropboxPkceAuthService({
    required this._tokens,
    required this.oauth,
    required this._httpClient,
    this.appKey = const String.fromEnvironment('DROPBOX_APP_KEY'),
  });

  static const _refreshTimeout = Duration(seconds: 30);
  static const _revokeTimeout = Duration(seconds: 15);

  final DropboxTokenDataSource _tokens;
  final http.Client _httpClient;

  @protected
  final DesktopOAuthPkceService oauth;
  @protected
  final String appKey;

  Future<void>? _connecting;
  Future<String>? _refreshing;

  /// Bumped when a session starts or ends, so that a refresh begun for an
  /// older one can neither store its token nor end the current session.
  int _session = 0;

  /// Whether this class is the one for the current platform.
  @protected
  bool get isSupportedPlatform;

  /// Sends the user through the browser and returns the tokens, unsaved.
  @protected
  Future<DesktopOAuthTokenSet> signIn();

  /// Makes a [signIn] that waits for the browser fail with `cancelled`.
  @protected
  Future<void> stopWaiting();

  @override
  Future<void> cancelSignIn() async {
    await stopWaiting();
    try {
      await _connecting;
    } catch (_) {
      // For the caller of connect.
    }
  }

  @override
  Future<void> connect() => _connecting ??= _connect().whenComplete(() {
    _connecting = null;
  });

  Future<void> _connect() async {
    _checkAvailable();
    await startSession(await signIn());
  }

  /// Only here is the previous session, if any, replaced.
  @protected
  Future<void> startSession(DesktopOAuthTokenSet tokens) async {
    _startNewSession();
    await _tokens.save(tokens.toJson());
  }

  /// Local tokens go even when Dropbox cannot be told.
  @override
  Future<void> disconnect() async {
    try {
      await _revoke().timeout(_revokeTimeout);
    } catch (error) {
      // Only the type: a message may carry a token.
      logWarning('Dropbox revocation failed: ${error.runtimeType}');
    } finally {
      _startNewSession();
      await _tokens.clear();
    }
  }

  @override
  Future<bool> isConnected() async => await _tokens.read() != null;

  @override
  Future<String> getValidAccessToken({bool forceRefresh = false}) async {
    _checkAvailable();
    if (_refreshing case final refreshing?) return refreshing;

    final session = _session;
    final json = await _tokens.read();
    if (session != _session) {
      return getValidAccessToken(forceRefresh: forceRefresh);
    }
    if (json == null) {
      throw const CloudStorageException(
        CloudStorageErrorCode.authorizationRequired,
      );
    }
    final tokens = DesktopOAuthTokenSet.fromJson(json);
    if (!forceRefresh && DateTime.now().isBefore(tokens.expiresAt)) {
      return tokens.accessToken;
    }
    if (_refreshing case final refreshing?) return refreshing;
    late final Future<String> refresh;
    refresh = _refresh(tokens.refreshToken, session).whenComplete(() {
      if (identical(_refreshing, refresh)) _refreshing = null;
    });
    return _refreshing = refresh;
  }

  Future<String> _refresh(String refreshToken, int session) async {
    final DesktopOAuthTokenSet tokens;
    try {
      // Dropbox returns no new refresh token: the result keeps this one.
      tokens = await oauth
          .refreshToken(clientId: appKey, refreshToken: refreshToken)
          .timeout(_refreshTimeout);
    } on GoogleAuthorizationRequiredException {
      // The shared code's name for a refused refresh token. It must not leave
      // this class, or the user would be asked to reconnect Google.
      if (session != _session) return getValidAccessToken();
      _startNewSession();
      try {
        await _tokens.clear();
      } catch (error) {
        logWarning('Dropbox token cleanup failed: ${error.runtimeType}');
      }
      throw const CloudStorageException(
        CloudStorageErrorCode.authorizationRequired,
      );
    }
    if (session != _session) return getValidAccessToken();
    await _tokens.save(tokens.toJson());
    return tokens.accessToken;
  }

  /// Also disables the refresh token behind the access token. An expired one
  /// is refused, so it is refreshed first or the grant would stay alive.
  Future<void> _revoke() async {
    if (!await isConnected()) return;
    final session = _session;
    for (final forceRefresh in [false, true]) {
      final token = await getValidAccessToken(forceRefresh: forceRefresh);
      // Timed out meanwhile: this may already be the next session's token.
      if (session != _session) return;
      final response = await _httpClient.post(
        Uri.https('api.dropboxapi.com', '/2/auth/token/revoke'),
        headers: {'Authorization': 'Bearer $token'},
      );
      if (response.statusCode == 200) return;
      if (response.statusCode != 401 || forceRefresh) {
        logWarning('Dropbox revocation failed: HTTP ${response.statusCode}');
        return;
      }
    }
  }

  void _startNewSession() {
    _session += 1;
    _refreshing = null;
  }

  void _checkAvailable() {
    if (!isSupportedPlatform) {
      throw const CloudStorageException(
        CloudStorageErrorCode.unsupportedProvider,
      );
    }
    if (appKey.isEmpty) {
      logWarning('Dropbox sign-in unavailable: set DROPBOX_APP_KEY.');
      throw const CloudStorageException(
        CloudStorageErrorCode.authenticationFailed,
      );
    }
  }
}
