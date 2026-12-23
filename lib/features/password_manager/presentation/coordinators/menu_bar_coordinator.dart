import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// macOS menu bar (status item) -> Dart. Native owns the item; the only call
/// it makes is `lockVault`, surfaced as [lockRequests] for the vault shell to
/// handle through its own lock path (the full lock of the Settings lock button).
class MenuBarCoordinator {
  MenuBarCoordinator({MethodChannel? channel, bool? enabled})
    : _channel = channel ?? const MethodChannel(_channelName),
      _enabled =
          enabled ?? (!kIsWeb && defaultTargetPlatform == TargetPlatform.macOS);

  static const _channelName = 'dev.camillobucciarelli.custode/menu_bar';

  final MethodChannel _channel;
  final bool _enabled;
  final _lockRequests = StreamController<void>.broadcast();

  Stream<void> get lockRequests => _lockRequests.stream;

  void initialize() {
    if (!_enabled) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'lockVault') {
        // No listener (no vault shell mounted) makes this a no-op.
        _lockRequests.add(null);
      }
    });
  }
}
