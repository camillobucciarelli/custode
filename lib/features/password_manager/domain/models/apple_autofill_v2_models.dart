import 'package:equatable/equatable.dart';
import 'package:password_manager/core/utils/redacted_value.dart';

import '../services/host_identity.dart' show isPlainHostname;

enum AppleAutofillV2ServiceIdentifierType {
  domain('domain'),
  url('url'),
  bundleId('bundleId'),
  androidPackage('androidPackage');

  const AppleAutofillV2ServiceIdentifierType(this.channelValue);

  final String channelValue;
}

class AppleAutofillV2ServiceIdentifier extends Equatable {
  const AppleAutofillV2ServiceIdentifier({
    required this.type,
    required this.value,
  });

  const AppleAutofillV2ServiceIdentifier.domain(String value)
    : this(type: AppleAutofillV2ServiceIdentifierType.domain, value: value);

  const AppleAutofillV2ServiceIdentifier.url(String value)
    : this(type: AppleAutofillV2ServiceIdentifierType.url, value: value);

  const AppleAutofillV2ServiceIdentifier.bundleId(String value)
    : this(type: AppleAutofillV2ServiceIdentifierType.bundleId, value: value);

  const AppleAutofillV2ServiceIdentifier.androidPackage(String value)
    : this(
        type: AppleAutofillV2ServiceIdentifierType.androidPackage,
        value: value,
      );

  final AppleAutofillV2ServiceIdentifierType type;
  final String value;

  Map<String, String> toChannelMap() {
    return {'type': type.channelValue, 'value': value};
  }

  @override
  List<Object?> get props => [type, value];
}

/// spec 023 T301 — one stored passkey, on its way to the Apple sealed cache
/// (`contracts/passkey_platform_bridges.md`).
///
/// [privateKeyPem] is the secret. It is absent from [props] and [toString],
/// and it is written only into the channel map that the native side seals:
/// it must never reach a plaintext metadata file, a log line or a channel
/// error (Constitution I).
class AppleAutofillV2Passkey extends Equatable {
  const AppleAutofillV2Passkey({
    required this.relyingPartyId,
    required this.credentialId,
    required this.username,
    required this.privateKeyPem,
    required this.algorithm,
    this.userHandle,
    this.backupEligible = true,
    this.backupState = true,
  });

  final String relyingPartyId;

  /// base64url, as stored — the extension matches `allowedCredentials`
  /// against this string, so it is never re-encoded on the way.
  final String credentialId;
  final String? userHandle;
  final String username;
  final String privateKeyPem;

  /// `ES256` | `EdDSA` | `RS256`.
  final String algorithm;
  final bool backupEligible;
  final bool backupState;

  Map<String, Object?> toChannelMap() => {
    'rpId': relyingPartyId,
    'credentialId': credentialId,
    'userHandle': userHandle,
    'username': username,
    'privateKeyPem': privateKeyPem,
    'algorithm': algorithm,
    'be': backupEligible,
    'bs': backupState,
  };

  @override
  List<Object?> get props => [
    relyingPartyId,
    credentialId,
    userHandle,
    username,
    RedactedValue(privateKeyPem),
    algorithm,
    backupEligible,
    backupState,
  ];

  @override
  String toString() =>
      'AppleAutofillV2Passkey('
      'relyingPartyId: $relyingPartyId, '
      'credentialId: $credentialId, '
      'username: $username, '
      'privateKeyPem: <redacted>, '
      'algorithm: $algorithm, '
      'be: $backupEligible, '
      'bs: $backupState)';
}

class AppleAutofillV2Credential extends Equatable {
  const AppleAutofillV2Credential({
    required this.id,
    required this.title,
    required this.username,
    required this.password,
    required this.url,
    required this.serviceIdentifiers,
    this.passkeys = const [],
  });

  final String id;
  final String title;
  final String username;
  final String password;
  final String? url;
  final List<AppleAutofillV2ServiceIdentifier> serviceIdentifiers;

  /// spec 023 T301 — the entry's usable passkeys, sealed alongside the
  /// password. Empty for an ordinary login. A credential with an empty
  /// [password] and a non-empty list is still published: it has something to
  /// sign with, even though it has nothing to fill.
  final List<AppleAutofillV2Passkey> passkeys;

  Map<String, Object?> toChannelMap() {
    return {
      'id': id,
      'title': title,
      'username': username,
      'password': password,
      'url': url,
      'serviceIdentifiers': serviceIdentifiers
          .map((identifier) => identifier.toChannelMap())
          .toList(growable: false),
      'passkeys': passkeys
          .map((passkey) => passkey.toChannelMap())
          .toList(growable: false),
    };
  }

  @override
  List<Object?> get props => [
    id,
    title,
    username,
    RedactedValue(password),
    url,
    serviceIdentifiers,
    passkeys,
  ];

  @override
  String toString() {
    return 'AppleAutofillV2Credential('
        'id: $id, '
        'title: $title, '
        'username: $username, '
        'password: <redacted>, '
        'url: $url, '
        'serviceIdentifiers: $serviceIdentifiers, '
        'passkeys: ${passkeys.length})';
  }
}

class AppleAutofillV2PublishResult extends Equatable {
  const AppleAutofillV2PublishResult({
    required this.publishedCount,
    required this.skippedCount,
    required this.identityCount,
    required this.identityStoreSynced,
    this.passkeyPublishedCount = 0,
    this.warnings = const [],
  });

  factory AppleAutofillV2PublishResult.fromMap(Map<dynamic, dynamic>? map) {
    return AppleAutofillV2PublishResult(
      publishedCount: _readInt(map, 'publishedCount'),
      skippedCount: _readInt(map, 'skippedCount'),
      identityCount: _readInt(map, 'identityCount'),
      identityStoreSynced: _readBool(map, 'identityStoreSynced'),
      // Absent from an older native side, which then reports zero rather
      // than claiming passkeys it did not store.
      passkeyPublishedCount: _readInt(map, 'passkeyPublishedCount'),
      warnings: _readStringList(map, 'warnings'),
    );
  }

  const AppleAutofillV2PublishResult.unsupported()
    : this(
        publishedCount: 0,
        skippedCount: 0,
        identityCount: 0,
        identityStoreSynced: false,
        warnings: const ['unsupported_platform'],
      );

  final int publishedCount;
  final int skippedCount;
  final int identityCount;
  final bool identityStoreSynced;

  /// spec 023 T301 — how many passkeys the native side sealed.
  final int passkeyPublishedCount;
  final List<String> warnings;

  @override
  List<Object?> get props => [
    publishedCount,
    skippedCount,
    identityCount,
    identityStoreSynced,
    passkeyPublishedCount,
    warnings,
  ];
}

class AppleAutofillV2ClearResult extends Equatable {
  const AppleAutofillV2ClearResult({
    required this.cleared,
    required this.identityStoreCleared,
    required this.keychainKeyCleared,
    this.warnings = const [],
  });

  factory AppleAutofillV2ClearResult.fromMap(Map<dynamic, dynamic>? map) {
    return AppleAutofillV2ClearResult(
      cleared: _readBool(map, 'cleared'),
      identityStoreCleared: _readBool(map, 'identityStoreCleared'),
      keychainKeyCleared: _readBool(map, 'keychainKeyCleared'),
      warnings: _readStringList(map, 'warnings'),
    );
  }

  const AppleAutofillV2ClearResult.unsupported()
    : this(
        cleared: false,
        identityStoreCleared: false,
        keychainKeyCleared: false,
        warnings: const ['unsupported_platform'],
      );

  final bool cleared;
  final bool identityStoreCleared;
  final bool keychainKeyCleared;
  final List<String> warnings;

  @override
  List<Object?> get props => [
    cleared,
    identityStoreCleared,
    keychainKeyCleared,
    warnings,
  ];
}

class AppleAutofillV2Status extends Equatable {
  const AppleAutofillV2Status({
    required this.supported,
    required this.version,
    required this.appGroupAvailable,
    required this.keychainAccessGroupAvailable,
    required this.metadataCount,
    required this.encryptedCacheAvailable,
    required this.cacheAvailable,
    this.databaseId,
    this.generatedAtEpochMs,
    this.authSessionTtlMs = 0,
    this.lastAuthenticatedAtEpochMs,
  });

  factory AppleAutofillV2Status.fromMap(
    Map<dynamic, dynamic>? map, {
    required bool supported,
  }) {
    return AppleAutofillV2Status(
      supported: supported,
      version: _readInt(map, 'version'),
      appGroupAvailable: _readBool(map, 'appGroupAvailable'),
      keychainAccessGroupAvailable: _readBool(
        map,
        'keychainAccessGroupAvailable',
      ),
      metadataCount: _readInt(map, 'metadataCount'),
      encryptedCacheAvailable: _readBool(map, 'encryptedCacheAvailable'),
      cacheAvailable: _readBool(map, 'cacheAvailable'),
      databaseId: _readString(map, 'databaseId'),
      generatedAtEpochMs: _readIntOrNull(map, 'generatedAtEpochMs'),
      authSessionTtlMs: _readInt(map, 'authSessionTtlMs'),
      lastAuthenticatedAtEpochMs: _readIntOrNull(
        map,
        'lastAuthenticatedAtEpochMs',
      ),
    );
  }

  const AppleAutofillV2Status.unsupported()
    : this(
        supported: false,
        version: 2,
        appGroupAvailable: false,
        keychainAccessGroupAvailable: false,
        metadataCount: 0,
        encryptedCacheAvailable: false,
        cacheAvailable: false,
      );

  final bool supported;
  final int version;
  final bool appGroupAvailable;
  final bool keychainAccessGroupAvailable;
  final int metadataCount;
  final bool encryptedCacheAvailable;
  final bool cacheAvailable;
  final String? databaseId;
  final int? generatedAtEpochMs;

  /// Android only: the reuse window currently stored natively. `0` on Apple.
  final int authSessionTtlMs;

  /// Android only: when a release was last authenticated. Never says which entry.
  final int? lastAuthenticatedAtEpochMs;

  @override
  List<Object?> get props => [
    supported,
    version,
    appGroupAvailable,
    keychainAccessGroupAvailable,
    metadataCount,
    encryptedCacheAvailable,
    cacheAvailable,
    databaseId,
    generatedAtEpochMs,
    authSessionTtlMs,
    lastAuthenticatedAtEpochMs,
  ];
}

/// spec 023 T405 — whether this device can be a passkey provider at all.
///
/// Android only. Credential Manager's provider side arrived in API 34, so on
/// an older device the settings row says so rather than offering a switch that
/// does nothing (FR-013).
class AndroidPasskeyProviderAvailability extends Equatable {
  const AndroidPasskeyProviderAvailability({
    required this.available,
    required this.apiLevel,
  });

  factory AndroidPasskeyProviderAvailability.fromMap(
    Map<dynamic, dynamic>? map,
  ) {
    return AndroidPasskeyProviderAvailability(
      available: _readBool(map, 'available'),
      apiLevel: _readInt(map, 'apiLevel'),
    );
  }

  /// Not Android, or an Android too old to have a provider to register with.
  const AndroidPasskeyProviderAvailability.unsupported()
    : this(available: false, apiLevel: 0);

  final bool available;

  /// The device's SDK level, so the row can say *how* old it is. `0` where the
  /// question does not apply.
  final int apiLevel;

  /// API 34, where the platform first has a credential provider.
  static const minimumApiLevel = 34;

  @override
  List<Object?> get props => [available, apiLevel];
}

class AppleAutofillV2PendingAssociation extends Equatable {
  const AppleAutofillV2PendingAssociation({
    required this.id,
    required this.databaseId,
    required this.entryId,
    required this.serviceIdentifierType,
    required this.serviceIdentifierValue,
    required this.displayService,
    required this.createdAtEpochMs,
    this.platform,
  });

  factory AppleAutofillV2PendingAssociation.fromMap(Map<dynamic, dynamic> map) {
    final type = _readString(map, 'serviceIdentifierType') ?? '';
    final serviceIdentifierValue = _sanitizePendingServiceIdentifierValue(
      type: type,
      value: _readString(map, 'serviceIdentifierValue') ?? '',
    );
    final displayService = _sanitizePendingDisplayService(
      type: type,
      value: _readString(map, 'displayService') ?? '',
      fallbackValue: serviceIdentifierValue,
    );

    return AppleAutofillV2PendingAssociation(
      id: _readString(map, 'id') ?? '',
      databaseId: _readString(map, 'databaseId') ?? '',
      entryId: _readString(map, 'entryId') ?? '',
      serviceIdentifierType: type.trim(),
      serviceIdentifierValue: serviceIdentifierValue,
      displayService: displayService,
      createdAtEpochMs: _readInt(map, 'createdAtEpochMs'),
      platform: _readString(map, 'platform')?.trim(),
    );
  }

  final String id;
  final String databaseId;
  final String entryId;
  final String serviceIdentifierType;
  final String serviceIdentifierValue;
  final String displayService;
  final int createdAtEpochMs;
  final String? platform;

  @override
  List<Object?> get props => [
    id,
    databaseId,
    entryId,
    serviceIdentifierType,
    RedactedValue(serviceIdentifierValue),
    RedactedValue(displayService),
    createdAtEpochMs,
    platform,
  ];

  @override
  String toString() {
    return 'AppleAutofillV2PendingAssociation('
        'id: $id, '
        'databaseId: $databaseId, '
        'entryId: $entryId, '
        'serviceIdentifierType: $serviceIdentifierType, '
        'serviceIdentifierValue: <redacted>, '
        'displayService: <redacted>, '
        'createdAtEpochMs: $createdAtEpochMs, '
        'platform: $platform)';
  }
}

class AppleAutofillV2ClearPendingAssociationsResult extends Equatable {
  const AppleAutofillV2ClearPendingAssociationsResult({
    required this.clearedCount,
    this.warnings = const [],
  });

  factory AppleAutofillV2ClearPendingAssociationsResult.fromMap(
    Map<dynamic, dynamic>? map,
  ) {
    return AppleAutofillV2ClearPendingAssociationsResult(
      clearedCount: _readInt(map, 'clearedCount'),
      warnings: _readStringList(map, 'warnings'),
    );
  }

  const AppleAutofillV2ClearPendingAssociationsResult.unsupported()
    : this(clearedCount: 0, warnings: const ['unsupported_platform']);

  final int clearedCount;
  final List<String> warnings;

  @override
  List<Object?> get props => [clearedCount, warnings];
}

/// What the vault did with a capture. Reported back to the native side so the
/// token is dropped, and so a decline is remembered (FR-011).
enum AndroidAutofillCaptureOutcome {
  saved('saved'),
  updated('updated'),
  declined('declined'),
  cancelled('cancelled'),
  failed('failed');

  const AndroidAutofillCaptureOutcome(this.channelValue);

  final String channelValue;
}

/// A credential the user submitted to another app, handed over by the Android
/// autofill service exactly once.
///
/// Android only. The password lives in this object and nowhere else: it is
/// never persisted, logged, or included in [toString] or [props].
class AndroidAutofillCapture extends Equatable {
  const AndroidAutofillCapture({
    required this.token,
    required this.username,
    required this.password,
    required this.packageName,
    required this.webDomain,
    required this.capturedAtEpochMs,
  });

  factory AndroidAutofillCapture.fromMap(Map<dynamic, dynamic>? map) {
    return AndroidAutofillCapture(
      token: _readString(map, 'token') ?? '',
      username: _readString(map, 'username') ?? '',
      password: _readString(map, 'password') ?? '',
      packageName: _readString(map, 'packageName'),
      webDomain: _readString(map, 'webDomain'),
      capturedAtEpochMs: _readInt(map, 'capturedAtEpochMs'),
    );
  }

  final String token;

  /// Empty on a change-password screen with no username field.
  final String username;
  final String password;
  final String? packageName;
  final String? webDomain;
  final int capturedAtEpochMs;

  /// The site the capture came from, or null. An app with a web view says what
  /// it likes here, so only a plain hostname counts.
  String? get site {
    final domain = webDomain?.trim() ?? '';
    return isPlainHostname(domain) ? domain : null;
  }

  /// The site if the capture came from a browser, otherwise the app.
  String? get association {
    if (site case final site?) return site;
    final package = packageName?.trim();
    return package == null || package.isEmpty ? null : package;
  }

  @override
  List<Object?> get props => [
    token,
    RedactedValue(username),
    RedactedValue(password),
    packageName,
    webDomain,
    capturedAtEpochMs,
  ];

  @override
  String toString() {
    return 'AndroidAutofillCapture('
        'token: $token, '
        'username: <redacted>, '
        'password: <redacted>, '
        'packageName: $packageName, '
        'webDomain: $webDomain, '
        'capturedAtEpochMs: $capturedAtEpochMs)';
  }
}

Object? _read(Map<dynamic, dynamic>? map, String key) =>
    map == null ? null : map[key];

int _readInt(Map<dynamic, dynamic>? map, String key) {
  final value = _read(map, key);
  return value is int ? value : 0;
}

int? _readIntOrNull(Map<dynamic, dynamic>? map, String key) {
  final value = _read(map, key);
  return value is int ? value : null;
}

bool _readBool(Map<dynamic, dynamic>? map, String key) {
  final value = _read(map, key);
  return value is bool ? value : false;
}

String? _readString(Map<dynamic, dynamic>? map, String key) {
  final value = _read(map, key);
  return value is String ? value : null;
}

List<String> _readStringList(Map<dynamic, dynamic>? map, String key) {
  final value = _read(map, key);
  if (value is! List) {
    return const [];
  }
  return value.whereType<String>().toList(growable: false);
}

String _sanitizePendingServiceIdentifierValue({
  required String type,
  required String value,
}) {
  final normalizedType = _normalizePendingType(type);
  final normalized = switch (normalizedType) {
    'domain' => _normalizedPendingHost(value),
    'url' => _normalizedPendingOrigin(value) ?? _normalizedPendingHost(value),
    'bundleid' ||
    'iosbundle' ||
    'iosbundleid' => _normalizedPendingBundleId(value),
    'androidpackage' ||
    'androidpackageid' ||
    'packagename' ||
    'androidappid' ||
    'androidapp' => _normalizedPendingAndroidPackage(value),
    _ => null,
  };
  return normalized ?? '';
}

String _sanitizePendingDisplayService({
  required String type,
  required String value,
  required String fallbackValue,
}) {
  final normalizedType = _normalizePendingType(type);
  if (normalizedType == 'domain' || normalizedType == 'url') {
    final host = _normalizedPendingHost(value);
    if (host != null && host.isNotEmpty) {
      return host;
    }
  }

  final normalized = _sanitizePendingServiceIdentifierValue(
    type: type,
    value: value,
  );
  return normalized.isNotEmpty ? normalized : fallbackValue;
}

String _normalizePendingType(String value) {
  return value.trim().toLowerCase().replaceAll(RegExp(r'[\s_-]+'), '');
}

String? _normalizedPendingOrigin(String rawValue) {
  final value = rawValue.trim();
  if (value.isEmpty || _isNativePendingValue(value)) {
    return null;
  }
  final uri = Uri.tryParse(_pendingValueWithDefaultScheme(value));
  if (uri == null || uri.host.isEmpty) {
    return null;
  }
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') {
    return null;
  }
  final host = _cleanPendingHost(uri.host);
  if (host == null) {
    return null;
  }
  return Uri(
    scheme: scheme,
    host: host,
    port: uri.hasPort ? uri.port : null,
  ).toString();
}

String? _normalizedPendingHost(String rawValue) {
  var value = rawValue.trim();
  if (value.isEmpty || _isNativePendingValue(value)) {
    return null;
  }

  if (value.contains('://')) {
    final uri = Uri.tryParse(value);
    if (uri == null || uri.host.isEmpty) {
      return null;
    }
    return _cleanPendingHost(uri.host);
  }

  if (value.startsWith('//')) {
    value = value.substring(2);
  }
  if (value.contains('@')) {
    return null;
  }
  final delimiterIndex = _firstPendingDelimiterIndex(value);
  if (delimiterIndex >= 0) {
    value = value.substring(0, delimiterIndex);
  }
  final uri = Uri.tryParse('https://$value');
  if (uri == null || uri.host.isEmpty) {
    return null;
  }
  return _cleanPendingHost(uri.host);
}

String? _cleanPendingHost(String? rawHost) {
  var host = rawHost?.trim().toLowerCase() ?? '';
  if (host.startsWith('[') && host.endsWith(']')) {
    host = host.substring(1, host.length - 1);
  }
  while (host.endsWith('.')) {
    host = host.substring(0, host.length - 1);
  }
  for (final prefix in const ['www.', 'm.', 'mobile.']) {
    if (host.startsWith(prefix)) {
      host = host.substring(prefix.length);
      break;
    }
  }
  if (host.isEmpty || host.length > 253 || host.contains(RegExp(r'[\s/@:]'))) {
    return null;
  }
  return host;
}

String? _normalizedPendingBundleId(String rawValue) {
  var value = rawValue.trim().toLowerCase();
  if (value.isEmpty) {
    return null;
  }
  if (value.startsWith('iosbundleid:')) {
    value = value
        .substring('iosbundleid:'.length)
        .replaceAll(RegExp(r'^/+'), '');
  }
  final delimiterIndex = _firstPendingDelimiterIndex(value);
  if (delimiterIndex >= 0) {
    value = value.substring(0, delimiterIndex);
  }
  value = value.replaceAll(RegExp(r'^/+|/+$'), '');
  if (value.isEmpty || value.length > 255) {
    return null;
  }
  if (!RegExp(r'^[a-z0-9.-]+$').hasMatch(value)) {
    return null;
  }
  return value;
}

String? _normalizedPendingAndroidPackage(String rawValue) {
  var value = rawValue.trim().toLowerCase();
  if (value.isEmpty) {
    return null;
  }
  if (value.startsWith('androidapp:')) {
    value = value
        .substring('androidapp:'.length)
        .replaceAll(RegExp(r'^/+'), '');
  }
  final delimiterIndex = _firstPendingDelimiterIndex(value);
  if (delimiterIndex >= 0) {
    value = value.substring(0, delimiterIndex);
  }
  value = value.replaceAll(RegExp(r'^/+|/+$'), '');
  if (value.isEmpty || value.length > 255) {
    return null;
  }
  if (!RegExp(r'^[a-z0-9._]+$').hasMatch(value)) {
    return null;
  }
  return value;
}

String _pendingValueWithDefaultScheme(String value) {
  if (value.contains('://')) {
    return value;
  }
  if (value.startsWith('//')) {
    return 'https:$value';
  }
  return 'https://$value';
}

bool _isNativePendingValue(String value) {
  final normalized = value.trim().toLowerCase();
  return normalized.startsWith('iosbundleid:') ||
      normalized.startsWith('androidapp:');
}

int _firstPendingDelimiterIndex(String value) {
  var result = -1;
  for (final delimiter in const ['/', '?', '#']) {
    final index = value.indexOf(delimiter);
    if (index >= 0 && (result == -1 || index < result)) {
      result = index;
    }
  }
  return result;
}
