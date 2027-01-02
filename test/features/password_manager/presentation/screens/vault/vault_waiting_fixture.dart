// Shared fakes for the Waiting screen's widget tests and goldens.
import 'package:password_manager/features/password_manager/data/services/vault_kdbx_service.dart';
import 'package:password_manager/features/password_manager/domain/models/apple_autofill_v2_models.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_custom_field.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_entry.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_snapshot.dart';
import 'package:password_manager/features/password_manager/domain/repositories/autofill_ports.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/apple_autofill_v2_coordinator.dart';

import 'vault_shell_test_utils.dart';

const kWaitingEntry = VaultEntry(
  id: 'e1',
  groupId: 'root',
  title: 'Google',
  username: 'ada@example.com',
  password: 'pw',
  url: '',
  notes: '',
);

AppleAutofillV2PendingAssociation siteLink(String id, String site, int at) =>
    AppleAutofillV2PendingAssociation(
      id: id,
      databaseId: 'db',
      entryId: 'e1',
      serviceIdentifierType: 'domain',
      serviceIdentifierValue: site,
      displayService: site,
      createdAtEpochMs: at,
    );

class FakeAssociations extends NoopAppleAutofillV2Coordinator {
  FakeAssociations(this.pending);

  List<AppleAutofillV2PendingAssociation> pending;
  final cleared = <String>[];

  @override
  Future<List<AppleAutofillV2PendingAssociation>> readPendingAssociations({
    String? databasePath,
  }) async => [
    for (final a in pending)
      if (!cleared.contains(a.id)) a,
  ];

  @override
  Future<void> clearPendingAssociations({List<String>? ids}) async =>
      cleared.addAll(ids ?? const []);
}

class FakeCaptureClient implements AppleAutofillV2Client {
  String password = 'submitted';
  String? token;
  int capturedAtEpochMs = DateTime.now().millisecondsSinceEpoch;
  String username = 'ada';
  final resolved = <(String, AndroidAutofillCaptureOutcome)>[];

  @override
  bool get isSupported => true;

  @override
  Future<String?> takePendingCaptureToken() async {
    final taken = token;
    token = null;
    return taken;
  }

  @override
  Future<AndroidAutofillCapture?> readPendingCapture(String token) async =>
      AndroidAutofillCapture(
        token: token,
        username: username,
        password: password,
        packageName: 'com.example.app',
        webDomain: '$token.example.com',
        capturedAtEpochMs: capturedAtEpochMs,
      );

  @override
  Future<AppleAutofillV2ClearPendingAssociationsResult> resolvePendingCapture({
    required String token,
    required AndroidAutofillCaptureOutcome outcome,
  }) async {
    resolved.add((token, outcome));
    return const AppleAutofillV2ClearPendingAssociationsResult(clearedCount: 1);
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// [VaultKdbxService.patchEntry] for a fake with a vault to load: patches what
/// [loadVault] returns now, through [updateEntry].
mixin PatchesLoadedEntry implements VaultKdbxService {
  @override
  Future<bool> patchEntry({
    required String databasePath,
    required String password,
    String? keyFilePath,
    required String entryId,
    bool Function(List<VaultEntry> current)? onlyIf,
    bool Function()? isOpen,
    required VaultEntryPatch? Function(VaultEntry current) change,
  }) async {
    final vault = await loadVault(
      databasePath: databasePath,
      password: password,
    );
    final entry = vault.allEntries.where((e) => e.id == entryId).firstOrNull;
    if (entry == null) return false;
    final patch = change(entry);
    if (patch == null) return true;
    await updateEntry(
      databasePath: databasePath,
      password: password,
      entryId: entryId,
      title: entry.title,
      username: entry.username,
      entryPassword: patch.password ?? entry.password,
      url: patch.url ?? entry.url,
      notes: entry.notes,
      customFields: patch.customFields ?? entry.customFields,
    );
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class WaitingKdbx with PatchesLoadedEntry implements VaultKdbxService {
  bool fail = false;

  /// Holds every write back until completed.
  Future<void>? gate;
  final created = <String>[];
  final createdFields = <List<VaultCustomField>>[];
  final updated = <String>[];

  @override
  Future<VaultSnapshot> loadVault({
    required String databasePath,
    required String password,
    String? keyFilePath,
    String? currentGroupId,
  }) async => const VaultSnapshot(
    rootGroupId: 'root',
    currentGroupId: 'root',
    groups: [],
    entries: [kWaitingEntry],
    allEntries: [kWaitingEntry],
    encryption: kTestVaultEncryption,
  );

  @override
  Future<List<VaultEntry>> loadRecycleBinEntries({
    required String databasePath,
    required String password,
    String? keyFilePath,
  }) async => const [];

  @override
  Future<String> createEntry({
    required String databasePath,
    required String password,
    String? keyFilePath,
    required String groupId,
    required String title,
    required String username,
    required String entryPassword,
    required String url,
    required String notes,
    List<VaultCustomField> customFields = const [],
  }) async {
    await gate;
    if (fail) throw StateError('disk full');
    created.add(title);
    createdFields.add(customFields);
    return 'new';
  }

  @override
  Future<bool> updateEntry({
    required String databasePath,
    required String password,
    String? keyFilePath,
    String? openedPassword,
    required String entryId,
    required String title,
    required String username,
    required String entryPassword,
    required String url,
    required String notes,
    List<VaultCustomField> customFields = const [],
    List<String> addedAttachmentPaths = const [],
    List<String> removedAttachmentKeys = const [],
    RebasedEntryFields Function(VaultEntry now)? rebase,
  }) async {
    await gate;
    if (fail) throw StateError('disk full');
    updated.add(url);
    return false;
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// A vault of one record that keeps what is written to it. Null once deleted.
class OneRecordKdbx extends WaitingKdbx {
  OneRecordKdbx([this.entry = kWaitingEntry]);

  VaultEntry? entry;

  /// Null: the check itself fails.
  bool? keepsHistory = true;

  @override
  Future<bool> keepsReplacedPassword({
    required String databasePath,
    required String password,
    String? keyFilePath,
    required String entryId,
    required String newPassword,
  }) async => keepsHistory ?? (throw StateError('unreadable'));

  @override
  Future<VaultSnapshot> loadVault({
    required String databasePath,
    required String password,
    String? keyFilePath,
    String? currentGroupId,
  }) async => VaultSnapshot(
    rootGroupId: 'root',
    currentGroupId: 'root',
    groups: const [],
    entries: [?entry],
    allEntries: [?entry],
    encryption: kTestVaultEncryption,
  );

  @override
  Future<bool> updateEntry({
    required String databasePath,
    required String password,
    String? keyFilePath,
    String? openedPassword,
    required String entryId,
    required String title,
    required String username,
    required String entryPassword,
    required String url,
    required String notes,
    List<VaultCustomField> customFields = const [],
    List<String> addedAttachmentPaths = const [],
    List<String> removedAttachmentKeys = const [],
    RebasedEntryFields Function(VaultEntry now)? rebase,
  }) async {
    await gate;
    entry = VaultEntry(
      id: entryId,
      groupId: 'root',
      title: title,
      username: username,
      password: entryPassword,
      url: url,
      notes: notes,
      customFields: customFields,
    );
    return false;
  }
}
