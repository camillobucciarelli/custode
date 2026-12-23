import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:loggy/loggy.dart';
import 'package:password_manager/features/password_manager/data/datasources/dropbox_token_data_source.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_oauth_pkce_service.dart';
import 'package:password_manager/features/password_manager/data/services/dropbox_desktop_auth_service.dart';
import 'package:password_manager/features/password_manager/domain/models/cloud_storage_error.dart';

/// Issue #296 T014: the real loopback flow and token storage, with a fake
/// browser, token endpoint and secure store. Every secret contains [_secret],
/// which no log may show.
const _secret = 'SENTINEL';
const _googleKey = 'GOOGLE_DESKTOP_CREDENTIALS_JSON';
const _dropboxKey = 'DROPBOX_CREDENTIALS_JSON';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // The binding blocks real HTTP; the loopback callback needs it.
  HttpOverrides.global = null;

  const storage = FlutterSecureStorage();
  final logs = _Logs();
  late List<http.Request> requests;
  late FutureOr<http.Response> Function(http.Request) server;
  late List<Uri> opened;
  late void Function(Uri authUri) browser;
  late List<int> ports;

  Future<String?> stored() => storage.read(key: _dropboxKey);

  String session(String name, {bool expired = false}) => DesktopOAuthTokenSet(
    accessToken: '$_secret-access-$name',
    refreshToken: '$_secret-refresh-$name',
    expiresAt: DateTime.now().add(Duration(hours: expired ? -1 : 1)),
  ).toJson();

  void seed(String json) => FlutterSecureStorage.setMockInitialValues({
    _googleKey: 'google-session',
    _dropboxKey: json,
  });

  DropboxDesktopAuthService service({
    String appKey = 'appkey',
    bool isDesktop = true,
    Duration callbackTimeout = const Duration(seconds: 20),
  }) {
    final client = MockClient((request) async {
      requests.add(request);
      return server(request);
    });
    return DropboxDesktopAuthService(
      tokens: DropboxTokenDataSource(secureStorage: storage),
      oauth: DesktopOAuthPkceService(
        httpClient: client,
        provider: DesktopOAuthProvider.dropbox(ports: ports),
        callbackTimeout: callbackTimeout,
      ),
      httpClient: client,
      appKey: appKey,
      isDesktopOverride: isDesktop,
    );
  }

  /// The browser coming back to the redirect URI with [answer].
  void callBack(Uri authUri, Map<String, String> answer) => http
      .get(
        Uri.parse(authUri.queryParameters['redirect_uri']!)
            .replace(queryParameters: answer),
      )
      .ignore();

  void approve(Uri authUri) => callBack(authUri, {
    'code': '$_secret-code',
    'state': authUri.queryParameters['state']!,
  });

  http.Response issued(String name, {bool withRefreshToken = false}) =>
      http.Response(
        jsonEncode({
          'access_token': '$_secret-access-$name',
          'expires_in': 14400,
          'token_type': 'bearer',
          if (withRefreshToken) 'refresh_token': '$_secret-refresh-$name',
          'account_id': 'dbid:$_secret',
        }),
        200,
      );

  Matcher fails(CloudStorageErrorCode code) =>
      throwsA(isA<CloudStorageException>().having((e) => e.code, 'code', code));

  Future<void> expectPortsFree() async {
    for (final port in ports) {
      final socket = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        port,
      );
      await socket.close();
    }
  }

  setUp(() async {
    Loggy.initLoggy(logPrinter: logs);
    logs.lines.clear();
    requests = [];
    opened = [];
    browser = approve;
    server = (_) => issued('new', withRefreshToken: true);
    // Free ports, so that a running Custode cannot fail these tests.
    final sockets = [
      for (var i = 0; i < 2; i++)
        await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    ];
    ports = [for (final socket in sockets) socket.port];
    for (final socket in sockets) {
      await socket.close();
    }
    FlutterSecureStorage.setMockInitialValues({_googleKey: 'google-session'});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/url_launcher'),
          (call) async {
            opened.add(Uri.parse((call.arguments as Map)['url'] as String));
            browser(opened.last);
            return true;
          },
        );
  });

  tearDown(() async {
    expect(await storage.read(key: _googleKey), 'google-session');
    expect(logs.lines.join('\n'), isNot(contains(_secret)));
  });

  test('the ports and path are the registered ones', () {
    const dropbox = DesktopOAuthProvider.dropbox();
    expect(
      dropbox.ports.map(
        (port) => 'http://${dropbox.redirectHost}:$port${dropbox.redirectPath}',
      ),
      [
        'http://localhost:17853/callback',
        'http://localhost:22853/callback',
        'http://localhost:27853/callback',
      ],
    );
  });

  group('connect', () {
    test('signs in with PKCE, offline access and no secret', () async {
      final auth = service();

      await auth.connect();

      final query = opened.single.queryParameters;
      final verifier = requests.single.bodyFields['code_verifier']!;
      final redirectUri = 'http://localhost:${ports.first}/callback';
      expect(
        '${opened.single}',
        startsWith('https://www.dropbox.com/oauth2/authorize?'),
      );
      expect(query, {
        'client_id': 'appkey',
        'redirect_uri': redirectUri,
        'response_type': 'code',
        'scope':
            'account_info.read files.metadata.read '
            'files.content.read files.content.write',
        'state': query['state'],
        'token_access_type': 'offline',
        'code_challenge': base64Url
            .encode(sha256.convert(ascii.encode(verifier)).bytes)
            .replaceAll('=', ''),
        'code_challenge_method': 'S256',
      });
      expect(
        '${requests.single.url}',
        'https://api.dropboxapi.com/oauth2/token',
      );
      expect(requests.single.bodyFields, {
        'client_id': 'appkey',
        'code': '$_secret-code',
        'grant_type': 'authorization_code',
        'redirect_uri': redirectUri,
        'code_verifier': verifier,
      });
      expect(await auth.isConnected(), isTrue);
      expect(await auth.getValidAccessToken(), '$_secret-access-new');
      expect(requests, hasLength(1));
      await expectPortsFree();
    });

    test('concurrent calls share one sign-in', () async {
      final auth = service();
      await Future.wait([auth.connect(), auth.connect()]);
      expect(opened, hasLength(1));
    });

    test('another call opens the waiting page again', () async {
      final auth = service();
      final shown = Completer<void>();
      browser = (_) => shown.complete();
      final first = auth.connect();
      await shown.future;
      await pumpEventQueue();

      browser = approve;
      await Future.wait([first, auth.connect()]);
      expect(opened, hasLength(2));
      expect(opened.last, opened.first);
      expect(requests, hasLength(1));
    });

    test('a page that cannot open again leaves the sign-in waiting', () async {
      final auth = service();
      final shown = Completer<void>();
      browser = (_) => shown.complete();
      final first = auth.connect();
      await shown.future;
      await pumpEventQueue();

      browser = (_) => throw StateError('no browser');
      await expectLater(auth.connect(), throwsA(anything));
      browser = approve;
      await Future.wait([first, auth.connect()]);
      expect(opened.last, opened.first);
      expect(await auth.isConnected(), isTrue);
    });

    test('an explicit cancel ends the wait and allows a new sign-in', () async {
      final auth = service();
      await auth.cancelSignIn();
      browser = (_) => unawaited(auth.cancelSignIn());

      await expectLater(auth.connect(), fails(CloudStorageErrorCode.cancelled));
      expect(requests, isEmpty);
      await expectPortsFree();

      browser = approve;
      await auth.connect();
      await auth.cancelSignIn();
      expect(await auth.isConnected(), isTrue);
    });

    test('a busy port moves on to the next', () async {
      final busy = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        ports.first,
      );
      addTearDown(busy.close);

      await service().connect();

      expect(
        opened.single.queryParameters['redirect_uri'],
        'http://localhost:${ports.last}/callback',
      );
    });

    test('a port another process holds only on ::1 is busy too', () async {
      final ServerSocket busy;
      try {
        busy = await ServerSocket.bind(
          InternetAddress.loopbackIPv6,
          ports.first,
        );
      } on SocketException {
        markTestSkipped('no IPv6 on this machine');
        return;
      }
      addTearDown(busy.close);

      await service().connect();

      expect(
        opened.single.queryParameters['redirect_uri'],
        'http://localhost:${ports.last}/callback',
      );
    });

    test('all ports busy is its own error, before any browser opens', () async {
      for (final port in ports) {
        final busy = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          port,
        );
        addTearDown(busy.close);
      }

      await expectLater(
        service().connect(),
        fails(CloudStorageErrorCode.signInPortsBusy),
      );
      expect(opened, isEmpty);
    });

    // Every failure leaves the working session alone and closes the ports.
    final failures =
        <String, (CloudStorageErrorCode, void Function(), Duration?)>{
          'a wrong state': (
            CloudStorageErrorCode.authenticationFailed,
            () =>
                browser = (uri) =>
                    callBack(uri, {'code': '$_secret-code', 'state': 'forged'}),
            null,
          ),
          'a missing state': (
            CloudStorageErrorCode.authenticationFailed,
            () => browser = (uri) => callBack(uri, {'code': '$_secret-code'}),
            null,
          ),
          'denied consent': (
            CloudStorageErrorCode.cancelled,
            () => browser = (uri) => callBack(uri, {
              'error': 'access_denied',
              'state': uri.queryParameters['state']!,
            }),
            null,
          ),
          'an error with markup and a secret': (
            CloudStorageErrorCode.authenticationFailed,
            () =>
                browser = (uri) =>
                    callBack(uri, {'error': '<script>$_secret</script>'}),
            null,
          ),
          'no answer from the browser': (
            CloudStorageErrorCode.timeout,
            () => browser = (_) {},
            const Duration(milliseconds: 50),
          ),
          'a refused code': (
            CloudStorageErrorCode.authenticationFailed,
            () =>
                server = (_) => http.Response('{"error":"invalid_grant"}', 400),
            null,
          ),
          'a server failure during the exchange': (
            CloudStorageErrorCode.serverFailure,
            () => server = (_) => http.Response(_secret, 503),
            null,
          ),
        };
    failures.forEach((name, failure) {
      final (code, arrange, timeout) = failure;
      test('$name fails and keeps the current session', () async {
        final before = session('old');
        seed(before);
        arrange();

        await expectLater(
          service(callbackTimeout: timeout ?? const Duration(seconds: 20))
              .connect(),
          fails(code),
        );

        expect(await stored(), before);
        await expectPortsFree();
      });
    });
  });

  group('refresh', () {
    test('keeps the refresh token, which Dropbox does not resend', () async {
      seed(session('old', expired: true));

      expect(await service().getValidAccessToken(), '$_secret-access-new');

      expect(requests.single.bodyFields, {
        'client_id': 'appkey',
        'grant_type': 'refresh_token',
        'refresh_token': '$_secret-refresh-old',
      });
      final after = DesktopOAuthTokenSet.fromJson((await stored())!);
      expect(after.accessToken, '$_secret-access-new');
      expect(after.refreshToken, '$_secret-refresh-old');
    });

    test('concurrent callers share one request', () async {
      seed(session('old'));
      final auth = service();

      final tokens = await Future.wait([
        for (var i = 0; i < 3; i++)
          auth.getValidAccessToken(forceRefresh: true),
      ]);

      expect(tokens.toSet(), {'$_secret-access-new'});
      expect(requests, hasLength(1));
    });

    // Dropbox may append a message to the code, as seen live on
    // `invalid_client: Invalid client_id`.
    for (final error in ['invalid_grant', 'invalid_grant: token $_secret']) {
      test('"${error.split(' ').first}" ends the session', () async {
        seed(session('old', expired: true));
        server = (_) => http.Response(jsonEncode({'error': error}), 400);
        final auth = service();

        await expectLater(
          auth.getValidAccessToken(),
          fails(CloudStorageErrorCode.authorizationRequired),
        );
        expect(await auth.isConnected(), isFalse);
      });
    }

    final temporary = <String, (http.Response Function(), Matcher)>{
      'a 500': (
        () => http.Response('{"error":"invalid_grant"}', 500),
        fails(CloudStorageErrorCode.serverFailure),
      ),
      'a 429': (
        () => http.Response('', 429),
        fails(CloudStorageErrorCode.rateLimited),
      ),
      'a wrong app key': (
        () => http.Response('{"error":"invalid_client: Invalid"}', 400),
        fails(CloudStorageErrorCode.authenticationFailed),
      ),
      // Typed by DropboxStorageProvider.
      'no network': (
        () => throw const SocketException('offline'),
        throwsA(isA<SocketException>()),
      ),
    };
    temporary.forEach((name, failure) {
      test('$name keeps the session', () async {
        final before = session('old', expired: true);
        seed(before);
        server = (_) => failure.$1();

        await expectLater(service().getValidAccessToken(), failure.$2);

        expect(await stored(), before);
      });
    });

    test('a refresh that lands after a new sign-in is dropped', () async {
      seed(session('old', expired: true));
      final late = Completer<http.Response>();
      server = (request) => request.bodyFields['grant_type'] == 'refresh_token'
          ? late.future
          : issued('second', withRefreshToken: true);
      final auth = service();

      final pending = auth.getValidAccessToken();
      await auth.connect();
      late.complete(http.Response('{"error":"invalid_grant"}', 400));

      expect(await pending, '$_secret-access-second');
      expect(await stored(), contains('$_secret-refresh-second'));
    });
  });

  group('disconnect', () {
    test('revokes, then clears the tokens', () async {
      seed(session('old'));
      String? storedDuringRevoke;
      server = (_) async {
        storedDuringRevoke = await stored();
        return http.Response('', 200);
      };
      final auth = service();

      await auth.disconnect();

      final request = requests.single;
      expect(
        '${request.method} ${request.url}',
        'POST https://api.dropboxapi.com/2/auth/token/revoke',
      );
      expect(request.headers['Authorization'], 'Bearer $_secret-access-old');
      expect(request.body, isEmpty);
      expect(storedDuringRevoke, isNotNull);
      expect(await auth.isConnected(), isFalse);
    });

    test('refreshes a refused token, or the grant would survive', () async {
      seed(session('old'));
      server = (request) => switch (request.headers['Authorization']) {
        null => issued('new'),
        'Bearer $_secret-access-new' => http.Response('', 200),
        _ => http.Response('', 401),
      };

      await service().disconnect();

      expect(requests.map((r) => r.url.path), [
        '/2/auth/token/revoke',
        '/oauth2/token',
        '/2/auth/token/revoke',
      ]);
      expect(await stored(), isNull);
    });

    for (final expired in [false, true]) {
      test('clears the tokens offline (expired: $expired)', () async {
        seed(session('old', expired: expired));
        server = (_) => throw const SocketException('offline $_secret');

        await service().disconnect();

        expect(await stored(), isNull);
      });
    }

    test('without a session asks Dropbox nothing', () async {
      await service().disconnect();
      expect(requests, isEmpty);
    });
  });

  test('a build without the app key fails typed and opens nothing', () async {
    final auth = service(appKey: '');
    await expectLater(
      auth.connect(),
      fails(CloudStorageErrorCode.authenticationFailed),
    );
    expect(await auth.isConnected(), isFalse);
    expect(opened, isEmpty);
  });

  test('mobile is refused until T015', () async {
    final auth = service(isDesktop: false);
    for (final call in [auth.connect, auth.getValidAccessToken]) {
      await expectLater(
        call(),
        fails(CloudStorageErrorCode.unsupportedProvider),
      );
    }
    expect(await auth.isConnected(), isFalse);
    expect(opened, isEmpty);
  });
}

class _Logs extends LoggyPrinter {
  final lines = <String>[];

  @override
  void onLog(LogRecord record) => lines.add('$record ${record.error}');
}
