import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Dropbox's `content_hash` of [bytes] in lowercase hex: SHA-256 over the
/// concatenated SHA-256 digests of the 4 MiB blocks. An empty file has no
/// block. See
/// https://docs.dropboxapi.com/dropbox-api/docs/technical-reference/content-hash
String dropboxContentHash(Uint8List bytes) {
  const block = 4 * 1024 * 1024;
  final digests = BytesBuilder();
  for (var i = 0; i < bytes.length; i += block) {
    final end = min(i + block, bytes.length);
    digests.add(sha256.convert(Uint8List.sublistView(bytes, i, end)).bytes);
  }
  return sha256.convert(digests.takeBytes()).toString();
}
