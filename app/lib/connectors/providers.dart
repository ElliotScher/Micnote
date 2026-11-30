// The connectors' providers: secure storage for their secrets, an HTTP
// client, and the email accounts, once the core is open.
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../state/providers.dart';
import 'credentials.dart';
import 'email/accounts.dart';
import 'email/contacts.dart';
import 'email/email_connector.dart';
import 'email/senders.dart';
import 'oauth.dart';

final credentialStoreProvider = Provider<CredentialStore>(
  (ref) => SecureCredentialStore(),
);

final httpClientProvider = Provider<http.Client>((ref) {
  final c = http.Client();
  ref.onDispose(c.close);
  return c;
});

/// Which providers this build can connect (its client IDs).
final oauthProvidersProvider =
    Provider<({OAuthProvider? google, OAuthProvider? microsoft})>(
      (ref) => (
        google: OAuthProvider.google(),
        microsoft: OAuthProvider.microsoft(),
      ),
    );

final emailAccountsProvider = FutureProvider<EmailAccounts>((ref) async {
  final core = await ref.watch(coreProvider.future);
  final client = ref.watch(httpClientProvider);
  final ids = ref.watch(oauthProvidersProvider);
  return EmailAccounts(
    core: core,
    credentials: ref.watch(credentialStoreProvider),
    oauth: OAuthClient(client),
    google: ids.google,
    microsoft: ids.microsoft,
  );
});

final emailConnectorProvider = FutureProvider<EmailConnector>((ref) async {
  final accounts = await ref.watch(emailAccountsProvider.future);
  final client = ref.watch(httpClientProvider);
  return EmailConnector(
    accounts: accounts,
    contacts: ContactSearch(client, accounts),
    senders: {
      EmailProvider.gmail: GmailSender(client, accounts),
      EmailProvider.outlook: GraphSender(client, accounts),
      EmailProvider.imap: SmtpSender(const EnoughMailTransport(), accounts),
    },
  );
});
