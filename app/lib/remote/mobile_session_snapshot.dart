import 'dart:async';

import 'package:dsh_client/dsh_client.dart';

/// The hidden drawer, notifications, pet and Android service normally share
/// one session/list. Keep them together *before* starting that read on a
/// mobile handoff. A previous connection's rows never certify current work.
class MobileSessionSnapshot {
  MobileSessionSnapshot(this.client, this.generation) {
    _pending[client] = this;
  }

  static final _pending = Expando<MobileSessionSnapshot>();
  final DshClient client;
  final MuxGeneration generation;
  final _result = Completer<List<SessionSummary>>();

  bool get released => _result.isCompleted;

  static MobileSessionSnapshot? _current(DshClient client) {
    final pending = _pending[client];
    return pending != null && identical(client.mux.generation, pending.generation) ? pending : null;
  }

  static Future<List<SessionSummary>> read(DshClient client) =>
      _current(client)?._result.future ?? client.sessionSnapshot();

  static bool waiting(DshClient client) => _current(client) != null;

  /// Explicit demand also satisfies all passive readers of this generation.
  static bool request(DshClient client) {
    final pending = _current(client);
    if (pending == null) return false;
    pending.release();
    return true;
  }

  void release({bool cancel = false}) {
    if (released) return;
    if (identical(_pending[client], this)) _pending[client] = null;
    if (cancel || !identical(client.mux.generation, generation)) {
      _result.completeError(const DshTransportException('session/list: deferred connection ended'));
    } else {
      _result.complete(client.sessionSnapshot());
    }
  }
}
