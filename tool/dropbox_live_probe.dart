// Hand-run live probe for issue #296, task T003 (Dropbox file API).
// Never part of CI: it needs a network, a throwaway Dropbox account and a
// person to sign in. Run it from the repository root:
//
//   fvm dart run tool/dropbox_live_probe.dart <path to .env.dart.define.json>
//
// It reads only DROPBOX_APP_KEY from that file, works only inside a new,
// uniquely named folder in the App folder, and uploads only generated vaults.
// Tokens live in memory, are never printed or written, and are revoked at the
// end. The evidence format is fixed by specs/010-multi-cloud-storage/spec.md.
//
// Terminal text is Italian, like tool/drive_conditional_spike.dart; evidence
// files are English.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:kdbx/kdbx.dart';

const _scopes = [
  'account_info.read',
  'files.content.read',
  'files.content.write',
  'files.metadata.read',
];
const _specDir = 'specs/010-multi-cloud-storage';
const _blockSize = 4 * 1024 * 1024;

Future<void> main(List<String> args) async {
  DropboxProbe? probe;
  StreamSubscription<ProcessSignal>? sigint;
  try {
    if (args.length != 1) {
      throw const ProbeError(
        'Uso: fvm dart run tool/dropbox_live_probe.dart '
        '<percorso di .env.dart.define.json>',
      );
    }
    if (!Directory(_specDir).existsSync()) {
      throw const ProbeError('Lancia lo script dalla radice del repository.');
    }
    probe = DropboxProbe(
      appKey: readAppKey(File(args.single)),
      evidenceDir: Directory('$_specDir/evidence/dropbox'),
    );
    final passed = await probe.run((url) async {
      stdout.writeln(
        "Usa un account Dropbox USA E GETTA. Apri questo indirizzo, accedi, "
        'autorizza e copia il codice:\n\n$url\n',
      );
      stdout.write('Codice: ');
      final code = stdin.readLineSync()?.trim() ?? '';
      // From here Ctrl-C must still clean up and revoke.
      sigint = ProcessSignal.sigint.watch().listen((_) {
        stdout.writeln('\nInterruzione: pulizia e revoca in corso...');
        probe!.stopped = true;
      });
      return code;
    });
    stdout.writeln(
      passed
          ? '\nTutte le prove superate.'
          : '\nFALLITO: una prova o la pulizia finale.',
    );
    exitCode = passed ? 0 : 1;
  } on ProbeError catch (error) {
    stderr.writeln('\nERRORE: ${error.message}');
    exitCode = 1;
  } catch (error) {
    // Only the type: a raw message can quote file content or a response.
    stderr.writeln('\nERRORE inatteso: ${error.runtimeType}');
    exitCode = 1;
  } finally {
    await sigint?.cancel();
    probe?.close();
  }
}

/// A failure whose message is safe to print.
class ProbeError implements Exception {
  const ProbeError(this.message);
  final String message;
  @override
  String toString() => message;
}

String readAppKey(File file) {
  if (!file.existsSync()) {
    throw const ProbeError('Il file dei dart-define non esiste.');
  }
  final Object? json;
  try {
    json = jsonDecode(file.readAsStringSync());
  } on FormatException {
    throw const ProbeError('Il file dei dart-define non è JSON valido.');
  }
  if (json is Map && json.containsKey('DROPBOX_APP_SECRET')) {
    throw const ProbeError(
      'Il file contiene un app secret Dropbox: toglilo, non serve.',
    );
  }
  final key = json is Map ? json['DROPBOX_APP_KEY'] : null;
  if (key is! String || !RegExp(r'^[a-z0-9]+$').hasMatch(key)) {
    throw const ProbeError('DROPBOX_APP_KEY manca o non è valida nel file.');
  }
  return key;
}

/// SHA-256 over the concatenated SHA-256 digests of the 4 MiB blocks.
String contentHash(Uint8List bytes) {
  final digests = BytesBuilder();
  for (var i = 0; i < bytes.length; i += _blockSize) {
    final end = min(i + _blockSize, bytes.length);
    digests.add(sha256.convert(Uint8List.sublistView(bytes, i, end)).bytes);
  }
  return sha256.convert(digests.takeBytes()).toString();
}

/// One subject's checks. Texts are constants plus Dropbox error tags.
class Evidence {
  Evidence(this.subject, this.intro);
  final String subject;
  final String intro;
  final _checks = <String>[];
  final _counterProbes = <String>[];
  bool passed = true;

  bool check(bool ok, String text, {bool counter = false}) {
    passed = passed && ok;
    (counter ? _counterProbes : _checks).add('$text: ${ok ? 'pass' : 'FAIL'}');
    stdout.writeln('  [${ok ? 'OK' : 'FALLITA'}] $text');
    return ok;
  }

  /// The spec 010 artifact. Throws rather than return anything unsanitized.
  String toJson(DateTime at, Set<String> secrets) {
    final texts = ['$intro Checks: ${_checks.join('; ')}.', ..._counterProbes];
    final json = const JsonEncoder.withIndent('  ').convert({
      'schemaVersion': 1,
      'providerId': 'dropbox',
      'subject': subject,
      'observedAtUtc': '${at.toUtc().toIso8601String().split('.').first}Z',
      'result': passed ? 'present' : 'absent',
      'probeSummary': texts.first,
      'counterProbes': _counterProbes,
      'sanitized': true,
    });
    // URLs, paths, emails, prefixed ids and tokens, long hex or opaque values.
    final forbidden = RegExp(
      r'[/\\@]|\b(id|rev|ns|dbid|dbmid):|\bsl\.|[0-9a-f]{9,}|[a-z0-9]{24,}',
      caseSensitive: false,
    );
    if (_counterProbes.isEmpty ||
        texts.any(forbidden.hasMatch) ||
        secrets.any(json.contains)) {
      throw ProbeError('Evidenza $subject non sanificata: file non scritto.');
    }
    return '$json\n';
  }
}

class _Reply {
  _Reply(this.status, this.bytes, this.json);
  final int status;
  final Uint8List bytes;
  final Map<String, dynamic> json;

  /// Union tags only, for example `path conflict file`.
  String get tag {
    final tags = <String>[];
    Object? node = json['error'];
    while (node is Map) {
      final tag = node['.tag'];
      if (tag is! String || !RegExp(r'^[a-z_]{1,40}$').hasMatch(tag)) break;
      tags.add(tag);
      node = node['reason'] ?? node[tag];
    }
    return tags.isEmpty ? 'no tag' : tags.join(' ');
  }

  bool get isConflict => status == 409 && tag.startsWith('path conflict');
}

class DropboxProbe {
  DropboxProbe({
    required this.appKey,
    required this.evidenceDir,
    Uri? api,
    Uri? content,
    this.hold = const Duration(seconds: 3),
    this.settle = const [
      Duration.zero,
      Duration(seconds: 5),
      Duration(seconds: 15),
    ],
  }) : api = api ?? Uri.https('api.dropboxapi.com'),
       content = content ?? Uri.https('content.dropboxapi.com');

  final String appKey;
  final Directory evidenceDir;
  final Uri api;
  final Uri content;

  /// How long a half-sent upload stays open before the concurrent read.
  final Duration hold;

  /// When to re-read after the connection was dropped.
  final List<Duration> settle;

  /// Set on Ctrl-C: the next probe request fails, cleanup still runs.
  bool stopped = false;
  bool _cleaning = false;

  final _client = HttpClient()..connectionTimeout = const Duration(seconds: 30);
  final _credentials = Credentials(ProtectedValue.fromString('synthetic'));
  final _secrets = <String>{};
  final _random = Random.secure();
  String? _accessToken;
  String? _folder;

  String get _vault => '$_folder/probe.kdbx';
  String get _second => '$_folder/second.kdbx';

  void close() => _client.close(force: true);

  /// Returns whether every subject passed. Tokens are revoked and the test
  /// folder is removed on every exit path.
  Future<bool> run(Future<String> Function(Uri url) askCode) async {
    final startedAt = DateTime.now().toUtc();
    final subjects = [
      Evidence(
        'base_operations',
        'Create, read, update and refusal to create over an existing name, '
            'with generated vaults.',
      ),
      Evidence(
        'conditionalWrite',
        'Updates carrying an old revision, or the revision of a deleted file, '
            'with strict conflict detection.',
      ),
      Evidence(
        'single_file',
        'Uploads of a generated multi-block vault, read while half sent and '
            'after the connection was dropped.',
      ),
    ];
    File file(Evidence e) => File(
      '${evidenceDir.path}/'
      '${startedAt.toIso8601String().substring(0, 10)}-${e.subject}.json',
    );
    // The fixed name has one slot per day: never replace an earlier result.
    if (subjects.any((e) => file(e).existsSync())) {
      throw const ProbeError(
        'Esistono già evidenze Dropbox con la data di oggi (UTC): '
        'spostale o cancellale prima di ripetere la prova.',
      );
    }
    var cleaned = false;
    try {
      await _signIn(askCode);
      await _createFolder();
      final revisions = await _baseOperations(subjects[0]);
      _write(file(subjects[0]), subjects[0], startedAt);
      await _conditionalWrite(subjects[1], revisions);
      _write(file(subjects[1]), subjects[1], startedAt);
      await _singleFile(subjects[2]);
      _write(file(subjects[2]), subjects[2], startedAt);
    } finally {
      _cleaning = true;
      // Neither throws, so the original failure stays the reported one.
      cleaned = await _removeFolder();
      cleaned = await _revoke() && cleaned;
    }
    return cleaned && subjects.every((e) => e.passed);
  }

  void _write(File file, Evidence evidence, DateTime at) {
    final json = evidence.toJson(at, _secrets);
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(json);
    stdout.writeln('  evidenza scritta: ${file.path}');
  }

  // ------------------------------------------------------------- probes

  Future<({String target, String stale, String current, Uint8List bytes})>
  _baseOperations(Evidence e) async {
    stdout.writeln('\nbase_operations');
    final v1 = await _newVault();
    final v2 = await _newVault();
    final v3 = await _newVault();

    final created = await _upload(_vault, v1);
    _expectOk(created, 'creazione');
    final id = created.json['id'] as String;
    final rev1 = created.json['rev'] as String;
    e.check(
      created.json['content_hash'] == contentHash(v1),
      'create returns the locally computed content hash',
    );
    final meta = await _metadata(id);
    e.check(
      meta.status == 200 &&
          meta.json['rev'] == rev1 &&
          meta.json['content_hash'] == contentHash(v1) &&
          meta.json['size'] == v1.length,
      'metadata read by file id matches the create',
    );
    e.check(await _holds(v1, opens: true), 'downloaded bytes match and open');

    // Undocumented: does upload take a file id as its path?
    var target = id;
    var updated = await _upload(id, v2, rev: rev1);
    if (updated.status == 200) {
      e.check(true, 'update addressed by file id is accepted');
    } else if (updated.status == 400 || updated.status == 409) {
      e.check(
        await _holds(v1),
        'update addressed by file id is refused with HTTP ${updated.status} '
        '(${updated.tag}) and changes nothing, so the path is used',
      );
      target = _vault;
      updated = await _upload(target, v2, rev: rev1);
    }
    _expectOk(updated, 'aggiornamento');
    final rev2 = updated.json['rev'] as String;
    e.check(
      updated.json['id'] == id && rev2 != rev1,
      'update keeps the file id and changes the revision',
    );
    e.check(
      await _holds(v2),
      'after the update the new bytes are read back from the only file',
      counter: true,
    );

    final duplicate = await _upload(_vault, v3);
    e.check(
      duplicate.isConflict,
      'create on an existing name is refused with HTTP ${duplicate.status} '
      '(${duplicate.tag})',
    );
    e.check(
      await _holds(v2),
      'after the refused create the old bytes are unchanged and no second '
      'file exists',
      counter: true,
    );
    final control = await _upload(_second, v3);
    e.check(
      control.status == 200,
      'the same create on a free name is accepted, so the request was valid',
      counter: true,
    );
    _expectOk(await _delete(_second), 'cancellazione');
    return (target: target, stale: rev1, current: rev2, bytes: v2);
  }

  Future<void> _conditionalWrite(
    Evidence e,
    ({String target, String stale, String current, Uint8List bytes}) base,
  ) async {
    stdout.writeln('\nconditionalWrite');
    final next = await _newVault();
    final stale = await _upload(base.target, next, rev: base.stale);
    e.check(
      stale.isConflict,
      'update with a stale revision is refused with HTTP ${stale.status} '
      '(${stale.tag})',
    );
    e.check(
      await _holds(base.bytes) &&
          (await _metadata(_vault)).json['rev'] == base.current,
      'after the stale update bytes and revision are unchanged and no '
      'conflicted copy exists',
      counter: true,
    );
    final fresh = await _upload(base.target, next, rev: base.current);
    e.check(
      fresh.status == 200 && await _holds(next),
      'the same update with the current revision is accepted and its bytes '
      'land',
      counter: true,
    );
    _expectOk(fresh, 'aggiornamento di controllo');

    _expectOk(await _delete(_vault), 'cancellazione');
    final gone = await _metadata(_vault);
    e.check(
      gone.status == 409 && gone.tag == 'path not_found',
      'the deleted file is really absent before the next update',
      counter: true,
    );
    final rev = fresh.json['rev'] as String;
    for (final target in {base.target, _vault}) {
      final by = target == _vault ? 'path' : 'file id';
      final deleted = await _upload(target, next, rev: rev);
      e.check(
        deleted.status == 409,
        'update of the deleted file by $by is refused with HTTP '
        '${deleted.status} (${deleted.tag})',
      );
      e.check(
        (await _list()).isEmpty,
        'the update by $by did not recreate the deleted file',
        counter: true,
      );
    }
    final control = await _upload(_vault, next);
    e.check(
      control.status == 200,
      'a create at the deleted name is accepted, so the location was writable',
      counter: true,
    );
    _expectOk(await _delete(_vault), 'cancellazione');
  }

  Future<void> _singleFile(Evidence e) async {
    stdout.writeln('\nsingle_file');
    // Over 4 MiB, so the server-side hash check covers several blocks and the
    // interrupted body spans many network packets.
    final before = await _newVault(attachment: 5 * 1024 * 1024);
    final after = await _newVault(attachment: 5 * 1024 * 1024);
    final created = await _upload(_vault, before);
    _expectOk(created, 'creazione');
    final rev = created.json['rev'] as String;
    e.check(
      created.json['content_hash'] == contentHash(before),
      'multi-block content hash matches',
    );

    for (final (label, sent) in [
      ('half of the body', after.length ~/ 2),
      ('all but the last byte', after.length - 1),
    ]) {
      var during = false;
      await _upload(
        _vault,
        after,
        rev: rev,
        sendFirst: sent,
        midway: () async => during = await _holds(before),
        drop: true,
      );
      e.check(
        during,
        'with $label sent, a concurrent read finds only the old vault',
      );
      e.check(
        await _staysAs(before, rev),
        'after dropping the connection with $label sent, the old vault stays '
        'the only file, unchanged and openable',
      );
    }

    await _upload(
      _second,
      after,
      sendFirst: after.length ~/ 2,
      midway: () async {},
      drop: true,
    );
    e.check(
      await _staysAs(before, rev),
      'an interrupted create leaves no partial file',
    );

    var during = false;
    final control = await _upload(
      _vault,
      after,
      rev: rev,
      sendFirst: after.length ~/ 2,
      midway: () async => during = await _holds(before),
    );
    e.check(
      control.status == 200 && during && await _holds(after, opens: true),
      'the same upload, paused at half and then completed, is accepted and '
      'replaces the old vault with an openable new one, so the interrupted '
      'requests were valid',
      counter: true,
    );
  }

  /// Whether the folder holds exactly the mapped file with exactly [bytes].
  Future<bool> _holds(Uint8List bytes, {bool opens = false}) async {
    final names = await _list();
    final file = await _request(
      content,
      'files/download',
      arg: {'path': _vault},
    );
    if (names.length != 1 ||
        names.single != 'probe.kdbx' ||
        file.status != 200 ||
        sha256.convert(file.bytes) != sha256.convert(bytes)) {
      return false;
    }
    if (!opens) return true;
    try {
      await KdbxFormat().read(file.bytes, _credentials);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _staysAs(Uint8List bytes, String rev) async {
    for (final delay in settle) {
      await Future<void>.delayed(delay);
      if (!await _holds(bytes, opens: delay == settle.last) ||
          (await _metadata(_vault)).json['rev'] != rev) {
        return false;
      }
    }
    return true;
  }

  Future<Uint8List> _newVault({int attachment = 1024}) async {
    final file = KdbxFormat().create(_credentials, 'Synthetic probe');
    final entry = KdbxEntry.create(file, file.body.rootGroup);
    file.body.rootGroup.addEntry(entry);
    entry
      ..setString(KdbxKeyCommon.TITLE, PlainValue('Synthetic'))
      ..createBinary(
        isProtected: false,
        name: 'random.bin',
        bytes: Uint8List.fromList(
          List.generate(attachment, (_) => _random.nextInt(256)),
        ),
      );
    return Uint8List.fromList(await file.save());
  }

  // --------------------------------------------------- session and folder

  Future<void> _signIn(Future<String> Function(Uri url) askCode) async {
    final verifier = _randomUrlSafe(48);
    final challenge = base64Url
        .encode(sha256.convert(ascii.encode(verifier)).bytes)
        .replaceAll('=', '');
    // No redirect_uri: Dropbox shows the code for the user to copy.
    final code = await askCode(
      Uri.https('www.dropbox.com', '/oauth2/authorize', {
        'client_id': appKey,
        'response_type': 'code',
        'code_challenge': challenge,
        'code_challenge_method': 'S256',
        'token_access_type': 'offline',
        'scope': _scopes.join(' '),
      }),
    );
    if (code.isEmpty) throw const ProbeError('Nessun codice inserito.');
    _secrets.addAll([appKey, verifier, code]);
    final reply = await _send(
      api.replace(path: '/oauth2/token'),
      headers: {'Content-Type': 'application/x-www-form-urlencoded'},
      body: utf8.encode(
        Uri(
          queryParameters: {
            'grant_type': 'authorization_code',
            'code': code,
            'code_verifier': verifier,
            'client_id': appKey,
          },
        ).query,
      ),
    );
    _accessToken = reply.json['access_token'] as String?;
    if (reply.status != 200 || _accessToken == null) {
      throw ProbeError('Accesso non riuscito (HTTP ${reply.status}).');
    }
    final granted = '${reply.json['scope']}'.split(' ');
    if (reply.json['refresh_token'] == null ||
        !_scopes.every(granted.contains)) {
      throw const ProbeError(
        "Mancano il refresh token o uno dei quattro permessi dell'app.",
      );
    }
  }

  Future<void> _createFolder() async {
    final stamp = DateTime.now().toUtc().millisecondsSinceEpoch;
    final path = '/custode-probe-$stamp-${_random.nextInt(1 << 32)}';
    _secrets.add(path.substring(1));
    stdout.writeln("Cartella di prova nella cartella dell'app: $path");
    final reply = await _request(
      api,
      'files/create_folder_v2',
      arg: {'path': path, 'autorename': false},
    );
    _expectOk(reply, 'creazione della cartella');
    _folder = path;
  }

  /// Deletes the folder only while it holds nothing but this run's files.
  Future<bool> _removeFolder() async {
    if (_folder == null) return true;
    try {
      final names = await _list();
      if (names.every({'probe.kdbx', 'second.kdbx'}.contains) &&
          (await _delete(_folder!)).status == 200) {
        return true;
      }
    } catch (_) {
      // Reported below.
    }
    stderr.writeln('ATTENZIONE: cancella a mano la cartella $_folder.');
    return false;
  }

  Future<bool> _revoke() async {
    if (_accessToken == null) return true;
    try {
      // Also disables the refresh token issued with this access token.
      if ((await _request(api, 'auth/token/revoke')).status == 200) {
        stdout.writeln('Token revocati.');
        return true;
      }
    } catch (_) {
      // Reported below.
    } finally {
      _accessToken = null;
    }
    stderr.writeln(
      "ATTENZIONE: revoca fallita. Scollega l'app a mano dalle impostazioni "
      'del tuo account Dropbox (App connesse).',
    );
    return false;
  }

  // ----------------------------------------------------------- endpoints

  Future<_Reply> _metadata(String path) =>
      _request(api, 'files/get_metadata', arg: {'path': path});

  Future<_Reply> _delete(String path) =>
      _request(api, 'files/delete_v2', arg: {'path': path});

  Future<List<String>> _list() async {
    final names = <String>[];
    var reply = await _request(
      api,
      'files/list_folder',
      arg: {'path': _folder},
    );
    while (true) {
      _expectOk(reply, 'elenco della cartella');
      for (final entry in reply.json['entries'] as List) {
        names.add((entry as Map)['name'] as String);
      }
      if (reply.json['has_more'] != true) return names;
      reply = await _request(
        api,
        'files/list_folder/continue',
        arg: {'cursor': reply.json['cursor']},
      );
    }
  }

  /// `mode: update(rev)` with [rev], else `mode: add`.
  Future<_Reply> _upload(
    String path,
    Uint8List bytes, {
    String? rev,
    int? sendFirst,
    Future<void> Function()? midway,
    bool drop = false,
  }) => _request(
    content,
    'files/upload',
    arg: {
      'path': path,
      'mode': rev == null ? 'add' : {'.tag': 'update', 'update': rev},
      'autorename': false,
      'strict_conflict': true,
      'mute': true,
      'content_hash': contentHash(bytes),
    },
    body: bytes,
    sendFirst: sendFirst,
    midway: midway,
    drop: drop,
  );

  void _expectOk(_Reply reply, String what) {
    if (reply.status != 200) {
      throw ProbeError(
        'Prova inconcludente: $what, HTTP ${reply.status} (${reply.tag}).',
      );
    }
  }

  // ----------------------------------------------------------- transport

  Future<_Reply> _request(
    Uri host,
    String route, {
    Map<String, Object?>? arg,
    Uint8List? body,
    int? sendFirst,
    Future<void> Function()? midway,
    bool drop = false,
  }) async {
    if (stopped && !_cleaning) {
      throw const ProbeError("Interrotto dall'utente.");
    }
    final rpc = host == api;
    // Arguments are ASCII only here, so the header needs no extra escaping.
    final reply = await _send(
      host.replace(path: '/2/$route'),
      headers: {
        'Authorization': 'Bearer $_accessToken',
        if (rpc && arg != null) 'Content-Type': 'application/json',
        if (body != null) 'Content-Type': 'application/octet-stream',
        if (!rpc) 'Dropbox-API-Arg': jsonEncode(arg),
      },
      body: body ?? (rpc && arg != null ? utf8.encode(jsonEncode(arg)) : null),
      sendFirst: sendFirst,
      midway: midway,
      drop: drop,
    );
    // Not an answer about file semantics: stop instead of recording a result.
    if (reply.status == 401 ||
        reply.status == 403 ||
        reply.status == 429 ||
        reply.status >= 500) {
      throw ProbeError(
        'Prova inconcludente: $route, HTTP ${reply.status} (${reply.tag}).',
      );
    }
    return reply;
  }

  /// With [midway], sends [sendFirst] bytes, waits [hold], runs it while the
  /// request is still open, then drops the connection or sends the rest.
  Future<_Reply> _send(
    Uri uri, {
    required Map<String, String> headers,
    Uint8List? body,
    int? sendFirst,
    Future<void> Function()? midway,
    bool drop = false,
  }) async {
    final request = await _client.postUrl(uri);
    headers.forEach(request.headers.set);
    final bytes = body ?? Uint8List(0);
    request.contentLength = bytes.length;
    if (midway == null) {
      request.add(bytes);
    } else {
      var ended = false;
      unawaited(
        request.done.then<void>(
          (_) => ended = true,
          onError: (_) => ended = true,
        ),
      );
      request.add(Uint8List.sublistView(bytes, 0, sendFirst));
      await request.flush();
      await Future<void>.delayed(hold);
      await midway();
      if (ended) {
        throw const ProbeError(
          'Prova inconcludente: il server ha chiuso la richiesta prima del '
          'corpo completo.',
        );
      }
      if (drop) {
        request.abort();
        return _Reply(0, Uint8List(0), const {});
      }
      request.add(Uint8List.sublistView(bytes, sendFirst!));
    }
    final response = await request.close().timeout(const Duration(minutes: 3));
    final data = BytesBuilder(copy: false);
    await response.timeout(const Duration(minutes: 1)).forEach(data.add);
    final received = data.takeBytes();
    Object? json;
    if (response.headers.contentType?.mimeType == 'application/json') {
      json = jsonDecode(utf8.decode(received));
    }
    _remember(json);
    return _Reply(
      response.statusCode,
      received,
      json is Map<String, dynamic> ? json : const {},
    );
  }

  /// Collects every private value the service returned, so that evidence can
  /// be checked against the real values and not only against patterns.
  void _remember(Object? node) {
    const private = {
      'access_token', 'refresh_token', 'account_id', 'uid', 'id', 'rev', //
      'path_lower', 'path_display', 'cursor', 'upload_session_id',
      'content_hash',
    };
    if (node is List) node.forEach(_remember);
    if (node is Map) {
      node.forEach((key, value) {
        if (value is String && value.length > 5 && private.contains(key)) {
          _secrets.add(value);
        }
        _remember(value);
      });
    }
  }

  String _randomUrlSafe(int bytes) =>
      base64Url.encode(List.generate(bytes, (_) => _random.nextInt(256)));
}
