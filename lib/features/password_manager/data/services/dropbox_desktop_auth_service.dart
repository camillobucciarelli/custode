import 'dart:io';

import 'desktop_oauth_pkce_service.dart';
import 'dropbox_pkce_auth_service.dart';

/// Dropbox sign-in on macOS, Windows and Linux (issue #296 T014): the browser
/// comes back to a loopback port.
class DropboxDesktopAuthService extends DropboxPkceAuthService {
  DropboxDesktopAuthService({
    required super.tokens,
    required super.oauth,
    required super.httpClient,
    super.appKey,
    this._isDesktopOverride,
  });

  final bool? _isDesktopOverride;

  @override
  bool get isSupportedPlatform =>
      _isDesktopOverride ??
      (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

  @override
  Future<DesktopOAuthTokenSet> signIn() =>
      oauth.interactiveSignIn(clientId: appKey);

  @override
  Future<void> stopWaiting() async => oauth.cancelSignIn();
}
