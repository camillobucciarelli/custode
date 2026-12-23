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

  /// While a sign-in waits, another call opens its page again, in case the
  /// user closed the browser. Both calls end together.
  @override
  Future<void> connect() async {
    final page = oauth.waitingPage;
    final signIn = super.connect()..ignore();
    if (page != null) await oauth.openBrowser(page);
    await signIn;
  }

  @override
  Future<void> stopWaiting() async => oauth.cancelSignIn();
}
