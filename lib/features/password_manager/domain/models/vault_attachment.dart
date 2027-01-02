import 'package:equatable/equatable.dart';

class VaultAttachment extends Equatable {
  const VaultAttachment({
    required this.key,
    required this.name,
    required this.size,
    this.digest,
  });

  final String key;
  final String name;
  final int size;

  /// Hash of the content, only where a replaced file must be told from the old
  /// one: loading the vault does not compute it.
  final String? digest;

  @override
  List<Object?> get props => [key, name, size, digest];
}
