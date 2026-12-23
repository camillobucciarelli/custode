/// Sign-in and tokens, as `DropboxStorageProvider` and `DropboxApiService`
/// need them. Issue #296 T014 and T015 implement it; until then nothing does
/// and Dropbox is not registered.
abstract interface class DropboxAuthService {
  Future<void> connect();
  Future<void> disconnect();
  Future<bool> isConnected();

  /// A usable access token, refreshed when expired or when [forceRefresh] says
  /// the server just refused the last one. Throws `CloudStorageException` with
  /// `authorizationRequired` when the user must sign in again.
  Future<String> getValidAccessToken({bool forceRefresh = false});
}
