import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kdbx/kdbx.dart';
import 'package:password_manager/features/password_manager/domain/usecases/store_master_password.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/database_session_coordinator.dart';
import 'package:password_manager/features/password_manager/domain/usecases/resolve_database_duplicate_usecase.dart';
import 'package:password_manager/features/password_manager/domain/usecases/link_database_to_remote_usecase.dart';
import 'package:password_manager/features/password_manager/domain/usecases/get_active_database_usecase.dart';
import 'package:password_manager/features/password_manager/domain/usecases/create_database_usecase.dart';
import 'package:password_manager/features/password_manager/domain/models/recent_database_removal_mode.dart';
import 'package:password_manager/features/password_manager/data/repositories/database_session_repository_impl.dart';
import 'package:password_manager/features/password_manager/data/datasources/secure_data_source.dart';
import 'package:password_manager/features/password_manager/data/services/database_path_mutex.dart';
import 'package:password_manager/features/password_manager/data/services/database_rename_transaction.dart';
import 'package:password_manager/features/password_manager/data/services/vault_kdbx_service.dart';
import 'package:password_manager/features/password_manager/domain/entities/database_record.dart';
import 'package:password_manager/features/password_manager/domain/entities/database_security_profile.dart';
import 'package:password_manager/features/password_manager/domain/models/apple_autofill_v2_models.dart';
import 'package:password_manager/features/password_manager/domain/models/database_sync_mapping.dart';
import 'package:password_manager/features/password_manager/domain/models/storage_account_summary.dart';
import 'package:password_manager/features/password_manager/domain/models/sync_merge_models.dart'
    show MergeDatabaseId;
import 'package:password_manager/features/password_manager/presentation/coordinators/sync_merge_coordinator.dart';
import 'package:password_manager/features/password_manager/domain/models/remote_file.dart';
import 'package:password_manager/features/password_manager/domain/models/sync_conflict.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_entry.dart';
import 'package:password_manager/features/password_manager/data/datasources/local_data_source.dart';
import 'package:password_manager/features/password_manager/domain/repositories/database_registry_repository.dart';
import 'package:password_manager/features/password_manager/domain/repositories/database_security_repository.dart';
import 'package:password_manager/features/password_manager/domain/repositories/database_sync_repository.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/apple_autofill_v2_coordinator.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/vault_session_coordinator.dart';

import 'fake_database_ports.dart';

import 'package:password_manager/features/password_manager/presentation/coordinators/session_secret_holder.dart';
import 'package:path/path.dart' as p;

void main() {
  group('VaultSessionCoordinator', () {
    late _FakeLocalDataSource localDataSource;
    late _FakeRegistryRepository registryRepository;
    late _FakeSecurityRepository securityRepository;
    late _FakeSyncRepository syncRepository;
    late _FakeSecureDataSource secureDataSource;
    late _FakeVaultKdbxService vaultKdbxService;
    late _FakeAppleAutofillV2Coordinator appleAutofillV2Coordinator;
    late SessionSecretHolder sessionSecretHolder;
    late VaultSessionCoordinator coordinator;

    setUp(() {
      localDataSource = _FakeLocalDataSource();
      registryRepository = _FakeRegistryRepository();
      securityRepository = _FakeSecurityRepository();
      syncRepository = _FakeSyncRepository();
      secureDataSource = _FakeSecureDataSource();
      vaultKdbxService = _FakeVaultKdbxService();
      appleAutofillV2Coordinator = _FakeAppleAutofillV2Coordinator();
      sessionSecretHolder = SessionSecretHolder();
      coordinator = VaultSessionCoordinator(
        databaseFileRepository: FakeDatabaseFileRepository(),
        databaseRenameTransaction: DatabaseRenameTransaction(
          mutex: DatabasePathMutex(),
          syncRepository: syncRepository,
        ),
        sessionSecretHolder: sessionSecretHolder,
        localDataSource: localDataSource,
        databaseRegistryRepository: registryRepository,
        databaseSecurityRepository: securityRepository,
        secureDataSource: secureDataSource,
        databaseSyncRepository: syncRepository,
        vaultKdbxService: vaultKdbxService,
        appleAutofillV2Coordinator: appleAutofillV2Coordinator,
        settingsWait: const Duration(milliseconds: 500),
      );
    });

    group('spec-011 FR-2 session secret lifetime', () {
      test('lockVault clears the session secret', () async {
        sessionSecretHolder.set('secret');

        await coordinator.lockVault(currentDatabasePath: '/tmp/vault.kdbx');

        expect(sessionSecretHolder.hasSecret, isFalse);
        expect(
          sessionSecretHolder.read,
          throwsA(isA<SessionSecretMissingError>()),
        );
      });

      test('changeDatabase clears the session secret', () async {
        sessionSecretHolder.set('secret');

        await coordinator.changeDatabase(
          currentDatabasePath: '/tmp/vault.kdbx',
        );

        expect(sessionSecretHolder.hasSecret, isFalse);
        expect(
          sessionSecretHolder.read,
          throwsA(isA<SessionSecretMissingError>()),
        );
      });

      test('handleAppDetached clears the session secret without touching the '
          'keystore', () {
        sessionSecretHolder.set('secret');
        secureDataSource.passwords['db-1'] = 'secret';

        coordinator.handleAppDetached();

        expect(sessionSecretHolder.hasSecret, isFalse);
        // The persistent biometric credential must survive termination
        // (spec-011 AC-3).
        expect(secureDataSource.passwords['db-1'], 'secret');
        expect(
          sessionSecretHolder.read,
          throwsA(isA<SessionSecretMissingError>()),
        );
      });

      test('a vault operation after clearing fails with the locked error, '
          'never an empty string', () {
        sessionSecretHolder.set('secret');
        sessionSecretHolder.clear();

        expect(
          sessionSecretHolder.read,
          throwsA(isA<SessionSecretMissingError>()),
        );
      });

      test('password change updates the session secret', () async {
        final tempDir = await Directory.systemTemp.createTemp(
          'vault_session_secret_test_',
        );
        addTearDown(() => tempDir.delete(recursive: true));
        final databasePath = '${tempDir.path}/vault.kdbx';
        await File(databasePath).writeAsBytes(const [1, 2, 3], flush: true);
        registryRepository.records = [_recordForTest('db-1', databasePath)];
        sessionSecretHolder.set('old-secret');

        await coordinator.updateDatabaseSettings(
          DatabaseSettingsUpdateRequest(
            currentDatabasePath: databasePath,
            fileName: 'vault.kdbx',
            keyFilePath: null,
            biometricProtectionEnabled: false,
            changePassword: true,
            inactivityLockTimeoutSeconds: null,
            currentPassword: 'old-secret',
            newPassword: 'new-secret',
          ),
        );

        expect(sessionSecretHolder.read(), 'new-secret');
      });
    });

    group('a cleanup or a change that never ends', () {
      late String databasePath;

      setUp(() async {
        final tempDir = await Directory.systemTemp.createTemp('vault_hung_');
        addTearDown(() => tempDir.delete(recursive: true));
        databasePath = '${tempDir.path}/vault.kdbx';
        await File(databasePath).writeAsBytes(const [1, 2, 3], flush: true);
        registryRepository.records = [_recordForTest('db-1', databasePath)];
        sessionSecretHolder.set('old-secret');
      });

      final ends = <String, Future<void> Function(VaultSessionCoordinator)>{
        'lock': (c) => c.lockVault(currentDatabasePath: databasePath),
        'close': (c) => c.changeDatabase(currentDatabasePath: databasePath),
      };

      // A password change held at its last write until [release] completes.
      Future<Future<void>> changing(Completer<void> release) async {
        final writing = Completer<void>();
        securityRepository.onNextSave = () {
          writing.complete();
          return release.future;
        };
        final change = coordinator.updateDatabaseSettings(
          DatabaseSettingsUpdateRequest(
            currentDatabasePath: databasePath,
            fileName: 'vault.kdbx',
            keyFilePath: null,
            biometricProtectionEnabled: false,
            changePassword: true,
            inactivityLockTimeoutSeconds: null,
            currentPassword: 'old-secret',
            newPassword: 'new-secret',
          ),
        );
        await writing.future;
        return change;
      }

      for (final MapEntry(key: name, value: end) in ends.entries) {
        test(
          '$name: the secret goes before a sync cleanup that hangs',
          () async {
            final hung = VaultSessionCoordinator(
              databaseFileRepository: FakeDatabaseFileRepository(),
              databaseRenameTransaction: coordinator.databaseRenameTransaction,
              sessionSecretHolder: sessionSecretHolder,
              localDataSource: localDataSource,
              databaseRegistryRepository: registryRepository,
              databaseSecurityRepository: securityRepository,
              secureDataSource: secureDataSource,
              databaseSyncRepository: syncRepository,
              vaultKdbxService: vaultKdbxService,
              syncMergeCoordinator: _HangingMerge(),
            );

            unawaited(end(hung));
            await pumpEventQueue();

            expect(sessionSecretHolder.hasSecret, isFalse);
          },
        );
      }

      test(
        'a close waits for a re-key, with the secret already gone',
        () async {
          final release = Completer<void>();
          final change = await changing(release);

          var closed = false;
          final closing = ends['close']!(coordinator)
              .then((_) => closed = true);
          await pumpEventQueue();

          expect(sessionSecretHolder.hasSecret, isFalse);
          expect(closed, isFalse);
          release.complete();
          await change;
          await closing;
        },
      );

      // The screen gives up on a stalled cleanup and a new session opens; the
      // old one then resumes.
      for (final MapEntry(key: name, value: close) in {
        'lock': false,
        'close': true,
      }.entries) {
        for (final other in ['/tmp/vault.kdbx', '/tmp/other.kdbx']) {
          test('$name: a stalled cleanup that resumes leaves the session '
              'opened on $other alone', () async {
            final merge = _GatedMerge();
            final captures = <String>['old'];
            final stalled = VaultSessionCoordinator(
              databaseFileRepository: FakeDatabaseFileRepository(),
              databaseRenameTransaction: coordinator.databaseRenameTransaction,
              sessionSecretHolder: sessionSecretHolder,
              localDataSource: localDataSource,
              databaseRegistryRepository: registryRepository,
              databaseSecurityRepository: securityRepository,
              secureDataSource: secureDataSource,
              databaseSyncRepository: syncRepository,
              vaultKdbxService: vaultKdbxService,
              appleAutofillV2Coordinator: appleAutofillV2Coordinator,
              syncMergeCoordinator: merge,
              onDatabaseClosed: () async => captures.clear(),
            );
            await appleAutofillV2Coordinator.publishVault(
              databasePath: databasePath,
              entries: const [],
            );

            final ending = close
                ? stalled.changeDatabase(currentDatabasePath: databasePath)
                : stalled.lockVault(currentDatabasePath: databasePath);
            await pumpEventQueue();

            // Nothing new is open: the whole cleanup has already run.
            expect(sessionSecretHolder.hasSecret, isFalse);
            expect(appleAutofillV2Coordinator.published, isNull);
            if (close) expect(captures, isEmpty);

            sessionSecretHolder.set('new-secret');
            await registryRepository.setActive('db-new');
            await appleAutofillV2Coordinator.publishVault(
              databasePath: other,
              entries: const [],
            );
            captures.add('new');
            merge.release.complete();
            await ending;

            expect(appleAutofillV2Coordinator.published, other);
            expect(captures, contains('new'));
            expect(registryRepository.activeId, 'db-new');
            expect(sessionSecretHolder.read(), 'new-secret');
          });
        }
      }

      test('a change given up on does not delay the next lock', () async {
        unawaited(await changing(Completer<void>()));
        await ends['lock']!(coordinator);

        // Well under the 500 ms this coordinator waits.
        await ends['lock']!(coordinator)
            .timeout(const Duration(milliseconds: 250));
      });
    });

    group('a change that fails after the lock gave up', () {
      late String path;
      late VaultKdbxService real;
      late VaultSessionCoordinator late_;
      late DatabasePathMutex mutex;

      setUp(() async {
        final dir = await Directory.systemTemp.createTemp('vault_late_');
        addTearDown(() => dir.delete(recursive: true));
        path = '${dir.path}/vault.kdbx';
        final file = KdbxFormat().create(
          Credentials(ProtectedValue.fromString('old')),
          'v',
        );
        await File(path).writeAsBytes(await file.save(), flush: true);
        registryRepository.records = [_recordForTest('db-1', path)];
        sessionSecretHolder.set('old');
        mutex = DatabasePathMutex();
        real = VaultKdbxService(mutex: mutex);
        late_ = VaultSessionCoordinator(
          databaseFileRepository: FakeDatabaseFileRepository(),
          databaseRenameTransaction: DatabaseRenameTransaction(
            mutex: mutex,
            syncRepository: syncRepository,
          ),
          sessionSecretHolder: sessionSecretHolder,
          localDataSource: localDataSource,
          databaseRegistryRepository: registryRepository,
          databaseSecurityRepository: securityRepository,
          secureDataSource: secureDataSource,
          databaseSyncRepository: syncRepository,
          vaultKdbxService: real,
          appleAutofillV2Coordinator: appleAutofillV2Coordinator,
          settingsWait: const Duration(milliseconds: 200),
        );
      });

      DatabaseSettingsUpdateRequest request({
        String? password,
        String? current,
        int? timeout,
        String fileName = 'vault.kdbx',
        String? keyFile,
        bool biometric = false,
      }) => DatabaseSettingsUpdateRequest(
        currentDatabasePath: path,
        fileName: fileName,
        keyFilePath: keyFile,
        biometricProtectionEnabled: biometric,
        changePassword: password != null,
        inactivityLockTimeoutSeconds: timeout,
        currentPassword: current,
        newPassword: password,
      );

      // Re-keys, hangs on the profile, is locked out, then fails once [then]
      // has run.
      Future<void> failLate(Future<void> Function() then) async {
        final writing = Completer<void>();
        final release = Completer<void>();
        securityRepository.onNextSave = () async {
          writing.complete();
          await release.future;
          throw Exception('denied');
        };
        final change = expectLater(
          late_.updateDatabaseSettings(
            request(password: 'new', current: 'old'),
          ),
          throwsException,
        );
        await writing.future;
        await late_.lockVault(currentDatabasePath: path);
        await then();
        release.complete();
        await change;
      }

      DatabaseRecord record() => registryRepository.records.single;
      DatabaseSecurityProfile profile() => securityRepository.profiles['db-1']!;

      Future<bool> opens(String at, String password, [String? keyFile]) async {
        try {
          await VaultKdbxService().loadVault(
            databasePath: at,
            password: password,
            keyFilePath: keyFile,
          );
          return true;
        } catch (_) {
          return false;
        }
      }

      // Biometric unlock was already on before the two changes.
      void enrolled() =>
          securityRepository.profiles['db-1'] = const DatabaseSecurityProfile(
            databaseId: 'db-1',
            biometricProtectionEnabled: true,
          );

      // [change] waits for the file while an auto-lock change is saved.
      Future<void> saveWhileWaiting(
        DatabaseSettingsUpdateRequest change, {
        String? keyFile,
      }) async {
        enrolled();
        final release = Completer<void>();
        final held = mutex.withDatabaseLock([path], () => release.future);
        final waiting = late_.updateDatabaseSettings(change);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await late_.updateDatabaseSettings(
          request(timeout: 300, biometric: true),
        );
        release.complete();
        await held;
        await waiting;
      }

      test('a rename whose keystore clear hangs has already recorded the new '
          'name', () async {
        final clearing = Completer<void>();
        // Never answers: the app is killed while it waits.
        secureDataSource.onNextClear = () {
          clearing.complete();
          return Completer<void>().future;
        };

        late_
            .updateDatabaseSettings(request(fileName: 'renamed.kdbx'))
            .ignore();
        await clearing.future;

        expect(record().canonicalPath, endsWith('renamed.kdbx'));
        expect(File(record().canonicalPath).existsSync(), isTrue);
      });

      test('a rename waiting for the file keeps the path it wrote', () async {
        await saveWhileWaiting(
          request(fileName: 'renamed.kdbx', biometric: true),
        );

        expect(record().canonicalPath, endsWith('renamed.kdbx'));
        expect(record().displayName, 'renamed.kdbx');
        expect(File(record().canonicalPath).existsSync(), isTrue);
        expect(profile().inactivityLockTimeoutSeconds, 300);
      });

      test(
        'a password change waiting for the file keeps its password',
        () async {
          await saveWhileWaiting(
            request(password: 'new', current: 'old', biometric: true),
          );

          expect(await opens(path, 'new'), isTrue);
          expect(secureDataSource.passwords['db-1'], 'new');
          expect(sessionSecretHolder.read(), 'new');
          expect(profile().inactivityLockTimeoutSeconds, 300);
        },
      );

      test(
        'a key file change waiting for the file keeps its key file',
        () async {
          final keyFile = '${File(path).parent.path}/a.key';
          await File(keyFile).writeAsBytes(List.filled(32, 7));

          await saveWhileWaiting(request(keyFile: keyFile, biometric: true));

          expect(await opens(path, 'old', keyFile), isTrue);
          expect(profile().keyFilePath, keyFile);
          expect(profile().inactivityLockTimeoutSeconds, 300);
        },
      );

      // [change] hangs in the keystore, [meanwhile] runs, then the keystore
      // refuses it.
      Future<void> failAfter(
        DatabaseSettingsUpdateRequest change,
        Future<void> Function() meanwhile, {
        Matcher error = throwsException,
      }) async {
        enrolled();
        final hung = Completer<void>();
        final release = Completer<void>();
        secureDataSource.onNextSave = () async {
          hung.complete();
          await release.future;
          throw Exception('denied');
        };
        final result = expectLater(late_.updateDatabaseSettings(change), error);
        await hung.future;
        await meanwhile();
        release.complete();
        await result;
      }

      Future<void> saveTimeout() async {
        secureDataSource.onNextSave = null;
        await late_.updateDatabaseSettings(
          request(timeout: 300, biometric: true),
        );
      }

      test(
        'a superseded password change that fails puts the password back',
        () async {
          await failAfter(
            request(password: 'new', current: 'old', biometric: true),
            saveTimeout,
          );

          expect(await opens(path, 'old'), isTrue);
          expect(secureDataSource.passwords['db-1'], 'old');
          expect(sessionSecretHolder.read(), 'old');
          expect(profile().inactivityLockTimeoutSeconds, 300);
        },
      );

      for (final afterTheWait in [false, true]) {
        test('biometrics turned off while an older password change is about '
            'to store it leave nothing stored (after the wait: '
            '$afterTheWait)', () async {
          enrolled();
          final hung = Completer<void>();
          final release = Completer<void>();
          secureDataSource.onNextSave = () async {
            hung.complete();
            await release.future;
          };
          final older = late_.updateDatabaseSettings(
            request(password: 'new', current: 'old', biometric: true),
          );
          await hung.future;
          final off = late_.updateDatabaseSettings(request());
          // The newer one gives up on the older after `settingsWait`.
          if (afterTheWait) {
            await off;
          } else {
            // Time to get as far as it can while the older one still hangs.
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
          release.complete();
          await older;
          await off;

          expect(profile().biometricProtectionEnabled, isFalse);
          expect(secureDataSource.passwords, isEmpty);
        });
      }

      DatabaseSessionCoordinator session() {
        final files = FakeDatabaseFileRepository()..existingPaths.add(path);
        return DatabaseSessionCoordinator(
          sessionSecretHolder: sessionSecretHolder,
          databaseFileRepository: files,
          databaseSessionRepository: DatabaseSessionRepositoryImpl(
            localDataSource: localDataSource,
            secureDataSource: secureDataSource,
          ),
          databaseRegistryRepository: registryRepository,
          databaseSecurityRepository: securityRepository,
          databaseSyncRepository: syncRepository,
          linkDatabaseToRemote: LinkDatabaseToRemoteUseCase(syncRepository),
          getActiveDatabaseUseCase: GetActiveDatabaseUseCase(
            registryRepository,
          ),
          resolveDatabaseDuplicateUseCase: ResolveDatabaseDuplicateUseCase(
            registryRepository,
            syncRepository,
          ),
          unlockDatabaseUseCase: FakeUnlockDatabaseUseCase(),
          createDatabaseUseCase: CreateDatabaseUseCase(
            databaseFileRepository: files,
          ),
        );
      }

      Future<void> turnOff() => session().updateBiometricProtection(
        databasePath: path,
        enabled: false,
      );
      Future<void> remove() => session().removeRecentDatabase(
        path: path,
        mode: RecentDatabaseRemovalMode.removeOnly,
      );

      for (final MapEntry(key: name, value: meanwhile) in {
        'biometrics turned off': turnOff,
        'the database removed': remove,
      }.entries) {
        Future<void> duringSave(Future<void> Function() save) async {
          enrolled();
          final hung = Completer<void>();
          final release = Completer<void>();
          secureDataSource.onNextSave = () async {
            hung.complete();
            await release.future;
          };
          final saving = save();
          await hung.future;
          await meanwhile();
          release.complete();
          await saving;

          expect(secureDataSource.passwords, isEmpty);
        }

        test('$name while a settings change stores the password leaves '
            'nothing stored', () async {
          await duringSave(
            () => late_.updateDatabaseSettings(
              request(password: 'new', current: 'old', biometric: true),
            ),
          );
        });

        test('$name while the session stores the password leaves nothing '
            'stored', () async {
          await duringSave(
            () => session().updateBiometricProtection(
              databasePath: path,
              enabled: true,
            ),
          );
        });
      }

      test('a change that fails after its database was removed does not '
          'bring it back', () async {
        enrolled();
        final hung = Completer<void>();
        final release = Completer<void>();
        secureDataSource.onNextSave = () async {
          hung.complete();
          await release.future;
          throw Exception('denied');
        };
        final failing = expectLater(
          late_.updateDatabaseSettings(
            request(password: 'new', current: 'old', biometric: true),
          ),
          throwsException,
        );
        await hung.future;
        await remove();
        release.complete();
        await failing;

        expect(registryRepository.records, isEmpty);
        expect(securityRepository.profiles, isEmpty);
        expect(secureDataSource.passwords, isEmpty);
      });

      // The database is removed while the settings change writes its profile.
      test(
        'a database removed before the save gets no password stored',
        () async {
          enrolled();
          securityRepository.onNextSave = remove;

          await late_.updateDatabaseSettings(
            request(password: 'new', current: 'old', biometric: true),
          );

          expect(secureDataSource.saves, 0);
          expect(secureDataSource.passwords, isEmpty);
        },
      );

      test('a check that fails after a settings change stored the password '
          'leaves nothing stored', () async {
        enrolled();
        secureDataSource.onNextSave = () async =>
            registryRepository.failNextList = true;

        await late_.updateDatabaseSettings(
          request(password: 'new', current: 'old', biometric: true),
        );

        expect(secureDataSource.passwords, isEmpty);
        expect(await opens(path, 'new'), isTrue);
      });

      test('a check that fails after the session stored the password leaves '
          'nothing stored', () async {
        enrolled();
        secureDataSource.onNextSave = () async =>
            registryRepository.failNextList = true;

        await session().updateBiometricProtection(
          databasePath: path,
          enabled: true,
        );

        expect(secureDataSource.passwords, isEmpty);
      });

      // Biometrics go off during the save and the keystore refuses to clear.
      Future<void> offAndStuck() async {
        secureDataSource.onNextSave = () async {
          securityRepository.profiles['db-1'] = const DatabaseSecurityProfile(
            databaseId: 'db-1',
          );
          secureDataSource.clearFails = true;
        };
      }

      final mayRemain = throwsA(isA<StoredPasswordMayRemainException>());

      test('a settings change reports a password it could not clear', () async {
        enrolled();
        await offAndStuck();

        final result = await late_.updateDatabaseSettings(
          request(password: 'new', current: 'old', biometric: true),
        );

        expect(result.passwordMayRemain, isTrue);
        expect(await opens(path, 'new'), isTrue);
      });

      test('the session reports a password it could not clear', () async {
        enrolled();
        await offAndStuck();

        await expectLater(
          session().updateBiometricProtection(
            databasePath: path,
            enabled: true,
          ),
          mayRemain,
        );
      });

      test('a rollback reports a password it could not clear', () async {
        securityRepository.profiles['db-1'] = const DatabaseSecurityProfile(
          databaseId: 'db-1',
        );
        securityRepository.failNextSave = true;
        secureDataSource.clearFails = true;

        await expectLater(
          late_.updateDatabaseSettings(
            request(password: 'new', current: 'old'),
          ),
          throwsA(
            isA<StoredPasswordMayRemainException>().having(
              (e) => e.message,
              'message',
              startsWith('The change failed.'),
            ),
          ),
        );
        expect(await opens(path, 'old'), isTrue);
      });

      test(
        'unlock clears what a failed save left once biometrics are off',
        () async {
          enrolled();
          secureDataSource.onNextSave = () async {
            securityRepository.profiles['db-1'] = const DatabaseSecurityProfile(
              databaseId: 'db-1',
            );
            secureDataSource.passwords['db-1'] = 'half written';
            throw Exception('denied');
          };

          await session().unlockWithManualCredentials(
            databasePath: path,
            password: 'old',
            keyFilePath: null,
          );

          expect(secureDataSource.passwords, isEmpty);
        },
      );

      // A keystore clear that never returns stands for the app being killed
      // there: whatever is on disk then is what stays.
      for (final MapEntry(key: name, value: turnOffBy) in {
        'a settings change': () => late_.updateDatabaseSettings(request()),
        'the session': turnOff,
      }.entries) {
        test('$name turning biometrics off never saves the flag before the '
            'password is cleared', () async {
          enrolled();
          secureDataSource.passwords['db-1'] = 'old';
          final frozen = Completer<void>();
          final release = Completer<void>();
          secureDataSource.onNextClear = () async {
            frozen.complete();
            await release.future;
          };
          final turningOff = turnOffBy();
          await frozen.future;

          expect(
            !profile().biometricProtectionEnabled &&
                secureDataSource.passwords.isNotEmpty,
            isFalse,
          );
          release.complete();
          await turningOff;
          expect(profile().biometricProtectionEnabled, isFalse);
          expect(secureDataSource.passwords, isEmpty);
        });
      }

      test('a stored password that cannot be cleared is reported', () async {
        enrolled();
        secureDataSource.passwords['db-1'] = 'old';
        secureDataSource.clearFails = true;

        final result = await late_.updateDatabaseSettings(request());

        expect(result.passwordMayRemain, isTrue);
      });

      test('a missing file is put back', () async {
        await failAfter(
          request(password: 'new', current: 'old', biometric: true),
          () => File(path).delete(),
        );

        expect(await opens(path, 'old'), isTrue);
        expect(secureDataSource.passwords['db-1'], 'old');
      });

      test(
        'a file swapped for one with the old key keeps the old key',
        () async {
          final other = KdbxFormat().create(
            Credentials(ProtectedValue.fromString('old')),
            'other',
          );
          final bytes = await other.save();

          await failAfter(
            request(password: 'new', current: 'old', biometric: true),
            () => File(path).writeAsBytes(bytes, flush: true),
          );

          expect(await File(path).readAsBytes(), bytes);
          expect(secureDataSource.passwords['db-1'], 'old');
          expect(sessionSecretHolder.read(), 'old');
        },
      );

      test('a kept password is reported as such', () async {
        await failAfter(
          request(password: 'new', current: 'old', biometric: true),
          () async {
            final root = (await real.loadVault(
              databasePath: path,
              password: 'new',
            )).rootGroupId;
            await real.createGroup(
              databasePath: path,
              password: 'new',
              parentGroupId: root,
              name: 'Later',
            );
          },
          error: throwsA(isA<CredentialKeptException>()),
        );

        expect(secureDataSource.passwords['db-1'], 'new');
      });

      test('a file nobody touched is rolled back', () async {
        await failLate(() async {});

        await real.loadVault(databasePath: path, password: 'old');
      });

      test('a file saved since is kept, with its metadata', () async {
        await failLate(() async {
          sessionSecretHolder.set('new');
          final root = (await real.loadVault(
            databasePath: path,
            password: 'new',
          )).rootGroupId;
          await real.createGroup(
            databasePath: path,
            password: 'new',
            parentGroupId: root,
            name: 'Saved after unlock',
          );
        });

        final vault = await VaultKdbxService().loadVault(
          databasePath: path,
          password: 'new',
        );
        expect(
          vault.groups.map((group) => group.name),
          contains('Saved after unlock'),
        );
        expect(securityRepository.profiles['db-1'], isNotNull);
        expect(sessionSecretHolder.read(), 'new');
      });

      test('an older change finishing late leaves the newer one\'s '
          'metadata', () async {
        for (final fails in [false, true]) {
          final writing = Completer<void>();
          final release = Completer<void>();
          securityRepository.profiles.clear();
          secureDataSource.onNextClear = () async {
            writing.complete();
            await release.future;
          };
          final older = late_
              .updateDatabaseSettings(request(timeout: 60))
              .then((_) {}, onError: (_) {});
          await writing.future;
          await late_.updateDatabaseSettings(request(timeout: 300));
          securityRepository.failNextSave = fails;
          release.complete();
          await older;

          expect(
            securityRepository.profiles['db-1']!.inactivityLockTimeoutSeconds,
            300,
            reason: 'older fails: $fails',
          );
        }
      });

      test(
        'a close that ends late does not deselect the next database',
        () async {
          final gate = Completer<void>();
          appleAutofillV2Coordinator.clearGate = gate;
          await registryRepository.setActive('db-1');
          final closing = late_.changeDatabase(currentDatabasePath: path);
          await pumpEventQueue();
          await registryRepository.setActive('db-2');
          gate.complete();
          await closing;

          expect(await registryRepository.getActive(), 'db-2');
        },
      );
    });

    group('a session that ends during a settings change', () {
      late String databasePath;

      setUp(() async {
        final tempDir = await Directory.systemTemp.createTemp('vault_ended_');
        addTearDown(() => tempDir.delete(recursive: true));
        databasePath = '${tempDir.path}/vault.kdbx';
        await File(databasePath).writeAsBytes(const [1, 2, 3], flush: true);
        registryRepository.records = [_recordForTest('db-1', databasePath)];
        sessionSecretHolder.set('old-secret');
      });

      Future<DatabaseSettingsUpdateResult> update({
        String fileName = 'vault.kdbx',
        bool changePassword = false,
      }) => coordinator.updateDatabaseSettings(
        DatabaseSettingsUpdateRequest(
          currentDatabasePath: databasePath,
          fileName: fileName,
          keyFilePath: null,
          biometricProtectionEnabled: false,
          changePassword: changePassword,
          inactivityLockTimeoutSeconds: null,
          currentPassword: changePassword ? 'old-secret' : null,
          newPassword: changePassword ? 'new-secret' : null,
        ),
      );

      // Runs [end] while the change is writing its profile.
      void during(Future<void> Function() end, {bool fail = false}) {
        securityRepository.onNextSave = () async {
          await end();
          if (fail) throw Exception('Profile write failed.');
        };
      }

      Future<void> lock() =>
          coordinator.lockVault(currentDatabasePath: databasePath);

      final ends = <String, Future<void> Function()>{
        'a lock': lock,
        'a close': () =>
            coordinator.changeDatabase(currentDatabasePath: databasePath),
        'a detach': () async => coordinator.handleAppDetached(),
        'a lock whose autofill clear fails': () async {
          appleAutofillV2Coordinator.clearError = Exception('no');
          await expectLater(lock(), throwsException);
        },
      };

      for (final MapEntry(key: name, value: end) in ends.entries) {
        test('$name: a failing rename leaves the vault locked', () async {
          during(end, fail: true);

          await expectLater(update(fileName: 'new.kdbx'), throwsException);

          expect(sessionSecretHolder.hasSecret, isFalse);
          expect(File(databasePath).existsSync(), isTrue);
          expect(registryRepository.records.single.canonicalPath, databasePath);
        });
      }

      for (final clearFails in [false, true]) {
        test('a lock waits for the change, with the secret already gone '
            '(autofill clear fails: $clearFails)', () async {
          if (clearFails) {
            appleAutofillV2Coordinator.clearError = Exception('no');
          }
          final writing = Completer<void>();
          final release = Completer<void>();
          securityRepository.onNextSave = () {
            writing.complete();
            return release.future;
          };
          final changing = update(changePassword: true);
          await writing.future;

          var locked = false;
          final locking = lock()
              .catchError((_) {})
              .whenComplete(() => locked = true);
          await pumpEventQueue();

          expect(sessionSecretHolder.hasSecret, isFalse);
          expect(locked, isFalse);
          release.complete();
          await changing;
          await locking;
        });
      }

      test('a change that never ends does not keep the lock waiting', () async {
        final writing = Completer<void>();
        securityRepository.onNextSave = () {
          writing.complete();
          return Completer<void>().future;
        };
        unawaited(update(changePassword: true));
        await writing.future;

        await lock().timeout(const Duration(seconds: 5));

        expect(sessionSecretHolder.hasSecret, isFalse);
      });

      test('a rename still lands', () async {
        during(lock);

        final result = await update(fileName: 'new.kdbx');

        expect(sessionSecretHolder.hasSecret, isFalse);
        expect(File(result.databasePath).existsSync(), isTrue);
        expect(
          registryRepository.records.single.canonicalPath,
          result.databasePath,
        );
      });

      test('a password change does not bring the session back', () async {
        // While re-keying, before the new password would be set.
        vaultKdbxService.onChange = lock;

        await update(changePassword: true);

        expect(sessionSecretHolder.hasSecret, isFalse);
        expect(vaultKdbxService.finalizeCount, 1);
      });

      for (final fail in [false, true]) {
        test('a later unlock keeps its own secret (fails: $fail)', () async {
          during(() async {
            await lock();
            sessionSecretHolder.set('unlocked-again');
            sessionSecretHolder.keyFileOverride = (path: '/keys/k');
          }, fail: fail);

          final done = update(changePassword: true);
          fail ? await expectLater(done, throwsException) : await done;

          expect(sessionSecretHolder.read(), 'unlocked-again');
          expect(sessionSecretHolder.keyFileOverride, (path: '/keys/k'));
        });
      }

      test('without one, a failed change keeps the session', () async {
        during(() async {}, fail: true);

        await expectLater(update(changePassword: true), throwsException);

        expect(sessionSecretHolder.read(), 'old-secret');
      });
    });

    group('spec-011 Slice 2 keystore gating (FR-3/FR-5)', () {
      late Directory tempDir;
      late String databasePath;

      setUp(() async {
        tempDir = await Directory.systemTemp.createTemp('vault_gating_test_');
        addTearDown(() => tempDir.delete(recursive: true));
        databasePath = '${tempDir.path}/vault.kdbx';
        await File(databasePath).writeAsBytes(const [1, 2, 3], flush: true);
        registryRepository.records = [_recordForTest('db-1', databasePath)];
      });

      DatabaseSettingsUpdateRequest changePasswordRequest({
        required bool biometricProtectionEnabled,
      }) => DatabaseSettingsUpdateRequest(
        currentDatabasePath: databasePath,
        fileName: 'vault.kdbx',
        keyFilePath: null,
        biometricProtectionEnabled: biometricProtectionEnabled,
        changePassword: true,
        inactivityLockTimeoutSeconds: null,
        currentPassword: 'old-secret',
        newPassword: 'new-secret',
      );

      test('FR-3: master password change persists the new credential when '
          'biometric protection is enabled', () async {
        sessionSecretHolder.set('old-secret');

        await coordinator.updateDatabaseSettings(
          changePasswordRequest(biometricProtectionEnabled: true),
        );

        expect(secureDataSource.passwords, {'db-1': 'new-secret'});
        expect(sessionSecretHolder.read(), 'new-secret');
      });

      test('FR-3/FR-5: master password change with biometric protection '
          'disabled writes nothing and erases any stale entry', () async {
        sessionSecretHolder.set('old-secret');
        secureDataSource.passwords['db-1'] = 'stale-secret';

        await coordinator.updateDatabaseSettings(
          changePasswordRequest(biometricProtectionEnabled: false),
        );

        expect(secureDataSource.passwords, isEmpty);
        expect(sessionSecretHolder.read(), 'new-secret');
      });

      test('FR-5: disabling biometric protection in settings erases the '
          'stored credential in the same operation', () async {
        securityRepository.profiles['db-1'] = const DatabaseSecurityProfile(
          databaseId: 'db-1',
          biometricProtectionEnabled: true,
        );
        secureDataSource.passwords['db-1'] = 'secret';
        sessionSecretHolder.set('secret');

        await coordinator.updateDatabaseSettings(
          DatabaseSettingsUpdateRequest(
            currentDatabasePath: databasePath,
            fileName: 'vault.kdbx',
            keyFilePath: null,
            biometricProtectionEnabled: false,
            changePassword: false,
            inactivityLockTimeoutSeconds: null,
          ),
        );

        expect(
          securityRepository.profiles['db-1']!.biometricProtectionEnabled,
          isFalse,
        );
        expect(secureDataSource.passwords, isEmpty);
      });

      test('FR-3: enabling biometric protection in settings persists the '
          'current session secret', () async {
        sessionSecretHolder.set('secret');

        await coordinator.updateDatabaseSettings(
          DatabaseSettingsUpdateRequest(
            currentDatabasePath: databasePath,
            fileName: 'vault.kdbx',
            keyFilePath: null,
            biometricProtectionEnabled: true,
            changePassword: false,
            inactivityLockTimeoutSeconds: null,
          ),
        );

        expect(secureDataSource.passwords, {'db-1': 'secret'});
      });
    });

    test('spec 014 FR-3: renaming a database whose at-rest name is opaque '
        'renames it in the registry only, never on disk', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'vault_session_test_',
      );
      addTearDown(() => tempDir.delete(recursive: true));

      // The at-rest shape managed storage allocates: 32 hex, no extension.
      final opaqueFile = File(
        '${tempDir.path}/0123456789abcdef0123456789abcdef',
      );
      await opaqueFile.writeAsBytes(const [1, 2, 3], flush: true);

      registryRepository.records = [
        DatabaseRecord(
          databaseId: 'db-1',
          canonicalPath: opaqueFile.path,
          displayName: 'Old name.kdbx',
          sourceType: DatabaseSourceType.local,
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ),
      ];
      sessionSecretHolder.set('secret');

      final result = await coordinator.updateDatabaseSettings(
        DatabaseSettingsUpdateRequest(
          currentDatabasePath: opaqueFile.path,
          fileName: 'New name.kdbx',
          keyFilePath: null,
          biometricProtectionEnabled: false,
          changePassword: false,
          inactivityLockTimeoutSeconds: null,
        ),
      );

      expect(result.databasePath, opaqueFile.path);
      expect(opaqueFile.existsSync(), isTrue);
      expect(
        Directory(tempDir.path).listSync().map((e) => p.basename(e.path)),
        ['0123456789abcdef0123456789abcdef'],
        reason: 'the human-readable name must never reach the filesystem',
      );
      expect(syncRepository.movedFrom, isNull);
      expect(
        registryRepository.records.single.displayName,
        'New name.kdbx',
        reason: 'the new name lives in the encrypted registry',
      );
    });

    test(
      'updateDatabaseSettings renames database and updates mapping/profile',
      () async {
        final tempDir = await Directory.systemTemp.createTemp(
          'vault_session_test_',
        );
        addTearDown(() => tempDir.delete(recursive: true));

        final oldFile = File('${tempDir.path}/old.kdbx');
        await oldFile.writeAsBytes(const [1, 2, 3], flush: true);
        final keyFile = File('${tempDir.path}/main.key');
        await keyFile.writeAsBytes(const [4, 5, 6], flush: true);

        registryRepository.records = [
          DatabaseRecord(
            databaseId: 'db-1',
            canonicalPath: oldFile.path,
            displayName: 'old.kdbx',
            sourceType: DatabaseSourceType.local,
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
          ),
        ];
        sessionSecretHolder.set('secret');

        final result = await coordinator.updateDatabaseSettings(
          DatabaseSettingsUpdateRequest(
            currentDatabasePath: oldFile.path,
            fileName: 'renamed.kdbx',
            keyFilePath: keyFile.path,
            biometricProtectionEnabled: true,
            changePassword: false,
            inactivityLockTimeoutSeconds: null,
          ),
        );

        expect(result.databasePath.endsWith('renamed.kdbx'), isTrue);
        expect(File(result.databasePath).existsSync(), isTrue);
        expect(oldFile.existsSync(), isFalse);
        expect(syncRepository.movedFrom, oldFile.path);
        expect(syncRepository.movedTo, result.databasePath);

        final profile = securityRepository.profiles['db-1'];
        expect(profile, isNotNull);
        expect(profile!.keyFilePath, keyFile.path);
        expect(profile.biometricProtectionEnabled, isTrue);
        expect(vaultKdbxService.currentKeyFilePath, isNull);
        expect(vaultKdbxService.newKeyFilePath, keyFile.path);
        expect(vaultKdbxService.currentPassword, 'secret');
        expect(vaultKdbxService.newPassword, 'secret');
        expect(vaultKdbxService.finalizeCount, 1);
        // spec-011 FR-3: biometric protection enabled ⇒ the credential is
        // persisted under the database's own key.
        expect(secureDataSource.passwords, {'db-1': 'secret'});
      },
    );

    test('updateDatabaseSettings does not persist profile paths when password change fails', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'vault_session_test_',
      );
      addTearDown(() => tempDir.delete(recursive: true));

      final oldFile = File('${tempDir.path}/old.kdbx');
      await oldFile.writeAsBytes(const [1, 2, 3], flush: true);
      final keyFile = File('${tempDir.path}/main.key');
      await keyFile.writeAsBytes(const [4, 5, 6], flush: true);

      registryRepository.records = [
        DatabaseRecord(
          databaseId: 'db-1',
          canonicalPath: oldFile.path,
          displayName: 'old.kdbx',
          sourceType: DatabaseSourceType.local,
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ),
      ];
      vaultKdbxService.shouldThrowOnChangeMasterPassword = true;

      await expectLater(
        coordinator.updateDatabaseSettings(
          DatabaseSettingsUpdateRequest(
            currentDatabasePath: oldFile.path,
            fileName: 'renamed.kdbx',
            keyFilePath: keyFile.path,
            biometricProtectionEnabled: true,
            changePassword: true,
            inactivityLockTimeoutSeconds: null,
            currentPassword: 'old-secret',
            newPassword: 'new-secret',
          ),
        ),
        throwsA(isA<Exception>()),
      );

      // `p.join`, not string interpolation: production builds the renamed
      // path with `p.join`, so on Windows it produces a `\` separator while
      // the interpolated literal kept a `/`. The rollback pair being
      // asserted (rename forward, then rename back) is unchanged.
      final renamedPath = p.join(tempDir.path, 'renamed.kdbx');
      expect(oldFile.existsSync(), isTrue);
      expect(File(renamedPath).existsSync(), isFalse);
      expect(syncRepository.moves, [
        (oldFile.path, renamedPath),
        (renamedPath, oldFile.path),
      ]);
      expect(securityRepository.profiles['db-1'], isNull);
      expect(secureDataSource.passwords, isEmpty);
    });

    test('mapping failure rolls database rename back', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'vault_mapping_rollback_',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final oldFile = File('${tempDir.path}/old.kdbx');
      await oldFile.writeAsBytes(const [1]);
      registryRepository.records = [_recordForTest('db-1', oldFile.path)];
      sessionSecretHolder.set('secret');
      syncRepository.failNextMove = true;

      await expectLater(
        coordinator.updateDatabaseSettings(
          DatabaseSettingsUpdateRequest(
            currentDatabasePath: oldFile.path,
            fileName: 'renamed.kdbx',
            keyFilePath: null,
            biometricProtectionEnabled: true,
            changePassword: false,
            inactivityLockTimeoutSeconds: null,
          ),
        ),
        throwsException,
      );

      expect(await oldFile.exists(), isTrue);
      expect(await File('${tempDir.path}/renamed.kdbx').exists(), isFalse);
      expect(registryRepository.records.single.canonicalPath, oldFile.path);
      expect(vaultKdbxService.currentPassword, isNull);
    });

    test('does not remove the last unlock credential', () async {
      const databasePath = '/tmp/key-only.kdbx';
      registryRepository.records = [
        DatabaseRecord(
          databaseId: 'db-key-only',
          canonicalPath: databasePath,
          displayName: 'key-only.kdbx',
          sourceType: DatabaseSourceType.local,
          createdAt: DateTime(2026),
          updatedAt: DateTime(2026),
        ),
      ];
      // spec 014 FR-8: the security profile is the only key-file source.
      securityRepository.profiles['db-key-only'] =
          const DatabaseSecurityProfile(
            databaseId: 'db-key-only',
            keyFilePath: '/tmp/current.key',
          );
      sessionSecretHolder.set('');

      await expectLater(
        coordinator.updateDatabaseSettings(
          const DatabaseSettingsUpdateRequest(
            currentDatabasePath: databasePath,
            fileName: 'key-only.kdbx',
            keyFilePath: null,
            biometricProtectionEnabled: false,
            changePassword: false,
            inactivityLockTimeoutSeconds: null,
          ),
        ),
        throwsException,
      );

      expect(vaultKdbxService.currentPassword, isNull);
      expect(
        securityRepository.profiles['db-key-only']!.keyFilePath,
        '/tmp/current.key',
      );
    });

    test(
      'profile failure rolls back credentials and pending key metadata',
      () async {
        final tempDir = await Directory.systemTemp.createTemp(
          'vault_session_rollback_test_',
        );
        addTearDown(() => tempDir.delete(recursive: true));
        final databasePath = '${tempDir.path}/vault.kdbx';
        final currentKey = '${tempDir.path}/current.key';
        final pendingKey = '${tempDir.path}/pending.key';
        await File(databasePath).writeAsBytes(const [1]);
        await File(currentKey).writeAsBytes(const [2]);
        await File(pendingKey).writeAsBytes(const [3]);
        registryRepository.records = [_recordForTest('db-1', databasePath)];
        securityRepository.profiles['db-1'] = DatabaseSecurityProfile(
          databaseId: 'db-1',
          keyFilePath: currentKey,
          // spec-011 FR-3: rollback must re-establish the keystore entry
          // because this profile had biometric protection enabled.
          biometricProtectionEnabled: true,
        );
        sessionSecretHolder.set('old-secret');
        secureDataSource.passwords['db-1'] = 'old-secret';
        securityRepository.failNextSave = true;

        await expectLater(
          coordinator.updateDatabaseSettings(
            DatabaseSettingsUpdateRequest(
              currentDatabasePath: databasePath,
              fileName: 'vault.kdbx',
              keyFilePath: pendingKey,
              biometricProtectionEnabled: true,
              changePassword: true,
              inactivityLockTimeoutSeconds: 60,
              currentPassword: 'old-secret',
              newPassword: 'new-secret',
            ),
          ),
          throwsException,
        );

        expect(vaultKdbxService.rollbackCount, 1);
        expect(secureDataSource.passwords, {'db-1': 'old-secret'});
        expect(sessionSecretHolder.read(), 'old-secret');
        expect(securityRepository.profiles['db-1']!.keyFilePath, currentKey);
        expect(await File(pendingKey).exists(), isTrue);
      },
    );

    test('secure storage failure rolls back credential transaction', () async {
      const databasePath = '/tmp/vault.kdbx';
      registryRepository.records = [_recordForTest('db-1', databasePath)];
      sessionSecretHolder.set('old-secret');
      secureDataSource.failNextSave = true;

      await expectLater(
        coordinator.updateDatabaseSettings(
          const DatabaseSettingsUpdateRequest(
            currentDatabasePath: databasePath,
            fileName: 'vault.kdbx',
            keyFilePath: null,
            biometricProtectionEnabled: true,
            changePassword: true,
            inactivityLockTimeoutSeconds: null,
            currentPassword: 'old-secret',
            newPassword: 'new-secret',
          ),
        ),
        throwsException,
      );

      expect(vaultKdbxService.rollbackCount, 1);
      // No profile existed before, so the restore leaves no credential
      // behind and re-establishes the old session secret in memory.
      expect(secureDataSource.passwords, isEmpty);
      expect(sessionSecretHolder.read(), 'old-secret');
    });

    test('profile failure reopens with old credentials, not new', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'vault_session_real_rollback_',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final databasePath = '${tempDir.path}/vault.kdbx';
      await _createTestDatabase(databasePath, 'old-secret');
      registryRepository.records = [_recordForTest('db-1', databasePath)];
      sessionSecretHolder.set('old-secret');
      securityRepository.failNextSave = true;
      final realService = VaultKdbxService();
      coordinator = VaultSessionCoordinator(
        databaseFileRepository: FakeDatabaseFileRepository(),
        databaseRenameTransaction: DatabaseRenameTransaction(
          mutex: DatabasePathMutex(),
          syncRepository: syncRepository,
        ),
        sessionSecretHolder: sessionSecretHolder,
        localDataSource: localDataSource,
        databaseRegistryRepository: registryRepository,
        databaseSecurityRepository: securityRepository,
        secureDataSource: secureDataSource,
        databaseSyncRepository: syncRepository,
        vaultKdbxService: realService,
        appleAutofillV2Coordinator: appleAutofillV2Coordinator,
      );

      await expectLater(
        coordinator.updateDatabaseSettings(
          DatabaseSettingsUpdateRequest(
            currentDatabasePath: databasePath,
            fileName: 'vault.kdbx',
            keyFilePath: null,
            biometricProtectionEnabled: true,
            changePassword: true,
            inactivityLockTimeoutSeconds: null,
            currentPassword: 'old-secret',
            newPassword: 'new-secret',
          ),
        ),
        throwsException,
      );

      await expectLater(
        realService.loadVault(
          databasePath: databasePath,
          password: 'old-secret',
        ),
        completes,
      );
      await expectLater(
        realService.loadVault(
          databasePath: databasePath,
          password: 'new-secret',
        ),
        throwsA(anything),
      );
    });

    // spec-006 T3 / constitution VII: master-password changes write a
    // dated local copy before the re-key, kept (never auto-deleted) —
    // distinct from `beginCredentialChange`'s own transient rollback
    // `.bak`, which IS deleted on success (see the `finalizeCount`
    // assertion in the first test above).
    test('updateDatabaseSettings writes a dated pre-rekey backup before '
        'changing the master password', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'vault_session_backup_test_',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final databasePath = '${tempDir.path}/vault.kdbx';
      final originalBytes = await _createTestDatabase(
        databasePath,
        'old-secret',
      );
      registryRepository.records = [_recordForTest('db-1', databasePath)];
      sessionSecretHolder.set('old-secret');
      final realService = VaultKdbxService();
      coordinator = VaultSessionCoordinator(
        databaseFileRepository: FakeDatabaseFileRepository(),
        databaseRenameTransaction: DatabaseRenameTransaction(
          mutex: DatabasePathMutex(),
          syncRepository: syncRepository,
        ),
        sessionSecretHolder: sessionSecretHolder,
        localDataSource: localDataSource,
        databaseRegistryRepository: registryRepository,
        databaseSecurityRepository: securityRepository,
        secureDataSource: secureDataSource,
        databaseSyncRepository: syncRepository,
        vaultKdbxService: realService,
        appleAutofillV2Coordinator: appleAutofillV2Coordinator,
      );

      final result = await coordinator.updateDatabaseSettings(
        DatabaseSettingsUpdateRequest(
          currentDatabasePath: databasePath,
          fileName: 'vault.kdbx',
          keyFilePath: null,
          biometricProtectionEnabled: false,
          changePassword: true,
          inactivityLockTimeoutSeconds: null,
          currentPassword: 'old-secret',
          newPassword: 'new-secret',
        ),
      );
      expect(result.passwordChanged, isTrue);

      // Exactly one dated backup, named
      // `vault.<yyyyMMdd-HHmmss-ffffff>.pre-rekey.kdbx`, sitting next to
      // the (now re-keyed) database — and it still opens with the OLD
      // password, proving it's the pre-change file, not a copy of the
      // new one.
      final backups = tempDir
          .listSync()
          .whereType<File>()
          .where(
            (file) =>
                file.path.contains('.pre-rekey.kdbx') &&
                file.path.contains('vault.'),
          )
          .toList();
      expect(backups, hasLength(1));
      expect(
        RegExp(r'vault\.\d{8}-\d{6}-\d{6}\.pre-rekey\.kdbx$')
            .hasMatch(backups.single.path),
        isTrue,
        reason: 'Backup file name: ${backups.single.path}',
      );
      expect(
        await backups.single.readAsBytes(),
        originalBytes,
        reason: 'The backup must be a copy of the pre-rekey bytes.',
      );

      // The re-keyed database now opens with the NEW password (the
      // backup is a separate, additional file — it does not replace the
      // normal atomic-rekey behaviour already covered above).
      await expectLater(
        realService.loadVault(
          databasePath: databasePath,
          password: 'new-secret',
        ),
        completes,
      );
    });

    test('updateDatabaseSettings does not write a pre-rekey backup when '
        'neither the password nor the key file changes', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'vault_session_no_backup_test_',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final databasePath = '${tempDir.path}/vault.kdbx';
      await File(databasePath).writeAsBytes(const [1, 2, 3]);
      registryRepository.records = [_recordForTest('db-1', databasePath)];
      sessionSecretHolder.set('secret');

      await coordinator.updateDatabaseSettings(
        DatabaseSettingsUpdateRequest(
          currentDatabasePath: databasePath,
          fileName: 'vault.kdbx',
          keyFilePath: null,
          biometricProtectionEnabled: true,
          changePassword: false,
          inactivityLockTimeoutSeconds: 120,
        ),
      );

      final backups = tempDir
          .listSync()
          .whereType<File>()
          .where((file) => file.path.contains('.pre-rekey.'))
          .toList();
      expect(backups, isEmpty);
    });

    test('persisted key path is read from the database profile', () async {
      final shared = p.join(Directory.systemTemp.path, 'shared.key');
      registryRepository.records = [
        _recordForTest('db-1', '/tmp/a.kdbx'),
        _recordForTest('db-2', '/tmp/b.kdbx'),
      ];
      securityRepository.profiles['db-1'] = DatabaseSecurityProfile(
        databaseId: 'db-1',
        keyFilePath: shared,
      );
      securityRepository.profiles['db-2'] = DatabaseSecurityProfile(
        databaseId: 'db-2',
        keyFilePath: shared,
      );

      expect(await coordinator.getPersistedKeyFilePath('/tmp/a.kdbx'), shared);
    });

    test('changeDatabase clears the selected key file and active database '
        'but keeps the stored biometric credential (spec-011)', () async {
      secureDataSource.passwords['db-1'] = 'secret';
      sessionSecretHolder.set('secret');
      registryRepository.activeId = 'db-1';

      await coordinator.changeDatabase(currentDatabasePath: '/tmp/a.kdbx');

      expect(secureDataSource.passwords['db-1'], 'secret');
      expect(sessionSecretHolder.hasSecret, isFalse);
      expect(registryRepository.activeId, isNull);
      expect(appleAutofillV2Coordinator.clearCallCount, 1);
    });

    for (final (clearFails, deselectFails) in [
      (true, false),
      (false, true),
      (true, true),
    ]) {
      test('changeDatabase finishes, then reports what failed: clear '
          '$clearFails, deselect $deselectFails', () async {
        sessionSecretHolder.set('secret');
        registryRepository.activeId = 'db-1';
        if (clearFails) {
          appleAutofillV2Coordinator.clearError =
              const AutofillClearException();
        }
        registryRepository.failSetActive = deselectFails;

        await expectLater(
          coordinator.changeDatabase(currentDatabasePath: '/tmp/a.kdbx'),
          throwsA(
            isA<DatabaseCloseException>()
                .having((e) => e.autofillCleared, 'cleared', !clearFails)
                .having((e) => e.deselected, 'deselected', !deselectFails),
          ),
        );

        expect(sessionSecretHolder.hasSecret, isFalse);
        expect(appleAutofillV2Coordinator.clearCallCount, 1);
        expect(registryRepository.activeId, deselectFails ? 'db-1' : isNull);
      });
    }

    test('lockVault drops the session secret, then reports a failed '
        'clear', () async {
      sessionSecretHolder.set('secret');
      appleAutofillV2Coordinator.clearError = const AutofillClearException();

      await expectLater(
        coordinator.lockVault(currentDatabasePath: '/tmp/a.kdbx'),
        throwsA(isA<AutofillClearException>()),
      );

      expect(sessionSecretHolder.hasSecret, isFalse);
    });

    test('lockVault clears Apple autofill credentials but keeps the stored '
        'biometric credential (spec-011)', () async {
      secureDataSource.passwords['db-1'] = 'secret';
      sessionSecretHolder.set('secret');

      await coordinator.lockVault(currentDatabasePath: '/tmp/a.kdbx');

      expect(secureDataSource.passwords['db-1'], 'secret');
      expect(sessionSecretHolder.hasSecret, isFalse);
      expect(appleAutofillV2Coordinator.clearCallCount, 1);
    });

    test('getInactivityLockTimeoutForPath returns correct timeout when database is registered', () async {
      const databasePath = '/tmp/test.kdbx';
      registryRepository.records = [
        DatabaseRecord(
          databaseId: 'db-1',
          canonicalPath: databasePath,
          displayName: 'test.kdbx',
          sourceType: DatabaseSourceType.local,
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ),
      ];
      securityRepository.profiles['db-1'] = DatabaseSecurityProfile(
        databaseId: 'db-1',
        inactivityLockTimeoutSeconds: 300,
      );

      final result = await coordinator.getInactivityLockTimeoutForPath(
        databasePath: databasePath,
      );

      expect(result, 300);
    });

    test('getInactivityLockTimeoutForPath returns null when database path is empty', () async {
      registryRepository.records = [
        DatabaseRecord(
          databaseId: 'db-1',
          canonicalPath: '/tmp/test.kdbx',
          displayName: 'test.kdbx',
          sourceType: DatabaseSourceType.local,
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ),
      ];

      final result = await coordinator.getInactivityLockTimeoutForPath(
        databasePath: '',
      );

      expect(result, isNull);
    });
  });
}

DatabaseRecord _recordForTest(String id, String path) => DatabaseRecord(
  databaseId: id,
  canonicalPath: path,
  displayName: path.split('/').last,
  sourceType: DatabaseSourceType.local,
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
);

Future<Uint8List> _createTestDatabase(String path, String password) async {
  final file = KdbxFormat().create(
    Credentials.composite(ProtectedValue.fromString(password), null),
    'Test',
  );
  final bytes = await file.save();
  await File(path).writeAsBytes(bytes, flush: true);
  return bytes;
}

class _FakeLocalDataSource implements LocalDataSource {
  String? selectedKeyFilePath;

  @override
  Future<bool> getAutofillPromptSeen() async => false;

  @override
  Future<void> setAutofillPromptSeen(bool seen) async {}
}

class _FakeRegistryRepository implements DatabaseRegistryRepository {
  List<DatabaseRecord> records = [];
  String? activeId;
  bool failSetActive = false;
  bool failNextList = false;

  @override
  Future<DatabaseRecord?> findByHash(String fileHash) async => null;

  @override
  Future<DatabaseRecord?> findBySource({
    required DatabaseSourceType sourceType,
    required String sourceRef,
  }) async => null;

  @override
  Future<String?> getActive() async => activeId;

  @override
  Future<DatabaseRecord?> getById(String databaseId) async {
    return records
        .where((record) => record.databaseId == databaseId)
        .firstOrNull;
  }

  @override
  Future<List<DatabaseRecord>> list() async {
    if (failNextList) {
      failNextList = false;
      throw Exception('registry read failed');
    }
    return records;
  }

  @override
  Future<void> remove(String databaseId) async {
    records = records
        .where((record) => record.databaseId != databaseId)
        .toList();
  }

  @override
  Future<void> setActive(String? databaseId) async {
    if (failSetActive) throw Exception('registry write failed');
    activeId = databaseId;
  }

  @override
  Future<void> upsert(DatabaseRecord record) async {
    records = [
      ...records.where((item) => item.databaseId != record.databaseId),
      record,
    ];
  }
}

class _FakeSecurityRepository implements DatabaseSecurityRepository {
  final Map<String, DatabaseSecurityProfile> profiles = {};
  bool failNextSave = false;
  Future<void> Function()? onNextSave;

  @override
  Future<DatabaseSecurityProfile?> getProfile(String databaseId) async {
    return profiles[databaseId];
  }

  @override
  Future<void> removeProfile(String databaseId) async {
    profiles.remove(databaseId);
  }

  @override
  Future<void> saveProfile(DatabaseSecurityProfile profile) async {
    final hook = onNextSave;
    onNextSave = null;
    await hook?.call();
    if (failNextSave) {
      failNextSave = false;
      throw Exception('Profile write failed.');
    }
    profiles[profile.databaseId] = profile;
  }
}

class _FakeSecureDataSource implements SecureDataSource {
  final Map<String, String> metadataEntries = {};

  @override
  Future<String?> readMetadataKey() async =>
      metadataEntries['METADATA_ENCRYPTION_KEY'];

  @override
  Future<String> createMetadataKey() async {
    // Deterministic non-secret test key, built at runtime so secret
    // scanners never see a base64-looking literal.
    final key = base64Encode(List<int>.generate(32, (i) => i));
    metadataEntries['METADATA_ENCRYPTION_KEY'] = key;
    return key;
  }

  @override
  Future<void> deleteLegacyMasterPassword() async {}

  /// spec-011 FR-4: one entry per database id.
  final Map<String, String> passwords = {};
  bool failNextSave = false;
  bool clearFails = false;
  int saves = 0;
  Future<void> Function()? onNextClear;
  Future<void> Function()? onNextSave;

  @override
  Future<void> clearMasterPassword(String databaseId) async {
    if (clearFails) throw Exception('denied');
    final hook = onNextClear;
    onNextClear = null;
    await hook?.call();
    passwords.remove(databaseId);
  }

  @override
  Future<String?> getMasterPassword(String databaseId) async =>
      passwords[databaseId];

  @override
  Future<void> saveMasterPassword(String databaseId, String password) async {
    saves++;
    final hook = onNextSave;
    onNextSave = null;
    await hook?.call();
    if (failNextSave) {
      failNextSave = false;
      throw Exception('Secure storage write failed.');
    }
    passwords[databaseId] = password;
  }
}

class _FakeVaultKdbxService extends VaultKdbxService {
  bool shouldThrowOnChangeMasterPassword = false;
  Future<void> Function()? onChange;
  String? currentKeyFilePath;
  String? newKeyFilePath;
  String? currentPassword;
  String? newPassword;
  int rollbackCount = 0;
  int finalizeCount = 0;

  @override
  Future<KdbxCredentialChange> beginCredentialChange({
    required String databasePath,
    required String currentPassword,
    String? currentKeyFilePath,
    required String newPassword,
    String? newKeyFilePath,
  }) async {
    await onChange?.call();
    if (shouldThrowOnChangeMasterPassword) {
      throw Exception('Unable to change password.');
    }
    this.currentKeyFilePath = currentKeyFilePath;
    this.newKeyFilePath = newKeyFilePath;
    this.currentPassword = currentPassword;
    this.newPassword = newPassword;
    return KdbxCredentialChange(
      writtenHash: '',
      databasePath: databasePath,
      backupPath: '$databasePath.test-backup',
    );
  }

  @override
  Future<void> finalizeCredentialChange(KdbxCredentialChange change) async {
    finalizeCount += 1;
  }

  @override
  Future<bool> rollbackCredentialChange(KdbxCredentialChange change) async {
    rollbackCount += 1;
    return true;
  }
}

class _FakeAppleAutofillV2Coordinator
    implements AppleAutofillV2CoordinatorContract {
  Completer<void>? clearGate;
  int clearCallCount = 0;
  int publishCallCount = 0;
  Object? clearError;

  /// The vault whose credentials AutoFill currently offers.
  String? published;

  @override
  Future<void> clearCredentials({String? databasePath}) async {
    await clearGate?.future;
    clearCallCount += 1;
    published = null;
    final error = clearError;
    if (error != null) throw error;
  }

  @override
  Future<void> clearPendingAssociations({List<String>? ids}) async {}

  @override
  Future<void> publishVault({
    required String databasePath,
    required List<VaultEntry> entries,
  }) async {
    published = databasePath;
    publishCallCount += 1;
  }

  @override
  Future<List<AppleAutofillV2PendingAssociation>> readPendingAssociations({
    String? databasePath,
  }) async {
    return const [];
  }
}

class _GatedMerge implements SyncMergeCoordinator {
  final release = Completer<void>();

  @override
  Future<void> invalidate(MergeDatabaseId databaseId) => release.future;

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _HangingMerge implements SyncMergeCoordinator {
  @override
  Future<void> invalidate(MergeDatabaseId databaseId) =>
      Completer<void>().future;

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _FakeSyncRepository implements DatabaseSyncRepository {
  @override
  Set<String> get availableProviderIds => const {'google_drive'};

  @override
  Future<void> cancelConnect({required String providerId}) async {}

  String? movedFrom;
  String? movedTo;
  final List<(String, String)> moves = [];
  bool failNextMove = false;

  @override
  Future<void> connect({required String providerId}) async {}

  @override
  Future<void> disconnect({required String providerId}) async {}

  @override
  Future<Uint8List> downloadRemoteFile(
    String fileId, {
    required String providerId,
  }) async {
    throw UnimplementedError();
  }

  @override
  Future<DatabaseSyncMapping?> getMapping(String databasePath) async => null;

  @override
  Future<List<DatabaseSyncMapping>> getAllMappings() async => const [];

  @override
  Future<bool> isConnected({required String providerId}) async => false;

  @override
  Future<DatabaseSyncMapping> linkDatabaseToRemote({
    required String databasePath,
    required String providerId,
    String? remoteFileId,
    String? remoteFileName,
  }) async {
    throw UnimplementedError();
  }

  @override
  Future<List<RemoteFile>> listRemoteFiles({
    required String providerId,
    String? query,
  }) async {
    return const [];
  }

  @override
  Future<DatabaseSyncMappingPathMove> moveMappingPath({
    required String fromDatabasePath,
    required String toDatabasePath,
  }) async {
    if (failNextMove) {
      failNextMove = false;
      throw Exception('Mapping move failed.');
    }
    movedFrom = fromDatabasePath;
    movedTo = toDatabasePath;
    moves.add((fromDatabasePath, toDatabasePath));
    return DatabaseSyncMappingPathMove(
      fromDatabasePath: fromDatabasePath,
      toDatabasePath: toDatabasePath,
      sourceBefore: null,
      destinationBefore: null,
    );
  }

  @override
  Future<void> restoreMappingPathMove(DatabaseSyncMappingPathMove move) async {}

  @override
  Future<void> setDownloadedBaseline(
    String databasePath,
    Uint8List bytes,
  ) async {}

  @override
  Future<void> removeMapping(String databasePath) async {}

  @override
  Future<void> setAutoSync(String databasePath, bool enabled) async {}

  @override
  Future<SyncNowResult> syncNow(
    String databasePath, {
    SyncConflictResolution? resolution,
    SyncConflict? shownConflict,
  }) async {
    return const SyncNowSuccess();
  }

  @override
  Future<StorageAccountSummary> getConnectedAccount({
    required String providerId,
  }) async => const StorageAccountSummary(displayLabel: 'Google Drive account');
}
