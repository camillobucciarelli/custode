import '../repositories/database_registry_repository.dart';
import '../repositories/database_security_repository.dart';

/// A master password may still be stored for a database that should have none.
class StoredPasswordMayRemainException implements Exception {
  const StoredPasswordMayRemainException({this.changeFailed = false});

  /// The settings change was rolled back as well.
  final bool changeFailed;

  String get message =>
      '${changeFailed ? 'The change failed. ' : ''}'
      'A saved master password may remain on this device.';

  @override
  String toString() => message;
}

/// [clear], tried twice. A failure is reported, never dropped.
Future<void> clearStoredMasterPassword(Future<void> Function() clear) async {
  try {
    await clear();
  } catch (_) {
    try {
      await clear();
    } catch (_) {
      throw const StoredPasswordMayRemainException();
    }
  }
}

/// The only way to store a master password: kept while the database is listed
/// and its saved profile has biometrics on, cleared otherwise. A save can wait
/// on a system prompt, so that is asked before it and again after it. A save
/// that fails may have written, so it is cleared too. False when nothing is
/// left stored.
Future<bool> storeMasterPasswordIfAllowed({
  required String databaseId,
  required DatabaseRegistryRepository registry,
  required DatabaseSecurityRepository security,
  required Future<void> Function() save,
  required Future<void> Function() clear,
}) async {
  Future<bool> keep() async {
    try {
      final records = await registry.list();
      final profile = await security.getProfile(databaseId);
      if (records.any((record) => record.databaseId == databaseId) &&
          (profile?.biometricProtectionEnabled ?? false)) {
        return true;
      }
    } catch (_) {
      // Unknown is not allowed.
    }
    await clearStoredMasterPassword(clear);
    return false;
  }

  if (!await keep()) return false;
  try {
    await save();
  } catch (_) {
    await clearStoredMasterPassword(clear);
    rethrow;
  }
  return keep();
}
