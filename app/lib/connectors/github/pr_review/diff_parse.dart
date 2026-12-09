// A pull request's diff, line by line, for the review editor (stage 4 §4.6).
// The rules for which lines take a comment are the core's
// (core/src/planner/diff.cpp), which the core checks again at confirm: in
// each hunk ("@@ -12,5 +12,7 @@") an unchanged line can be commented on from
// either side (LEFT with its old number, RIGHT with its new one), an added
// line only on the RIGHT, a removed one only on the LEFT. A file without a
// patch (binary, or too big for GitHub to show) has no lines to comment on.

enum RowKind { hunk, context, added, removed, note }

enum Side { left, right }

Side? sideNamed(Object? name) => switch (name) {
  'LEFT' => Side.left,
  'RIGHT' => Side.right,
  _ => null,
};

String sideName(Side s) => s == Side.left ? 'LEFT' : 'RIGHT';

/// One row of a file's diff as shown.
class DiffRow {
  const DiffRow(this.kind, this.text, {this.oldLine, this.newLine});

  final RowKind kind;

  /// The line without its +, - or space; a hunk's header as it is.
  final String text;

  /// Its number in the old file (context and removed lines).
  final int? oldLine;

  /// Its number in the new file (context and added lines).
  final int? newLine;

  /// The line number a comment from `side` would use; null if it can't
  /// take one from there.
  int? lineOn(Side side) => side == Side.left ? oldLine : newLine;

  /// The side a comment on this row goes on by default: the new file's,
  /// unless the line was removed.
  Side? get defaultSide => switch (kind) {
    RowKind.context || RowKind.added => Side.right,
    RowKind.removed => Side.left,
    _ => null,
  };
}

class DiffFile {
  const DiffFile(this.path, this.status, this.rows, {this.hasPatch = true});

  final String path;

  /// GitHub's: added, modified, removed, renamed...
  final String status;
  final List<DiffRow> rows;

  /// False for a binary file or one too big to show.
  final bool hasPatch;

  /// The row for a line on a side, if the diff has it.
  DiffRow? rowAt(Side side, int line) {
    for (final r in rows) {
      if (r.lineOn(side) == line) return r;
    }
    return null;
  }
}

int? _start(String s, String sign) {
  if (!s.startsWith(sign)) return null;
  final parts = s.substring(1).split(',');
  if (parts.length > 2) return null;
  final start = int.tryParse(parts[0]);
  if (start == null || start < 0) return null;
  if (parts.length == 2 && (int.tryParse(parts[1]) ?? -1) < 0) return null;
  return start;
}

/// Parses one file's unified diff (GitHub's "patch").
List<DiffRow> parsePatch(String patch) {
  final rows = <DiffRow>[];
  var inHunk = false;
  var left = 0;
  var right = 0;
  for (final line in patch.split('\n')) {
    if (line.startsWith('@@ ')) {
      final words = line.substring(3).split(' ');
      final oldStart = words.isNotEmpty ? _start(words[0], '-') : null;
      final newStart = words.length > 1 ? _start(words[1], '+') : null;
      // Not a hunk header after all: skipped to the next one.
      inHunk = oldStart != null && newStart != null;
      left = oldStart ?? 0;
      right = newStart ?? 0;
      if (inHunk) rows.add(DiffRow(RowKind.hunk, line));
      continue;
    }
    if (!inHunk || line.isEmpty) continue;
    final text = line.substring(1);
    switch (line[0]) {
      case ' ':
        rows.add(
          DiffRow(RowKind.context, text, oldLine: left++, newLine: right++),
        );
      case '+':
        rows.add(DiffRow(RowKind.added, text, newLine: right++));
      case '-':
        rows.add(DiffRow(RowKind.removed, text, oldLine: left++));
      default: // "\ No newline at end of file"
        rows.add(DiffRow(RowKind.note, line));
    }
  }
  return rows;
}

/// The files of a pull request as the github.pr lookup gives them
/// ({files: [{path, status, patch?}]}).
List<DiffFile> filesOf(Map<String, Object?>? pr) => [
  for (final f in (pr?['files'] as List<Object?>? ?? const []))
    if (f case {'path': final String path}) _file(path, f),
];

DiffFile _file(String path, Map<Object?, Object?> f) {
  final patch = f['patch'];
  return DiffFile(
    path,
    f['status'] as String? ?? '',
    patch is String ? parsePatch(patch) : const [],
    hasPatch: patch is String,
  );
}

/// Whether a comment can go on that line of those files.
bool onDiff(List<DiffFile> files, String path, Side side, int line) {
  for (final f in files) {
    if (f.path == path && f.rowAt(side, line) != null) return true;
  }
  return false;
}
