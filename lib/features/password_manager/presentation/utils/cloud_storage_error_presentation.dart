import '../../domain/errors/google_authorization_required_exception.dart';
import '../../domain/models/cloud_storage_error.dart';
import '../../domain/models/database_sync_mapping.dart';
import 'sync_provider_presentation.dart';

/// spec 010 Phase 4: the provider port converts every remote failure into a
/// [CloudStorageException], so presentation must recognise
/// `authorizationRequired` alongside the legacy typed exception that
/// pre-port fakes and tests still throw.
/// The untyped branch matters because `driveOpenErrorMessage` still routes
/// untyped exceptions by message, so a type-only predicate let the picker's
/// heading and button ("Unable to connect" / "Retry") disagree with the body
/// they sat above ("Use Reconnect below"). One predicate now decides all three.
bool isCloudAuthorizationRequired(Object error) {
  if (error is GoogleAuthorizationRequiredException) return true;
  if (error is CloudStorageException) {
    return error.code == CloudStorageErrorCode.authorizationRequired;
  }
  final normalized = error.toString().toLowerCase();
  return normalized.contains('authorization needs to be renewed') ||
      normalized.contains('authorization is outdated') ||
      normalized.contains('google account not connected');
}

/// What went wrong with [provider] and what the user can do, never with the
/// error's own text. Google Drive keeps the messages of its callers.
///
/// [vaultIsHere] is false while the vault exists only in the cloud. [creating]
/// is true for a new remote file, where a conflict is a name already taken.
String cloudErrorMessage(
  Object error,
  SyncProviderPresentation provider, {
  bool vaultIsHere = true,
  bool creating = false,
}) {
  final name = provider.name;
  final code = isCloudAuthorizationRequired(error)
      ? CloudStorageErrorCode.authorizationRequired
      : error is CloudStorageException
      ? error.code
      : CloudStorageErrorCode.unknown;
  final (problem, next) = switch (code) {
    CloudStorageErrorCode.authorizationRequired => (
      'Custode no longer has access to $name.',
      'Reconnect $name to continue.',
    ),
    CloudStorageErrorCode.cancelled => ('$name sign-in was cancelled.', null),
    CloudStorageErrorCode.authenticationFailed => (
      'Unable to sign in to $name.',
      'Try again.',
    ),
    CloudStorageErrorCode.signInPortsBusy => (
      const CloudStorageException(CloudStorageErrorCode.signInPortsBusy)
          .safeMessage,
      null,
    ),
    CloudStorageErrorCode.forbidden => ('$name denied access.', 'Try again.'),
    CloudStorageErrorCode.unsupportedProvider => (
      'This version of Custode cannot sync with $name.',
      null,
    ),
    CloudStorageErrorCode.notFound => (
      "The file is no longer in Custode's $name folder.",
      null,
    ),
    CloudStorageErrorCode.conflict when creating => (
      'A file with this name already exists in $name, and it was not replaced.',
      'Pick that file, or rename this vault and try again.',
    ),
    CloudStorageErrorCode.conflict => (
      'The file changed in $name in the meantime.',
      'Sync again to compare the two versions.',
    ),
    CloudStorageErrorCode.fileTooLarge => (
      'This vault is too large to sync with $name.',
      null,
    ),
    CloudStorageErrorCode.storageFull => (
      'Your $name is full.',
      'Free some space there, then try again.',
    ),
    CloudStorageErrorCode.rateLimited => ('$name is busy.', 'Try again later.'),
    CloudStorageErrorCode.timeout => (
      '$name took too long to answer.',
      'Try again.',
    ),
    CloudStorageErrorCode.networkUnavailable => (
      'Unable to reach $name.',
      'Check your connection and try again.',
    ),
    CloudStorageErrorCode.malformedResponse ||
    CloudStorageErrorCode.serverFailure => (
      '$name is temporarily unavailable.',
      'Try again later.',
    ),
    CloudStorageErrorCode.unknown => (
      'Something went wrong with $name.',
      'Try again.',
    ),
  };
  return [
    problem,
    if (vaultIsHere && code != CloudStorageErrorCode.cancelled)
      'Your vault is safe on this device.',
    ?next,
  ].join(' ');
}

/// Spec 025 FR-C5: the local database exists but the upload did not.
String remoteCreateFailedNotice(String providerId, Object error) {
  final provider = syncProviderById(providerId);
  final reason = provider.id == googleDriveProviderId
      ? ''
      : '${cloudErrorMessage(error, provider, vaultIsHere: false, creating: true)} ';
  return 'Database created on this device. It could not be uploaded to '
      '${provider.name}. ${reason}You can link it from Sync.';
}
