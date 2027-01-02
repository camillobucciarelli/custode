// A late answer to "Replace the newer password?", on a real vault file: what
// the record got since the question stays, and what is left out is named.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kdbx/kdbx.dart';
import 'package:password_manager/features/password_manager/data/services/database_path_mutex.dart';
import 'package:password_manager/features/password_manager/data/services/vault_kdbx_service.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_custom_field.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_entry.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_snapshot.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/vault/vault_bloc.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/vault/vault_event.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/vault/vault_state.dart';

import 'vault/vault_bloc_harness.dart';

const _master = 'secret';
const _a = VaultCustomField(key: 'A', value: 'a', isProtected: true);
const _b = VaultCustomField(key: 'B', value: 'b');
const _mineA = VaultCustomField(key: 'A', value: 'mine', isProtected: true);

void main() {
  late String path;
  late File file;
  late VaultKdbxService vault;
  late VaultBloc bloc;
  late List<String> infos;

  Future<VaultEntry> record() async => (await vault.loadAllEntries(
    databasePath: path,
    password: _master,
  )).single;

  Future<VaultState> until(bool Function(VaultState state) test) async =>
      test(bloc.state) ? bloc.state : await bloc.stream.firstWhere(test);

  UpdateVaultEntry edit(
    VaultEntry from, {
    String? title,
    String? password,
    List<VaultCustomField>? fields,
    List<String> remove = const [],
    List<String> add = const [],
  }) => UpdateVaultEntry(
    entryId: from.id,
    title: title ?? from.title,
    username: from.username,
    password: password ?? from.password,
    openedPassword: from.password,
    url: from.url,
    notes: from.notes,
    customFields: fields ?? from.customFields,
    removedAttachmentKeys: remove,
    attachmentPaths: add,
  );

  /// Another app or a browser writes the record: the bloc has not seen it.
  Future<void> elsewhere({String? password, String? url}) => vault.patchEntry(
    databasePath: path,
    password: _master,
    entryId: bloc.state.allEntries.single.id,
    change: (_) => (password: password, url: url, customFields: null),
  );

  Future<void> save(UpdateVaultEntry event) async {
    final done = bloc.stream
        .firstWhere((state) => state.isSaving)
        .then((_) => bloc.stream.firstWhere((state) => !state.isSaving));
    bloc.add(event);
    await done;
  }

  Future<void> ask({
    String? title,
    List<VaultCustomField>? fields,
    List<String> remove = const [],
  }) async {
    await elsewhere(password: 'p1');
    await save(
      edit(
        bloc.state.allEntries.single,
        title: title,
        password: 'typed',
        fields: fields,
        remove: remove,
      ),
    );
    expect(bloc.state.pendingOverwrite, isNotNull);
  }

  Future<VaultEntry> replace() async {
    final question = bloc.state.pendingOverwrite!;
    await save(
      question.withPassword(
        question.password,
        opened: question.openedPassword!,
        answersOverwrite: true,
      ),
    );
    await pumpEventQueue();
    final after = await record();
    expect(after.password, 'typed');
    return after;
  }

  setUp(() async {
    final directory = await Directory.systemTemp.createTemp('kv-late-');
    addTearDown(() => directory.delete(recursive: true));
    path = '${directory.path}/v.kdbx';
    final created = KdbxFormat().create(
      Credentials(ProtectedValue.fromString(_master)),
      'V',
    );
    created.body.meta.historyMaxItems.set(0);
    await File(path).writeAsBytes(await created.save());
    vault = VaultKdbxService(mutex: DatabasePathMutex());
    final root = await vault.loadVault(databasePath: path, password: _master);
    final id = await vault.createEntry(
      databasePath: path,
      password: _master,
      groupId: root.rootGroupId,
      title: 'T',
      username: 'u',
      entryPassword: 'p0',
      url: 'w',
      notes: 'n',
      customFields: const [_a, _b],
    );
    file = File('${directory.path}/k.bin')
      ..writeAsBytesSync(List.filled(32, 1));
    final first = await record();
    await vault.updateEntry(
      databasePath: path,
      password: _master,
      entryId: id,
      title: first.title,
      username: first.username,
      entryPassword: first.password,
      url: first.url,
      notes: first.notes,
      customFields: first.customFields,
      addedAttachmentPaths: [file.path],
    );
    bloc = buildTestVaultBloc(
      databasePath: path,
      kdbx: vault,
      snapshot: const VaultSnapshot(
        rootGroupId: '',
        currentGroupId: '',
        groups: [],
        entries: [],
        allEntries: [],
      ),
    )..add(const InitializeVault());
    addTearDown(() => bloc.close());
    infos = [];
    await until((state) => state.allEntries.isNotEmpty && !state.isLoading);
    final messages = bloc.stream.listen((state) {
      if (state.infoMessage case final text? when !infos.contains(text)) {
        infos.add(text);
      }
    });
    addTearDown(messages.cancel);
  });

  test('a file replaced by one of the same size stays', () async {
    await ask(remove: ['k.bin']);
    file.writeAsBytesSync(List.filled(32, 2));
    await save(edit(await record(), remove: ['k.bin'], add: [file.path]));
    final after = await replace();
    expect(after.attachments.map((file) => file.key), ['k.bin']);
    expect(infos.single, contains('not saved: removed attachments.'));
  });

  test('the file the first edit removed is removed', () async {
    await ask(remove: ['k.bin']);
    await save(edit(await record(), title: 'Later'));
    final after = await replace();
    expect(after.attachments, isEmpty);
    expect(after.title, 'Later');
    expect(infos, isEmpty);
  });

  test('changes to different custom fields are both kept', () async {
    await ask(fields: const [_mineA, _b]);
    const laterB = VaultCustomField(key: 'B', value: 'later');
    const added = VaultCustomField(key: 'C', value: 'c', isProtected: true);
    await save(edit(await record(), fields: const [_a, laterB, added]));
    final after = await replace();
    expect(after.customFields, unorderedEquals([_mineA, laterB, added]));
    expect(infos, isEmpty);
  });

  test('another order of the custom fields is no change', () async {
    await ask(fields: const [_mineA]);
    await save(edit(await record(), title: 'Later', fields: const [_b, _a]));
    final after = await replace();
    expect(after.customFields, [_mineA], reason: 'B was removed');
    expect(infos, isEmpty);
  });

  test('of a custom field changed twice the later one stays, whatever the '
      'case of its name', () async {
    await ask(
      fields: const [
        VaultCustomField(key: 'a', value: 'mine'),
        _b,
      ],
    );
    const later = VaultCustomField(key: 'A', value: 'later', isProtected: true);
    await save(edit(await record(), fields: const [later, _b]));
    final after = await replace();
    expect(after.customFields, unorderedEquals([later, _b]));
    expect(infos.single, contains('not saved: custom fields.'));
  });

  test('a change the app has not loaded yet stays too', () async {
    await ask(title: 'Mine');
    await elsewhere(url: 'elsewhere');
    final after = await replace();
    expect((after.title, after.url), ('Mine', 'elsewhere'));
  });

  // The editor numbers the websites again on every save.
  List<VaultCustomField> sites(List<String> urls) => [
    for (final (i, url) in urls.indexed)
      VaultCustomField(key: 'KP2A_URL_${i + 1}', value: url),
  ];

  ({List<VaultCustomField> fields, List<String> dropped}) rebase(
    List<VaultCustomField> before,
    List<VaultCustomField> mine,
    List<VaultCustomField> later,
  ) {
    VaultEntry entry(List<VaultCustomField> fields) => VaultEntry(
      id: 'e',
      groupId: 'g',
      title: 't',
      username: 'u',
      password: '',
      url: 'w',
      notes: '',
      customFields: fields,
    );
    final from = entry(before);
    final moved = edit(
      from,
      fields: mine,
    ).withPassword('typed', opened: '', base: from).rebasedOn(entry(later));
    return (fields: moved.fields.customFields, dropped: moved.dropped);
  }

  test('a website neither edit touched stays', () {
    final moved = rebase(sites(['x', 'y']), sites(['y']), sites(['L', 'y']));
    expect(moved.fields, sites(['L', 'y']));
    expect(moved.dropped, ['websites']);
  });

  test('of any two edits of the websites none loses one in silence', () {
    List<List<String>> edits(List<String> urls, String added) => [
      for (final i in urls.indexed) [...urls]..removeAt(i.$1),
      for (final i in urls.indexed) [...urls]..[i.$1] = added,
      [...urls, added],
      urls,
    ];
    var pairs = 0;
    for (final before in [
      ['x'],
      ['x', 'y'],
      ['x', 'y', 'z'],
    ]) {
      for (final mine in edits(before, 'M')) {
        for (final later in edits(before, 'L')) {
          pairs++;
          final moved = rebase(sites(before), sites(mine), sites(later));
          final reason = '$before, $mine, $later';
          final got = [for (final field in moved.fields) field.value];
          final conflict = mine != before && later != before;
          // Two edits that came to the same list are no conflict.
          final equal = mine.join() == later.join();
          expect(got, later == before ? mine : later, reason: reason);
          expect(
            moved.dropped,
            conflict && !equal ? ['websites'] : isEmpty,
            reason: reason,
          );
        }
      }
    }
    expect(pairs, 116);
  });

  test('a website whose name became a secret field is numbered again', () {
    const secret = VaultCustomField(
      key: 'kp2a_url_1',
      value: 's',
      isProtected: true,
    );
    final moved = rebase(const [], sites(['M', 'N']), const [secret]);
    expect(moved.fields, [
      secret,
      const VaultCustomField(key: 'KP2A_URL_3', value: 'M'),
      const VaultCustomField(key: 'KP2A_URL_2', value: 'N'),
    ]);
    expect(moved.dropped, isEmpty);
  });
}
