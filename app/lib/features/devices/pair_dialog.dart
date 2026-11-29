// Pairing a puck (stage 4 PR 2), over USB until Bluetooth comes in stage 5:
// get the puck into its pairing window, pick its port, see the colours it
// shows, press its button.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:micnote_core/micnote_core.dart';

import '../../state/providers.dart';
import 'usb_ports.dart';

/// Opens the pairing wizard. `ports` is for tests.
Future<void> showPairDialog(BuildContext context, {List<String>? ports}) =>
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => PairDialog(ports: ports ?? likelyUsbPorts()),
    );

enum _Step { ready, waiting, confirm, done, failed }

class PairDialog extends ConsumerStatefulWidget {
  const PairDialog({super.key, required this.ports});

  final List<String> ports;

  @override
  ConsumerState<PairDialog> createState() => _PairDialogState();
}

class _PairDialogState extends ConsumerState<PairDialog> {
  late final TextEditingController _port = TextEditingController(
    text: widget.ports.isEmpty ? '' : widget.ports.first,
  );
  _Step _step = _Step.ready;
  List<String> _colours = const [];
  String _error = '';
  StreamSubscription<Map<String, Object?>>? _events;

  static const _swatches = {
    'red': Colors.red,
    'green': Colors.green,
    'blue': Colors.blue,
    'yellow': Colors.yellow,
    'cyan': Colors.cyan,
    'magenta': Color(0xFFE040FB),
  };

  @override
  void dispose() {
    unawaited(_events?.cancel());
    _port.dispose();
    super.dispose();
  }

  Future<void> _pair() async {
    final port = _port.text.trim();
    if (port.isEmpty) return;
    setState(() => _step = _Step.waiting);
    unawaited(_events?.cancel()); // a previous attempt's
    _events = null;
    final core = await ref.read(coreProvider.future);
    // Listen before submitting, so no event is missed.
    int? job;
    final early = <Map<String, Object?>>[];
    void onEvent(Map<String, Object?> e) {
      if (job == null) {
        early.add(e);
        return;
      }
      if (e['job'] != job) return;
      switch (e['type']) {
        case 'pairing.sas':
          setState(() {
            _colours = (e['colours'] as List<Object?>).cast<String>();
            _step = _Step.confirm;
          });
        case 'job.done':
          setState(() => _step = _Step.done);
          ref.invalidate(devicesProvider);
        case 'job.failed' || 'job.cancelled':
          setState(() {
            _error = e['error'] as String? ?? 'Pairing stopped.';
            _step = _Step.failed;
          });
      }
    }

    _events = core.events.listen(onEvent);
    try {
      job = await core.submit('devices.pair@1', {
        'usb': port,
        'name': 'Micnote',
      });
    } on CoreException catch (e) {
      setState(() {
        _error = e.message;
        _step = _Step.failed;
      });
      return;
    }
    early.forEach(onEvent);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final (title, body, actions) = switch (_step) {
      _Step.ready => (
        'Pair a puck',
        Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '1. Plug the puck into this computer with its USB cable.\n'
              '2. Hold its button for 5 seconds, until its light starts '
              'pulsing: it\'s ready to pair for the next minute.\n'
              '3. Pick its port below, then press Pair.',
            ),
            const SizedBox(height: 16),
            if (widget.ports.length > 1)
              DropdownMenu<String>(
                initialSelection: _port.text,
                label: const Text('Port'),
                dropdownMenuEntries: [
                  for (final p in widget.ports)
                    DropdownMenuEntry(value: p, label: p),
                ],
                onSelected: (p) => _port.text = p ?? '',
              )
            else
              TextField(
                controller: _port,
                decoration: InputDecoration(
                  labelText: 'Port',
                  hintText: widget.ports.isEmpty
                      ? 'COM3, or /dev/ttyACM0'
                      : null,
                  helperText: widget.ports.isEmpty
                      ? 'No puck found by itself: type its port.'
                      : null,
                ),
              ),
          ],
        ),
        [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(onPressed: _pair, child: const Text('Pair')),
        ],
      ),
      _Step.waiting => (
        'Pairing…',
        const Row(
          children: [
            CircularProgressIndicator(),
            SizedBox(width: 16),
            Expanded(child: Text('Talking to the puck…')),
          ],
        ),
        <Widget>[],
      ),
      _Step.confirm => (
        'Press the puck\'s button',
        Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('The puck is showing these colours:'),
            const SizedBox(height: 12),
            Row(
              children: [
                for (final c in _colours)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: Chip(
                      avatar: CircleAvatar(
                        backgroundColor: _swatches[c] ?? Colors.grey,
                      ),
                      label: Text(c),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            const Text(
              'Press its button once to confirm. (Over the cable you don\'t '
              'need to check the colours; over Bluetooth you will.)',
            ),
          ],
        ),
        <Widget>[],
      ),
      _Step.done => (
        'Paired',
        const Text(
          'The puck is paired with this computer. Its recordings will sync '
          'whenever it\'s plugged in.',
        ),
        [
          FilledButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Done'),
          ),
        ],
      ),
      _Step.failed => (
        'Not paired',
        Text(_error, style: TextStyle(color: theme.colorScheme.error)),
        [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Close'),
          ),
          FilledButton(
            onPressed: () => setState(() => _step = _Step.ready),
            child: const Text('Try again'),
          ),
        ],
      ),
    };
    return AlertDialog(
      title: Text(title),
      content: SizedBox(width: 460, child: body),
      actions: actions,
    );
  }
}
