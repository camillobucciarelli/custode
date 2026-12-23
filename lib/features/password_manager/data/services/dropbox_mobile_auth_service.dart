import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:loggy/loggy.dart';

import '../../domain/models/cloud_storage_error.dart';
import '../datasources/dropbox_token_data_source.dart';
import 'desktop_oauth_pkce_service.dart';
import 'dropbox_pkce_auth_service.dart';

/// Dropbox sign-in on Android and iOS (issue #296 T015): the system browser
/// comes back through the `db-<APP_KEY>` URL scheme.
///
/// The native side queues the URLs it receives and calls the channel, without
/// arguments, for each one. Taking them empties the queue, so a URL is seen
/// once whether it started the app or found it running.
///
/// Any app can open that scheme. A URL counts only if it carries the `state`
/// of the pending sign-in; every other one is dropped, changes nothing, and is
/// never logged.
class DropboxMobileAuthService extends DropboxPkceAuthService {
  DropboxMobileAuthService({
    required super.tokens,
    required this._pendingSignIn,
    required super.oauth,
    required super.httpClient,
    super.appKey,
    this._isMobileOverride,
  });

  static const _channel = MethodChannel(
    'dev.camillobucciarelli.kdbxKeyVault/dropbox_sign_in',
  );

  /// Time to find a password and pass a second factor.
  static const _signInLifetime = Duration(minutes: 10);

  static const _exchangeTimeout = Duration(seconds: 30);

  final DropboxTokenDataSource _pendingSignIn;
  final bool? _isMobileOverride;

  /// The [signIn] in progress; null when the app was restarted meanwhile.
  Completer<DesktopOAuthTokenSet>? _waiting;

  /// What [_waiting] asked for.
  ({Uri uri, String state, String codeVerifier})? _request;
  Timer? _expiry;
  bool _listening = false;

  /// Callbacks and cancellation run one at a time, so the first one wins.
  Future<void> _queue = Future.value();

  @override
  bool get isSupportedPlatform =>
      _isMobileOverride ?? (Platform.isAndroid || Platform.isIOS);

  /// Registered in the Dropbox console: it must match exactly.
  String get _redirectUri => 'db-$appKey://2/token';

  /// Call at app start: a callback that starts the app completes the sign-in
  /// begun by the previous process.
  void listenForCallbacks() {
    if (_listening || appKey.isEmpty || !isSupportedPlatform) return;
    _listening = true;
    _channel.setMethodCallHandler((_) => _oneAtATime(_takeCallbacks));
    unawaited(_oneAtATime(_takeCallbacks));
  }

  /// While a sign-in waits, another call opens its page again, in case the
  /// user closed the browser, with its whole lifetime ahead. Both calls end
  /// together.
  @override
  Future<void> connect() async {
    final waiting = _waiting;
    final signIn = super.connect();
    if (waiting != null) {
      await _oneAtATime(() async {
        if (identical(_waiting, waiting)) await _startLifetime();
      });
      if (identical(_waiting, waiting)) await oauth.openBrowser(_request!.uri);
    }
    await signIn;
  }

  @override
  Future<DesktopOAuthTokenSet> signIn() async {
    listenForCallbacks();
    final waiting = Completer<DesktopOAuthTokenSet>();
    // It may fail while the browser is still opening.
    waiting.future.ignore();
    final request = oauth.authorizationRequest(
      clientId: appKey,
      redirectUri: _redirectUri,
    );
    await _oneAtATime(() async {
      _request = request;
      await _startLifetime();
      _waiting = waiting;
    });
    try {
      await oauth.openBrowser(request.uri);
      return await waiting.future;
    } catch (_) {
      // Only does something when the browser did not open.
      await _giveUp(CloudStorageErrorCode.authenticationFailed);
      rethrow;
    } finally {
      _expiry?.cancel();
    }
  }

  Future<void> _startLifetime() async {
    final request = _request!;
    await _pendingSignIn.save(
      jsonEncode({
        'state': request.state,
        'codeVerifier': request.codeVerifier,
        'expiresAt': DateTime.now().add(_signInLifetime).millisecondsSinceEpoch,
      }),
    );
    _expiry?.cancel();
    _expiry = Timer(
      _signInLifetime,
      () => _giveUp(CloudStorageErrorCode.timeout),
    );
  }

  /// The user may come back to copy a password, so only a callback, the
  /// timeout or this ends the wait. A callback already here wins, and an
  /// exchange already running is left to finish.
  @override
  Future<void> stopWaiting() => _giveUp(CloudStorageErrorCode.cancelled);

  Future<void> _giveUp(CloudStorageErrorCode code) => _oneAtATime(() async {
    await _takeCallbacks();
    final waiting = _waiting;
    if (waiting == null) return;
    _waiting = null;
    try {
      await _pendingSignIn.clear();
    } catch (error) {
      logWarning('Dropbox sign-in cleanup failed: ${error.runtimeType}');
    }
    waiting.completeError(CloudStorageException(code));
  });

  Future<void> _oneAtATime(Future<void> Function() action) {
    final result = _queue.then((_) => action());
    _queue = result.catchError((_) {});
    return result;
  }

  Future<void> _takeCallbacks() async {
    try {
      final urls = await _channel.invokeListMethod<String>('takePendingUrls');
      for (final url in urls ?? const <String>[]) {
        await _handleCallback(url);
      }
    } catch (error) {
      // Only the type: a message may carry the URL.
      logWarning('Dropbox callback not handled: ${error.runtimeType}');
    }
  }

  Future<void> _handleCallback(String url) async {
    final answer = _parse(url);
    final pending = answer == null ? null : await _readPending();
    if (pending == null || answer!['state'] != pending.state) {
      logWarning('Dropbox callback refused: no sign-in is waiting for it.');
      if (answer != null && pending == null) {
        // Expired. The timer of the wait stands still while the device sleeps.
        _waiting?.completeError(
          const CloudStorageException(CloudStorageErrorCode.timeout),
        );
        _waiting = null;
      }
      return;
    }
    final waiting = _waiting;
    _waiting = null;
    try {
      // Single use: gone before anything else can fail.
      await _pendingSignIn.clear();
      if (answer['error'] case final error?) {
        throw oauth.authorizationDenied(error);
      }
      final code = answer['code'];
      if (code == null) {
        throw const CloudStorageException(
          CloudStorageErrorCode.authenticationFailed,
        );
      }
      final tokens = await oauth
          .exchangeCode(
            clientId: appKey,
            code: code,
            redirectUri: _redirectUri,
            codeVerifier: pending.codeVerifier,
          )
          .timeout(_exchangeTimeout);
      if (waiting == null) {
        await startSession(tokens);
      } else {
        waiting.complete(tokens);
      }
    } catch (error, stack) {
      if (waiting == null) {
        logWarning('Dropbox sign-in not completed: ${error.runtimeType}');
      } else {
        waiting.completeError(error, stack);
      }
    }
  }

  /// The query of [url], or null when it is not the redirect URI.
  Map<String, String>? _parse(String url) {
    try {
      final uri = Uri.parse(url);
      final expected = Uri.parse(_redirectUri);
      final matches =
          uri.scheme == expected.scheme &&
          uri.authority == expected.authority &&
          uri.path == expected.path;
      return matches ? uri.queryParameters : null;
    } catch (_) {
      // Malformed percent-encoding.
      return null;
    }
  }

  Future<({String state, String codeVerifier})?> _readPending() async {
    final json = await _pendingSignIn.read();
    if (json == null) return null;
    final map = jsonDecode(json) as Map<String, dynamic>;
    final left = DateTime.fromMillisecondsSinceEpoch(map['expiresAt'] as int)
        .difference(DateTime.now());
    // More than the whole lifetime left: the clock was set back.
    if (left <= Duration.zero || left > _signInLifetime) {
      await _pendingSignIn.clear();
      return null;
    }
    return (
      state: map['state'] as String,
      codeVerifier: map['codeVerifier'] as String,
    );
  }
}
