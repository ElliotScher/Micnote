// First run (stage 4 §3, onboarding): what Micnote does, that it all stays
// on this device, and which AI models it will use here.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';
import '../settings/models_section.dart';

class OnboardingPage extends ConsumerStatefulWidget {
  const OnboardingPage({super.key});

  @override
  ConsumerState<OnboardingPage> createState() => _OnboardingPageState();
}

class _OnboardingPageState extends ConsumerState<OnboardingPage> {
  int _step = 0;
  bool _saving = false;

  static const _titles = ['Welcome', 'Your privacy', 'AI models'];

  Future<void> _finish() async {
    setState(() => _saving = true);
    final core = await ref.read(coreProvider.future);
    await core.call('settings.set@1', {'key': 'app.onboarded', 'value': true});
    ref.invalidate(onboardedProvider);
  }

  @override
  Widget build(BuildContext context) {
    final last = _step == _titles.length - 1;
    return Scaffold(
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Step ${_step + 1} of ${_titles.length}',
                  style: Theme.of(context).textTheme.labelLarge,
                ),
                const SizedBox(height: 8),
                Text(
                  _titles[_step],
                  style: Theme.of(context).textTheme.headlineMedium,
                ),
                const SizedBox(height: 24),
                Expanded(
                  child: SingleChildScrollView(
                    child: switch (_step) {
                      0 => const _Welcome(),
                      1 => const _Privacy(),
                      _ => const ModelsSection(),
                    },
                  ),
                ),
                const SizedBox(height: 24),
                Row(
                  children: [
                    if (_step > 0)
                      TextButton(
                        onPressed: () => setState(() => _step--),
                        child: const Text('Back'),
                      ),
                    const Spacer(),
                    FilledButton(
                      onPressed: _saving
                          ? null
                          : last
                          ? _finish
                          : () => setState(() => _step++),
                      child: Text(last ? 'Get started' : 'Next'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Welcome extends StatelessWidget {
  const _Welcome();

  @override
  Widget build(BuildContext context) => const Text(
    'Micnote turns what you say into the puck into things done. Record a '
    'memo ("email Jeff about moving the review to Thursday"), and when the '
    'puck syncs, Micnote writes down what you said and drafts the email, '
    'issue or reminder for you.\n\n'
    'Nothing is sent or created on its own: you read each draft, change it '
    'if you like, and confirm it yourself.',
  );
}

class _Privacy extends StatelessWidget {
  const _Privacy();

  @override
  Widget build(BuildContext context) => const Text(
    'Everything happens on this device. Your recordings, the text of what '
    'you said and the drafts are stored here, encrypted, and the AI that '
    'transcribes and drafts runs here too.\n\n'
    'Micnote has no account and no server, and it never reports how you '
    'use it. It only goes online to download its AI models, and, once you '
    'connect them, to act on your email or GitHub when you confirm.',
  );
}
