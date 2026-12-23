import '../../../../core/theme/app_glyph.dart';
import '../../domain/models/database_sync_mapping.dart';

/// How the UI names and describes one cloud sync provider.
class SyncProviderPresentation {
  const SyncProviderPresentation({
    required this.id,
    required this.name,
    required this.shortName,
    required this.tagline,
    required this.safetyLine,
    required this.glyph,
  });

  final String id;
  final String name;

  /// [name] where there is little room.
  final String shortName;
  final String tagline;

  /// What happens when two devices save at once, the failure first (spec 010,
  /// safety categories). Shown before the user chooses.
  final String safetyLine;
  final AppGlyph glyph;

  /// Whether a pending sign-in can be cancelled and its page opened again.
  /// Google offers neither.
  bool get canCancelSignIn => id != googleDriveProviderId;
}

/// Every provider the app knows. Offer only those this build supports, with
/// [offeredSyncProviders].
const List<SyncProviderPresentation> kSyncProviders = [
  SyncProviderPresentation(
    id: googleDriveProviderId,
    name: 'Google Drive',
    shortName: 'Drive',
    tagline: 'Sync via your Google account',
    safetyLine:
        'If two devices save at the same moment, one save can replace the '
        'other until the device that made it connects again.',
    glyph: AppGlyph.cloud,
  ),
  SyncProviderPresentation(
    id: dropboxProviderId,
    name: 'Dropbox',
    shortName: 'Dropbox',
    tagline: 'Sync via your Dropbox account',
    safetyLine:
        'If two devices save at the same moment, Dropbox refuses the second '
        'save, so nothing is replaced silently.',
    glyph: AppGlyph.cloud,
  ),
];

/// The descriptor of [id], also when this build cannot sign in to it.
SyncProviderPresentation syncProviderById(String id) => kSyncProviders
    .firstWhere((it) => it.id == id, orElse: () => kSyncProviders.first);

/// The providers to offer, given `DatabaseSyncRepository.availableProviderIds`.
List<SyncProviderPresentation> offeredSyncProviders(Set<String> availableIds) =>
    [
      for (final provider in kSyncProviders)
        if (availableIds.contains(provider.id)) provider,
    ];
