import '../bloc/vault/vault_state.dart';

/// How many items wait for the user's answer in an open vault. Sync is a
/// status, not an item.
int waitingItemCount(
  VaultState state, {
  int generatedPasswords = 0,
  int oneTimeCodes = 0,
}) =>
    state.passkeyClashes.length +
    state.passkeyOtherVault.length +
    state.passkeyFailures.length +
    state.passkeyUnreadableCount +
    state.pendingAppleAutofillAssociations.length +
    state.pendingAndroidAutofillSaves.length +
    generatedPasswords +
    oneTimeCodes;

/// The only thing a locked vault says about what is waiting: never a site or
/// a username.
String lockedWaitingTitle(int count) =>
    count == 1 ? '1 item is waiting' : '$count items are waiting';

String lockedWaitingBody(int count) =>
    count == 1 ? 'Unlock to review it.' : 'Unlock to review them.';
