import 'package:password_manager/features/password_manager/data/datasources/menu_bar_data_source.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dev.camillobucciarelli.custode/menu_bar');

  Future<void> call(String method) => TestDefaultBinaryMessengerBinding
      .instance
      .defaultBinaryMessenger
      .handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(MethodCall(method)),
        (_) {},
      );

  test('lockVault emits a lock request; other methods are ignored', () async {
    final dataSource = MenuBarDataSource(channel: channel, enabled: true)
      ..initialize();
    var locks = 0;
    final sub = dataSource.lockRequests.listen((_) => locks++);
    await call('lockVault');
    await call('other');
    await Future<void>.delayed(Duration.zero);
    expect(locks, 1);
    await sub.cancel();
  });

  test('disabled platform registers no handler', () async {
    final dataSource = MenuBarDataSource(channel: channel, enabled: false)
      ..initialize();
    var locks = 0;
    final sub = dataSource.lockRequests.listen((_) => locks++);
    await call('lockVault');
    await Future<void>.delayed(Duration.zero);
    expect(locks, 0);
    await sub.cancel();
  });
}
