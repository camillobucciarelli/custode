import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:loggy/loggy.dart';
import 'package:password_manager/features/password_manager/data/datasources/dropbox_token_data_source.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_oauth_pkce_service.dart';
import 'package:password_manager/features/password_manager/data/services/dropbox_mobile_auth_service.dart';
import 'package:password_manager/features/password_manager/domain/models/cloud_storage_error.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/otpauth_deep_link_coordinator.dart';

/// Issue #296 T015, with a fake browser, native queue, token endpoint and
/// secure store. Time is the fake clock of `testWidgets`. Every secret contains
/// [_secret], which no log may show.
const _secret = 'SENTINEL';
const _pendingKey = 'DROPBOX_PENDING_SIGN_IN_JSON';
const _channelName = 'dev.camillobucciarelli.kdbxKeyVault/dropbox_sign_in';
const _otpChannelName = 'dev.camillobucciarelli.kdbxKeyVault/otpauth_deep_link';
const _timeout = Duration(minutes: 10);

void main() {
  const storage = FlutterSecureStorage();
  final logs = _Logs();
  late List<http.Request> requests;
  late FutureOr<http.Response> Function(http.Request) server;
  late List<Uri> opened;
  late bool browserOpens;
  late List<String> nativeQueue;

  TestDefaultBinaryMessenger messenger() =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  /// One process: a second instance is the app after the system killed it.
  DropboxMobileAuthService process({
    String appKey = 'appkey',
    bool isMobile = true,
  }) {
    final client = MockClient((request) async {
      requests.add(request);
      return server(request);
    });
    return DropboxMobileAuthService(
      tokens: DropboxTokenDataSource(secureStorage: storage),
      pendingSignIn: DropboxTokenDataSource.pendingSignIn(
        secureStorage: storage,
      ),
      oauth: DesktopOAuthPkceService(
        httpClient: client,
        provider: const DesktopOAuthProvider.dropbox(),
      ),
      httpClient: client,
      appKey: appKey,
      isMobileOverride: isMobile,
    );
  }

  /// Not awaited: Dart answers only when it is done with the callback.
  void announceCallback() => unawaited(
    messenger().handlePlatformMessage(
      _channelName,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('callbackReceived'),
      ),
      (_) {},
    ),
  );

  /// The native side: queue the URL, then call Dart without it.
  Future<void> deliver(WidgetTester tester, String url) async {
    nativeQueue.add(url);
    announceCallback();
    await tester.pump();
  }

  String callback(Map<String, String> query) =>
      Uri.parse('db-appkey://2/token')
          .replace(queryParameters: query)
          .toString();

  String approved([int attempt = 0]) => callback({
    'code': '$_secret-code',
    'state': opened[attempt].queryParameters['state']!,
  });

  void toBackground(WidgetTester tester) => [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
  ].forEach(tester.binding.handleAppLifecycleStateChanged);

  void toForeground(WidgetTester tester) => [
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ].forEach(tester.binding.handleAppLifecycleStateChanged);

  Future<String?> pending() => storage.read(key: _pendingKey);

  /// Starts a sign-in and leaves the app for the browser. The result is `ok`
  /// or the error.
  Future<List<Object>> leaveForBrowser(
    WidgetTester tester,
    DropboxMobileAuthService auth,
  ) async {
    final result = <Object>[];
    unawaited(
      auth.connect().then((_) => result.add('ok'), onError: result.add),
    );
    await tester.pump();
    expect(opened, isNotEmpty);
    toBackground(tester);
    return result;
  }

  Matcher failed(CloudStorageErrorCode code) => equals([
    isA<CloudStorageException>().having((e) => e.code, 'code', code),
  ]);

  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    Loggy.initLoggy(logPrinter: logs);
    logs.lines.clear();
    requests = [];
    opened = [];
    browserOpens = true;
    nativeQueue = [];
    server = (_) => http.Response(
      jsonEncode({
        'access_token': '$_secret-access',
        'refresh_token': '$_secret-refresh',
        'expires_in': 14400,
      }),
      200,
    );
    FlutterSecureStorage.setMockInitialValues({});
    messenger()
      ..setMockMethodCallHandler(const MethodChannel(_channelName), (
        call,
      ) async {
        final urls = nativeQueue;
        nativeQueue = [];
        return urls;
      })
      ..setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/url_launcher'),
        (call) async {
          opened.add(Uri.parse((call.arguments as Map)['url'] as String));
          return browserOpens;
        },
      );
  });

  tearDown(() => expect(logs.lines.join('\n'), isNot(contains(_secret))));

  testWidgets('a warm app signs in with the registered redirect URI', (
    tester,
  ) async {
    final auth = process();
    final result = await leaveForBrowser(tester, auth);
    final query = opened.single.queryParameters;
    expect(query['redirect_uri'], 'db-appkey://2/token');
    expect(query['token_access_type'], 'offline');
    expect(query['code_challenge_method'], 'S256');

    await deliver(tester, approved());
    toForeground(tester);
    await tester.pump(_timeout);

    expect(result, ['ok']);
    expect(requests.single.bodyFields, {
      'client_id': 'appkey',
      'code': '$_secret-code',
      'grant_type': 'authorization_code',
      'redirect_uri': 'db-appkey://2/token',
      'code_verifier': requests.single.bodyFields['code_verifier'],
    });
    expect(await auth.getValidAccessToken(), '$_secret-access');
    expect(await pending(), isNull);
  });

  testWidgets('a callback that starts the app completes the sign-in', (
    tester,
  ) async {
    await leaveForBrowser(tester, process());
    nativeQueue.add(approved());

    final restarted = process()..listenForCallbacks();
    await tester.pump();

    expect(await restarted.isConnected(), isTrue);
    expect(requests, hasLength(1));
    expect(await pending(), isNull);
    await tester.pump(_timeout);
  });

  testWidgets('a callback that finds the app restarted completes it too', (
    tester,
  ) async {
    await leaveForBrowser(tester, process());
    final restarted = process()..listenForCallbacks();
    await tester.pump();
    expect(await restarted.isConnected(), isFalse);

    await deliver(tester, approved());

    expect(await restarted.isConnected(), isTrue);
    await tester.pump(_timeout);
  });

  testWidgets('a callback delivered twice is used once', (tester) async {
    final result = await leaveForBrowser(tester, process());

    nativeQueue.add(approved());
    await deliver(tester, approved());
    await deliver(tester, approved());

    expect(result, ['ok']);
    expect(requests, hasLength(1));
  });

  testWidgets('two deliveries at the same instant are used once', (
    tester,
  ) async {
    final result = await leaveForBrowser(tester, process());
    messenger().setMockMethodCallHandler(
      const MethodChannel(_channelName),
      (_) async => [approved()],
    );

    announceCallback();
    announceCallback();
    await tester.pump();

    expect(result, ['ok']);
    expect(requests, hasLength(1));
  });

  testWidgets('a native failure does not log its message', (tester) async {
    messenger().setMockMethodCallHandler(
      const MethodChannel(_channelName),
      (_) => throw PlatformException(code: 'x', message: _secret),
    );

    process().listenForCallbacks();
    await tester.pump();

    expect(logs.lines.single, contains('PlatformException'));
  });

  testWidgets('denied consent is cancelled', (tester) async {
    final result = await leaveForBrowser(tester, process());

    await deliver(
      tester,
      callback({
        'error': 'access_denied',
        'state': opened.single.queryParameters['state']!,
      }),
    );

    expect(result, failed(CloudStorageErrorCode.cancelled));
    expect(requests, isEmpty);
    expect(await pending(), isNull);
  });

  testWidgets('coming back, even for long, keeps waiting', (tester) async {
    final result = await leaveForBrowser(tester, process());
    toForeground(tester);
    await tester.pump(const Duration(minutes: 9));
    expect(result, isEmpty);

    toBackground(tester);
    await deliver(tester, approved());

    expect(result, ['ok']);
  });

  testWidgets('an explicit cancel ends the wait and allows a new sign-in', (
    tester,
  ) async {
    final auth = process();
    final result = await leaveForBrowser(tester, auth);
    toForeground(tester);

    await auth.cancelSignIn();
    // At once, with no other turn of the event loop in between.
    final second = await leaveForBrowser(tester, auth);

    expect(result, failed(CloudStorageErrorCode.cancelled));
    // The abandoned page can no longer sign in, not even during a new attempt.
    expect(opened, hasLength(2));
    await deliver(tester, approved());
    expect(second, isEmpty);
    expect(requests, isEmpty);

    await deliver(tester, approved(1));
    expect(second, ['ok']);
  });

  testWidgets('a callback already queued wins over a cancel', (tester) async {
    final auth = process();
    final result = await leaveForBrowser(tester, auth);
    nativeQueue.add(approved());

    unawaited(auth.cancelSignIn());
    await tester.pump();

    expect(result, ['ok']);
  });

  testWidgets('a cancel does not interrupt a running exchange', (tester) async {
    final auth = process();
    final result = await leaveForBrowser(tester, auth);
    final slow = Completer<http.Response>();
    final answer = await server(http.Request('POST', Uri()));
    server = (_) => slow.future;
    await deliver(tester, approved());

    unawaited(auth.cancelSignIn());
    await tester.pump();
    expect(result, isEmpty);
    slow.complete(answer);
    await tester.pump();

    expect(result, ['ok']);
  });

  testWidgets('a cancel with nothing waiting does nothing', (tester) async {
    final auth = process();
    await auth.cancelSignIn();

    final result = await leaveForBrowser(tester, auth);
    await deliver(tester, approved());
    await auth.cancelSignIn();

    expect(result, ['ok']);
    expect(await auth.isConnected(), isTrue);
  });

  testWidgets('a second connect reopens the same page and ends with the '
      'first', (tester) async {
    final auth = process();
    final first = await leaveForBrowser(tester, auth);
    toForeground(tester);
    final second = await leaveForBrowser(tester, auth);
    expect(opened, hasLength(2));
    expect(opened.last, opened.first);

    await deliver(tester, approved());

    expect(first, ['ok']);
    expect(second, ['ok']);
    expect(requests, hasLength(1));
  });

  testWidgets('a late callback after a cancel is refused', (tester) async {
    final auth = process();
    await leaveForBrowser(tester, auth);
    await auth.cancelSignIn();
    expect(await pending(), isNull);

    await deliver(tester, approved());

    expect(await auth.isConnected(), isFalse);
    expect(requests, isEmpty);
  });

  testWidgets('a second connect renews the lifetime', (tester) async {
    final auth = process();
    final first = await leaveForBrowser(tester, auth);
    final record = jsonDecode((await pending())!) as Map<String, dynamic>;
    await storage.write(
      key: _pendingKey,
      value: jsonEncode({...record, 'expiresAt': 0}),
    );
    await tester.pump(const Duration(minutes: 9));
    final second = await leaveForBrowser(tester, auth);
    await tester.pump(const Duration(minutes: 9));
    expect(first, isEmpty);

    await deliver(tester, approved());

    expect(first, ['ok']);
    expect(second, ['ok']);
  });

  testWidgets('a cancel ends both connects', (tester) async {
    final auth = process();
    final first = await leaveForBrowser(tester, auth);
    final second = await leaveForBrowser(tester, auth);

    unawaited(auth.cancelSignIn());
    await tester.pump();

    expect(first, failed(CloudStorageErrorCode.cancelled));
    expect(second, failed(CloudStorageErrorCode.cancelled));
  });

  testWidgets('a page that cannot be reopened fails only the second connect', (
    tester,
  ) async {
    final auth = process();
    final first = await leaveForBrowser(tester, auth);
    browserOpens = false;
    final second = await leaveForBrowser(tester, auth);

    expect(second, failed(CloudStorageErrorCode.authenticationFailed));
    expect(first, isEmpty);
    await deliver(tester, approved());
    expect(first, ['ok']);
  });

  final forged = <String, String Function()>{
    'a wrong state': () => callback({'code': _secret, 'state': 'forged'}),
    'no state': () => callback({'code': _secret}),
    'a denial with a wrong state': () =>
        callback({'error': 'access_denied', 'state': _secret}),
    'the right state on another path': () =>
        approved().replaceFirst('/token', '/other'),
    'the right state on another scheme': () =>
        approved().replaceFirst('db-appkey', 'db-other'),
    'broken encoding': () => 'db-appkey://2/token?state=%FF%&code=$_secret',
    'no URL at all': () => ':: $_secret',
  };
  forged.forEach((name, url) {
    testWidgets('$name is refused and the real callback still works', (
      tester,
    ) async {
      final result = await leaveForBrowser(tester, process());
      final before = await pending();

      await deliver(tester, url());
      // Opening the link brings the app forward.
      toForeground(tester);
      await tester.pump(const Duration(seconds: 5));

      expect(result, isEmpty);
      expect(requests, isEmpty);
      expect(await pending(), before);

      toBackground(tester);
      await deliver(tester, approved());
      expect(result, ['ok']);
    });
  });

  testWidgets('a callback after the lifetime ends the wait as a timeout', (
    tester,
  ) async {
    final result = await leaveForBrowser(tester, process());
    // The timer of the wait is behind, as after the device slept.
    final record = jsonDecode((await pending())!) as Map<String, dynamic>;
    await storage.write(
      key: _pendingKey,
      value: jsonEncode({...record, 'expiresAt': 0}),
    );

    await deliver(tester, approved());

    expect(result, failed(CloudStorageErrorCode.timeout));
    expect(requests, isEmpty);
    expect(await pending(), isNull);
  });

  testWidgets('a wait without an answer times out', (tester) async {
    final result = <Object>[];
    unawaited(process().connect().then((_) {}, onError: result.add));
    await tester.pump();
    await tester.pump(_timeout);

    expect(result, failed(CloudStorageErrorCode.timeout));
    expect(await pending(), isNull);
  });

  for (final (name, expiresIn) in [
    ('expired', const Duration(seconds: -1)),
    ('dated in the future', const Duration(hours: 1)),
  ]) {
    testWidgets('a pending sign-in $name is refused and removed', (
      tester,
    ) async {
      FlutterSecureStorage.setMockInitialValues({
        _pendingKey: jsonEncode({
          'state': 'right',
          'codeVerifier': _secret,
          'expiresAt': DateTime.now().add(expiresIn).millisecondsSinceEpoch,
        }),
      });
      nativeQueue.add(callback({'code': _secret, 'state': 'right'}));

      final auth = process()..listenForCallbacks();
      await tester.pump();

      expect(await auth.isConnected(), isFalse);
      expect(requests, isEmpty);
      expect(await pending(), isNull);
    });
  }

  testWidgets('a failed exchange is reported and cannot be replayed', (
    tester,
  ) async {
    server = (_) => http.Response('{"error":"$_secret"}', 503);
    final result = await leaveForBrowser(tester, process());

    await deliver(tester, approved());
    await deliver(tester, approved());

    expect(result, failed(CloudStorageErrorCode.serverFailure));
    expect(requests, hasLength(1));
    expect(await pending(), isNull);
  });

  testWidgets('a failed exchange at app start leaves no session', (
    tester,
  ) async {
    await leaveForBrowser(tester, process());
    nativeQueue.add(approved());
    server = (_) => throw const SocketException('offline $_secret');

    final restarted = process()..listenForCallbacks();
    await tester.pump();

    expect(await restarted.isConnected(), isFalse);
    expect(await pending(), isNull);
    await tester.pump(_timeout);
  });

  testWidgets('no browser fails at once and leaves nothing pending', (
    tester,
  ) async {
    browserOpens = false;
    final result = <Object>[];
    unawaited(process().connect().then((_) {}, onError: result.add));
    await tester.pump();

    expect(result, failed(CloudStorageErrorCode.authenticationFailed));
    expect(await pending(), isNull);
  });

  testWidgets('without a key, or on a desktop, nothing starts', (tester) async {
    for (final (auth, code) in [
      (process(appKey: ''), CloudStorageErrorCode.authenticationFailed),
      (process(isMobile: false), CloudStorageErrorCode.unsupportedProvider),
    ]) {
      nativeQueue = ['untouched'];
      auth.listenForCallbacks();
      final result = <Object>[];
      unawaited(auth.connect().then((_) {}, onError: result.add));
      await tester.pump();
      expect(result, failed(code));
      expect(nativeQueue, ['untouched']);
    }
    expect(opened, isEmpty);
  });

  testWidgets('otpauth links still arrive, and only they do', (tester) async {
    const link = 'otpauth://totp/Example:alice?secret=ABC123&issuer=';
    var cold = ['${link}Cold'];
    messenger().setMockMethodCallHandler(const MethodChannel(_otpChannelName), (
      call,
    ) async {
      final urls = cold;
      cold = [];
      return urls;
    });
    final otp = OtpAuthDeepLinkCoordinator();
    final events = <OtpAuthDeepLinkEvent>[];
    final subscription = otp.events.listen(events.add);
    addTearDown(subscription.cancel);
    await otp.initialize();
    otp.markVaultAvailable();
    final result = await leaveForBrowser(tester, process());

    await deliver(tester, approved());
    cold = ['${link}Warm'];
    await messenger().handlePlatformMessage(
      _otpChannelName,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('receiveOtpAuthUrl'),
      ),
      (_) {},
    );
    await tester.pump();

    expect(result, ['ok']);
    expect(events.map((event) => event.otpAuth?.title), ['Cold', 'Warm']);
  });

  // Otherwise Flutter pushes the URL, with its code, as a route.
  test('the callback URL cannot reach Flutter routing', () {
    expect(
      File('ios/Runner/Info.plist').readAsStringSync(),
      matches(RegExp(r'<key>FlutterDeepLinkingEnabled</key>\s*<false/>')),
    );
    final manifest = File('android/app/src/main/AndroidManifest.xml')
        .readAsStringSync();
    final main = RegExp(
      r'<activity\s+android:name="\.MainActivity".*?</activity>',
      dotAll: true,
    ).stringMatch(manifest)!;
    expect(main, isNot(contains('android.intent.action.VIEW')));
  });
}

class _Logs extends LoggyPrinter {
  final lines = <String>[];

  @override
  void onLog(LogRecord record) => lines.add('$record ${record.error}');
}
