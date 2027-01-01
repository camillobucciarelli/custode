import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_passkey_signer.dart';
import 'package:password_manager/features/password_manager/data/services/ed25519_signer.dart';
import 'package:password_manager/features/password_manager/data/services/passkey_parser.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_passkey.dart';
import 'package:pointycastle/export.dart';

import '../../../../fixtures/passkeys/vectors.dart';

VaultPasskey passkeyFor(String pem) => VaultPasskey(
  relyingPartyId: webauthnIoRpId,
  credentialId: Uint8List.fromList([9, 8, 7]),
  userHandle: Uint8List.fromList([1]),
  privateKeyPem: pem,
  algorithm: PasskeyParser.algorithmOf(pem),
  username: 'alice',
);

String hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Uint8List signedMessage(DesktopPasskeyAssertion a) => Uint8List.fromList([
  ...a.authenticatorData,
  ...SHA256Digest().process(a.clientDataJson),
]);

/// SubjectPublicKeyInfo → the BIT STRING payload.
Uint8List spkiKeyBytes(String pem) =>
    DerNode.parse(PasskeyParser.pemToDer(pem)!).children[1].bitStringBytes;

void main() {
  const signer = DesktopPasskeySigner();
  const challenge = 'dGVzdC1jaGFsbGVuZ2U';
  const origin = 'https://webauthn.io';

  test('authenticatorData matches the vector', () {
    final bytes = DesktopPasskeySigner.authenticatorData(
      rpId: webauthnIoRpId,
      backupEligible: true,
      backupState: true,
      userVerified: true,
    );
    expect(hex(bytes), webauthnIoAuthenticatorDataHex);
    expect(bytes, hasLength(37));
  });

  test('flags drop BE/BS when the stored flags are off', () {
    final bytes = DesktopPasskeySigner.authenticatorData(
      rpId: webauthnIoRpId,
      backupEligible: false,
      backupState: false,
      userVerified: true,
    );
    expect(bytes[32], 0x05);
  });

  test('UV is set only for a verified user, in the signed bytes', () {
    for (final (verified, flags) in [(true, 0x05), (false, 0x01)]) {
      final assertion = signer.sign(
        passkey: passkeyFor(es256PrivateKeyPem),
        challenge: challenge,
        origin: origin,
        userVerified: verified,
      );
      expect(assertion.authenticatorData[32] & 0x05, flags);
    }
  });

  test('clientDataJSON is the WebAuthn get serialization', () {
    final json = jsonDecode(
      utf8.decode(
        DesktopPasskeySigner.clientDataJson(
          challenge: challenge,
          origin: origin,
        ),
      ),
    );
    expect(json, {
      'type': 'webauthn.get',
      'challenge': challenge,
      'origin': origin,
      'crossOrigin': false,
    });
  });

  test('ES256 signature verifies with the public key', () {
    final assertion = signer.sign(
      passkey: passkeyFor(es256PrivateKeyPem),
      challenge: challenge,
      origin: origin,
      userVerified: true,
    );
    final domain = ECDomainParameters('prime256v1');
    final q = domain.curve.decodePoint(spkiKeyBytes(es256PublicKeyPem));
    final sig = DerNode.parse(assertion.signature).children;
    final verifier = ECDSASigner(SHA256Digest())
      ..init(false, PublicKeyParameter<ECPublicKey>(ECPublicKey(q, domain)));
    expect(
      verifier.verifySignature(
        signedMessage(assertion),
        ECSignature(sig[0].bigInt, sig[1].bigInt),
      ),
      isTrue,
    );
    expect(assertion.credentialId, [9, 8, 7]);
    expect(assertion.userHandle, [1]);
  });

  test('RS256 signature verifies with the public key', () {
    final assertion = signer.sign(
      passkey: passkeyFor(rs256PrivateKeyPem),
      challenge: challenge,
      origin: origin,
      userVerified: true,
    );
    final rsa = DerNode.parse(spkiKeyBytes(rs256PublicKeyPem)).children;
    final verifier = RSASigner(SHA256Digest(), '0609608648016503040201')
      ..init(
        false,
        PublicKeyParameter<RSAPublicKey>(
          RSAPublicKey(rsa[0].bigInt, rsa[1].bigInt),
        ),
      );
    expect(
      verifier.verifySignature(
        signedMessage(assertion),
        RSASignature(assertion.signature),
      ),
      isTrue,
    );
    expect(assertion.signature, hasLength(256));
  });

  test('EdDSA signs the assertion with the seed from the PKCS#8 key', () {
    final assertion = signer.sign(
      passkey: passkeyFor(eddsaPrivateKeyPem),
      challenge: challenge,
      origin: origin,
      userVerified: true,
    );
    final seed = DerNode.parse(
      DerNode.parse(PasskeyParser.pemToDer(eddsaPrivateKeyPem)!)
          .children[2]
          .content,
    ).content;

    expect(assertion.signature, hasLength(64));
    expect(
      assertion.signature,
      Ed25519Signer.sign(seed, signedMessage(assertion)),
    );
  });

  test('an Ed25519 key that is not a 32-byte seed is badKey', () {
    final der = Uint8List.fromList([
      ...[0x30, 0x2d, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03],
      ...[0x2b, 0x65, 0x70, 0x04, 0x21, 0x04, 0x1f],
      ...List.filled(31, 7),
    ]);
    final pem =
        '-----BEGIN PRIVATE KEY-----\n${base64.encode(der)}\n-----END PRIVATE KEY-----\n';

    expect(
      () => signer.sign(
        passkey: passkeyFor(pem),
        challenge: challenge,
        origin: origin,
        userVerified: true,
      ),
      throwsA(
        isA<DesktopPasskeySignException>().having(
          (e) => e.reason,
          'reason',
          VaultPasskeyUnusableReason.badKey,
        ),
      ),
    );
  });

  test('an unusable passkey is refused with its own reason', () {
    final broken = VaultPasskey(
      relyingPartyId: webauthnIoRpId,
      credentialId: Uint8List(0),
      privateKeyPem: truncatedPrivateKeyPem,
      algorithm: VaultPasskeyAlgorithm.unknown,
      unusableReason: VaultPasskeyUnusableReason.badKey,
    );
    expect(
      () => signer.sign(
        passkey: broken,
        challenge: challenge,
        origin: origin,
        userVerified: true,
      ),
      throwsA(
        isA<DesktopPasskeySignException>().having(
          (e) => e.reason,
          'reason',
          VaultPasskeyUnusableReason.badKey,
        ),
      ),
    );
  });

  test('exception text carries no key material', () {
    const e = DesktopPasskeySignException(VaultPasskeyUnusableReason.badKey);
    expect(e.toString(), 'DesktopPasskeySignException(badKey)');
  });
}
