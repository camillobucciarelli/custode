import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter_test/flutter_test.dart';
import 'package:password_manager/core/update/install_source.dart';

void main() {
  Future<bool> check(bool android, String? pkg) =>
      isInstalledFromGooglePlay(isAndroid: android, installer: () async => pkg);

  test('Play installer on Android is detected', () async {
    expect(await check(true, 'com.android.vending'), isTrue);
  });
  test('sideload, other store, non-Android are not Play', () async {
    expect(await check(true, null), isFalse);
    expect(await check(true, 'com.google.android.packageinstaller'), isFalse);
    expect(await check(false, 'com.android.vending'), isFalse);
  });
  test('channel failure is not Play', () async {
    expect(
      await isInstalledFromGooglePlay(
        isAndroid: true,
        installer: () async => throw Exception('x'),
      ),
      isFalse,
    );
  });
  test('the app checks for updates only where nothing else does', () async {
    Future<bool> supported(TargetPlatform platform, [String? pkg]) =>
        isUpdateCheckSupported(platform: platform, installer: () async => pkg);
    expect(await supported(TargetPlatform.iOS), isFalse);
    expect(await supported(TargetPlatform.macOS), isFalse);
    expect(
      await supported(TargetPlatform.android, 'com.android.vending'),
      isFalse,
    );
    expect(await supported(TargetPlatform.android), isTrue);
    expect(await supported(TargetPlatform.windows), isTrue);
    expect(await supported(TargetPlatform.linux), isTrue);
  });
}
