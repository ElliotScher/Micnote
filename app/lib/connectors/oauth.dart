// Connecting an account with OAuth 2 (stage 4 §4.8): the authorization code
// flow with PKCE and a loopback redirect (RFC 8252, RFC 7636). The system
// browser opens once, to sign in; Google refuses embedded web views. Running
// actions never leaves the app.
//
// The client IDs are the project's own registrations, given at build time:
//   flutter build linux --dart-define=MICNOTE_GOOGLE_CLIENT_ID=...
//     --dart-define=MICNOTE_GOOGLE_CLIENT_SECRET=... (a desktop client's
//     "secret" isn't secret: Google says so, and PKCE is what protects it)
//     --dart-define=MICNOTE_MICROSOFT_CLIENT_ID=...
// Without one, that provider is shown as not set up in this build.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

class OAuthProvider {
  const OAuthProvider({
    required this.name,
    required this.authorizeUrl,
    required this.tokenUrl,
    required this.clientId,
    required this.scopes,
    this.clientSecret,
    this.extraParams = const {},
    this.revokeUrl,
  });

  final String name;
  final Uri authorizeUrl;
  final Uri tokenUrl;
  final String clientId;
  final String? clientSecret;
  final List<String> scopes;
  final Map<String, String> extraParams;

  /// Where a token is revoked (RFC 7009); null if the provider has none.
  final Uri? revokeUrl;

  static const _googleId = String.fromEnvironment('MICNOTE_GOOGLE_CLIENT_ID');
  static const _googleSecret = String.fromEnvironment(
    'MICNOTE_GOOGLE_CLIENT_SECRET',
  );
  static const _microsoftId = String.fromEnvironment(
    'MICNOTE_MICROSOFT_CLIENT_ID',
  );

  /// Gmail: sending and reading contacts only (no reading mail); the
  /// calendar's events and free/busy, and tasks (stage 4 PR 6).
  static OAuthProvider? google({String id = _googleId, String? secret}) =>
      id.isEmpty
      ? null
      : OAuthProvider(
          name: 'Google',
          authorizeUrl: Uri.parse(
            'https://accounts.google.com/o/oauth2/v2/auth',
          ),
          tokenUrl: Uri.parse('https://oauth2.googleapis.com/token'),
          clientId: id,
          clientSecret:
              secret ?? (_googleSecret.isEmpty ? null : _googleSecret),
          scopes: const [
            'openid',
            'email',
            'https://www.googleapis.com/auth/gmail.send',
            'https://www.googleapis.com/auth/contacts.readonly',
            ...googleCalendarScopes,
            ...googleTasksScopes,
          ],
          // A refresh token, and the consent screen each time it's connected.
          extraParams: const {'access_type': 'offline', 'prompt': 'consent'},
          revokeUrl: Uri.parse('https://oauth2.googleapis.com/revoke'),
        );

  /// Outlook and Microsoft 365, through Microsoft Graph.
  static OAuthProvider? microsoft({String id = _microsoftId}) => id.isEmpty
      ? null
      : OAuthProvider(
          name: 'Microsoft',
          authorizeUrl: Uri.parse(
            'https://login.microsoftonline.com/common/oauth2/v2.0/authorize',
          ),
          tokenUrl: Uri.parse(
            'https://login.microsoftonline.com/common/oauth2/v2.0/token',
          ),
          clientId: id,
          scopes: const [
            'openid',
            'email',
            'offline_access',
            'Mail.Send',
            'Contacts.Read',
            ...microsoftCalendarScopes,
            ...microsoftTasksScopes,
          ],
        );

  static const googleCalendarScopes = [
    'https://www.googleapis.com/auth/calendar.events',
    'https://www.googleapis.com/auth/calendar.freebusy',
  ];
  static const googleTasksScopes = ['https://www.googleapis.com/auth/tasks'];
  static const microsoftCalendarScopes = ['Calendars.ReadWrite'];
  static const microsoftTasksScopes = ['Tasks.ReadWrite'];
}

/// Whether a token's granted scopes include `scope`. Google names its scopes
/// by URL; Microsoft may put its resource in front
/// ("https://graph.microsoft.com/Calendars.ReadWrite"), and compares
/// without case.
bool hasScope(Set<String> granted, String scope) => granted.any((g) {
  final a = g.toLowerCase();
  final b = scope.toLowerCase();
  return a == b || a.endsWith('/$b');
});

class OAuthTokens {
  const OAuthTokens({
    required this.access,
    required this.expiresAt,
    this.refresh,
    this.idClaims = const {},
    this.scopes,
  });

  factory OAuthTokens.fromJson(Map<String, Object?> j) => OAuthTokens(
    access: j['access'] as String,
    refresh: j['refresh'] as String?,
    expiresAt: DateTime.fromMillisecondsSinceEpoch(j['expires_at'] as int),
    scopes: scopesFrom(j['scope']),
  );

  /// A token response's "scope" (space-separated); null if absent.
  static Set<String>? scopesFrom(Object? scope) => scope is String
      ? {
          for (final s in scope.split(' '))
            if (s.isNotEmpty) s,
        }
      : null;

  final String access;
  final String? refresh;
  final DateTime expiresAt;

  /// The ID token's claims (email, name), when the provider sent one.
  final Map<String, Object?> idClaims;

  /// What the user allowed: someone can untick a permission on Google's
  /// consent screen. Null when the provider didn't say (tokens saved before
  /// this was kept), which is taken as allowing only what email needs.
  final Set<String>? scopes;

  Map<String, Object?> toJson() => {
    'access': access,
    'refresh': refresh,
    'expires_at': expiresAt.millisecondsSinceEpoch,
    if (scopes case final s?) 'scope': s.join(' '),
  };

  /// Expired, or about to be.
  bool staleAt(DateTime now) =>
      !now.isBefore(expiresAt.subtract(const Duration(minutes: 1)));

  /// The account's address, from the ID token.
  String? get email =>
      (idClaims['email'] ?? idClaims['preferred_username']) as String?;
}

/// The account has to be connected again (the refresh token was revoked or
/// has expired).
class ReconnectNeeded implements Exception {
  const ReconnectNeeded(this.provider, [this.detail = '']);

  final String provider;
  final String detail;

  @override
  String toString() => 'Reconnect your $provider account$detail';
}

class OAuthFailed implements Exception {
  const OAuthFailed(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Opens the sign-in page; the system browser in the app.
typedef OpenBrowser = Future<void> Function(Uri url);

class OAuthClient {
  OAuthClient(
    this._http, {
    Random? random,
    this.timeout = const Duration(minutes: 5),
    DateTime Function()? now,
  }) : _random = random ?? Random.secure(),
       _now = now ?? DateTime.now;

  final http.Client _http;
  final Random _random;
  final Duration timeout;
  final DateTime Function() _now;

  static const _unreserved =
      'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~';

  String _randomString(int n) => String.fromCharCodes([
    for (var i = 0; i < n; i++)
      _unreserved.codeUnitAt(_random.nextInt(_unreserved.length)),
  ]);

  /// RFC 7636's S256 challenge for a verifier.
  static String challengeFor(String verifier) => base64Url
      .encode(sha256.convert(ascii.encode(verifier)).bytes)
      .replaceAll('=', '');

  /// Signs in: a one-off server on 127.0.0.1 takes the browser's redirect.
  Future<OAuthTokens> signIn(OAuthProvider p, OpenBrowser open) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    try {
      final redirect = 'http://127.0.0.1:${server.port}/';
      final verifier = _randomString(64);
      final state = _randomString(32);
      final url = p.authorizeUrl.replace(
        queryParameters: {
          'client_id': p.clientId,
          'response_type': 'code',
          'redirect_uri': redirect,
          'scope': p.scopes.join(' '),
          'state': state,
          'code_challenge': challengeFor(verifier),
          'code_challenge_method': 'S256',
          ...p.extraParams,
        },
      );
      final code = _awaitCode(server, state);
      // If the browser can't open or the user never comes back, this wait
      // ends in an error once the server closes, with nobody listening.
      code.ignore();
      await open(url);
      return await _exchange(p, {
        'grant_type': 'authorization_code',
        'code': await code.timeout(timeout),
        'redirect_uri': redirect,
        'code_verifier': verifier,
      });
    } on TimeoutException {
      throw const OAuthFailed('Signing in took too long; try again.');
    } finally {
      await server.close(force: true);
    }
  }

  Future<String> _awaitCode(HttpServer server, String state) async {
    await for (final req in server) {
      final q = req.uri.queryParameters;
      // Anything without our state is someone else's request: refused.
      if (q['state'] != state) {
        req.response.statusCode = HttpStatus.badRequest;
        await req.response.close();
        continue;
      }
      final ok = q['code'] != null;
      req.response
        ..statusCode = ok ? HttpStatus.ok : HttpStatus.badRequest
        ..headers.contentType = ContentType.html
        ..write(
          '<!doctype html><meta charset="utf-8"><title>Micnote</title>'
          '<p>${ok ? 'Connected. You can close this tab and go back to Micnote.' : 'Not connected.'}</p>',
        );
      await req.response.close();
      if (ok) return q['code']!;
      throw OAuthFailed(
        'Not connected: ${q['error_description'] ?? q['error'] ?? 'no code'}',
      );
    }
    throw const OAuthFailed('Signing in stopped.');
  }

  /// A fresh access token; the refresh token too if the provider rotated it.
  Future<OAuthTokens> refresh(OAuthProvider p, OAuthTokens t) async {
    final refresh = t.refresh;
    if (refresh == null) throw ReconnectNeeded(p.name);
    final fresh = await _exchange(p, {
      'grant_type': 'refresh_token',
      'refresh_token': refresh,
    });
    return OAuthTokens(
      access: fresh.access,
      refresh: fresh.refresh ?? refresh,
      expiresAt: fresh.expiresAt,
      idClaims: fresh.idClaims,
      scopes: fresh.scopes ?? t.scopes,
    );
  }

  /// Revokes the tokens at the provider (RFC 7009), best effort: false if
  /// it has no way, or didn't answer.
  Future<bool> revoke(OAuthProvider p, OAuthTokens t) async {
    final url = p.revokeUrl;
    if (url == null) return false;
    try {
      final r = await _http.post(url, body: {'token': t.refresh ?? t.access});
      return r.statusCode == 200;
    } on Object {
      return false;
    }
  }

  Future<OAuthTokens> _exchange(
    OAuthProvider p,
    Map<String, String> form,
  ) async {
    final http.Response r;
    try {
      r = await _http.post(
        p.tokenUrl,
        body: {
          ...form,
          'client_id': p.clientId,
          'client_secret': ?p.clientSecret,
        },
      );
    } on Object catch (e) {
      throw OAuthFailed("Couldn't reach ${p.name}: $e");
    }
    final body = _json(r.body);
    if (r.statusCode != 200) {
      final error = body['error'];
      if (error == 'invalid_grant' && form['grant_type'] == 'refresh_token') {
        throw ReconnectNeeded(p.name, ': it was signed out');
      }
      throw OAuthFailed(
        '${p.name} said no: ${body['error_description'] ?? error ?? r.statusCode}',
      );
    }
    final access = body['access_token'];
    if (access is! String) {
      throw OAuthFailed('${p.name} sent no access token');
    }
    final seconds = body['expires_in'];
    return OAuthTokens(
      access: access,
      refresh: body['refresh_token'] as String?,
      expiresAt: _now().add(Duration(seconds: seconds is int ? seconds : 3600)),
      idClaims: _claims(body['id_token']),
      scopes: OAuthTokens.scopesFrom(body['scope']),
    );
  }

  static Map<String, Object?> _json(String text) {
    try {
      final v = jsonDecode(text);
      return v is Map<String, Object?> ? v : const {};
    } on FormatException {
      return const {};
    }
  }

  /// The ID token's claims. It came straight from the provider's token
  /// endpoint over TLS (OpenID Connect §3.1.3.7), so its signature isn't
  /// checked again here; only its email is used, to name the account.
  static Map<String, Object?> _claims(Object? idToken) {
    if (idToken is! String) return const {};
    final parts = idToken.split('.');
    if (parts.length != 3) return const {};
    try {
      final v = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
      );
      return v is Map<String, Object?> ? v : const {};
    } on FormatException {
      return const {};
    }
  }
}
