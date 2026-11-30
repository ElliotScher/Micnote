// The connectors this app has, and the bridge that answers the planner's
// lookups with them (stage 4 §4.3; the protocol is core/src/api/lookups.hpp):
// at start each connector's definition is registered with the core, the
// lookups they answer are declared (planner.lookups@1), and every
// planner.fetch event is answered with planner.fetch_result@1.
import 'dart:async';

import 'package:micnote_core/micnote_core.dart';

import 'connector.dart';

class ConnectorRegistry {
  ConnectorRegistry(List<Connector> connectors)
    : _byId = {for (final c in connectors) c.id: c};

  final Map<String, Connector> _byId;
  StreamSubscription<Map<String, Object?>>? _events;

  Iterable<Connector> get all => _byId.values;
  Connector? operator [](String id) => _byId[id];

  /// The lookups, by name, from every connector. A name two connectors both
  /// answer is the first one's.
  Map<String, Fetcher> get fetchers => {
    for (final c in _byId.values.toList().reversed) ...c.fetchers,
  };

  /// Registers with the core and starts answering lookups. Call once the
  /// core is open; `detach` (or closing the core) stops it.
  Future<void> attach(CoreClient core) async {
    await detach();
    for (final c in _byId.values) {
      if (c.definition case final def?) {
        await core.call('planner.register_connector@1', {'definition': def});
      }
    }
    final answering = fetchers;
    _events = core.events.listen((e) {
      if (e['type'] == 'planner.fetch') unawaited(_answer(core, answering, e));
    });
    await core.call('planner.lookups@1', {
      'fetchers': answering.keys.toList()..sort(),
    });
  }

  Future<void> detach() async {
    await _events?.cancel();
    _events = null;
  }

  static Future<void> _answer(
    CoreClient core,
    Map<String, Fetcher> fetchers,
    Map<String, Object?> e,
  ) async {
    final req = e['req'];
    final fetch = fetchers[e['fetcher']];
    Map<String, Object?> answer;
    try {
      if (fetch == null) throw StateError('no lookup ${e['fetcher']}');
      final item = e['item'] as Map<String, Object?>? ?? const {};
      answer = {'req': req, 'result': await fetch(item)};
    } on Object catch (err) {
      // Said, not thrown: the planner goes on without it.
      answer = {'req': req, 'error': '$err'};
    }
    try {
      await core.call('planner.fetch_result@1', answer);
    } on CoreException {
      // Too late (the planner stopped waiting): nothing to do.
    }
  }
}
