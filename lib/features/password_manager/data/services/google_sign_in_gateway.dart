import 'package:google_sign_in/google_sign_in.dart';

/// The Google account signed in on this device, as the gateway reports it.
///
/// [handle] is the plugin's own account object. It stays opaque to
/// `DriveAuthService`, which only passes it back to the gateway, so the
/// service never depends on `google_sign_in` types.
class GoogleSessionUser {
  const GoogleSessionUser({
    required this.id,
    required this.email,
    required this.handle,
  });

  final String id;
  final String email;
  final Object handle;
}

/// The single seam between `DriveAuthService` and the Google Sign-In plugin.
///
/// Every method says whether it may present UI. That distinction is the whole
/// point of the interface: the service must be able to reach a usable Drive
/// token without ever presenting a sign-in sheet when the device already
/// holds a valid session and grant.
abstract interface class GoogleSignInGateway {
  /// Idempotent; the gateway initializes the plugin at most once.
  Future<void> initialize({String? clientId, String? serverClientId});

  /// Never presents UI. Null when no session can be restored silently.
  Future<GoogleSessionUser?> restoreSession();

  /// May present UI (account chooser and consent).
  Future<GoogleSessionUser> authenticate({required List<String> scopes});

  /// Never presents UI. Null when [scopes] are not already granted to [user].
  Future<String?> existingAuthorization(
    GoogleSessionUser user, {
    required List<String> scopes,
  });

  /// May present UI (consent screen).
  Future<String> authorize(
    GoogleSessionUser user, {
    required List<String> scopes,
  });

  /// Revokes the grant, falling back to a plain sign-out when revocation
  /// fails, so the device never keeps a half-connected session.
  Future<void> disconnect();
}

/// `GoogleSignIn.instance`-backed gateway used by the app.
class PluginGoogleSignInGateway implements GoogleSignInGateway {
  PluginGoogleSignInGateway({GoogleSignIn? googleSignIn})
    : _googleSignIn = googleSignIn ?? GoogleSignIn.instance;

  final GoogleSignIn _googleSignIn;
  bool _initialized = false;

  @override
  Future<void> initialize({String? clientId, String? serverClientId}) async {
    if (_initialized) {
      return;
    }
    await _googleSignIn.initialize(
      clientId: clientId,
      serverClientId: serverClientId,
    );
    _initialized = true;
  }

  @override
  Future<GoogleSessionUser?> restoreSession() async {
    final attempt = _googleSignIn.attemptLightweightAuthentication();
    final user = attempt == null ? null : await attempt;
    return user == null ? null : _toSessionUser(user);
  }

  @override
  Future<GoogleSessionUser> authenticate({required List<String> scopes}) async {
    return _toSessionUser(await _googleSignIn.authenticate(scopeHint: scopes));
  }

  @override
  Future<String?> existingAuthorization(
    GoogleSessionUser user, {
    required List<String> scopes,
  }) async {
    final account = user.handle as GoogleSignInAccount;
    final authorization = await account.authorizationClient
        .authorizationForScopes(scopes);
    return authorization?.accessToken;
  }

  @override
  Future<String> authorize(
    GoogleSessionUser user, {
    required List<String> scopes,
  }) async {
    final account = user.handle as GoogleSignInAccount;
    final authorization = await account.authorizationClient.authorizeScopes(
      scopes,
    );
    return authorization.accessToken;
  }

  @override
  Future<void> disconnect() async {
    try {
      await _googleSignIn.disconnect();
    } catch (_) {
      await _googleSignIn.signOut();
    }
  }

  static GoogleSessionUser _toSessionUser(GoogleSignInAccount account) {
    return GoogleSessionUser(
      id: account.id,
      email: account.email,
      handle: account,
    );
  }
}
