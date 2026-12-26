import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/services.dart';

const _channel = MethodChannel(
  'dev.camillobucciarelli.kdbxKeyVault/install_source',
);

/// True when running on Android and installed by Google Play. Any failure
/// reads as "not Play", so sideloaded builds keep the update check.
Future<bool> isInstalledFromGooglePlay({
  bool? isAndroid,
  Future<String?> Function()? installer,
}) async {
  if (!(isAndroid ?? defaultTargetPlatform == TargetPlatform.android)) {
    return false;
  }
  try {
    final pkg =
        await (installer?.call() ??
            _channel.invokeMethod<String>('installerPackage'));
    return pkg == 'com.android.vending';
  } catch (_) {
    return false;
  }
}

/// Whether the app itself looks for new versions. Not on Google Play installs,
/// where Play policy forbids self-update links, and not on Apple systems: the
/// App Store updates the app, or Sparkle does in the Mac app from the site.
Future<bool> isUpdateCheckSupported({
  TargetPlatform? platform,
  Future<String?> Function()? installer,
}) async {
  final target = platform ?? defaultTargetPlatform;
  if (target == TargetPlatform.iOS || target == TargetPlatform.macOS) {
    return false;
  }
  return !await isInstalledFromGooglePlay(
    isAndroid: target == TargetPlatform.android,
    installer: installer,
  );
}
