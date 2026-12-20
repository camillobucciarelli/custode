import 'dart:async';

import 'package:password_manager/features/password_manager/data/services/google_sign_in_gateway.dart';

const fakeGoogleSessionUser = GoogleSessionUser(
  id: 'synthetic-user-id',
  email: 'someone@example.com',
  handle: 'synthetic-handle',
);

/// Stands in for the Google Sign-In plugin in tests, and records every call so
/// a test can assert that nothing which may present UI ran. [authenticate] and
/// [authorize] are the two UI-presenting methods.
///
/// Desktop tests need an instance only because the service takes one; they
/// never reach it.
class FakeGoogleSignInGateway implements GoogleSignInGateway {
  FakeGoogleSignInGateway({this.session, this.grantedToken});

  GoogleSessionUser? session;
  String? grantedToken;

  /// Thrown by [restoreSession] when set, standing in for the stale-credential
  /// failure the iOS plugin propagates instead of returning null.
  Object? restoreSessionError;

  /// When set, [restoreSession] waits on it before answering, so a test can
  /// land a probe after a later call has already changed the session.
  Completer<void>? restoreSessionGate;

  int restoreSessionCalls = 0;
  int authenticateCalls = 0;
  int authorizeCalls = 0;
  int disconnectCalls = 0;

  @override
  Future<void> initialize({String? clientId, String? serverClientId}) async {}

  @override
  Future<GoogleSessionUser?> restoreSession() async {
    restoreSessionCalls += 1;
    final error = restoreSessionError;
    if (error != null) {
      throw error;
    }
    final gate = restoreSessionGate;
    final answer = session;
    if (gate != null) {
      await gate.future;
    }
    return answer;
  }

  @override
  Future<GoogleSessionUser> authenticate({required List<String> scopes}) async {
    authenticateCalls += 1;
    return session ??= fakeGoogleSessionUser;
  }

  @override
  Future<String?> existingAuthorization(
    GoogleSessionUser user, {
    required List<String> scopes,
  }) async => grantedToken;

  @override
  Future<String> authorize(
    GoogleSessionUser user, {
    required List<String> scopes,
  }) async {
    authorizeCalls += 1;
    return grantedToken ??= 'interactively-granted-access-token';
  }

  @override
  Future<void> disconnect() async {
    disconnectCalls += 1;
    session = null;
    grantedToken = null;
  }
}
