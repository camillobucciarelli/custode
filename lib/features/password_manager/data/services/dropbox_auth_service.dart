/// Sign-in and tokens, as `DropboxStorageProvider` and `DropboxApiService`
/// need them. `DropboxDesktopAuthService` and `DropboxMobileAuthService`
/// implement it; one of them is registered when `DROPBOX_APP_KEY` is set.
abstract interface class DropboxAuthService {
  Future<void> connect();

  /// Ends a [connect] that is waiting for the browser with `cancelled`. Does
  /// nothing when none is waiting. Once it returns, [connect] starts afresh.
  Future<void> cancelSignIn();
  Future<void> disconnect();
  Future<bool> isConnected();

  /// A usable access token, refreshed when expired or when [forceRefresh] says
  /// the server just refused the last one. Throws `CloudStorageException` with
  /// `authorizationRequired` when the user must sign in again.
  Future<String> getValidAccessToken({bool forceRefresh = false});
}
