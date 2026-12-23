import 'package:crypto/crypto.dart';

/// Issue #296: the two kinds of provider the sync suites run against.
enum ProviderShape {
  /// MD5 checksums, no revision, unconditional writes.
  google(conditionalWrites: false),

  /// `content_hash` checksums, a revision on every file, and an upload refused
  /// with `conflict` unless it names the current one.
  dropbox(conditionalWrites: true);

  const ProviderShape({required this.conditionalWrites});

  final bool conditionalWrites;

  String checksumOf(List<int> bytes) {
    if (this == google) return md5.convert(bytes).toString();
    const block = 4 * 1024 * 1024;
    return sha256.convert([
      for (var i = 0; i < bytes.length; i += block)
        ...sha256.convert(bytes.skip(i).take(block).toList()).bytes,
    ]).toString();
  }
}
