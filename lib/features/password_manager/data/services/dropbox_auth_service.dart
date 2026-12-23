/// Sign-in and tokens, as `DropboxStorageProvider` and `DropboxApiService`
/// need them. `DropboxDesktopAuthService` implements it; Android and iOS follow
/// with issue #296 T015, and only then is Dropbox registered (T017).
abstract interface class DropboxAuthService {
  Future<void> connect();
  Future<void> disconnect();
  Future<bool> isConnected();

  /// A usable access token, refreshed when expired or when [forceRefresh] says
  /// the server just refused the last one. Throws `CloudStorageException` with
  /// `authorizationRequired` when the user must sign in again.
  Future<String> getValidAccessToken({bool forceRefresh = false});
}
