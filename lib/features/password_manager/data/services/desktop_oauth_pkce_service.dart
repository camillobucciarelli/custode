import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:loggy/loggy.dart';
import 'package:url_launcher/url_launcher_string.dart';

import '../../domain/errors/google_authorization_required_exception.dart';
import '../../domain/models/cloud_storage_error.dart';

class DesktopOAuthTokenSet {
  const DesktopOAuthTokenSet({
    required this.accessToken,
    required this.refreshToken,
    required this.expiresAt,
  });

  final String accessToken;
  final String refreshToken;
  final DateTime expiresAt;

  Map<String, dynamic> toMap() {
    return {
      'accessToken': accessToken,
      'refreshToken': refreshToken,
      'expiresAt': expiresAt.toUtc().toIso8601String(),
    };
  }

  factory DesktopOAuthTokenSet.fromMap(Map<String, dynamic> map) {
    return DesktopOAuthTokenSet(
      accessToken: map['accessToken'] as String,
      refreshToken: map['refreshToken'] as String,
      expiresAt: DateTime.parse(map['expiresAt'] as String).toLocal(),
    );
  }

  String toJson() => jsonEncode(toMap());

  factory DesktopOAuthTokenSet.fromJson(String json) {
    return DesktopOAuthTokenSet.fromMap(
      jsonDecode(json) as Map<String, dynamic>,
    );
  }
}

/// What differs between the two services [DesktopOAuthPkceService] signs in to.
class DesktopOAuthProvider {
  const DesktopOAuthProvider.google()
    : name = 'Google',
      authEndpoint = 'https://accounts.google.com/o/oauth2/v2/auth',
      tokenEndpoint = 'https://oauth2.googleapis.com/token',
      scope = 'https://www.googleapis.com/auth/drive',
      offlineParameters = const {'access_type': 'offline', 'prompt': 'consent'},
      redirectHost = '127.0.0.1',
      redirectPath = '/oauth2callback',
      ports = const [],
      endedSessionErrors = const {'invalid_grant', 'unauthorized_client'},
      typesServerErrors = false;

  /// Issue #296. Dropbox accepts only redirect URIs registered in its console,
  /// so [ports] must match them.
  const DesktopOAuthProvider.dropbox({this.ports = const [17853, 22853, 27853]})
    : name = 'Dropbox',
      authEndpoint = 'https://www.dropbox.com/oauth2/authorize',
      tokenEndpoint = 'https://api.dropboxapi.com/oauth2/token',
      scope =
          'account_info.read files.metadata.read '
          'files.content.read files.content.write',
      offlineParameters = const {'token_access_type': 'offline'},
      redirectHost = 'localhost',
      redirectPath = '/callback',
      endedSessionErrors = const {'invalid_grant'},
      typesServerErrors = true;

  final String name;
  final String authEndpoint;
  final String tokenEndpoint;
  final String scope;
  final Map<String, String> offlineParameters;
  final String redirectHost;
  final String redirectPath;

  /// Tried in order; empty for any free port.
  final List<int> ports;

  /// Refresh errors that mean the user must sign in again.
  final Set<String> endedSessionErrors;

  /// Whether a 429 or 5xx of the token endpoint keeps its own error code
  /// instead of becoming `authenticationFailed`.
  final bool typesServerErrors;
}

class DesktopOAuthPkceService {
  DesktopOAuthPkceService({
    required this._httpClient,
    this._provider = const DesktopOAuthProvider.google(),
    this._callbackTimeout = const Duration(minutes: 3),
  });

  static const _tokenInfoEndpoint = 'https://oauth2.googleapis.com/tokeninfo';

  final http.Client _httpClient;
  final DesktopOAuthProvider _provider;
  final Duration _callbackTimeout;
  Completer<HttpRequest>? _cancellation;
  Uri? _waitingPage;

  /// The page [interactiveSignIn] waits for the user to complete, null when
  /// it does not wait.
  Uri? get waitingPage => _waitingPage;

  Future<DesktopOAuthTokenSet> interactiveSignIn({
    required String clientId,
    String? clientSecret,
  }) async {
    final cancellation = _cancellation = Completer<HttpRequest>();
    cancellation.future.ignore();
    final servers = await _bindLoopback();
    try {
      final redirectUri =
          'http://${_provider.redirectHost}:${servers.first.port}'
          '${_provider.redirectPath}';
      final request = authorizationRequest(
        clientId: clientId,
        redirectUri: redirectUri,
      );
      await openBrowser(request.uri);
      _waitingPage = request.uri;

      final callback =
          await Future.any([
            cancellation.future,
            ...servers.map((server) => server.first),
          ]).timeout(
            _callbackTimeout,
            onTimeout: () => throw const CloudStorageException(
              CloudStorageErrorCode.timeout,
            ),
          );
      _waitingPage = null;
      final code = callback.uri.queryParameters['code'];
      final returnedState = callback.uri.queryParameters['state'];

      if (callback.uri.queryParameters['error'] case final rawError?) {
        // Any local page can call this URL: never echo or log its raw text.
        final error = _oauthErrorCode(rawError) ?? 'unknown';
        await _respond(callback, 'Authentication denied: $error');
        throw authorizationDenied(rawError);
      }
      if (code == null || returnedState != request.state) {
        await _respond(callback, 'Authentication failed.');
        throw _authenticationFailed(
          'Invalid OAuth callback state or missing code.',
        );
      }

      await _respond(
        callback,
        'Authentication complete. You can close this tab.',
      );

      return await exchangeCode(
        clientId: clientId,
        clientSecret: clientSecret,
        code: code,
        redirectUri: redirectUri,
        codeVerifier: request.codeVerifier,
      );
    } finally {
      _waitingPage = null;
      for (final server in servers) {
        await server.close(force: true);
      }
    }
  }

  /// Ends the wait of [interactiveSignIn] for the browser with `cancelled`.
  void cancelSignIn() {
    final cancellation = _cancellation;
    if (cancellation == null || cancellation.isCompleted) return;
    cancellation.completeError(
      const CloudStorageException(CloudStorageErrorCode.cancelled),
    );
  }

  /// A fresh `state` and PKCE verifier, and the page that asks for consent.
  ({Uri uri, String state, String codeVerifier}) authorizationRequest({
    required String clientId,
    required String redirectUri,
  }) {
    final state = _randomUrlSafe(32);
    final codeVerifier = _randomUrlSafe(64);
    final codeChallenge = base64Url
        .encode(sha256.convert(utf8.encode(codeVerifier)).bytes)
        .replaceAll('=', '');
    final uri = Uri.parse(_provider.authEndpoint).replace(
      queryParameters: {
        'client_id': clientId,
        'redirect_uri': redirectUri,
        'response_type': 'code',
        'scope': _provider.scope,
        'state': state,
        ..._provider.offlineParameters,
        'code_challenge': codeChallenge,
        'code_challenge_method': 'S256',
      },
    );
    return (uri: uri, state: state, codeVerifier: codeVerifier);
  }

  Future<void> openBrowser(Uri uri) async {
    final launched = await launchUrlString(
      uri.toString(),
      mode: LaunchMode.externalApplication,
    );
    if (!launched) {
      throw _authenticationFailed(
        'Unable to open system browser for ${_provider.name} sign-in.',
      );
    }
  }

  /// What the `error` of a callback means. It is untrusted text, so only its
  /// leading OAuth error code can reach the log.
  CloudStorageException authorizationDenied(String rawError) {
    final error = _oauthErrorCode(rawError) ?? 'unknown';
    // `access_denied` is the user closing the consent screen; anything
    // else is an OAuth error code (spec-defined token, not free text).
    if (error == 'access_denied') {
      return const CloudStorageException(CloudStorageErrorCode.cancelled);
    }
    return _authenticationFailed(
      '${_provider.name} authentication denied: $error',
    );
  }

  /// A browser may resolve `localhost` to either loopback address, so a fixed
  /// port must be ours on both: another process holding one of them would
  /// receive the authorization code.
  Future<List<HttpServer>> _bindLoopback() async {
    if (_provider.ports.isEmpty) {
      return [await HttpServer.bind(InternetAddress.loopbackIPv4, 0)];
    }
    final addresses = [InternetAddress.loopbackIPv4];
    try {
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv6, 0);
      await probe.close();
      addresses.add(InternetAddress.loopbackIPv6);
    } on SocketException {
      // This machine has no IPv6.
    }
    for (final port in _provider.ports) {
      final servers = <HttpServer>[];
      try {
        for (final address in addresses) {
          servers.add(await HttpServer.bind(address, port));
        }
        return servers;
      } on SocketException {
        for (final server in servers) {
          await server.close(force: true);
        }
      }
    }
    logWarning('${_provider.name} sign-in: every loopback port is busy.');
    throw const CloudStorageException(CloudStorageErrorCode.signInPortsBusy);
  }

  Future<DesktopOAuthTokenSet> refreshToken({
    required String clientId,
    String? clientSecret,
    required String refreshToken,
  }) async {
    final response = await _httpClient.post(
      Uri.parse(_provider.tokenEndpoint),
      headers: {'Content-Type': 'application/x-www-form-urlencoded'},
      body: {
        'client_id': clientId,
        'client_secret': ?clientSecret,
        'grant_type': 'refresh_token',
        'refresh_token': refreshToken,
      },
    );

    if (response.statusCode < 200 || response.statusCode >= 300) {
      String? oauthError;
      try {
        final payload = jsonDecode(response.body);
        final value = payload is Map<String, dynamic> ? payload['error'] : null;
        if (value is String) oauthError = _oauthErrorCode(value);
      } catch (_) {}
      if ((response.statusCode == 400 || response.statusCode == 401) &&
          _provider.endedSessionErrors.contains(oauthError)) {
        throw const GoogleAuthorizationRequiredException();
      }
      throw _tokenRequestFailed('refresh', response.statusCode);
    }

    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final accessToken = payload['access_token'] as String?;
    final expiresIn = payload['expires_in'] as int?;
    if (accessToken == null || expiresIn == null) {
      throw const CloudStorageException(
        CloudStorageErrorCode.malformedResponse,
      );
    }

    return DesktopOAuthTokenSet(
      accessToken: accessToken,
      refreshToken: refreshToken,
      expiresAt: DateTime.now().add(Duration(seconds: expiresIn - 30)),
    );
  }

  Future<bool> tokenContainsScope({
    required String accessToken,
    required String requiredScope,
  }) async {
    final uri = Uri.parse(_tokenInfoEndpoint)
        .replace(queryParameters: {'access_token': accessToken});
    final response = await _httpClient.get(uri);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _authenticationFailed(
        'Unable to validate Google token scope (${response.statusCode}).',
      );
    }

    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final scopeValue = payload['scope'];
    if (scopeValue is! String || scopeValue.trim().isEmpty) {
      return false;
    }

    final scopes = scopeValue
        .split(RegExp(r'\s+'))
        .where((scope) => scope.isNotEmpty)
        .toSet();
    return scopes.contains(requiredScope);
  }

  Future<DesktopOAuthTokenSet> exchangeCode({
    required String clientId,
    String? clientSecret,
    required String code,
    required String redirectUri,
    required String codeVerifier,
  }) async {
    final response = await _httpClient.post(
      Uri.parse(_provider.tokenEndpoint),
      headers: {'Content-Type': 'application/x-www-form-urlencoded'},
      body: {
        'client_id': clientId,
        'client_secret': ?clientSecret,
        'code': code,
        'grant_type': 'authorization_code',
        'redirect_uri': redirectUri,
        'code_verifier': codeVerifier,
      },
    );

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _tokenRequestFailed('exchange', response.statusCode);
    }

    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final accessToken = payload['access_token'] as String?;
    final refreshToken = payload['refresh_token'] as String?;
    final expiresIn = payload['expires_in'] as int?;

    if (accessToken == null || refreshToken == null || expiresIn == null) {
      throw const CloudStorageException(
        CloudStorageErrorCode.malformedResponse,
      );
    }

    return DesktopOAuthTokenSet(
      accessToken: accessToken,
      refreshToken: refreshToken,
      expiresAt: DateTime.now().add(Duration(seconds: expiresIn - 30)),
    );
  }

  Future<void> _respond(HttpRequest request, String message) async {
    request.response
      ..statusCode = 200
      ..headers.contentType = ContentType.html
      ..write('<html><body><p>$message</p></body></html>');
    await request.response.close();
  }

  String _randomUrlSafe(int bytes) {
    final random = Random.secure();
    final values = List<int>.generate(bytes, (_) => random.nextInt(256));
    return base64Url.encode(values).replaceAll('=', '');
  }

  /// The error code at the start of [value], or null. Dropbox may append a
  /// message to it: `invalid_client: Invalid client_id`.
  static String? _oauthErrorCode(String value) =>
      RegExp(r'^([a-z][a-z0-9_]{0,63})(?::|$)').firstMatch(value)?.group(1);

  CloudStorageException _tokenRequestFailed(String step, int status) {
    final failure = _authenticationFailed(
      '${_provider.name} token $step failed ($status).',
    );
    if (!_provider.typesServerErrors) return failure;
    if (status == 429) {
      return const CloudStorageException(CloudStorageErrorCode.rateLimited);
    }
    if (status >= 500) {
      return const CloudStorageException(CloudStorageErrorCode.serverFailure);
    }
    return failure;
  }

  /// spec 010 T203: app-authored [hint] to the log (status codes and OAuth
  /// error tokens only, never a body, token or URL); fixed error outward.
  CloudStorageException _authenticationFailed(String hint) {
    logWarning('${_provider.name} OAuth unavailable: $hint');
    return const CloudStorageException(
      CloudStorageErrorCode.authenticationFailed,
    );
  }
}
