import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:kdbx/kdbx.dart';
import 'package:kdbx/src/crypto/protected_salt_generator.dart';
import 'package:kdbx/src/utils/byte_utils.dart';
import 'package:test/test.dart';

import 'internal/test_utils.dart';

void main() {
  TestUtil.setupLogging();
  final format = KdbxFormat();
  Credentials pw(String password) =>
      Credentials(ProtectedValue.fromString(password));

  KdbxFile createV3() =>
      format.create(pw('test'), 'db', header: KdbxHeader.createV3());

  /// A comment header field, which nothing but the header hash covers.
  Uint8List withComment(Uint8List bytes) => Uint8List.fromList([
    ...bytes.sublist(0, 12),
    ...[1, 2, 0, 0x68, 0x69],
    ...bytes.sublist(12),
  ]);

  void expectCorrectHash(KdbxFile file, Uint8List bytes) {
    final end = KdbxHeader.readFromBytes(bytes).endPos!;
    expect(
      file.body.meta.headerHash.get()!.asUint8List(),
      sha256.convert(bytes.sublist(0, end)).bytes,
    );
  }

  test('every kdbx 3 save writes the hash of the header it wrote', () async {
    final keePass = await format.read(
      await File('test/FooBar.kdbx').readAsBytes(),
      pw('FooBar'),
    );
    for (final (file, password) in [
      (createV3(), 'test'),
      (keePass, 'FooBar'),
    ]) {
      for (var i = 0; i < 2; i++) {
        final bytes = await file.save();
        expectCorrectHash(await format.read(bytes, pw(password)), bytes);
      }
    }
  });

  test('a changed kdbx 3 header is reported as a corrupted file', () async {
    final bytes = withComment(await createV3().save());
    await expectLater(
      format.read(bytes, pw('test')),
      throwsA(isA<KdbxCorruptedFileException>()),
    );
    await expectLater(
      format.read(bytes, pw('wrong')),
      throwsA(isA<KdbxInvalidKeyException>()),
    );
  });

  for (final empty in [false, true]) {
    test('a kdbx 3 file ${empty ? 'with an empty' : 'without a'} HeaderHash '
        'opens', () async {
      final file = createV3();
      final output = BytesBuilder();
      final writer = WriterHelper(output);
      file.header.generateSalts();
      file.header.write(writer);
      if (empty) {
        file.body.meta.headerHash.set(Uint8List(0).buffer);
      }
      await file.body.writeV3(
        writer,
        file,
        ProtectedSaltGenerator(file.header.protectedStreamKey!),
      );
      await format.read(withComment(output.toBytes()), pw('test'));
    });
  }
}
