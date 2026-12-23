import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../domain/repositories/menu_bar_port.dart';

/// The status item of `macos/Runner/AppDelegate.swift`. The only call the
/// native side makes is `lockVault`.
class MenuBarDataSource implements MenuBarPort {
  MenuBarDataSource({MethodChannel? channel, bool? enabled})
    : _channel = channel ?? const MethodChannel(channelName),
      _enabled =
          enabled ?? (!kIsWeb && defaultTargetPlatform == TargetPlatform.macOS);

  static const channelName = 'dev.camillobucciarelli.custode/menu_bar';

  final MethodChannel _channel;
  final bool _enabled;
  final _lockRequests = StreamController<void>.broadcast();

  @override
  Stream<void> get lockRequests => _lockRequests.stream;

  @override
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
