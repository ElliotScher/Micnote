// One file's diff in the review editor (stage 4 §4.6): the lines, numbered
// on both sides and coloured by what happened to them, each with its
// comments under it. Built as it scrolls, so a long file is cheap. Tapping
// a line that can take a comment adds one there (or puts the comment being
// moved there).
import 'package:flutter/material.dart';

import 'diff_parse.dart';

/// A comment as the diff shows it: its place in the review's list, and the
/// card for it.
typedef CommentCardBuilder = Widget Function(int index, DiffRow row);

class DiffView extends StatelessWidget {
  const DiffView({
    super.key,
    required this.file,
    required this.comments,
    required this.onTapLine,
    required this.card,
    this.moving = false,
  });

  final DiffFile file;

  /// The whole review's comments; this file's are shown.
  final List<Map<String, Object?>> comments;
  final void Function(DiffRow row) onTapLine;
  final CommentCardBuilder card;

  /// A comment is being moved: lines that can take it are highlighted.
  final bool moving;

  List<int> _commentsOn(DiffRow row) {
    final out = <int>[];
    for (final (i, c) in comments.indexed) {
      final side = sideNamed(c['side']);
      if (c['path'] == file.path &&
          side != null &&
          c['line'] == row.lineOn(side)) {
        out.add(i);
      }
    }
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (!file.hasPatch) {
      return Center(
        child: Text(
          "GitHub doesn't show this file's changes (it's binary, or too "
          'big), so it takes no comments.',
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodySmall,
        ),
      );
    }
    return ListView.builder(
      itemCount: file.rows.length,
      itemBuilder: (context, i) {
        final row = file.rows[i];
        final (Color?, String) look = switch (row.kind) {
          RowKind.added => (Colors.green.withValues(alpha: 0.15), '+'),
          RowKind.removed => (Colors.red.withValues(alpha: 0.15), '-'),
          RowKind.hunk => (scheme.surfaceContainerHighest, ''),
          RowKind.note => (null, ''),
          RowKind.context => (null, ' '),
        };
        final (bg, sign) = look;
        final open = row.defaultSide != null;
        String num(int? n) => n == null ? '' : '$n';
        final line = Container(
          color: moving && open ? scheme.primaryContainer : bg,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final n in [row.oldLine, row.newLine])
                SizedBox(
                  width: 44,
                  child: Text(
                    num(n),
                    textAlign: TextAlign.right,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                      color: scheme.outline,
                    ),
                  ),
                ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '$sign${row.text}',
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                ),
              ),
            ],
          ),
        );
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (open)
              Semantics(
                button: true,
                label: moving
                    ? 'Move the comment to line ${row.lineOn(row.defaultSide!)}'
                    : 'Comment on line ${row.lineOn(row.defaultSide!)}',
                child: InkWell(onTap: () => onTapLine(row), child: line),
              )
            else
              line,
            for (final c in _commentsOn(row)) card(c, row),
          ],
        );
      },
    );
  }
}
