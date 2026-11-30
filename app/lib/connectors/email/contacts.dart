// Contacts, read-only (stage 4 §4.5): Google's People API and Microsoft
// Graph, for the planner's contacts.lookup and the editor's suggestions.
// IMAP/SMTP accounts have none yet (CardDAV later).
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'accounts.dart';

class Contact {
  const Contact(this.name, this.emails);

  final String name;
  final List<String> emails;

  /// The shape the planner's contacts.lookup takes.
  Map<String, Object?> toJson() => {'name': name, 'emails': emails};
}

class ContactSearch {
  ContactSearch(this.client, this.accounts);

  final http.Client client;
  final EmailAccounts accounts;
  final _warmed = <String>{};

  /// Contacts matching `query` (a name or an address) across the accounts
  /// that have contacts. An account that fails is skipped: a lookup is a
  /// help, never a reason to stop.
  Future<List<Contact>> search(String query, {int limit = 10}) async {
    final q = query.trim();
    if (q.isEmpty) return const [];
    final found = <String, Contact>{};
    for (final a in await accounts.list()) {
      try {
        final list = switch (a.provider) {
          EmailProvider.gmail => await _google(a, q),
          EmailProvider.outlook => await _graph(a, q),
          EmailProvider.imap => const <Contact>[],
        };
        for (final c in list) {
          found.putIfAbsent(c.emails.first.toLowerCase(), () => c);
        }
      } on Object {
        // Skipped; see above.
      }
    }
    return found.values.take(limit).toList();
  }

  Future<Map<String, Object?>> _get(EmailAccount a, Uri url) async {
    final r = await client.get(
      url,
      headers: {'authorization': 'Bearer ${await accounts.accessToken(a)}'},
    );
    if (r.statusCode != 200) {
      throw StateError('contacts: HTTP ${r.statusCode}');
    }
    return jsonDecode(r.body) as Map<String, Object?>;
  }

  Future<List<Contact>> _google(EmailAccount a, String q) async {
    Uri url(String query) => Uri.https(
      'people.googleapis.com',
      '/v1/people:searchContacts',
      {'query': query, 'readMask': 'names,emailAddresses', 'pageSize': '10'},
    );
    // Google asks for an empty search first, to fill its cache.
    if (_warmed.add(a.id)) await _get(a, url(''));
    final j = await _get(a, url(q));
    return [
      for (final r in (j['results'] as List<Object?>? ?? const []))
        ?_googlePerson(r),
    ];
  }

  static Contact? _googlePerson(Object? result) {
    final p = (result as Map<String, Object?>?)?['person'] as Map?;
    final emails = [
      for (final e in (p?['emailAddresses'] as List<Object?>? ?? const []))
        if ((e as Map)['value'] case final String v) v,
    ];
    if (emails.isEmpty) return null;
    final names = p?['names'] as List<Object?>? ?? const [];
    final name = names.isEmpty
        ? emails.first
        : (names.first as Map)['displayName'] as String? ?? emails.first;
    return Contact(name, emails);
  }

  Future<List<Contact>> _graph(EmailAccount a, String q) async {
    final quoted = q.replaceAll("'", "''");
    final j = await _get(
      a,
      Uri.https('graph.microsoft.com', '/v1.0/me/contacts', {
        // An address is matched exactly, a name by how it starts: the
        // two forms Graph's contacts filter takes.
        r'$filter': q.contains('@')
            ? "emailAddresses/any(e:e/address eq '$quoted')"
            : "startswith(displayName,'$quoted')",
        r'$select': 'displayName,emailAddresses',
        r'$top': '10',
      }),
    );
    return [
      for (final c in (j['value'] as List<Object?>? ?? const []))
        ?_graphContact(c),
    ];
  }

  static Contact? _graphContact(Object? c) {
    final m = c as Map<String, Object?>?;
    final emails = [
      for (final e in (m?['emailAddresses'] as List<Object?>? ?? const []))
        if ((e as Map)['address'] case final String v) v,
    ];
    if (emails.isEmpty) return null;
    return Contact(m?['displayName'] as String? ?? emails.first, emails);
  }
}

/// The names worth looking up in what was said: capitalised words that
/// aren't the start of the sentence or everyday words ("Email Jeff and Maria
/// Lopez" -> Jeff, Maria Lopez).
List<String> namesIn(String said) {
  const common = {
    'i',
    'email',
    'mail',
    'send',
    'tell',
    'ask',
    'remind',
    'message',
    'write',
    'reply',
    'the',
    'a',
    'an',
    'and',
    'or',
    'to',
    'about',
    'monday',
    'tuesday',
    'wednesday',
    'thursday',
    'friday',
    'saturday',
    'sunday',
    'today',
    'tomorrow',
    'from',
    'my',
    'work',
    'please',
    'also',
    'then',
  };
  final names = <String>[];
  var run = <String>[];
  void flush() {
    if (run.isNotEmpty) names.add(run.join(' '));
    run = [];
  }

  for (final raw in said.split(RegExp(r'\s+'))) {
    final w = raw.replaceAll(RegExp(r"[^\p{L}'-]", unicode: true), '');
    final ends = RegExp(r'[,.;:!?]$').hasMatch(raw);
    final capital = w.isNotEmpty && w[0] != w[0].toLowerCase();
    if (capital && !common.contains(w.toLowerCase())) {
      run.add(w);
    } else {
      flush();
    }
    if (ends) flush();
  }
  flush();
  return names.toSet().take(3).toList();
}
