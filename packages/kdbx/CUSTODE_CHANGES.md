# Custode changes to kdbx 2.6.0

Vendored from pub.dev `kdbx` 2.6.0 (https://github.com/authpass/kdbx.dart),
GPL-3.0, see `LICENSE`. Goal: open, create and save every algorithm KeePassXC
offers (AES-256, ChaCha20, Twofish x AES-KDF, Argon2d, Argon2id).

## Library

- `lib/src/internal/consts.dart`: `Cipher.twofish`, UUID
  `ad68f29f-576f-4bb9-a36a-d47af965346c`.
- `lib/src/kdbx_format.dart`: kdbx 4 encrypt/decrypt route Twofish through the
  AES path. The AES-only helpers became `_cbcCipherV4` (AES or Twofish engine in
  CBC with the header IV), `_decryptContentV4` and `_encryptContentV4Cbc`, all
  with PKCS7 padding via `AesHelper`. kdbx 3 stays AES-only.
- `lib/src/kdbx_format.dart`: Twofish runs through `_BlockCopyCipher`, which
  copies each 16-byte input block into a scratch buffer before handing it to
  `TwofishEngine`. pointycastle 4.0.0 `TwofishEngine._decryptBlock` calls
  `_unpack32Le(input.sublist(inOff))`, copying the whole rest of the
  ciphertext for every block, so CBC decryption was quadratic: about 11 s for
  1 MiB, against 11 ms with the adapter. To report upstream to pointycastle
  (`lib/block/twofish.dart`, `_encryptBlock` has the same pattern); drop the
  adapter once a fixed release is out.
- `lib/src/kdbx_format.dart`: `KdbxFormat.read(bytes, credentials,
  {KdbxFile? keySource})`. When `keySource` was opened with the same
  credentials (hash compared) and its derived key was recorded for the KDF
  parameters and salt of `bytes`, the read reuses that key instead of running
  the KDF. The decrypt and every integrity check run in full and the result
  keeps `credentials`, so it can be saved. Any mismatch ignores `keySource`.
  The app uses it to re-read its own saves (cache misses, reads during an
  edit, sync merge sides and the merge candidate check) without a KDF. A
  kdbx 4 save rotates the KDF salt, as upstream, KeePass 2 and KeePassXC
  do, runs the KDF once for it and records the new derived key, so a read
  of the bytes just written with that file as `keySource` runs no KDF. The
  file also keeps the key from before its last save
  (`KdbxFile.transformedKeyFor`), so the revision still on disk while a save
  is written, or after a failed write, reopens without a KDF too; a
  credential change drops both keys.
- `lib/src/credentials/keyfile.dart`: a key file of exactly 32 bytes is the raw
  key, as in KeePass and KeePassXC; upstream hashed it with SHA-256, so
  vaults made by those programs with such a file did not open. The upstream
  reading stays as `KeyFileCredentials.legacy` / `KeyFileComposite.legacy`
  (`null` for every other length, where nothing changed). `KdbxFormat.read`
  tries the standard key and, only on `KdbxInvalidKeyException`, the legacy
  one (the legacy first when `keySource` uses it). The file keeps the
  credentials that opened it, so a save does not change its key. New files and
  new credentials use the standard key. `KdbxFile.isLockedWith(credentials)`
  accepts either reading; the app's open vault cache uses it.
- `lib/src/credentials/keyfile.dart`: the "unable to parse key file" warning no
  longer logs the exception, whose text can quote the key file.
- `lib/src/kdbx_format.dart`: a kdbx 3 read compares `Meta/HeaderHash`, when
  present and not empty, with the SHA-256 of the raw header and throws
  `KdbxCorruptedFileException` on a mismatch, as KeePassXC does.
  Every kdbx 3 save, here and upstream since at least 2.4.2, writes it for
  the header just written.
- `lib/src/crypto/key_encrypter_kdf.dart`:
  - `KdfType.Argon2id`, UUID `9e298b19-56db-4773-b23d-fc3ec6f0a1e6`
    (`KdfType.Argon2` keeps its name and means Argon2d).
  - The kdbx 4 AES-KDF UUID `7c02bb82-79a7-4ac0-927d-114a00648238` is read as
    AES-KDF, as KeePassXC does. We still write the classic
    `c9d9f39a-628a-4460-bf74-0d08c18a4fea`, as KeePass and KeePassXC do.
  - Argon2 passes the type to the Argon2 implementation (0 = d, 2 = id) instead
    of a hardcoded 0.
  - The KDF parameters come from a header nothing has authenticated yet, so
    they are bounded before any allocation. Outside these limits
    `encryptArgon2` and `encryptAesAsync` (kdbx 3 and 4, open and save) throw
    `KdbxUnsupportedException`:

    | Parameter | Limit |
    | --- | --- |
    | Argon2 memory | 8 KiB to 2 GiB |
    | Argon2 parallelism | 1 to 128 |
    | Argon2 iterations | at least 1, and memory in KiB x iterations at most 2^26 (1024 iterations at 64 MiB); memory counts as at least 8 KiB per lane, what Argon2 really uses |
    | Argon2 salt | at least 8 bytes |
    | Argon2 version | 0x10 or 0x13 |
    | AES-KDF rounds | 1 to 2^31 - 1 |
    | AES-KDF seed | exactly 32 bytes |
  - `KdfField.rounds` is `UInt64` instead of `Int64`, the type KeePass and
    KeePassXC write; KeePass 2 does not read an `Int64` round count.
- `lib/src/kdbx_header.dart`:
  - `KdbxHeader.createV4({Cipher cipher = Cipher.aes, KdbxKdfConfig? kdf})`.
    Without `kdf` the upstream defaults stay (Argon2d, 1 MiB, 2 iterations,
    parallelism 1).
  - `KdbxHeader.readFromBytes(Uint8List)`: outer header only, no credentials.
  - `KdbxHeader.kdfConfig`: KDF type and cost of an open or locked file (kdbx 3
    reports AES-KDF with its transform rounds).
  - `KdbxKdfConfig` (sealed), `KdbxAesKdfConfig`, `KdbxArgon2KdfConfig`.
- `lib/src/kdbx_dao.dart` / `lib/src/kdbx_file.dart`: `deletePermanently` of
  the recycle bin, or of a group containing it, calls the new
  `KdbxFile.internalForgetRecycleBin()`, which sets `meta.recycleBinUUID` to
  NIL and clears the memoised `recycleBin`. Upstream kept both, so a later
  `deleteEntry`/`deleteGroup` on the same open file moved the object into the
  detached group and the next save dropped it.
- `lib/src/internal/pointycastle_argon2.dart`: `argon2Async` runs in
  `Isolate.run` (inline on web), so key derivation no longer blocks the
  calling (UI) isolate. AES-KDF already ran in an isolate upstream.
- Native KDF (Dart native assets). `hook/build.dart` compiles `src/` with
  `native_toolchain_c` (CBuilder, -O3) into the `kdbx_native` code asset, for
  every target that runs hooks (Android, iOS, macOS, Windows, Linux, and
  `dart test`/`dart build cli`). Web has no FFI and uses
  `native_kdf_stub.dart`. `dart compile exe` rejects programs that import a
  package with hooks: use `dart build cli` for those.
  - `src/argon2/`: phc-winner-argon2 reference implementation (`ref.c`, not
    `opt.c`), CC0 / Apache-2.0, `src/argon2/LICENSE`, upstream commit
    `f57e61e19229e23c4445b85494dbf7c07de721cb` (master, 2021-06-25, tag
    `20190702` + 27). Unmodified; its pthread/Win32 thread support is on, so
    lanes run in parallel.
  - `src/aes_kdf.c`: the AES-KDF rounds (AES-256-ECB of the two 16-byte
    halves) on AES-NI (x86_64) or ARMv8 crypto (arm64), with runtime CPU
    detection. Returns "unsupported" elsewhere (32-bit ARM/x86, CPUs without
    the instructions); the SHA-256 at the end stays in Dart.
  - `lib/src/internal/native_kdf.dart` (+ `_ffi.dart`, `_stub.dart`):
    `@Native` bindings. `NativeArgon2` extends `PointyCastleArgon2` (same
    `Isolate.run`) and falls back to it only when the library or symbol
    cannot be loaded, or for less than 8 KiB per lane, which the C code
    rejects and pointycastle rounds up (from 2 KiB per lane). Any other
    native error, such as a failed allocation or thread creation, throws
    `KdbxUnsupportedException` and is not retried in Dart. `KdbxFormat()` now
    defaults to it.
    `KeyEncrypterKdf.encryptAesSync` tries native AES-KDF first, then the
    pointycastle loop. Inputs are copied to native memory and wiped after.
  - Measured AOT on an Apple M5 Pro (KeePassXC defaults): Argon2id 64 MiB /
    10 / p=4 about 1.3 s Dart against 70 to 110 ms native; AES-KDF
    1,000,000 rounds about 1.1 s Dart against 7 ms native.
  - Dependencies: `native_toolchain_c`, `hooks`, `code_assets`, `ffi`; SDK
    lower bound raised to 3.10 (hooks).
- `lib/kdbx.dart` also exports `Cipher`, `KdbxHeader`, the three
  `Kdbx*KdfConfig` types, `VarDictionary` and `PointyCastleArgon2` (the app's
  tests subclass it to count key derivations).

## Defaults for new databases

From KeePassXC `develop` (`src/crypto/kdf/Argon2Kdf.h`, `src/crypto/kdf/Kdf.h`):

| KDF | Default |
| --- | --- |
| Argon2d / Argon2id | 64 MiB (`ARGON2_DEFAULT_MEMORY = 1 << 16` KiB), 10 iterations (`ARGON2_DEFAULT_ROUNDS`), parallelism 4 (`ARGON2_DEFAULT_PARALLELISM`), version 0x13 |
| AES-KDF | 1,000,000 rounds (`KDF_DEFAULT_ROUNDS`) |

KeePassXC benchmarks the iteration count to about one second and lowers
parallelism to the CPU count; these are fixed values instead. Measured with
this package's pure-Dart Argon2 (pointycastle), AOT on an Apple Silicon Mac:
Argon2 defaults about 1.2 s, AES-KDF defaults about 1.1 s. Slower phones take
several times longer.

## Tests and fixtures

- `test/custode_ciphers_test.dart`: round trip of every cipher x KDF, header
  only read, Argon2id known answer through the KDF path (phc-winner-argon2
  `src/test.c`), Twofish-256 known answer (Bouncy Castle `TwofishTest`), and
  third-party files.
  Also every cipher x KDF: two saves rotate the KDF salt, the master seed
  and the IV, and the result reopens with a fresh read; a save runs exactly
  one KDF and a read of its bytes with the saved file as `keySource` runs
  none, and neither does the revision before that save (until a credential
  change). A read with a `keySource` runs no KDF and the result saves; other
  credentials or another salt ignore it.
  Also a ~1 MiB Twofish payload that must decrypt in under 2 s.
  Also an AES-KDF file whose `R` is stored as `Int64`, as upstream (and older
  Custode versions) wrote: opens, re-saves, re-opens, header-only read.
- `test/native_kdf_test.dart`: RFC 9106 Argon2d/Argon2id vectors (native via
  `argon2_ctx`, Dart via pointycastle), phc-winner-argon2 `test.c` Argon2id
  vectors through the kdbx path, AES-KDF known answers (computed with Apple
  CommonCrypto), native vs Dart on random parameters (including the
  KeePassXC defaults), the parameter limits, and the fallbacks. `test/kdbx4_test_pointycastle.dart`
  passes `PointyCastleArgon2` explicitly.
- `test/keyfile/keyfile_custode_test.dart`: 32 byte and 64 hex character key
  files, legacy vaults, KDF count of the second attempt, the log message.
  `test/keyfile/keepassxc-*.kdbx` were made with KeePassXC 2.8.0
  (`keepassxc-cli`); their throwaway keys are in the test.
- `test/kdbx3_header_hash_test.dart`: the stored hash after a save, a changed
  header, and files without the hash.
- `test/deleted_objects_test.dart`: permanent deletion of the recycle bin, then
  a delete to trash on the same file, survives a save and re-read.
- `test/pykeepass/`: KDBX 4 files written by KeePass and KeePassXC, copied from
  pykeepass (GPL-3.0). See its README.
- `.gitignore` for the files `dart pub get` and the upstream tests write.
- Removed the upstream prebuilt FFI Argon2 binaries
  (`argon2_ffi_plugin.dll`, `libargon2_ffi.dylib`, `libargon2_ffi_plugin.so`);
  `test/internal/test_utils.dart` uses the default pure-Dart Argon2 instead,
  and `test/kdbx4_test.dart` no longer requires FFI.
  The README section on building them was replaced by a pointer to the native
  KDF above, and `bin/kdbx.dart` uses the default `KdbxFormat()` instead of
  `Argon2FfiFlutter`.
- `test/kdbx4_test.dart`, `test/kdbx4_test_pointycastle.dart`: dropped the `src/kdbx_header.dart` import, now covered by `package:kdbx/kdbx.dart`.
