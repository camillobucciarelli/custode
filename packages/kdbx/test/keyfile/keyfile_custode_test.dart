import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:kdbx/kdbx.dart';
import 'package:logging/logging.dart';
import 'package:test/test.dart';

import '../internal/test_utils.dart';

/// The throwaway key files the `keepassxc-*.kdbx` fixtures were made with
/// (KeePassXC 2.8.0, `keepassxc-cli db-create --set-key-file`).
final _raw32 = sha256.convert(utf8.encode('custode test raw')).bytes;
final _hex64 = utf8.encode(
  sha256.convert(utf8.encode('custode test hex')).toString(),
);

Credentials _composite(List<int> keyFile, {String? password = 'test'}) =>
    Credentials.composite(
      password == null ? null : ProtectedValue.fromString(password),
      Uint8List.fromList(keyFile),
    );

/// The key Custode used to derive from a 32 byte key file, or the standard
/// one: spelled out here, not taken from the code under test.
KeyFileComposite _exact(List<int> key, {String? password = 'test'}) =>
    KeyFileComposite(
      password: password == null
          ? null
          : PasswordCredentials(ProtectedValue.fromString(password)),
      keyFile: KeyFileCredentials.fromBytes(Uint8List.fromList(key)),
    );

KeyFileComposite _hashed({String? password = 'test'}) =>
    _exact(sha256.convert(_raw32).bytes, password: password);

class _CountingArgon2 extends PointyCastleArgon2 {
  int calls = 0;

  @override
  Future<Uint8List> argon2Async(args) {
    calls++;
    return super.argon2Async(args);
  }
}

void main() {
  TestUtil.setupLogging();
  final format = KdbxFormat();
  final invalidKey = throwsA(isA<KdbxInvalidKeyException>());

  for (final (name, keyFile) in [('raw32', _raw32), ('hex64', _hex64)]) {
    for (final password in ['test', null]) {
      final kind = password == null ? 'only' : 'pw';
      test('KeePassXC vault $name-$kind opens, saves and reopens', () async {
        final bytes = await File(
          'test/keyfile/keepassxc-$name-$kind.kdbx',
        ).readAsBytes();
        final credentials = _composite(keyFile, password: password);
        final file = await format.read(bytes, credentials);
        expect(
          file.body.rootGroup.entries.single
              .getString(KdbxKeyCommon.TITLE)!
              .getText(),
          'fromxc',
        );
        await format.read(await file.save(), credentials);
      });
    }
  }

  test('a new vault uses the 32 bytes as the key', () async {
    final bytes = await format.create(_composite(_raw32), 'db').save();
    await format.read(bytes, _exact(_raw32));
    await expectLater(format.read(bytes, _hashed()), invalidKey);
  });

  for (final (version, header) in [
    ('3', KdbxHeader.createV3),
    ('4', KdbxHeader.createV4),
  ]) {
    for (final password in ['test', null]) {
      test('kdbx $version vault made with the hashed 32 byte key file still '
          'opens and keeps its key on save '
          '(${password == null ? 'no ' : ''}password)', () async {
        final old = _hashed(password: password);
        final credentials = _composite(_raw32, password: password);
        var bytes = await format.create(old, 'db', header: header()).save();
        for (var i = 0; i < 2; i++) {
          final file = await format.read(bytes, credentials);
          expect(file.isLockedWith(credentials), isTrue);
          bytes = await file.save();
          await format.read(bytes, old);
        }
      });
    }
  }

  test('the second attempt runs only for an ambiguous key file and an invalid '
      'key, and a keySource avoids it', () async {
    final counting = _CountingArgon2();
    final counted = KdbxFormat(counting);
    final legacyBytes = await format.create(_hashed(), 'db').save();
    final standardBytes = await format.create(_exact(_raw32), 'db').save();

    await counted.read(standardBytes, _composite(_raw32));
    expect(counting.calls, 1);

    counting.calls = 0;
    final file = await counted.read(legacyBytes, _composite(_raw32));
    expect(counting.calls, 2);
    await counted.read(legacyBytes, _composite(_raw32), keySource: file);
    expect(counting.calls, 2);

    counting.calls = 0;
    // A keySource with the other reading must not lock the file out.
    await counted.read(standardBytes, _composite(_raw32), keySource: file);
    expect(counting.calls, 2);

    counting.calls = 0;
    final wrong = _composite(_raw32, password: 'wrong');
    await expectLater(counted.read(legacyBytes, wrong), invalidKey);
    expect(counting.calls, 2);

    for (final keyFile in [_hex64, List.filled(33, 7), List.filled(31, 7)]) {
      counting.calls = 0;
      await expectLater(
        counted.read(legacyBytes, _composite(keyFile)),
        invalidKey,
      );
      expect(counting.calls, 1);
    }

    // Damaged content behind a valid key: not a credentials error.
    counting.calls = 0;
    final damaged = Uint8List.fromList(standardBytes);
    damaged[damaged.length - 60] ^= 1;
    await expectLater(
      counted.read(damaged, _composite(_raw32)),
      throwsA(isA<KdbxCorruptedFileException>()),
    );
    expect(counting.calls, 1);
  });

  test('an unparsable key file is logged without its content', () async {
    final records = <LogRecord>[];
    final subscription = Logger.root.onRecord.listen(records.add);
    addTearDown(subscription.cancel);
    // 64 hex characters and a newline: hex.decode throws a FormatException
    // that quotes its source.
    KeyFileCredentials(Uint8List.fromList([..._hex64, 0x0a]));

    final record = records.singleWhere((r) => r.level == Level.WARNING);
    expect(
      record.message,
      'Unable to parse key file as hex or XML, use as is.',
    );
    expect(record.error, isNull);
    expect(record.stackTrace, isNull);
  });
}
