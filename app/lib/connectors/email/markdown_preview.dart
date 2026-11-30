// A live preview of an email's markdown (stage 4 §4.5), drawn from the same
// parse the HTML part comes from, after the same cleaning (mime.dart): what
// it shows is what the HTML says. Links are shown, not followed.
import 'package:flutter/material.dart';
import 'package:markdown/markdown.dart' as md;

import 'mime.dart';

class MarkdownPreview extends StatelessWidget {
  const MarkdownPreview(this.markdown, {super.key});

  final String markdown;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final blocks = safeNodes(markdown);
    if (blocks.isEmpty) {
      return Text('Nothing written yet.', style: theme.textTheme.bodySmall);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [for (final b in blocks) _block(context, b, 0)],
    );
  }

  Widget _block(BuildContext context, md.Node n, int depth) {
    final t = Theme.of(context).textTheme;
    Widget spaced(Widget w) =>
        Padding(padding: const EdgeInsets.only(bottom: 8), child: w);
    // The parser only puts elements at the top (checked in the tests), but
    // a node is a node: shown as text if one ever isn't.
    // coverage:ignore-start
    if (n is! md.Element) return spaced(Text.rich(_inline(context, [n])));
    // coverage:ignore-end
    final kids = n.children ?? const <md.Node>[];
    switch (n.tag) {
      case 'h1' || 'h2' || 'h3' || 'h4' || 'h5' || 'h6':
        final style = switch (n.tag) {
          'h1' => t.headlineSmall,
          'h2' => t.titleLarge,
          'h3' => t.titleMedium,
          _ => t.titleSmall,
        };
        return spaced(Text.rich(_inline(context, kids), style: style));
      case 'ul' || 'ol':
        var i = 0;
        return spaced(
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final li in kids)
                Padding(
                  padding: EdgeInsets.only(left: 16.0 * (depth + 1)),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: 24,
                        child: Text(n.tag == 'ol' ? '${++i}.' : '•'),
                      ),
                      Expanded(child: _listItem(context, li, depth)),
                    ],
                  ),
                ),
            ],
          ),
        );
      case 'blockquote':
        return spaced(
          Container(
            padding: const EdgeInsets.only(left: 12),
            decoration: BoxDecoration(
              border: Border(
                left: BorderSide(
                  color: Theme.of(context).colorScheme.outlineVariant,
                  width: 3,
                ),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [for (final k in kids) _block(context, k, depth)],
            ),
          ),
        );
      case 'pre':
        return spaced(
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(8),
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            child: Text(
              n.textContent,
              style: const TextStyle(fontFamily: 'monospace'),
            ),
          ),
        );
      case 'hr':
        return const Divider();
      case 'table':
        // Shown as text, a row a line, cells split by |: rare in a
        // dictated email.
        final rows = [
          for (final part in kids.whereType<md.Element>())
            for (final tr
                in (part.children ?? const <md.Node>[]).whereType<md.Element>())
              [for (final c in tr.children ?? const <md.Node>[]) c.textContent]
                  .join(' | '),
        ];
        return spaced(Text(rows.join('\n')));
      default:
        return spaced(Text.rich(_inline(context, kids)));
    }
  }

  Widget _listItem(BuildContext context, md.Node li, int depth) {
    final kids = (li is md.Element ? li.children : null) ?? const <md.Node>[];
    final inline = <md.Node>[];
    final nested = <Widget>[];
    for (final k in kids) {
      if (k is md.Element && (k.tag == 'ul' || k.tag == 'ol' || k.tag == 'p')) {
        if (k.tag == 'p') {
          inline.addAll(k.children ?? const []);
        } else {
          nested.add(_block(context, k, depth + 1));
        }
      } else {
        inline.add(k);
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [Text.rich(_inline(context, inline)), ...nested],
    );
  }

  TextSpan _inline(BuildContext context, List<md.Node> nodes) {
    final scheme = Theme.of(context).colorScheme;
    InlineSpan one(md.Node n) {
      if (n is md.Text) return TextSpan(text: _decode(n.text));
      // Inline, the parser makes only text and elements (as above).
      // coverage:ignore-start
      if (n is! md.Element) return TextSpan(text: n.textContent);
      // coverage:ignore-end
      final kids = [for (final k in n.children ?? const <md.Node>[]) one(k)];
      return switch (n.tag) {
        'strong' => TextSpan(
          style: const TextStyle(fontWeight: FontWeight.bold),
          children: kids,
        ),
        'em' => TextSpan(
          style: const TextStyle(fontStyle: FontStyle.italic),
          children: kids,
        ),
        'del' => TextSpan(
          style: const TextStyle(decoration: TextDecoration.lineThrough),
          children: kids,
        ),
        'code' => TextSpan(
          text: _decode(n.textContent),
          style: TextStyle(
            fontFamily: 'monospace',
            backgroundColor: scheme.surfaceContainerHighest,
          ),
        ),
        'a' => TextSpan(
          style: TextStyle(
            color: scheme.primary,
            decoration: TextDecoration.underline,
          ),
          children: kids,
        ),
        'br' => const TextSpan(text: '\n'),
        _ => TextSpan(children: kids),
      };
    }

    return TextSpan(children: [for (final n in nodes) one(n)]);
  }

  /// The entities the parse leaves in text (escaping made them).
  static String _decode(String s) => s
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&amp;', '&');
}
