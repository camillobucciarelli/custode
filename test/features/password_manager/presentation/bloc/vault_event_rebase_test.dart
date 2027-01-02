// The websites of an edit moved onto a record that changed meanwhile. No vault
// file here: a test that ends at once would delete it while a bloc reads it,
// which Windows refuses.
import 'package:flutter_test/flutter_test.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_custom_field.dart';
import 'package:password_manager/features/password_manager/domain/models/vault_entry.dart';
import 'package:password_manager/features/password_manager/presentation/bloc/vault/vault_event.dart';

void main() {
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
    final moved = UpdateVaultEntry(
      entryId: 'e',
      title: 't',
      username: 'u',
      password: 'typed',
      url: 'w',
      notes: '',
      customFields: mine,
      base: entry(before),
    ).rebasedOn(entry(later));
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
