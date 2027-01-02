import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:http/http.dart' as http;
import 'package:password_manager/features/password_manager/data/services/cloud_storage_provider_lookup.dart';
import 'package:password_manager/features/password_manager/data/services/dropbox_auth_service.dart';
import 'package:password_manager/features/password_manager/data/services/dropbox_desktop_auth_service.dart';
import 'package:password_manager/features/password_manager/data/services/dropbox_mobile_auth_service.dart';
import 'package:password_manager/features/password_manager/data/services/dropbox_storage_provider.dart';
import 'package:password_manager/features/password_manager/data/services/google_drive_storage_provider.dart';
import 'package:password_manager/features/password_manager/di/password_manager_data_di.dart';
import 'package:password_manager/features/password_manager/domain/models/cloud_storage_error.dart';

/// Issue #296 T017. Everything is lazy, so only what a lookup needs is
/// supplied here and nothing touches a plugin.
void main() {
  GetIt register({required String appKey, required bool isMobile}) {
    final sl = GetIt.asNewInstance()
      ..registerSingleton(const FlutterSecureStorage())
      ..registerSingleton(http.Client());
    registerPasswordManagerDataDependencies(
      sl,
      keepVaultsOpenWhile: () => false,
      endedSessions: () => 0,
      dropboxAppKey: appKey,
      isMobile: isMobile,
    );
    return sl;
  }

  void expectGoogle(GetIt sl) => expect(
    sl<CloudStorageProviderLookup>().byId('google_drive'),
    same(sl<GoogleDriveStorageProvider>()),
  );

  for (final (platform, isMobile, service) in [
    ('mobile', true, isA<DropboxMobileAuthService>()),
    ('desktop', false, isA<DropboxDesktopAuthService>()),
  ]) {
    test('with a key, $platform gets its sign-in and Dropbox is offered', () {
      final sl = register(appKey: 'testkey', isMobile: isMobile);

      expect(sl<DropboxAuthService>(), service);
      expect(
        sl<CloudStorageProviderLookup>().byId('dropbox'),
        same(sl<DropboxStorageProvider>()),
      );
      expectGoogle(sl);
    });

    test('without a key, $platform has no Dropbox and Google is as before', () {
      final sl = register(appKey: '', isMobile: isMobile);

      expect(sl.isRegistered<DropboxAuthService>(), isFalse);
      expect(sl.isRegistered<DropboxStorageProvider>(), isFalse);
      expect(
        () => sl<CloudStorageProviderLookup>().byId('dropbox'),
        throwsA(
          isA<CloudStorageException>().having(
            (e) => e.code,
            'code',
            CloudStorageErrorCode.unsupportedProvider,
          ),
        ),
      );
      expectGoogle(sl);
    });
  }
}
