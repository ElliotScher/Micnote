// Reading what was said for the GitHub lookups, as the CLI does
// (core/cli/github.cpp): the pull request's number, and the one
// repository named.

bool _wordChar(String c) => RegExp(r'[A-Za-z0-9_\-./]').hasMatch(c);

/// The pull request number said, if any: "PR 12", "pull request 12",
/// "PR number 12", "#12".
int? saidPrNumber(String said) {
  final s = said.toLowerCase();
  for (final lead in const [
    'pull request number ',
    'pull request ',
    'pr number ',
    'pr ',
    'pr#',
    '#',
  ]) {
    for (var at = s.indexOf(lead); at >= 0; at = s.indexOf(lead, at + 1)) {
      // "upr 12", "sprint 5"
      if (lead[0] != '#' && at > 0 && _wordChar(s[at - 1])) continue;
      final digits = RegExp(r'^\d+').stringMatch(s.substring(at + lead.length));
      if (digits == null) continue;
      final end = at + lead.length + digits.length;
      final whole = end == s.length || !RegExp(r'[a-z0-9]').hasMatch(s[end]);
      final n = int.parse(digits);
      if (whole && n > 0) return n;
    }
  }
  return null;
}

/// `name` as a whole word of `text` (both lower case).
bool _said(String text, String name) {
  if (name.isEmpty) return false;
  for (var at = text.indexOf(name); at >= 0; at = text.indexOf(name, at + 1)) {
    final end = at + name.length;
    if ((at == 0 || !_wordChar(text[at - 1])) &&
        (end == text.length || !_wordChar(text[end]))) {
      return true;
    }
  }
  return false;
}

/// The one repository of `repos` (full names) named in `said`, in full or
/// by its own name; null if none is, or more than one.
String? namedRepo(String said, Iterable<String> repos) {
  final s = said.toLowerCase();
  final named = [
    for (final full in repos)
      if (_said(s, full.toLowerCase()) ||
          _said(s, full.toLowerCase().substring(full.indexOf('/') + 1)))
        full,
  ];
  return named.length == 1 ? named.single : null;
}
