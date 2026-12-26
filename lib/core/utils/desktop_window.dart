import 'package:flutter/services.dart';

const _channel = MethodChannel('dev.camillobucciarelli.custode/window');

/// Shows the app window in front of the others.
///
/// For a question that came from outside the app: a site waits for the answer
/// while the user looks at the browser. On macOS the window may even be closed.
/// The system decides: Windows can flash the taskbar button and Wayland can
/// show a notification instead. Does nothing on a platform without a handler.
Future<void> bringAppWindowToFront() async {
  try {
    await _channel.invokeMethod<void>('bringToFront');
  } on MissingPluginException {
    // Mobile, or a widget test.
  } on PlatformException {
    // The question is on screen either way.
  }
}
