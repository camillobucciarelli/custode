import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// The Dropbox session, next to Google's in the same secure storage.
class DropboxTokenDataSource {
  DropboxTokenDataSource({required this._secureStorage});

  static const _credentialsKey = 'DROPBOX_CREDENTIALS_JSON';

  final FlutterSecureStorage _secureStorage;

  Future<void> save(String json) =>
      _secureStorage.write(key: _credentialsKey, value: json);

  Future<String?> read() => _secureStorage.read(key: _credentialsKey);

  Future<void> clear() => _secureStorage.delete(key: _credentialsKey);
}
