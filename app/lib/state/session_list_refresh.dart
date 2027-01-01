import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'hosts_state.dart';
import 'read_list_identity.dart';
import 'sessions_state.dart';

/// The drawer stays mounted when closed. Only the visible list subscribes;
/// ordinary search spans both partitions, so its view is null.
final sessionListRefreshProvider = Provider.autoDispose.family<void, SessionArchiveFilter?>((ref, view) {
  final connection = ref.watch(readListLiveConnectionProvider);
  if (connection == null) return;
  final client = connection.client;
  final relay = connection.kind == HostKind.relay;
  if (!relay && !(connection.kind == HostKind.computer && client.carrier is SessionListCarrier)) return;
  final ready = client.mux.generations.listen((_) => ref.invalidateSelf());
  ref.onDispose(() => unawaited(ready.cancel()));
  final generation = client.mux.generation;
  if (generation == null) return;

  final capabilities = client.carrier.peerCapabilities;
  final poll = relay && capabilities?.contains('remote.session.events.v1') != true;
  final archived = view == SessionArchiveFilter.archived;
  final refreshOnShow = poll || relay && archived && capabilities?.contains(SessionArchiveFilter.capability) == true;
  // A full first read can be capped before it reaches the archived rows.
  final loadingArchive = archived && ref.watch(sessionsProvider.select((s) => s.isLoading));

  Timer? timer;
  final sessions = ref.watch(sessionsProvider.notifier);
  var listening = true;
  var visible = false;
  void show(bool next) {
    if (next == visible) return;
    visible = next;
    sessions.listVisibilityChanged(next);
  }

  void refresh() {
    if (!ref.mounted || !listening || !identical(client.mux.generation, generation)) return;
    if (!identical(ref.read(readListLiveConnectionProvider), connection)) return;
    unawaited(ref.read(sessionsProvider.notifier).refreshVisible(view));
  }

  void sync() {
    timer?.cancel();
    show(listening && WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);
    if (!visible || !refreshOnShow || loadingArchive) return;
    refresh();
    if (poll) timer = Timer.periodic(const Duration(seconds: 8), (_) => refresh());
  }

  final lifecycle = AppLifecycleListener(onStateChange: (_) => sync());
  ref.onCancel(() {
    listening = false;
    show(false);
    timer?.cancel();
  });
  ref.onResume(() {
    listening = true;
    scheduleMicrotask(sync);
  });
  ref.onDispose(() {
    listening = false;
    show(false);
    timer?.cancel();
    lifecycle.dispose();
  });
  scheduleMicrotask(sync);
});
