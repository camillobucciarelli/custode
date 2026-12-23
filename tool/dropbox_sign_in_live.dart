// Hand-run live check for issue #296, task T014: the shipped Dropbox sign-in,
// token refresh, revocation and storage adapter against the real service.
// Never part of CI: it needs a network and a person to sign in. It runs under
// `flutter test` because that code needs the Flutter libraries. From the
// repository root, on macOS:
//
//   fvm flutter test tool/dropbox_sign_in_live.dart \
//     --dart-define-from-file=<path to .env.dart.define.json>
//
// Only two things are replaced: the plugin that opens the browser (by `open`)
// and the secure storage (by memory). It creates one uniquely named file,
// changes and deletes only that one, and never prints a token or account data.
//
// Terminal text is Italian, like tool/dropbox_live_probe.dart.

import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:kdbx/kdbx.dart';
import 'package:password_manager/features/password_manager/data/datasources/dropbox_token_data_source.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_oauth_pkce_service.dart';
import 'package:password_manager/features/password_manager/data/services/dropbox_api_service.dart';
import 'package:password_manager/features/password_manager/data/services/dropbox_desktop_auth_service.dart';
import 'package:password_manager/features/password_manager/data/services/dropbox_storage_provider.dart';
import 'package:password_manager/features/password_manager/domain/models/cloud_storage_error.dart';
import 'package:password_manager/features/password_manager/domain/models/remote_file.dart';

void main() {
  test('Dropbox dal vivo', _run, timeout: const Timeout(Duration(minutes: 10)));
}

Future<void> _run() async {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/url_launcher'),
        (call) async {
          final url = (call.arguments as Map)['url'] as String;
          return (await Process.run('open', [url])).exitCode == 0;
        },
      );

  final client = http.Client();
  final tokens = _MemoryTokens();
  final auth = DropboxDesktopAuthService(
    tokens: tokens,
    oauth: DesktopOAuthPkceService(
      httpClient: client,
      provider: const DesktopOAuthProvider.dropbox(),
    ),
    httpClient: client,
  );
  final dropbox = DropboxStorageProvider(
    authService: auth,
    apiService: DropboxApiService(authService: auth, httpClient: client),
  );
  final name =
      'custode-check-${DateTime.now().millisecondsSinceEpoch}'
      '-${Random.secure().nextInt(1 << 32)}.kdbx';
  var mayExist = false;
  RemoteFile? file;
  var step = 'accesso';

  void check(bool ok) {
    if (!ok) throw const _CheckFailed();
  }

  void done() => _say('OK  $step');

  try {
    _say('Si apre il browser: accedi a Dropbox e autorizza (3 minuti).');
    await dropbox.connect();
    check(await dropbox.isConnected());
    done();

    step = 'account ed elenco dei file';
    await dropbox.getConnectedAccount();
    final before = await dropbox.listKdbxFiles();
    check(before.every((other) => other.name != name));
    done();

    step = 'creazione e rilettura di $name';
    final first = await _newVault();
    mayExist = true;
    final created = file = await dropbox.createFile(name: name, bytes: first);
    check(_same(await dropbox.downloadFile(created.id), first));
    done();

    step = 'aggiornamento sulla revisione letta';
    final second = await _newVault();
    final updated = file = await dropbox.updateFile(
      remoteFileId: created.id,
      bytes: second,
      expectedRevision: created.revision,
    );
    check(updated.id == created.id && updated.revision != created.revision);
    check(_same(await dropbox.downloadFile(created.id), second));
    done();

    step = 'rifiuto di una revisione vecchia';
    check(
      await _fails(
        CloudStorageErrorCode.conflict,
        () => dropbox.updateFile(
          remoteFileId: created.id,
          bytes: first,
          expectedRevision: created.revision,
        ),
      ),
    );
    done();

    step = 'rinnovo del token';
    final oldToken = await auth.getValidAccessToken();
    check(await auth.getValidAccessToken(forceRefresh: true) != oldToken);
    await dropbox.getFileMetadata(created.id);
    done();

    step = 'cancellazione del file di prova';
    check(await _delete(client, auth, updated));
    mayExist = false;
    done();

    step = 'revoca';
    final session = (await tokens.read())!;
    await dropbox.disconnect();
    check(!await dropbox.isConnected());
    // Put back, the revoked session must be refused and cleared again.
    await tokens.save(session);
    check(
      await _fails(
        CloudStorageErrorCode.authorizationRequired,
        () => auth.getValidAccessToken(forceRefresh: true),
      ),
    );
    check(!await dropbox.isConnected());
    done();

    _say('Tutte le prove superate.');
  } catch (error) {
    // CloudStorageException prints only its code; of the rest, only the type.
    final reason = error is CloudStorageException ? error : error.runtimeType;
    _say('FALLITO: $step ($reason).');
    fail('prova non superata');
  } finally {
    if (mayExist) {
      final own = file;
      if (own == null || !await _delete(client, auth, own)) {
        _say(
          'ATTENZIONE: se esiste, cancella a mano il file $name '
          "nella cartella dell'app su Dropbox.",
        );
      }
    }
    if (await dropbox.isConnected()) {
      await dropbox.disconnect();
      _say(
        "Revoca tentata: se serve, scollega l'app dalle impostazioni di "
        'Dropbox (App connesse).',
      );
    }
    client.close();
  }
}

/// The adapter has no delete. `parent_rev` refuses a file changed meanwhile.
Future<bool> _delete(
  http.Client client,
  DropboxDesktopAuthService auth,
  RemoteFile file,
) async {
  try {
    final response = await client.post(
      Uri.https('api.dropboxapi.com', '/2/files/delete_v2'),
      headers: {
        'Authorization': 'Bearer ${await auth.getValidAccessToken()}',
        'Content-Type': 'application/json',
      },
      body: '{"path":"/${file.name}","parent_rev":"${file.revision}"}',
    );
    return response.statusCode == 200;
  } catch (_) {
    return false;
  }
}

Future<bool> _fails(
  CloudStorageErrorCode code,
  Future<Object?> Function() call,
) async {
  try {
    await call();
    return false;
  } on CloudStorageException catch (error) {
    return error.code == code;
  }
}

bool _same(Uint8List a, Uint8List b) => listEquals(a, b);

/// A valid, empty vault; its random salts make every one different.
Future<Uint8List> _newVault() async => Uint8List.fromList(
  await KdbxFormat()
      .create(Credentials(ProtectedValue.fromString('synthetic')), 'Synthetic')
      .save(),
);

void _say(String line) => stdout.writeln(line);

class _MemoryTokens implements DropboxTokenDataSource {
  String? _json;

  @override
  Future<void> save(String json) async => _json = json;

  @override
  Future<String?> read() async => _json;

  @override
  Future<void> clear() async => _json = null;
}

class _CheckFailed implements Exception {
  const _CheckFailed();
}
