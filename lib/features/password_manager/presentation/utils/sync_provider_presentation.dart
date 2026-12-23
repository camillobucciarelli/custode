import '../../../../core/theme/app_glyph.dart';
import '../../domain/models/database_sync_mapping.dart';

/// How the UI names and describes one cloud sync provider.
class SyncProviderPresentation {
  const SyncProviderPresentation({
    required this.id,
    required this.name,
    required this.shortName,
    required this.tagline,
    required this.newFileLocation,
    required this.browseLabel,
    required this.checksumSource,
    this.emptyFolderHint,
    required this.safetyLine,
    required this.glyph,
  });

  final String id;
  final String name;

  /// [name] where there is little room.
  final String shortName;
  final String tagline;

  /// Where a new file goes, and what the file picker can see.
  final String newFileLocation;
  final String browseLabel;

  /// Shown when the account has no `.kdbx` Custode can see; null for a plain
  /// "none found".
  final String? emptyFolderHint;

  /// What the checksum the provider lists is, for the technical details.
  final String checksumSource;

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
    newFileLocation: 'In My Drive root',
    browseLabel: 'Browse your Google Drive files',
    checksumSource: 'metadata-md5',
    safetyLine:
        'If two devices save at the same moment, one save can replace the '
        'other. The replaced save then stays as a backup on the device that '
        'made it.',
    glyph: AppGlyph.cloud,
  ),
  SyncProviderPresentation(
    id: dropboxProviderId,
    name: 'Dropbox',
    shortName: 'Dropbox',
    tagline: 'Sync via your Dropbox account',
    newFileLocation: "In Custode's Dropbox folder",
    browseLabel: "Browse Custode's Dropbox folder",
    checksumSource: 'metadata-content-hash',
    emptyFolderHint:
        'No .kdbx files here yet. Custode sees only its own folder in '
        'Dropbox. Move your .kdbx file into that folder, then open this list '
        'again.',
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

/// "this device or Google Drive": every place a database can come from, for a
/// text shown before any choice.
String databaseSourceNames(Set<String> availableIds) {
  final names = [
    'this device',
    for (final provider in offeredSyncProviders(availableIds)) provider.name,
  ];
  final last = names.removeLast();
  return names.isEmpty ? last : '${names.join(', ')} or $last';
}
