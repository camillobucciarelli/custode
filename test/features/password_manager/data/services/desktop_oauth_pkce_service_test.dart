import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_oauth_pkce_service.dart';

/// Pins what Google's desktop sign-in sends, since Dropbox shares the code
/// (issue #296 T014). Written and passing before that code was extended.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // The binding blocks real HTTP; the loopback callback needs it.
  HttpOverrides.global = null;

  test('Google sign-in and refresh requests are unchanged', () async {
    late Uri authUri;
    final requests = <http.Request>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/url_launcher'),
          (call) async {
            authUri = Uri.parse((call.arguments as Map)['url'] as String);
            final query = authUri.queryParameters;
            http
                .get(
                  Uri.parse(query['redirect_uri']!).replace(
                    queryParameters: {
                      'code': 'the-code',
                      'state': query['state'],
                    },
                  ),
                )
                .ignore();
            return true;
          },
        );
    final service = DesktopOAuthPkceService(
      httpClient: MockClient((request) async {
        requests.add(request);
        return http.Response(
          '{"access_token":"access","refresh_token":"refresh","expires_in":3600}',
          200,
        );
      }),
    );

    final tokens = await service.interactiveSignIn(
      clientId: 'client',
      clientSecret: 'secret',
    );
    await service.refreshToken(
      clientId: 'client',
      clientSecret: 'secret',
      refreshToken: 'refresh',
    );

    final query = authUri.queryParameters;
    final redirectUri = query['redirect_uri']!;
    final verifier = requests.first.bodyFields['code_verifier']!;
    expect(
      redirectUri,
      matches(RegExp(r'^http://127\.0\.0\.1:\d+/oauth2callback$')),
    );
    expect(
      authUri.origin + authUri.path,
      'https://accounts.google.com/o/oauth2/v2/auth',
    );
    // Encoded, so that the order and the exact text are pinned too.
    expect(
      authUri.query,
      Uri(
        queryParameters: {
          'client_id': 'client',
          'redirect_uri': redirectUri,
          'response_type': 'code',
          'scope': 'https://www.googleapis.com/auth/drive',
          'state': query['state'],
          'access_type': 'offline',
          'prompt': 'consent',
          'code_challenge': base64Url
              .encode(sha256.convert(ascii.encode(verifier)).bytes)
              .replaceAll('=', ''),
          'code_challenge_method': 'S256',
        },
      ).query,
    );
    for (final request in requests) {
      expect('${request.url}', 'https://oauth2.googleapis.com/token');
    }
    expect(requests.map((r) => r.bodyFields), [
      {
        'client_id': 'client',
        'client_secret': 'secret',
        'code': 'the-code',
        'grant_type': 'authorization_code',
        'redirect_uri': redirectUri,
        'code_verifier': verifier,
      },
      {
        'client_id': 'client',
        'client_secret': 'secret',
        'grant_type': 'refresh_token',
        'refresh_token': 'refresh',
      },
    ]);
    // The JSON stored under Google's key.
    expect(tokens.toMap(), {
      'accessToken': 'access',
      'refreshToken': 'refresh',
      'expiresAt': tokens.expiresAt.toUtc().toIso8601String(),
    });
  });
}
