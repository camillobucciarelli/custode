import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:argon2_ffi_base/argon2_ffi_base.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:isolates/isolate_runner.dart';
import 'package:kdbx/kdbx.dart';
import 'package:kdbx/src/internal/native_kdf.dart';
import 'package:kdbx/src/kdbx_var_dictionary.dart';
import 'package:kdbx/src/utils/byte_utils.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:pointycastle/export.dart';

final _logger = Logger('key_encrypter_kdf');

enum KdfType {
  /// Argon2d. Name kept from upstream for compatibility.
  Argon2,
  Aes,
  Argon2id,
}

class KdfField<T extends Object> {
  KdfField(this.field, this.type);

  final String field;
  final ValueType<T> type;

  static final uuid = KdfField(r'$UUID', ValueType.typeBytes);
  static final salt = KdfField('S', ValueType.typeBytes);
  static final parallelism = KdfField('P', ValueType.typeUInt32);
  static final memory = KdfField('M', ValueType.typeUInt64);
  static final iterations = KdfField('I', ValueType.typeUInt64);
  static final version = KdfField('V', ValueType.typeUInt32);
  static final secretKey = KdfField('K', ValueType.typeBytes);
  static final assocData = KdfField('A', ValueType.typeBytes);
  // UInt64, as KeePass and KeePassXC write it (upstream: Int64, which
  // KeePass 2 does not accept).
  static final rounds = KdfField('R', ValueType.typeUInt64);

  static final fields = [
    salt,
    parallelism,
    memory,
    iterations,
    version,
    secretKey,
    assocData,
    rounds,
  ];

  static void debugAll(VarDictionary dict) {
    _logger.fine(
      'VarDictionary{\n${fields.map((f) => f.debug(dict)).join('\n')}',
    );
  }

  T? read(VarDictionary dict) => dict.get(type, field);
  void write(VarDictionary dict, T value) => dict.set(type, field, value);
  VarDictionaryItem<T> item(T value) =>
      VarDictionaryItem<T>(field, type, value);

  String debug(VarDictionary dict) {
    final value = dict.get(type, field);
    final strValue = type == ValueType.typeBytes
        ? ByteUtils.toHexList(value as Uint8List?)
        : value;
    return '$field=$strValue';
  }
}

class KeyEncrypterKdf {
  KeyEncrypterKdf(this.argon2);

  static const kdfUuids = <String, KdfType>{
    '72Nt34wpREuR96mkA+MKDA==': KdfType.Argon2,
    // c9d9f39a-628a-4460-bf74-0d08c18a4fea, written by KeePass and KeePassXC
    // for AES-KDF in both kdbx 3 and 4. Must stay the first Aes entry, it is
    // the one [kdfUuidForType] writes.
    'ydnzmmKKRGC/dA0IwYpP6g==': KdfType.Aes,
    // 7c02bb82-79a7-4ac0-927d-114a00648238, KeePassXC's kdbx4 AES-KDF id.
    // KeePassXC never writes it but accepts it, so we read it too.
    'fAK7gnmnSsCSfRFKAGSCOA==': KdfType.Aes,
    // 9e298b19-56db-4773-b23d-fc3ec6f0a1e6
    'nimLGVbbR3OyPfw+xvCh5g==': KdfType.Argon2id,
  };
  static KdbxUuid kdfUuidForType(KdfType type) {
    final uuid = kdfUuids.entries
        .firstWhere((element) => element.value == type)
        .key;
    return KdbxUuid(uuid);
  }

  static KdfType kdfTypeFor(VarDictionary kdfParameters) {
    final uuid = KdfField.uuid.read(kdfParameters);
    if (uuid == null) {
      throw KdbxCorruptedFileException('No Kdf UUID');
    }
    final kdfUuid = base64.encode(uuid);
    return kdfUuids[kdfUuid] ??
        (() => throw KdbxCorruptedFileException(
          'Invalid KDF UUID ${uuid.encodeBase64()}',
        ))();
  }

  // Limits for the KDF parameters of a vault header. The header is read before
  // anything authenticates it, so a crafted file must not be able to exhaust
  // memory, CPU or threads.
  static const minArgon2MemoryBytes = 8 * 1024;
  static const maxArgon2MemoryBytes = 2 * 1024 * 1024 * 1024;
  static const maxArgon2Parallelism = 128;

  /// Shortest salt Argon2 allows (RFC 9106, `ARGON2_MIN_SALT_LENGTH`).
  static const minArgon2SaltLength = 8;

  /// Upper bound of memory in KiB times iterations (1024 iterations at 64 MiB).
  /// Counts the memory Argon2 really uses, at least 8 KiB per lane.
  static const maxArgon2Work = 1 << 26;
  static const maxAesRounds = 0x7FFFFFFF;

  /// The seed is the AES-256 key.
  static const aesSeedLength = 32;

  final Argon2 argon2;

  Future<Uint8List> encrypt(Uint8List key, VarDictionary kdfParameters) async {
    final kdfType = kdfTypeFor(kdfParameters);
    switch (kdfType) {
      case KdfType.Argon2:
      case KdfType.Argon2id:
        _logger.fine('Must be using argon2 ($kdfType)');
        return await encryptArgon2(key, kdfParameters);
      case KdfType.Aes:
        _logger.fine('Must be using aes');
        return await encryptAes(key, kdfParameters);
    }
  }

  Future<Uint8List> encryptArgon2(
    Uint8List key,
    VarDictionary kdfParameters,
  ) async {
    final memoryBytes = KdfField.memory.read(kdfParameters)!;
    final iterations = KdfField.iterations.read(kdfParameters)!;
    final parallelism = KdfField.parallelism.read(kdfParameters)!;
    final salt = KdfField.salt.read(kdfParameters)!;
    final version = KdfField.version.read(kdfParameters)!;
    _checkArgon2Limits(memoryBytes, iterations, parallelism);
    if (salt.length < minArgon2SaltLength ||
        (version != Argon2Parameters.ARGON2_VERSION_10 &&
            version != Argon2Parameters.ARGON2_VERSION_13)) {
      throw KdbxUnsupportedException(
        'Unsupported Argon2 salt (${salt.length} bytes) or version $version',
      );
    }
    return await argon2.argon2Async(
      Argon2Arguments(
        key,
        salt,
        memoryBytes ~/ 1024,
        iterations,
        32,
        parallelism,
        // pointycastle Argon2Parameters: 0 = d, 1 = i, 2 = id.
        kdfTypeFor(kdfParameters) == KdfType.Argon2id ? 2 : 0,
        version,
      ),
    );
  }

  /// A UInt64 above 2^63 reads as a negative int, so the lower bounds reject
  /// it. The work bound divides, because the product could overflow.
  static void _checkArgon2Limits(
    int memoryBytes,
    int iterations,
    int parallelism,
  ) {
    if (memoryBytes < minArgon2MemoryBytes ||
        memoryBytes > maxArgon2MemoryBytes ||
        parallelism < 1 ||
        parallelism > maxArgon2Parallelism ||
        iterations < 1 ||
        iterations >
            maxArgon2Work ~/ max(memoryBytes ~/ 1024, 8 * parallelism)) {
      throw KdbxUnsupportedException(
        'Argon2 parameters out of range: memory $memoryBytes bytes, '
        'iterations $iterations, parallelism $parallelism',
      );
    }
  }

  @visibleForTesting
  static void checkAesRounds(int? rounds) {
    if (rounds == null || rounds < 1 || rounds > maxAesRounds) {
      throw KdbxUnsupportedException('AES-KDF rounds out of range: $rounds');
    }
  }

  Future<Uint8List> encryptAes(
    Uint8List key,
    VarDictionary kdfParameters,
  ) async {
    final encryptionKey = KdfField.salt.read(kdfParameters)!;
    final rounds = KdfField.rounds.read(kdfParameters);
    return await encryptAesAsync(EncryptAesArgs(encryptionKey, key, rounds));
  }

  static Future<Uint8List> encryptAesAsync(EncryptAesArgs args) async {
    checkAesRounds(args.rounds);
    final seedLength = args.encryptionKey?.length;
    if (seedLength != aesSeedLength) {
      throw KdbxUnsupportedException('AES-KDF seed of $seedLength bytes');
    }
    if (KdbxFormat.dartWebWorkaround) {
      return _encryptAesSync(args);
    }
    final runner = await IsolateRunner.spawn();
    final s = Stopwatch()..start();
    try {
      _logger.finest(
        'Starting encryptAes for ${args.rounds} '
        'rounds in isolate. ${args.encryptionKey!.length} ${args.key.length}',
      );
      return await runner.run(_encryptAesSync, args);
    } finally {
      _logger.finest('Done aes encrypt. ${s.elapsed}');
      await runner.kill();
    }
  }

  static Uint8List _encryptAesSync(EncryptAesArgs args) => encryptAesSync(args);

  /// The AES-KDF transform: hardware AES through [native] when it is
  /// available, the pointycastle loop otherwise. [native] is swapped in tests.
  @visibleForTesting
  static Uint8List encryptAesSync(
    EncryptAesArgs args, {
    bool Function(Uint8List key, Uint8List data, int rounds) native =
        tryNativeAesKdf,
  }) {
    final rounds = args.rounds!;
    final data = Uint8List.fromList(args.key);
    if (native(args.encryptionKey!, data, rounds)) {
      return crypto.sha256.convert(data).bytes as Uint8List;
    }
    final cipher = ECBBlockCipher(AESEngine())
      ..init(true, KeyParameter(args.encryptionKey!));
    var out1 = data;
    var out2 = Uint8List(args.key.length);

    for (var i = 0; i < rounds; i++) {
      for (var j = 0; j < out1.lengthInBytes;) {
        j += cipher.processBlock(out1, j, out2, j);
      }
      final tmp = out1;
      out1 = out2;
      out2 = tmp;
    }
    return crypto.sha256.convert(out1).bytes as Uint8List;
  }
}

class EncryptAesArgs {
  EncryptAesArgs(this.encryptionKey, this.key, this.rounds);

  final Uint8List? encryptionKey;
  final Uint8List key;
  final int? rounds;
}
