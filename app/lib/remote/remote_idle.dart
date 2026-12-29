import 'dart:async';

import 'package:dsh_remote/dsh_remote.dart' show RemoteTunnelCarrier;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/agent_backend_state.dart';
import '../state/features_state.dart' show jobsProvider;
import '../state/notify_state.dart' show callChatProvider;
import '../state/session_backup_state.dart';
import '../state/sessions_state.dart' show currentSessionProvider;

/// A live WebView owns its original session until the page is closed.
final remoteWebOpenProvider = Provider.autoDispose.family<void, RemoteTunnelCarrier>((ref, carrier) {});

/// Keep the mux and its identity across an idle background period, while
/// letting Android turn the radio off. Never wake just to check for work.
class RemoteIdle {
  RemoteIdle(this.ref, this.onSuspend) {
    _lifecycle = AppLifecycleListener(onStateChange: _lifecycleChanged);
    _lifecycleChanged(WidgetsBinding.instance.lifecycleState);
  }

  final Ref ref;
  final VoidCallback onSuspend;
  late final AppLifecycleListener _lifecycle;
  Timer? _timer;
  bool _hidden = false;
  bool _detached = false;
  RemoteTunnelCarrier? _candidate;
  RemoteTunnelCarrier? _sleeping;

  bool get suspended => _sleeping != null;

  void _lifecycleChanged(AppLifecycleState? state) {
    if (state == null || state == AppLifecycleState.inactive) return;
    if (state == AppLifecycleState.resumed) {
      _hidden = _detached = false;
      resume();
      return;
    }
    _hidden = true;
    if (!_detached && state == AppLifecycleState.detached) {
      _detached = true;
      _cancel();
    }
    _schedule();
  }

  void _cancel() {
    _timer?.cancel();
    _timer = null;
  }

  void resume() {
    _cancel();
    final carrier = _sleeping;
    _sleeping = null;
    carrier?.resume();
  }

  void consider(RemoteTunnelCarrier? carrier) {
    if (!identical(_candidate, carrier)) _cancel();
    _candidate = carrier;
    _schedule();
  }

  void _schedule() {
    if (!_hidden || _candidate == null || suspended || _timer != null) return;
    _timer = Timer(_detached ? const Duration(seconds: 15) : const Duration(seconds: 75), _check);
  }

  void _check() {
    _timer = null;
    final carrier = _candidate!;
    if (_busy(carrier) || !carrier.suspendIfIdle()) {
      // In-flight calls and transfers have no common completion signal.
      _timer = Timer(const Duration(seconds: 75), _check);
      return;
    }
    _sleeping = carrier;
    _candidate = null;
    onSuspend();
  }

  bool _busy(RemoteTunnelCarrier carrier) {
    if (ref.exists(remoteWebOpenProvider(carrier)) || ref.exists(sessionBackupSessionProvider)) return true;
    if (ref.exists(callChatProvider) && ref.read(callChatProvider) != null) return true;
    final id = ref.exists(currentSessionProvider) ? ref.read(currentSessionProvider) : null;
    if (id != null && ref.exists(jobsProvider(id)) && ref.read(jobsProvider(id)).value?.any((j) => j.live) == true) {
      return true;
    }
    if (!ref.exists(agentChatProvider)) return false;
    final chat = ref.read(agentChatProvider);
    // The controller detaches idle Codex watches after its short-switch
    // grace period. Do not cut a watch early and force a large history load.
    return chat.attached ||
        chat.opening ||
        chat.running ||
        chat.pending != null ||
        chat.approvals.isNotEmpty ||
        chat.questions.isNotEmpty ||
        chat.transcript.queued.isNotEmpty;
  }

  void dispose() {
    _lifecycle.dispose();
    resume();
  }
}
