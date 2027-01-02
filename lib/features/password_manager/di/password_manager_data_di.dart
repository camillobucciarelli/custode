import 'dart:io';

import 'package:get_it/get_it.dart';

import '../data/datasources/biometric_data_source.dart';
import '../data/datasources/database_registry_local_data_source.dart';
import '../data/datasources/database_security_local_data_source.dart';
import '../data/datasources/dropbox_token_data_source.dart';
import '../data/datasources/google_token_data_source.dart';
import '../data/datasources/key_file_names_data_source.dart';
import '../data/datasources/local_data_source.dart';
import '../data/datasources/menu_bar_data_source.dart';
import '../data/datasources/qr_code_decoder_data_source.dart';
import '../data/datasources/secure_data_source.dart';
import '../data/datasources/sync_metadata_data_source.dart';
import '../data/repositories/database_registry_repository_impl.dart';
import '../data/repositories/database_security_repository_impl.dart';
import '../data/repositories/database_session_repository_impl.dart';
import '../data/repositories/database_sync_repository_impl.dart';
import '../data/repositories/shared_preferences_password_generator_settings_repository.dart';
import '../data/repositories/sync_merge_repository_impl.dart';
import '../data/services/apple_autofill_v2_method_channel_client.dart';
import '../data/services/database_file_hash_recorder.dart';
import '../data/services/database_path_mutex.dart';
import '../data/services/database_rename_transaction.dart';
import '../data/services/cloud_storage_provider_lookup.dart';
import '../data/services/database_sync_orchestrator.dart';
import '../data/services/database_import_service.dart';
import '../data/services/desktop_oauth_pkce_service.dart';
import '../data/services/legacy_database_registry_migration.dart';
import '../data/services/desktop_browser_autofill_cache.dart';
import '../data/services/desktop_browser_autofill_reveal_bridge_service.dart';
import '../data/services/desktop_browser_pending_generation_service.dart';
import '../data/services/desktop_browser_save_service.dart';
import '../data/services/desktop_passkey_approval_service.dart';
import '../data/services/drive_auth_service.dart';
import '../data/services/dropbox_api_service.dart';
import '../data/services/dropbox_auth_service.dart';
import '../data/services/dropbox_desktop_auth_service.dart';
import '../data/services/dropbox_mobile_auth_service.dart';
import '../data/services/dropbox_storage_provider.dart';
import '../data/services/google_drive_api_service.dart';
import '../data/services/google_drive_storage_provider.dart';
import '../data/services/google_oauth_config.dart';
import '../data/services/google_sign_in_gateway.dart';
import '../data/services/vault_csv_import_service.dart';
import '../data/services/vault_duplicate_service.dart';
import '../data/services/vault_kdbx_service.dart';
import '../data/services/metadata_recovery_service.dart';
import '../domain/repositories/menu_bar_port.dart';
import '../domain/repositories/passkey_adoption_vault_port.dart';
import '../domain/repositories/database_file_repository.dart';
import '../domain/repositories/database_registry_repository.dart';
import '../domain/repositories/database_security_repository.dart';
import '../domain/repositories/database_session_repository.dart';
import '../domain/repositories/database_sync_repository.dart';
import '../domain/repositories/autofill_ports.dart';
import '../domain/repositories/metadata_recovery_repository.dart';
import '../domain/repositories/password_generator_settings_repository.dart';
import '../domain/repositories/qr_code_decoder.dart';
import '../domain/repositories/sync_merge_repository.dart';
import '../domain/services/apple_autofill_v2_payload_mapper.dart';
import '../domain/services/vault_autofill_matcher.dart';

/// [keepVaultsOpenWhile] is "a session is unlocked": decrypted vaults stay in
/// memory only while it holds. [endedSessions] counts the sessions that ended.
/// The composition root supplies both, since the session lives in presentation.
///
/// Without [dropboxAppKey] the build has no Dropbox: nothing of it is
/// registered and its provider id is unsupported. [isMobile] is for tests.
void registerPasswordManagerDataDependencies(
  GetIt sl, {
  required bool Function() keepVaultsOpenWhile,
  required int Function() endedSessions,
  String dropboxAppKey = const String.fromEnvironment('DROPBOX_APP_KEY'),
  bool? isMobile,
}) {
  sl.registerLazySingleton<DatabaseRegistryRepository>(
    () => DatabaseRegistryRepositoryImpl(localDataSource: sl()),
  );
  sl.registerLazySingleton<DatabaseSecurityRepository>(
    () => DatabaseSecurityRepositoryImpl(localDataSource: sl()),
  );
  sl.registerLazySingleton<DatabaseSyncRepository>(
    () => DatabaseSyncRepositoryImpl(
      cloudStorageProviders: sl(),
      databaseSyncOrchestrator: sl(),
    ),
  );
  sl.registerLazySingleton<PasswordGeneratorSettingsRepository>(
    () => SharedPreferencesPasswordGeneratorSettingsRepository(
      sharedPreferences: sl(),
    ),
  );
  // spec 008 T310 — the merge port's data implementation. Registered only now
  // that the frozen T204 contract and this implementation both compile; the
  // presentation layer depends on the T205 use cases and never on this type.
  sl.registerLazySingleton<SyncMergeRepository>(
    () => SyncMergeRepositoryImpl(
      registryRepository: sl(),
      securityRepository: sl(),
      syncRepository: sl(),
      secureDataSource: sl(),
      // spec 008 T401: the write-verify-converge cycle writes the local vault
      // and uploads it, so `commit` now needs the same shared writer
      // lock, storage provider and sync-metadata store every other database
      // writer in this codebase routes through.
      mutex: sl(),
      cloudStorageProviders: sl(),
      syncMetadataDataSource: sl(),
    ),
  );
  sl.registerLazySingleton<DatabaseSessionRepository>(
    () => DatabaseSessionRepositoryImpl(
      localDataSource: sl(),
      secureDataSource: sl(),
    ),
  );

  sl.registerLazySingleton<MetadataRecoveryRepository>(
    () => MetadataRecoveryService(secureDataSource: sl()),
  );
  sl.registerLazySingleton<LocalDataSource>(
    () => LocalDataSourceImpl(secureDataSource: sl()),
  );
  sl.registerLazySingleton<DatabaseRegistryLocalDataSource>(
    () => DatabaseRegistryLocalDataSourceImpl(
      sharedPreferences: sl(),
      secureDataSource: sl(),
    ),
  );
  sl.registerLazySingleton<DatabaseSecurityLocalDataSource>(
    () => DatabaseSecurityLocalDataSourceImpl(secureDataSource: sl()),
  );
  sl.registerLazySingleton<SecureDataSource>(
    () => SecureDataSourceImpl(secureStorage: sl()),
  );
  sl.registerLazySingleton<BiometricDataSource>(
    () => BiometricDataSourceImpl(localAuthentication: sl()),
  );
  sl.registerLazySingleton<MenuBarPort>(() => MenuBarDataSource());

  sl.registerLazySingleton<QrCodeDecoder>(
    () => const QrCodeDecoderDataSource(),
  );
  sl.registerLazySingleton<GoogleTokenDataSource>(
    () => GoogleTokenDataSourceImpl(secureStorage: sl()),
  );
  sl.registerLazySingleton<SyncMetadataDataSource>(
    () => SyncMetadataDataSourceImpl(secureDataSource: sl()),
  );
  sl.registerLazySingleton<KeyFileNamesDataSource>(
    () => KeyFileNamesDataSource(secureDataSource: sl()),
  );

  sl.registerLazySingleton(() => VaultAutofillMatcher());
  sl.registerLazySingleton(() => const AppleAutofillV2PayloadMapper());
  sl.registerLazySingleton(() => const DesktopBrowserAutofillMetadataMapper());
  sl.registerLazySingleton(() => DesktopBrowserAutofillCacheStore());
  sl.registerLazySingleton(() => DesktopBrowserPendingGenerationService());
  sl.registerLazySingleton(
    () => DesktopBrowserSaveService(
      mapper: sl(),
      sharedPreferences: sl(),
      locked: sl<DesktopPasskeyApprovalService>().lockedListenable,
      lockCheck: () => sl<DesktopPasskeyApprovalService>().lockedNow,
      endedSessions: endedSessions,
    ),
  );
  // spec 023 T502: the bridge has no UI, so its confirmation is delegated
  // here and answered by the vault shell.
  sl.registerLazySingleton(() => DesktopPasskeyApprovalService());
  sl.registerLazySingleton(
    () => DesktopBrowserAutofillRevealBridgeService(
      store: sl(),
      mapper: sl(),
      settingsRepository: sl(),
      passwordGenerator: sl(),
      pendingGeneration: sl(),
      saveService: sl(),
      // spec 023: the passkey hooks are bound per vault session by
      // `DesktopBrowserAutofillCoordinator`, which is the only place that
      // knows which database is open. Binding them here would let a write land
      // in a vault the user has switched away from.
      canVerifyUser: () => sl<BiometricDataSource>().isDeviceAuthSupported(),
      verifyUser: (reason) => sl<BiometricDataSource>()
          .authenticateWithDeviceCredential(reason: reason),
    ),
  );
  sl.registerLazySingleton<AppleAutofillV2Client>(
    () => AppleAutofillV2MethodChannelClient(),
  );
  // Same channel, stateless client: a second instance keeps the pending
  // passkey queue port apart from the wider autofill client interface.
  sl.registerLazySingleton<PendingPasskeyRegistrationPort>(
    () => AppleAutofillV2MethodChannelClient(),
  );
  // spec 008 T104/T105: one process-wide instance, shared by every database
  // writer below — a writer holding a private mutex would void the
  // serialization guarantee.
  sl.registerLazySingleton(() => DatabasePathMutex());
  sl.registerLazySingleton(
    () => DatabaseFileHashRecorder(registryRepository: sl()),
  );
  sl.registerLazySingleton(
    () => DatabaseRenameTransaction(mutex: sl(), syncRepository: sl()),
  );
  sl.registerLazySingleton(() => VaultCsvImportService());
  sl.registerLazySingleton(() => VaultDuplicateService());
  sl.registerLazySingleton(
    () => VaultKdbxService(
      mutex: sl(),
      fileHashRecorder: sl(),
      keepOpenWhile: keepVaultsOpenWhile,
    ),
  );
  sl.registerLazySingleton<PasskeyAdoptionVaultPort>(
    () => sl<VaultKdbxService>(),
  );
  sl.registerLazySingleton(
    () => DatabaseImportService(
      validateDatabaseUseCase: sl(),
      mutex: sl(),
      fileHashRecorder: sl(),
      // An unlock's decrypted file goes to the vault service, so unlocking
      // runs the key derivation once instead of twice (unlock, loadVault).
      adoptOpenedFile: sl<VaultKdbxService>().adoptOpenedFile,
    ),
  );
  sl.registerLazySingleton<DatabaseFileRepository>(
    () => sl<DatabaseImportService>(),
  );
  sl.registerLazySingleton(
    () => LegacyDatabaseRegistryMigration(
      sharedPreferences: sl(),
      registryRepository: sl(),
    ),
  );
  sl.registerLazySingleton(() => GoogleOAuthConfig.fromEnvironment());
  sl.registerLazySingleton(() => DesktopOAuthPkceService(httpClient: sl()));
  sl.registerLazySingleton<GoogleSignInGateway>(
    () => PluginGoogleSignInGateway(),
  );
  sl.registerLazySingleton(
    () => DriveAuthService(
      config: sl(),
      googleTokenDataSource: sl(),
      desktopOAuthPkceService: sl(),
      googleSignInGateway: sl(),
    ),
  );
  sl.registerLazySingleton(
    () => GoogleDriveApiService(driveAuthService: sl(), httpClient: sl()),
  );
  // spec 010: each adapter is bound behind the two-entry lookup, never as the
  // port itself. No registry, factory or map.
  sl.registerLazySingleton<GoogleDriveStorageProvider>(
    () => GoogleDriveStorageProvider(authService: sl(), apiService: sl()),
  );
  if (dropboxAppKey.isNotEmpty) {
    _registerDropbox(
      sl,
      appKey: dropboxAppKey,
      isMobile: isMobile ?? (Platform.isAndroid || Platform.isIOS),
    );
  }
  sl.registerLazySingleton(
    () => CloudStorageProviderLookup(
      googleDrive: sl<GoogleDriveStorageProvider>(),
      dropbox: sl.isRegistered<DropboxStorageProvider>()
          ? sl<DropboxStorageProvider>()
          : null,
    ),
  );
  sl.registerLazySingleton(
    () => DatabaseSyncOrchestrator(
      syncMetadataDataSource: sl(),
      cloudStorageProviders: sl(),
      // spec 014 FR-6: resolve a database path to its registry identifier.
      resolveDatabaseId: (databasePath) =>
          resolveDatabaseIdForSync(databasePath, sl()),
      mutex: sl(),
      fileHashRecorder: sl(),
    ),
  );
}

/// Issue #296 T017. Dropbox has its own PKCE service: the registered one is
/// Google's.
void _registerDropbox(
  GetIt sl, {
  required String appKey,
  required bool isMobile,
}) {
  DesktopOAuthPkceService oauth() => DesktopOAuthPkceService(
    httpClient: sl(),
    provider: const DesktopOAuthProvider.dropbox(),
  );
  sl.registerLazySingleton<DropboxAuthService>(
    () => isMobile
        ? DropboxMobileAuthService(
            tokens: DropboxTokenDataSource(secureStorage: sl()),
            pendingSignIn: DropboxTokenDataSource.pendingSignIn(
              secureStorage: sl(),
            ),
            oauth: oauth(),
            httpClient: sl(),
            appKey: appKey,
          )
        : DropboxDesktopAuthService(
            tokens: DropboxTokenDataSource(secureStorage: sl()),
            oauth: oauth(),
            httpClient: sl(),
            appKey: appKey,
          ),
  );
  sl.registerLazySingleton(
    () => DropboxStorageProvider(
      authService: sl(),
      apiService: DropboxApiService(authService: sl(), httpClient: sl()),
    ),
  );
}
