// Connecting a GitHub account (stage 4 §4.6) with OAuth's device flow
// (RFC 8628, as GitHub does it): the app shows a short code, the browser
// opens once at github.com/login/device, the user types the code there,
// and the app is told when they've said yes. No redirect, so no server on
// this machine.
//
// The OAuth app is the project's own (§8, decided 2026-11-28), its client
// ID given at build time:
//   flutter build linux --dart-define=MICNOTE_GITHUB_CLIENT_ID=...
// Without it, Settings says GitHub isn't set up in this build. An OAuth
// app's token doesn't expire, so there's nothing to refresh: if GitHub
// stops taking it, the account is connected again.
//
// The token is in secure storage under conn/github/<login>; which login is
// connected is the core setting "github.account" (one account at a time).
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:micnote_core/micnote_core.dart';

import '../credentials.dart';
import '../oauth.dart';
import 'api.dart';

/// What the user is shown while they say yes on github.com.
class DeviceCode {
  const DeviceCode({
    required this.deviceCode,
    required this.userCode,
    required this.verificationUri,
    required this.expiresIn,
    required this.interval,
  });

  final String deviceCode;

  /// "WDJB-MJHT": typed on GitHub's page.
  final String userCode;
  final Uri verificationUri;
  final Duration expiresIn;
  final Duration interval;
}

class GitHubDeviceFlow {
  GitHubDeviceFlow(
    this._http, {
    required this.clientId,
    this.scopes = 'repo',
    Uri? base,
    Future<void> Function(Duration)? sleep,
    DateTime Function()? now,
  }) : base = base ?? Uri.parse('https://github.com'),
       _sleep = sleep ?? Future<void>.delayed,
       _now = now ?? DateTime.now;

  static const buildClientId = String.fromEnvironment(
    'MICNOTE_GITHUB_CLIENT_ID',
  );

  /// This build's: null without a client ID.
  static GitHubDeviceFlow? configured(
    http.Client client, {
    String id = buildClientId,
  }) => id.isEmpty ? null : GitHubDeviceFlow(client, clientId: id);

  final http.Client _http;
  final String clientId;

  /// `repo`: issues, comments and reviews on your repositories, private
  /// ones too. GitHub's OAuth apps have nothing narrower that covers them.
  final String scopes;
  final Uri base;
  final Future<void> Function(Duration) _sleep;
  final DateTime Function() _now;

  Future<Map<String, Object?>> _post(
    String path,
    Map<String, String> form,
  ) async {
    final http.Response r;
    try {
      r = await _http.post(
        base.resolve(path),
        headers: {'accept': 'application/json'},
        body: form,
      );
    } on http.ClientException catch (e) {
      throw OAuthFailed("Couldn't reach GitHub: ${e.message}");
    }
    Object? v;
    try {
      v = jsonDecode(r.body);
    } on FormatException {
      v = null;
    }
    if (r.statusCode != 200 || v is! Map<String, Object?>) {
      throw OAuthFailed('GitHub said ${r.statusCode} to signing in.');
    }
    return v;
  }

  /// Asks GitHub for a code to show.
  Future<DeviceCode> start() async {
    final v = await _post('/login/device/code', {
      'client_id': clientId,
      'scope': scopes,
    });
    final device = v['device_code'];
    final user = v['user_code'];
    final uri = v['verification_uri'];
    if (device is! String || user is! String || uri is! String) {
      throw OAuthFailed(
        'GitHub gave no code: ${v['error_description'] ?? v['error'] ?? 'nothing'}',
      );
    }
    final verify = Uri.parse(uri);
    if (verify.scheme != 'https') {
      throw OAuthFailed('GitHub sent a sign-in page that isn\'t https: $uri');
    }
    return DeviceCode(
      deviceCode: device,
      userCode: user,
      verificationUri: verify,
      expiresIn: Duration(seconds: v['expires_in'] as int? ?? 900),
      interval: Duration(seconds: v['interval'] as int? ?? 5),
    );
  }

  /// Waits for the user to say yes: the access token. `stopped` ends the
  /// wait (the dialog was closed).
  Future<String> poll(DeviceCode code, {bool Function()? stopped}) async {
    final deadline = _now().add(code.expiresIn);
    var interval = code.interval;
    while (true) {
      await _sleep(interval);
      if (stopped?.call() ?? false) {
        throw const OAuthFailed('Connecting GitHub was cancelled.');
      }
      if (!_now().isBefore(deadline)) {
        throw const OAuthFailed('The code expired; connect again.');
      }
      final v = await _post('/login/oauth/access_token', {
        'client_id': clientId,
        'device_code': code.deviceCode,
        'grant_type': 'urn:ietf:params:oauth:grant-type:device_code',
      });
      if (v['access_token'] case final String token when token.isNotEmpty) {
        return token;
      }
      switch (v['error']) {
        case 'authorization_pending':
          continue;
        case 'slow_down':
          // GitHub says the interval to keep from now on; 5 s more if not.
          interval = switch (v['interval']) {
            final int s => Duration(seconds: s),
            _ => interval + const Duration(seconds: 5),
          };
        case 'expired_token':
          throw const OAuthFailed('The code expired; connect again.');
        case 'access_denied':
          throw const OAuthFailed('GitHub sign-in was cancelled.');
        default:
          throw OAuthFailed(
            'GitHub said no: ${v['error_description'] ?? v['error'] ?? 'no token'}',
          );
      }
    }
  }
}

/// Shows the code while the user signs in (Settings' dialog).
typedef ShowCode = void Function(DeviceCode code);

class GitHubAccount {
  GitHubAccount({
    required this.core,
    required this.credentials,
    required this.client,
    this.flow,
  });

  static const setting = 'github.account';

  final CoreClient core;
  final CredentialStore credentials;
  final http.Client client;

  /// Null when this build has no client ID.
  final GitHubDeviceFlow? flow;

  /// The connected login, if any.
  Future<String?> login() async {
    final v = (await core.call('settings.get@1', {'key': setting}))['value'];
    return v is String && v.isNotEmpty ? v : null;
  }

  /// The token to call GitHub with.
  Future<String> token() async {
    final login = await this.login();
    final saved = login == null
        ? null
        : await credentials.read(credentialKey('github', login));
    if (saved == null) {
      throw const ReconnectNeeded('GitHub', ': none is connected');
    }
    return saved;
  }

  /// Connects: shows the code, opens the browser at GitHub's page, waits for
  /// the yes, then saves the token under the account's login.
  Future<String> connect(
    ShowCode show,
    OpenBrowser open, {
    bool Function()? stopped,
  }) async {
    final f = flow;
    if (f == null) {
      throw const OAuthFailed('This build has no GitHub client ID.');
    }
    final code = await f.start();
    show(code);
    await open(code.verificationUri);
    final token = await f.poll(code, stopped: stopped);
    final login = await GitHubApi(client, () async => token).login();
    // Cancelled while GitHub was saying yes: nothing is kept.
    if (stopped?.call() ?? false) {
      throw const OAuthFailed('Connecting GitHub was cancelled.');
    }
    final before = await this.login();
    if (before != null && before != login) {
      await credentials.delete(credentialKey('github', before));
    }
    await credentials.write(credentialKey('github', login), token);
    await core.call('settings.set@1', {'key': setting, 'value': login});
    return login;
  }

  /// Forgets the account here. Its token stays valid at GitHub until the
  /// user revokes it there (revoking needs the app's client secret, which
  /// an installed app can't keep).
  Future<void> disconnect() async {
    final login = await this.login();
    if (login != null) {
      await credentials.delete(credentialKey('github', login));
    }
    await core.call('settings.set@1', {'key': setting, 'value': null});
  }
}
