import '../../../../core/utils/public_suffix_list.dart';

/// Whether [domain] is a public suffix (`com`, `co.uk`, `github.io`): a name
/// under which unrelated parties register, so none of them may use it as a
/// relying-party id.
///
/// [domain] is lower-case ASCII, as browsers send hosts. Like Chrome, a
/// top-level name the list does not know counts as a suffix of one label, so
/// `home.lan` can be the id of `login.home.lan`.
bool isPublicSuffixRpId(String domain) {
  final labels = domain.split('.');
  if (labels.length < 2 || labels.any((label) => label.isEmpty)) return true;
  if (registrableDomain(domain) != null) return false;
  // Null also stands for an unknown top-level name. Three labels in front
  // clear every rule, so a second null can only mean that.
  return registrableDomain('a.a.a.${labels.last}') != null;
}
