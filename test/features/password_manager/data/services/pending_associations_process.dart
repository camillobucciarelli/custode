// A second process on the autofill store, spawned by
// desktop_browser_autofill_cache_test.dart the way the browser spawns the
// native host.
import 'dart:io';

import 'package:password_manager/features/password_manager/data/services/desktop_browser_autofill_cache.dart';

Future<void> main(List<String> args) async {
  final directory = Directory(args[1]);
  if (args[0] == 'hold') {
    final lock = await File('${directory.path}/pending_associations.json.lock')
        .open(mode: FileMode.append);
    await lock.lock(FileLock.blockingExclusive);
    stdout.writeln('locked');
    await Future<void>.delayed(const Duration(minutes: 1));
    return;
  }
  final store = DesktopBrowserAutofillCacheStore(directory: directory);
  for (var i = 0; i < int.parse(args[3]); i++) {
    // Null is a refusal, not a loss: the lock stayed taken for its whole
    // bounded wait, which a loaded machine can do. The test's timeout ends it.
    while (await store.savePendingAssociation(
          entryId: 'entry-1',
          target: DesktopBrowserAutofillAssociationTarget(
            type: 'domain',
            value: '${args[2]}$i.example.com',
            displayService: '',
          ),
        ) ==
        null) {}
  }
}
