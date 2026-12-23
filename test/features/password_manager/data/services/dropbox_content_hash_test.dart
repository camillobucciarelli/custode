import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:password_manager/features/password_manager/data/services/dropbox_content_hash.dart';

import '../../../../../tool/dropbox_live_probe.dart' as probe;

// Issue #296 T013. The expected values were computed with Python's hashlib
// from the algorithm Dropbox documents, not with the code under test.

const _block = 4 * 1024 * 1024;

void main() {
  const expected = <(String, int), String>{
    ('empty', 0):
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
    ('under one block', 3):
        '35f9f2930ea344618822795eeec568ae67ab2987d8b19e4591e10527baa1df3d',
    ('one byte under 4 MiB', _block - 1):
        'e1d05b9adf4293b7fec11b099ce74116fc06dfa733a9833be9166ab4c769da43',
    ('exactly 4 MiB', _block):
        'b9654428408015906b44a00935b70af33830aa344b780b0eabd535a133150d04',
    ('one byte over 4 MiB', _block + 1):
        '4a6cc0a344febaa07772e7c974834b2fb1d24594d4ba15f27c97a54699709f44',
    ('exactly two blocks', 2 * _block):
        'b76a633d9733b991a976dba723df6940bfaf789390a929fe8f68fd1b4705c8c1',
    ('two blocks and a rest', 2 * _block + 5):
        'ca8fd9d4e4569dded35738038c5a4ff54a8463680059e32fb2ccf1c1019b79d5',
  };

  expected.forEach((input, hash) {
    final (label, length) = input;
    test('content_hash: $label', () {
      // A pattern whose period does not divide the block, so blocks differ.
      final bytes = Uint8List(length);
      for (var i = 0; i < length; i++) {
        bytes[i] = i % 251;
      }

      expect(dropboxContentHash(bytes), hash);
      // T003 proved this function live: Dropbox returned the same hash for a
      // small and a multi-block vault. The evidence holds no bytes, so
      // agreement with the probe is what ties the two together.
      expect(probe.contentHash(bytes), hash);
    });
  });
}
