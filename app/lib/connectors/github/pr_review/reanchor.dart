// Moving a review's comments onto a pull request that changed after it was
// drafted (stage 4 §4.6). A comment stays with the text of its line: in the
// new diff, the same file and side, a line with the same text, the nearest
// to where it was. A comment whose line is gone (or whose file is) is left
// where it was and flagged, for the user to move or delete.
import 'diff_parse.dart';

class Reanchored {
  const Reanchored(this.comments, this.flagged);

  /// Every comment, in the same order: moved where it could be.
  final List<Map<String, Object?>> comments;

  /// The indexes of those that couldn't be placed.
  final List<int> flagged;
}

Reanchored reanchor(
  List<Map<String, Object?>> comments,
  List<DiffFile> before,
  List<DiffFile> after,
) {
  final out = <Map<String, Object?>>[];
  final flagged = <int>[];
  for (final (i, c) in comments.indexed) {
    final moved = _place(c, before, after);
    if (moved == null) flagged.add(i);
    out.add(moved ?? c);
  }
  return Reanchored(out, flagged);
}

Map<String, Object?>? _place(
  Map<String, Object?> c,
  List<DiffFile> before,
  List<DiffFile> after,
) {
  final path = c['path'];
  final side = sideNamed(c['side']);
  final line = c['line'];
  if (path is! String || side == null || line is! int) return null;
  DiffFile? find(List<DiffFile> files) {
    for (final f in files) {
      if (f.path == path) return f;
    }
    return null;
  }

  final row = find(before)?.rowAt(side, line);
  final next = find(after);
  if (row == null || next == null) return null;
  int? best;
  for (final r in next.rows) {
    final n = r.lineOn(side);
    if (n == null || r.text != row.text) continue;
    if (best == null || (n - line).abs() < (best - line).abs()) best = n;
  }
  return best == null ? null : {...c, 'line': best};
}
