import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// The Dropbox session, next to Google's in the same secure storage.
class DropboxTokenDataSource {
  DropboxTokenDataSource({required this._secureStorage})
    : _key = 'DROPBOX_CREDENTIALS_JSON';

  /// Not the session but the mobile sign-in waiting for its browser callback:
  /// the system may kill Custode while the browser is in front.
  DropboxTokenDataSource.pendingSignIn({required this._secureStorage})
    : _key = 'DROPBOX_PENDING_SIGN_IN_JSON';

  final FlutterSecureStorage _secureStorage;
  final String _key;

  Future<void> save(String json) =>
      _secureStorage.write(key: _key, value: json);

  Future<String?> read() => _secureStorage.read(key: _key);

  Future<void> clear() => _secureStorage.delete(key: _key);
}
