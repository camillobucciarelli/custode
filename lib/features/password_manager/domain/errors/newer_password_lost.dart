/// Saving the editor would replace a password that changed while it was open,
/// and the vault's history limits leave no copy of it. Nothing was written:
/// the user decides.
final class NewerPasswordLost implements Exception {
  const NewerPasswordLost(this.newerPassword);

  final String newerPassword;

  @override
  String toString() => 'NewerPasswordLost(<redacted>)';
}
