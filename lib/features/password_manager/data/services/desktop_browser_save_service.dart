import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../../core/utils/display_text.dart';
import '../../domain/models/vault_entry.dart';
import 'browser_exact_origin.dart';
import 'desktop_browser_autofill_cache.dart';

/// What the browser banner proposes for a submitted login.
enum BrowserSaveKind { save, update }

/// How an answer to the banner ended. The names travel to the extension.
enum BrowserSaveResult {
  saved,
  updated,
  dismissed,

  /// The offer expired, was replaced, or never existed.
  gone,

  /// The vault no longer matches what the banner said. Nothing was written.
  changed,
  failed,

  /// The password holds a placeholder another KeePass app would replace, so it
  /// would not be the password there. Nothing was written; the app says why.
  refused,
}

/// [entryId] and [replaced], the password in place, are set for an update only.
/// [username] is the one to show.
typedef BrowserSaveDecision = ({
  BrowserSaveKind kind,
  String? entryId,
  String? replaced,
  String username,
});

/// The open vault, as the coordinator lends it for one session.
///
/// `entries` is what the app has loaded, enough to decide whether to ask:
/// opening the file again costs a key derivation. `loadEntries` reads the file,
/// for the decision that leads to a write.
///
/// `write` creates an entry when `entryId` is null, and otherwise sets only
/// the password of that entry. `isAgreed` is asked right before the write, with
/// the vault held, about what the file holds then: all its entries, or the one
/// to update. On a no, or when that entry is gone, `write` answers false and
/// has written nothing. `isOpen` is asked once more when the new file is ready
/// to replace the old one: encrypting it can take seconds.
typedef BrowserSaveVault = ({
  List<VaultEntry> entries,
  Future<List<VaultEntry>> Function() loadEntries,
  Future<bool> Function({
    required String? entryId,
    required String origin,
    required String username,
    required String password,
    required bool Function(List<VaultEntry> now) isAgreed,
    required bool Function() isOpen,
  })
  write,
});

/// Logins submitted in the browser, waiting for the user to answer the banner.
///
/// A password lives in this process only, for at most [lifetime], and its
/// record goes on any answer, on expiry, when the app locks and on [unbind]
/// (database change, app exit). Dart strings cannot be wiped, so "goes" means
/// unreachable.
class DesktopBrowserSaveService {
  DesktopBrowserSaveService({
    required this.mapper,
    required this.sharedPreferences,
    this.locked,
    this.lockCheck,
    this.endedSessions,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now,
       _neverSites = ValueNotifier(
         List.unmodifiable(
           sharedPreferences.getStringList(neverSitesKey) ?? const [],
         ),
       ) {
    locked?.addListener(_onLock);
  }

  static const neverSitesKey = 'browser_save_never_sites_v1';
  static const lifetime = Duration(minutes: 5);
  static const maxPending = 8;

  /// After this many "Not now" within [lifetime] a site is left alone.
  static const maxDeclines = 3;

  final DesktopBrowserAutofillMetadataMapper mapper;
  final SharedPreferences sharedPreferences;

  /// True while the app shows its lock. The vault is still bound then and the
  /// bridge still up, but nothing is taken in, shown or written.
  final ValueListenable<bool>? locked;

  /// The same by the clock: after a sleep an answer can arrive before the
  /// timer that sets [locked].
  final bool Function()? lockCheck;

  /// Counts the sessions that ended, so that a login of one never reaches the
  /// next, even of the same vault.
  final int Function()? endedSessions;
  final DateTime Function() _clock;
  final ValueNotifier<List<String>> _neverSites;
  final _random = Random.secure();
  final _pending = <String, _PendingSave>{};
  final _declines = <({String origin, String username, DateTime at})>[];

  BrowserSaveVault? _vault;
  String? _vaultId;

  /// Changes with a lock or another database, not with a reload or a rename of
  /// this one.
  int _session = 0;
  (int, int) get _openSession => (_session, endedSessions?.call() ?? 0);

  /// The bridge advertises the capability only while this holds.
  bool get isBound => _vault != null;

  bool get isLocked => (lockCheck?.call() ?? false) || (locked?.value ?? false);

  @visibleForTesting
  int get pendingCount => _pending.length;

  /// Lends the open vault. A reload or a rename of the same one keeps what is
  /// waiting.
  /// [vaultId] is what stays the same across a rename; [databasePath] without it.
  void bind({
    required String databasePath,
    String? vaultId,
    required BrowserSaveVault vault,
  }) {
    final id = vaultId ?? databasePath;
    if (id != _vaultId) unbind();
    _vaultId = id;
    _vault = vault;
  }

  void unbind() {
    _vault = null;
    _vaultId = null;
    _declines.clear();
    refusedSite.value = null;
    _forgetAll();
  }

  void _onLock() {
    if (locked!.value) _forgetAll();
  }

  /// An accept already on its way writes nothing after this.
  void _forgetAll() {
    _session++;
    _pending.keys.toList().forEach(_drop);
  }

  /// Holds a submitted login if there is something to propose, and answers
  /// with the opaque id of the proposal, or null.
  ///
  /// [replaces] is the earlier proposal of the same tab: a second attempt at
  /// signing in makes the first one worthless.
  String? capture({
    required String origin,
    required String username,
    required String password,
    required bool isNewPassword,
    String? replaces,
  }) {
    if (replaces != null) _drop(replaces);
    final vault = _vault;
    if (vault == null || isLocked || !_mayAsk(origin, username)) return null;
    final save = _PendingSave(
      origin: origin,
      username: username,
      password: password,
      isNewPassword: isNewPassword,
      expiresAt: _clock().add(lifetime),
      session: _openSession,
    );
    final decision = _decide(save, vault.entries);
    if (decision == null) return null;
    save.replaced = decision.replaced;

    while (_pending.length >= maxPending) {
      _drop(_pending.keys.first);
    }
    final id = base64Url.encode(List.generate(18, (_) => _random.nextInt(256)));
    save.expiry = Timer(lifetime, () => _drop(id));
    _pending[id] = save;
    return id;
  }

  /// What to show for [id] now, or null when there is nothing left to ask.
  BrowserSaveDecision? offer(String id, {required String origin}) {
    final save = _live(id, origin);
    if (save == null) return null;
    final decision = _decide(save, _vault!.entries);
    if (decision == null) _drop(id);
    return decision;
  }

  /// Writes the login if it still is the [kind] the user agreed to. The record
  /// goes first, so one answer writes at most once.
  Future<BrowserSaveResult> accept(
    String id, {
    required String origin,
    required BrowserSaveKind kind,
  }) async {
    final vault = _vault;
    final save = _live(id, origin);
    if (vault == null || save == null) return BrowserSaveResult.gone;
    _drop(id);
    if (hasFieldPlaceholder(save.password)) {
      refusedSite.value = origin;
      return BrowserSaveResult.refused;
    }
    // False from the first lock on, unlocked again or not.
    bool isOpen() => !isLocked && save.session == _openSession;
    try {
      final decision = _decide(save, await vault.loadEntries());
      if (!isOpen()) return BrowserSaveResult.gone;
      if (decision == null || decision.kind != kind) {
        return BrowserSaveResult.changed;
      }
      final written = await vault.write(
        entryId: decision.entryId,
        origin: origin,
        username: decision.username,
        password: save.password,
        isOpen: isOpen,
        // A lock, a sync or an edit may have come since the file was read.
        isAgreed: (now) => isOpen() && _decide(save, now) == decision,
      );
      if (!written) {
        return isOpen() ? BrowserSaveResult.changed : BrowserSaveResult.gone;
      }
      return kind == BrowserSaveKind.save
          ? BrowserSaveResult.saved
          : BrowserSaveResult.updated;
    } catch (_) {
      return BrowserSaveResult.failed;
    }
  }

  /// Forgets [id]. [byUser] is "Not now": the same account is not proposed
  /// again for [lifetime]. Otherwise the login failed or its tab is gone.
  void dismiss(String id, {required String origin, required bool byUser}) {
    final save = _live(id, origin);
    if (save == null) return;
    _drop(id);
    if (byUser) {
      _declines.add((origin: origin, username: save.username, at: _clock()));
    }
  }

  /// Sites the user does not want to be asked about, as exact origins.
  ValueListenable<List<String>> get neverSites => _neverSites;

  /// The site whose login was refused last, until the app has said why.
  final refusedSite = ValueNotifier<String?>(null);

  /// "Never for this site", for the site of the waiting [id] only.
  Future<BrowserSaveResult> never(String id, {required String origin}) async {
    if (_live(id, origin) == null) return BrowserSaveResult.gone;
    _pending.keys
        .where((other) => _pending[other]!.origin == origin)
        .toList()
        .forEach(_drop);
    return await _setNeverSites({..._neverSites.value, origin}.toList()..sort())
        ? BrowserSaveResult.dismissed
        : BrowserSaveResult.failed;
  }

  /// Asks again on [site]. False when the choice could not be stored.
  Future<bool> allowAgain(String site) => _setNeverSites([
    for (final other in _neverSites.value)
      if (other != site) other,
  ]);

  Future<bool> _setNeverSites(List<String> sites) async {
    try {
      if (!await sharedPreferences.setStringList(neverSitesKey, sites)) {
        return false;
      }
    } catch (_) {
      return false;
    }
    _neverSites.value = List.unmodifiable(sites);
    return true;
  }

  bool _mayAsk(String origin, String username) {
    if (overlayOriginMatch(
          serviceIdentifiers: [
            for (final site in _neverSites.value)
              DesktopBrowserAutofillServiceIdentifier(
                type: exactOriginServiceIdentifierType,
                value: site,
              ),
          ],
          origin: origin,
        ) !=
        null) {
      return false;
    }
    final now = _clock();
    _declines.removeWhere((no) => now.difference(no.at) >= lifetime);
    final here = _declines.where((no) => no.origin == origin);
    return here.length < maxDeclines &&
        !here.any((no) => _sameUser(no.username, username));
  }

  /// Save, update, or null for nothing to propose.
  ///
  /// Null also when several entries could be the one to change, or when the
  /// page never said whose password it was and the site has entries: guessing
  /// there could overwrite the wrong account.
  BrowserSaveDecision? _decide(_PendingSave save, List<VaultEntry> entries) {
    final here = entries.where((entry) {
      final metadata = mapper.mapEntry(
        entry,
        updatedAtEpochMs: 0,
        requirePassword: false,
      );
      return metadata != null &&
          overlayOriginMatch(
                serviceIdentifiers: metadata.serviceIdentifiers,
                origin: save.origin,
              ) !=
              null;
    }).toList();
    List<VaultEntry> named(String name) => [
      for (final entry in here)
        if (_sameUser(entry.username, name)) entry,
    ];
    // A page chose it, and it ends up in the vault.
    final storedName = siteFieldText(save.username);
    // The name as submitted comes first: "a{b}" and "a(b)" are two accounts.
    var same = named(save.username);
    if (same.isEmpty) same = named(storedName);
    if (storedName.isEmpty && same.isEmpty && here.isNotEmpty) {
      // A change-password form names nobody: with one account it is that one,
      // and the banner says which.
      if (!save.isNewPassword || here.length > 1) return null;
      same = here;
    }
    if (same.any((entry) => entry.password == save.password)) return null;
    if (same.length > 1) return null;
    final entry = same.firstOrNull;
    // Changed since the login was submitted, in the app or by a sync: that
    // password is the newer one.
    if (save.replaced != null && save.replaced != entry?.password) return null;
    return entry == null
        ? (
            kind: BrowserSaveKind.save,
            entryId: null,
            replaced: null,
            username: storedName,
          )
        : (
            kind: BrowserSaveKind.update,
            entryId: entry.id,
            replaced: entry.password,
            username: entry.username,
          );
  }

  static bool _sameUser(String a, String b) =>
      a.trim().toLowerCase() == b.trim().toLowerCase();

  /// A suspended computer stalls timers, so the age is checked on use too.
  _PendingSave? _live(String id, String origin) {
    final save = _pending[id];
    if (save == null || save.origin != origin || isLocked) return null;
    if (_clock().isBefore(save.expiresAt) && save.session == _openSession) {
      return save;
    }
    _drop(id);
    return null;
  }

  void _drop(String id) => _pending.remove(id)?.expiry?.cancel();
}

class _PendingSave {
  _PendingSave({
    required this.origin,
    required this.username,
    required this.password,
    required this.isNewPassword,
    required this.expiresAt,
    required this.session,
  });

  final String origin;
  final String username;
  final String password;
  final bool isNewPassword;
  final DateTime expiresAt;
  final (int, int) session;
  Timer? expiry;

  /// The password an update would replace, as it was at the submit.
  String? replaced;
}
