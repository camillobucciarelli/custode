import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:password_manager/features/password_manager/presentation/coordinators/otpauth_deep_link_coordinator.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('OtpAuthPayload', () {
    test('parses standard TOTP URI without exposing the secret', () {
      final payload = OtpAuthPayload.tryParse(
        'otpauth://totp/Example:alice@example.com?secret=ABC123&issuer=Example',
      );

      expect(payload, isNotNull);
      expect(payload!.title, 'Example');
      expect(payload.username, 'alice@example.com');
      expect(payload.label, 'Example:alice@example.com');
    });

    test('prefills no placeholder', () {
      final payload = OtpAuthPayload.tryParse(
        'otpauth://totp/x:%7BPASSWORD%7D?secret=ABC123&issuer=%7BURL%7D',
      )!;
      expect((payload.title, payload.username), ('(URL)', '(PASSWORD)'));
    });

    test('rejects HOTP and migration links', () {
      expect(
        OtpAuthPayload.tryParse(
          'otpauth://hotp/Example:alice?secret=ABC123&counter=1',
        ),
        isNull,
      );
      expect(
        OtpAuthPayload.tryParse('otpauth://migration/offline?data=abc'),
        isNull,
      );
    });

    test('rejects TOTP URI without secret', () {
      expect(
        OtpAuthPayload.tryParse('otpauth://totp/Example:alice?issuer=Example'),
        isNull,
      );
    });
  });

  group('OtpAuthDeepLinkCoordinator', () {
    test('buffers inbound links until vault is available', () async {
      final coordinator = OtpAuthDeepLinkCoordinator();
      coordinator.receiveUrl(
        'otpauth://totp/Example:alice?secret=ABC123&issuer=Example',
      );

      expect(coordinator.pendingCount, 1);

      final eventFuture = coordinator.events.first;
      coordinator.markVaultAvailable();
      final event = await eventFuture;

      expect(event.isValid, isTrue);
      expect(event.otpAuth!.title, 'Example');
      expect(coordinator.pendingCount, 0);
    });

    test('emits controlled error for unsupported links', () async {
      final coordinator = OtpAuthDeepLinkCoordinator();
      final eventFuture = coordinator.events.first;

      coordinator.markVaultAvailable();
      coordinator.receiveUrl('otpauth://migration/offline?data=abc');
      final event = await eventFuture;

      expect(event.isValid, isFalse);
      expect(event.errorMessage, contains('totp'));
    });
  });

  // iOS/macOS queue the URL and then announce it: the announcement carries no
  // URL, so a link that also started the app is imported once.
  group('native hand-off', () {
    const name = 'dev.camillobucciarelli.kdbxKeyVault/otpauth_deep_link';
    const url = 'otpauth://totp/Acme:me?secret=JBSWY3DPEHPK3PXP&issuer=Acme';
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late List<String> queue;

    void announce() => ui.channelBuffers.push(
      name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('receiveOtpAuthUrl'),
      ),
      (_) {},
    );

    setUp(() {
      queue = [];
      messenger.setMockMethodCallHandler(const MethodChannel(name), (_) async {
        final urls = List<String>.of(queue);
        queue.clear();
        return urls;
      });
    });
    tearDown(() {
      messenger.setMockMethodCallHandler(const MethodChannel(name), null);
      // The coordinator of this test must not answer the next one's link.
      const MethodChannel(name).setMethodCallHandler(null);
    });

    test('a cold-start link is delivered once', () async {
      queue.add(url);
      // Buffered until Dart listens, as on a real cold start.
      announce();
      final coordinator = OtpAuthDeepLinkCoordinator();
      await coordinator.initialize();
      await pumpEventQueue();

      expect(coordinator.pendingCount, 1);
    });

    test('a link received while running is delivered once', () async {
      final coordinator = OtpAuthDeepLinkCoordinator();
      await coordinator.initialize();

      queue.add(url);
      announce();
      await pumpEventQueue();

      expect(coordinator.pendingCount, 1);
    });
  });
}
