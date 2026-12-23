import '../../domain/models/cloud_storage_error.dart';
import '../../domain/repositories/cloud_storage_provider.dart';

/// The two providers Custode knows (issue #296), matched on the persisted
/// provider id. There is no fallback: a mapping is executable only by the
/// provider that owns its remote file.
class CloudStorageProviderLookup {
  const CloudStorageProviderLookup({required this._googleDrive, this._dropbox});

  final CloudStorageProvider _googleDrive;

  /// Null, so unsupported, until the Dropbox adapter exists (#296 T016/T017).
  final CloudStorageProvider? _dropbox;

  /// Throws `unsupportedProvider` for any other id. Callers look the provider
  /// up before any sign-in, remote call, backup or local write. The raw id is
  /// never interpolated.
  CloudStorageProvider byId(String providerId) {
    for (final provider in [_googleDrive, ?_dropbox]) {
      if (provider.providerId == providerId) return provider;
    }
    throw const CloudStorageException(
      CloudStorageErrorCode.unsupportedProvider,
    );
  }
}
