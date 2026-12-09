// The connectors' providers: secure storage for their secrets, an HTTP
// client, the email accounts (whose Google and Microsoft sign-ins calendar
// and tasks use too) and the GitHub account, once the core is open.
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../state/providers.dart';
import 'calendar/api.dart';
import 'calendar/calendar_connector.dart';
import 'credentials.dart';
import 'email/accounts.dart';
import 'email/contacts.dart';
import 'email/email_connector.dart';
import 'email/senders.dart';
import 'github/api.dart';
import 'github/auth.dart';
import 'github/github_connector.dart';
import 'oauth.dart';
import 'tasks/api.dart';
import 'tasks/tasks_connector.dart';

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

/// GitHub's sign-in, if this build has its client ID.
final githubDeviceFlowProvider = Provider<GitHubDeviceFlow?>(
  (ref) => GitHubDeviceFlow.configured(ref.watch(httpClientProvider)),
);

final githubAccountProvider = FutureProvider<GitHubAccount>((ref) async {
  final core = await ref.watch(coreProvider.future);
  return GitHubAccount(
    core: core,
    credentials: ref.watch(credentialStoreProvider),
    client: ref.watch(httpClientProvider),
    flow: ref.watch(githubDeviceFlowProvider),
  );
});

final githubConnectorProvider = FutureProvider<GitHubConnector>((ref) async {
  final account = await ref.watch(githubAccountProvider.future);
  return GitHubConnector(
    account: account,
    api: GitHubApi(ref.watch(httpClientProvider), account.token),
    core: await ref.watch(coreProvider.future),
  );
});

final calendarConnectorProvider = FutureProvider<CalendarConnector>((
  ref,
) async {
  final accounts = await ref.watch(emailAccountsProvider.future);
  final client = ref.watch(httpClientProvider);
  return CalendarConnector(
    accounts: accounts,
    contacts: (await ref.watch(emailConnectorProvider.future)).contacts,
    services: {
      EmailProvider.gmail: GoogleCalendar(client, accounts),
      EmailProvider.outlook: GraphCalendar(client, accounts),
    },
  );
});

final tasksConnectorProvider = FutureProvider<TasksConnector>((ref) async {
  final accounts = await ref.watch(emailAccountsProvider.future);
  final client = ref.watch(httpClientProvider);
  return TasksConnector(
    accounts: accounts,
    services: {
      EmailProvider.gmail: GoogleTasks(client, accounts),
      EmailProvider.outlook: GraphTasks(client, accounts),
    },
  );
});
