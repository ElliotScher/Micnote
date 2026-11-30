// The user's email accounts (stage 4 §4.5): Gmail and Outlook by OAuth, and
// any other by IMAP/SMTP with an app password. What isn't secret (the
// address, the servers, the signature) is a setting in the core
// ("email.accounts"); tokens and passwords are in secure storage.
import 'dart:convert';

import 'package:micnote_core/micnote_core.dart';

import '../credentials.dart';
import '../oauth.dart';

enum EmailProvider { gmail, outlook, imap }

/// How a mail server's connection is secured.
enum MailSecurity { tls, starttls }

class MailServer {
  const MailServer({
    required this.host,
    required this.port,
    this.security = MailSecurity.tls,
  });

  factory MailServer.fromJson(Map<String, Object?> j) => MailServer(
    host: j['host'] as String,
    port: j['port'] as int,
    security: j['security'] == 'starttls'
        ? MailSecurity.starttls
        : MailSecurity.tls,
  );

  final String host;
  final int port;
  final MailSecurity security;

  Map<String, Object?> toJson() => {
    'host': host,
    'port': port,
    'security': security.name,
  };
}

class EmailAccount {
  const EmailAccount({
    required this.provider,
    required this.address,
    this.label = '',
    this.name = '',
    this.signature = '',
    this.username = '',
    this.smtp,
    this.imap,
  });

  factory EmailAccount.fromJson(Map<String, Object?> j) => EmailAccount(
    provider: EmailProvider.values.byName(j['provider'] as String),
    address: j['address'] as String,
    label: j['label'] as String? ?? '',
    name: j['name'] as String? ?? '',
    signature: j['signature'] as String? ?? '',
    username: j['username'] as String? ?? '',
    smtp: switch (j['smtp']) {
      final Map<String, Object?> m => MailServer.fromJson(m),
      _ => null,
    },
    imap: switch (j['imap']) {
      final Map<String, Object?> m => MailServer.fromJson(m),
      _ => null,
    },
  );

  final EmailProvider provider;
  final String address;

  /// What the user calls it ("work"); the planner matches it.
  final String label;

  /// The sender's name in From.
  final String name;
  final String signature;

  /// IMAP/SMTP only: the login, if it isn't the address.
  final String username;
  final MailServer? smtp;
  final MailServer? imap;

  /// Its id: the address, which is unique and what the planner drafts.
  String get id => address.toLowerCase();

  Map<String, Object?> toJson() => {
    'provider': provider.name,
    'address': address,
    'label': label,
    'name': name,
    'signature': signature,
    if (username.isNotEmpty) 'username': username,
    if (smtp case final s?) 'smtp': s.toJson(),
    if (imap case final s?) 'imap': s.toJson(),
  };

  EmailAccount copyWith({String? label, String? name, String? signature}) =>
      EmailAccount(
        provider: provider,
        address: address,
        label: label ?? this.label,
        name: name ?? this.name,
        signature: signature ?? this.signature,
        username: username,
        smtp: smtp,
        imap: imap,
      );
}

class EmailAccounts {
  EmailAccounts({
    required this.core,
    required this.credentials,
    required this.oauth,
    this.google,
    this.microsoft,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  static const setting = 'email.accounts';

  final CoreClient core;
  final CredentialStore credentials;
  final OAuthClient oauth;

  /// Null when this build has no client ID for it.
  final OAuthProvider? google;
  final OAuthProvider? microsoft;
  final DateTime Function() _now;

  OAuthProvider? providerFor(EmailProvider p) => switch (p) {
    EmailProvider.gmail => google,
    EmailProvider.outlook => microsoft,
    EmailProvider.imap => null,
  };

  Future<List<EmailAccount>> list() async {
    final got = await core.call('settings.get@1', {'key': setting});
    final v = got['value'];
    if (v is! List) return const [];
    return [
      for (final a in v)
        if (a is Map<String, Object?>) EmailAccount.fromJson(a),
    ];
  }

  Future<void> _save(List<EmailAccount> accounts) =>
      core.call('settings.set@1', {
        'key': setting,
        'value': [for (final a in accounts) a.toJson()],
      });

  /// The account to send from: the one asked for, or the first.
  Future<EmailAccount?> find(String? id) async {
    final all = await list();
    if (all.isEmpty) return null;
    if (id == null || id.isEmpty) return all.first;
    for (final a in all) {
      if (a.id == id.toLowerCase()) return a;
    }
    return null;
  }

  /// Adds (or replaces, by address) an account with its secret: tokens for
  /// OAuth, the app password for IMAP/SMTP.
  Future<void> add(EmailAccount account, String secret) async {
    await credentials.write(credentialKey('email', account.id), secret);
    final all = [
      for (final a in await list())
        if (a.id != account.id) a,
      account,
    ];
    await _save(all);
  }

  Future<void> update(EmailAccount account) async {
    await _save([
      for (final a in await list()) a.id == account.id ? account : a,
    ]);
  }

  /// Removes it, revoking its sign-in at the provider where that's
  /// possible (Google); the tokens are deleted here either way.
  Future<void> remove(String id) async {
    final key = credentialKey('email', id);
    final account = await find(id);
    final p = account == null ? null : providerFor(account.provider);
    final saved = await credentials.read(key);
    if (p != null && saved != null) {
      try {
        await oauth.revoke(
          p,
          OAuthTokens.fromJson(jsonDecode(saved) as Map<String, Object?>),
        );
      } on FormatException {
        // Not tokens: nothing to revoke.
      }
    }
    await credentials.delete(key);
    await _save([
      for (final a in await list())
        if (a.id != id) a,
    ]);
  }

  /// Connects a Gmail or Outlook account: signs in, then saves it.
  Future<EmailAccount> connect(EmailProvider kind, OpenBrowser open) async {
    final p = providerFor(kind);
    if (p == null) {
      throw OAuthFailed('This build has no ${kind.name} client ID.');
    }
    final tokens = await oauth.signIn(p, open);
    final address = tokens.email;
    if (address == null) {
      throw OAuthFailed("${p.name} didn't say which address this is.");
    }
    final account = EmailAccount(
      provider: kind,
      address: address,
      label: kind == EmailProvider.gmail ? 'Gmail' : 'Outlook',
      name: tokens.idClaims['name'] as String? ?? '',
    );
    await add(account, jsonEncode(tokens.toJson()));
    return account;
  }

  /// An access token that works now: refreshed (and the refresh token's
  /// rotation saved) if it has expired, or if `force`.
  Future<String> accessToken(EmailAccount a, {bool force = false}) async {
    final p = providerFor(a.provider);
    if (p == null) throw ReconnectNeeded(a.provider.name, ': not set up');
    final saved = await credentials.read(credentialKey('email', a.id));
    if (saved == null) throw ReconnectNeeded(p.name);
    var tokens = OAuthTokens.fromJson(
      jsonDecode(saved) as Map<String, Object?>,
    );
    if (force || tokens.staleAt(_now())) {
      tokens = await oauth.refresh(p, tokens);
      await credentials.write(
        credentialKey('email', a.id),
        jsonEncode(tokens.toJson()),
      );
    }
    return tokens.access;
  }

  /// IMAP/SMTP: the app password.
  Future<String> password(EmailAccount a) async =>
      await credentials.read(credentialKey('email', a.id)) ??
      (throw ReconnectNeeded(a.address, ': its password is missing'));
}
