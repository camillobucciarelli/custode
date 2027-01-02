import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_autofill_cache.dart';
import 'package:password_manager/features/password_manager/data/services/desktop_browser_save_service.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_entry.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _origin = 'https://example.com';

VaultEntry _entry({
  String id = 'a',
  String username = 'alice',
  String password = 'old',
  String url = _origin,
}) => VaultEntry(
  id: id,
  groupId: 'root',
  title: 'Example',
  username: username,
  password: password,
  url: url,
  notes: '',
);

void main() {
  late DateTime now;
  late DesktopBrowserSaveService service;
  late List<({String? entryId, String username, String password})> writes;
  late ValueNotifier<bool> locked;
  Object? writeError;

  /// What happens, and what the file holds, when the write gets its turn.
  Future<void> Function()? beforeWrite;
  List<VaultEntry>? inFile;

  void open(List<VaultEntry> entries, {String path = '/a.kdbx'}) =>
      service.bind(
        databasePath: path,
        vault: (
          entries: entries,
          loadEntries: () async => entries,
          write:
              ({
                required entryId,
                required origin,
                required username,
                required password,
                required isAgreed,
                required isOpen,
              }) async {
                if (writeError case final error?) throw error;
                await beforeWrite?.call();
                if (!isAgreed(inFile ?? entries)) return false;
                writes.add((
                  entryId: entryId,
                  username: username,
                  password: password,
                ));
                return true;
              },
        ),
      );

  String? capture({
    String origin = _origin,
    String username = 'alice',
    String password = 'new',
    bool isNewPassword = false,
    String? replaces,
  }) => service.capture(
    origin: origin,
    username: username,
    password: password,
    isNewPassword: isNewPassword,
    replaces: replaces,
  );

  Future<DesktopBrowserSaveService> build() async => DesktopBrowserSaveService(
    mapper: const DesktopBrowserAutofillMetadataMapper(),
    sharedPreferences: await SharedPreferences.getInstance(),
    locked: locked,
    clock: () => now,
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    now = DateTime(2027);
    writes = [];
    writeError = beforeWrite = inFile = null;
    locked = ValueNotifier(false);
    service = await build();
  });
  tearDown(() => service.unbind());

  test('a new account is a save, a new password is an update', () {
    open([_entry()]);
    expect(service.offer(capture(username: 'bob')!, origin: _origin), (
      kind: BrowserSaveKind.save,
      entryId: null,
      replaced: null,
      username: 'bob',
    ));
    // Names differ in case only: one account, shown as the vault has it.
    expect(service.offer(capture(username: 'Alice')!, origin: _origin), (
      kind: BrowserSaveKind.update,
      entryId: 'a',
      replaced: 'old',
      username: 'alice',
    ));
  });

  test('what the vault already holds is not proposed', () {
    open([_entry()]);
    expect(capture(password: 'old'), isNull);
    expect(service.pendingCount, 0);
  });

  test('www pairs with the bare host, another host or scheme does not', () {
    open([_entry()]);
    expect(capture(origin: 'https://www.example.com', password: 'old'), isNull);
    final other = capture(origin: 'https://evil.example.com', password: 'old');
    expect(
      service.offer(other!, origin: 'https://evil.example.com')!.kind,
      BrowserSaveKind.save,
    );
  });

  test('several matching entries are never guessed between', () {
    open([_entry(), _entry(id: 'b', password: 'older')]);
    expect(capture(), isNull);
  });

  test('a form that names nobody updates a lone account, and only when the '
      'password is a new one', () {
    open([_entry()]);
    expect(capture(username: ''), isNull);
    expect(
      service
          .offer(capture(username: '', isNewPassword: true)!, origin: _origin)!
          .username,
      'alice',
    );
    open([_entry(), _entry(id: 'b', username: 'bob')]);
    expect(capture(username: '', isNewPassword: true), isNull);
  });

  test('a password another KeePass app would change is refused, save or '
      'update, and the app is told the site only', () async {
    open([_entry()]);
    for (final username in ['bob', 'alice']) {
      final id = capture(username: username, password: 'x{REF:P@T:Bank}')!;
      final kind = service.offer(id, origin: _origin)!.kind;
      expect(
        await service.accept(id, origin: _origin, kind: kind),
        BrowserSaveResult.refused,
      );
      expect(service.refusedSite.value, _origin);
      expect(service.pendingCount, 0);
      service.refusedSite.value = null;
    }
    expect(writes, isEmpty);

    // A brace is not a placeholder.
    final id = capture(password: 'x{y}z')!;
    expect(
      await service.accept(id, origin: _origin, kind: BrowserSaveKind.update),
      BrowserSaveResult.updated,
    );
    expect(service.refusedSite.value, isNull);
  });

  test('a user name cannot bring a placeholder into the vault, and still '
      'finds its account', () async {
    open([]);
    final id = capture(username: '{PASSWORD}\u0001')!;
    await service.accept(id, origin: _origin, kind: BrowserSaveKind.save);
    expect(writes.single.username, '(PASSWORD)');

    for (final stored in ['(PASSWORD)', '{PASSWORD}']) {
      open([_entry(username: stored)]);
      expect(capture(username: '{PASSWORD}', password: 'old'), isNull);
    }
  });

  test('the name as submitted wins over its stored form, in any order, and '
      'never the other way round', () async {
    final exact = _entry(id: 'exact', username: 'a{b}');
    final stored = _entry(id: 'stored', username: 'a(b)');
    for (final entries in [
      [exact, stored],
      [stored, exact],
    ]) {
      for (final (username, id) in [('a{b}', 'exact'), ('a(b)', 'stored')]) {
        open(entries);
        final save = capture(username: username)!;
        expect(service.offer(save, origin: _origin)!.entryId, id);
        await service.accept(
          save,
          origin: _origin,
          kind: BrowserSaveKind.update,
        );
        expect(writes.removeLast().entryId, id);
      }
    }
    // Another account, not a brace record under its stored name.
    open([exact]);
    expect(
      service.offer(capture(username: 'a(b)')!, origin: _origin)!.kind,
      BrowserSaveKind.save,
    );
  });

  test('accept writes once, and only what was agreed to', () async {
    open([_entry()]);
    final id = capture()!;
    expect(
      await service.accept(id, origin: _origin, kind: BrowserSaveKind.update),
      BrowserSaveResult.updated,
    );
    expect(writes.single, (entryId: 'a', username: 'alice', password: 'new'));
    expect(
      await service.accept(id, origin: _origin, kind: BrowserSaveKind.update),
      BrowserSaveResult.gone,
    );

    // Shown as a new account, but the vault got one in the meantime.
    open([]);
    final stale = capture()!;
    open([_entry()]);
    expect(
      await service.accept(stale, origin: _origin, kind: BrowserSaveKind.save),
      BrowserSaveResult.changed,
    );
    expect(writes, hasLength(1));
  });

  test('a write that fails says so', () async {
    open([]);
    writeError = StateError('read-only');
    expect(
      await service.accept(
        capture()!,
        origin: _origin,
        kind: BrowserSaveKind.save,
      ),
      BrowserSaveResult.failed,
    );
    expect(service.pendingCount, 0);
  });

  test('an id is worthless on another origin, and stays good on its own', () {
    open([]);
    final id = capture()!;
    expect(service.offer(id, origin: 'https://evil.test'), isNull);
    service.dismiss(id, origin: 'https://evil.test', byUser: true);
    expect(service.offer(id, origin: _origin), isNotNull);
  });

  test('locking or changing vault forgets everything, a reload does not', () {
    open([]);
    final id = capture()!;
    open([_entry(id: 'z', username: 'zoe')]);
    expect(service.offer(id, origin: _origin), isNotNull);
    open([], path: '/b.kdbx');
    expect(service.pendingCount, 0);

    capture();
    service.unbind();
    expect(service.pendingCount, 0);
    expect(service.isBound, isFalse);
    expect(capture(), isNull);
  });

  test('the app locking forgets everything and takes nothing in', () async {
    open([]);
    final id = capture()!;
    locked.value = true;
    expect(service.pendingCount, 0);
    expect(service.isBound, isTrue, reason: 'the vault itself stays open');
    expect(capture(), isNull);
    locked.value = false;
    expect(service.offer(id, origin: _origin), isNull);
    expect(
      await service.accept(id, origin: _origin, kind: BrowserSaveKind.save),
      BrowserSaveResult.gone,
    );
    expect(capture(), isNotNull);
  });

  test('a lock refuses an accept that is already on its way', () async {
    open([]);
    final id = capture()!;
    final turn = Completer<void>();
    beforeWrite = () => turn.future;
    final answer = service.accept(
      id,
      origin: _origin,
      kind: BrowserSaveKind.save,
    );
    await pumpEventQueue();
    locked.value = true;
    // Unlocked again before the write gets its turn: still a no.
    locked.value = false;
    turn.complete();
    expect(await answer, BrowserSaveResult.gone);
    expect(writes, isEmpty);
  });

  test('an edit or a sync before the write is not overwritten', () async {
    for (final now in <List<VaultEntry>>[
      [_entry(username: 'bob')],
      [_entry(password: 'new')],
      [_entry(url: 'https://other.test')],
      [_entry(id: 'b')],
    ]) {
      open([_entry()]);
      inFile = now;
      expect(
        await service.accept(
          capture()!,
          origin: _origin,
          kind: BrowserSaveKind.update,
        ),
        BrowserSaveResult.changed,
      );
    }
    open([]);
    inFile = [_entry()];
    expect(
      await service.accept(
        capture()!,
        origin: _origin,
        kind: BrowserSaveKind.save,
      ),
      BrowserSaveResult.changed,
      reason: 'a sync brought the account in',
    );
    expect(writes, isEmpty);
  });

  test('two accepts at once write once', () async {
    open([]);
    final id = capture()!;
    Future<BrowserSaveResult> accept() =>
        service.accept(id, origin: _origin, kind: BrowserSaveKind.save);
    expect(await Future.wait([accept(), accept()]), [
      BrowserSaveResult.saved,
      BrowserSaveResult.gone,
    ]);
    expect(writes, hasLength(1));
  });

  test('five minutes by the clock, even if timers stood still', () {
    open([]);
    final id = capture()!;
    now = now.add(DesktopBrowserSaveService.lifetime);
    expect(service.offer(id, origin: _origin), isNull);
    expect(service.pendingCount, 0);
  });

  testWidgets('five minutes by the timer, with nobody asking', (tester) async {
    open([]);
    capture();
    await tester.pump(DesktopBrowserSaveService.lifetime);
    expect(service.pendingCount, 0);
  });

  test('a page cannot pile up or repeat proposals', () {
    open([]);
    for (var i = 0; i < 50; i++) {
      capture(username: 'u$i');
    }
    expect(service.pendingCount, DesktopBrowserSaveService.maxPending);

    final first = capture()!;
    final second = capture(password: 'newer', replaces: first)!;
    expect(service.offer(first, origin: _origin), isNull);
    service.dismiss(second, origin: _origin, byUser: true);
    expect(capture(), isNull, reason: 'the user just said no to this one');

    for (final name in ['x', 'y']) {
      service.dismiss(capture(username: name)!, origin: _origin, byUser: true);
    }
    expect(capture(username: 'w'), isNull, reason: 'three times no');
    now = now.add(DesktopBrowserSaveService.lifetime);
    expect(capture(username: 'w'), isNotNull);
  });

  test('a failed login is dropped without counting as a no', () {
    open([]);
    service.dismiss(capture()!, origin: _origin, byUser: false);
    expect(capture(), isNotNull);
  });

  test('never is remembered as the site alone, and can be undone', () async {
    open([]);
    expect(
      await service.never(capture()!, origin: _origin),
      BrowserSaveResult.dismissed,
    );
    expect(capture(), isNull);
    expect(capture(origin: 'https://www.example.com'), isNull);
    expect(capture(origin: 'https://other.test'), isNotNull);

    final preferences = await SharedPreferences.getInstance();
    expect(preferences.getKeys(), {DesktopBrowserSaveService.neverSitesKey});
    final reopened = await build();
    expect(reopened.neverSites.value, [_origin]);

    expect(await service.allowAgain(_origin), isTrue);
    expect(capture(), isNotNull);
  });

  test('never needs a live proposal for that very site', () async {
    open([]);
    final id = capture()!;
    expect(
      await service.never(id, origin: 'https://victim.test'),
      BrowserSaveResult.gone,
    );
    expect(service.neverSites.value, isEmpty);
  });
}
