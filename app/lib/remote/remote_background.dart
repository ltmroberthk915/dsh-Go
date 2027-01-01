import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart' show RemoteDshClient;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../state/android_features.dart';
import '../state/agent_backend_state.dart' show agentBackendChoiceProvider;
import '../state/connection_state.dart';
import '../state/hosts_state.dart';
import 'link_status.dart';
import 'mobile_session_snapshot.dart';
import 'remote_idle.dart';

const _channel = MethodChannel('io.github.ccch1mneyyy.dsh_app/remote_background');

typedef RemoteBackgroundOptions = ({bool audio, bool location});

final remoteBackgroundOptionsProvider = AsyncNotifierProvider<RemoteBackgroundPreferences, RemoteBackgroundOptions>(
  RemoteBackgroundPreferences.new,
);

class RemoteBackgroundPreferences extends AsyncNotifier<RemoteBackgroundOptions> {
  static const _audioKey = 'remote_background_audio';
  static const _locationKey = 'remote_background_location';

  // HarmonyOS freezes the app seconds after it leaves the foreground unless a
  // continuous task holds it, and the audio task is the only one remote has.
  RemoteBackgroundOptions _read(SharedPreferences prefs) => (
    audio: prefs.getBool(_audioKey) ?? ref.read(operatingSystemProvider) == 'ohos',
    location: prefs.getBool(_locationKey) ?? false,
  );

  @override
  Future<RemoteBackgroundOptions> build() async => _read(await SharedPreferences.getInstance());

  Future<void> setAudio(bool enabled) => _set(_audioKey, enabled);
  Future<void> setLocation(bool enabled) => _set(_locationKey, enabled);

  Future<void> _set(String key, bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setBool(key, enabled)) throw StateError('remote_background_preference_write_failed');
    if (ref.mounted) state = AsyncData(_read(prefs));
  }
}

Future<bool> requestRemoteBackgroundLocation() async =>
    await _channel.invokeMethod<bool>('requestRemoteLocation') ?? false;

final _remotePhaseProvider = Provider.autoDispose((ref) {
  final host = ref.watch(activeHostProvider);
  final phase = host.isLocal
      ? null
      : ref.watch(hostLinkStatusProvider(host).select((s) => s.isLoading || s.hasError ? null : s.value?.phase));
  return (host, phase);
});

final _remoteHostLinkProvider = Provider.autoDispose<HostLink?>((ref) {
  final host = ref.watch(activeHostProvider);
  return host.isLocal ? null : ref.watch(hostLinkProvider(host));
});

/// Reports the active link independently of the UI route and the local engine.
final remoteBackgroundProvider = Provider.autoDispose<void>((ref) {
  final os = ref.watch(operatingSystemProvider);
  if (os != 'android' && os != 'ohos') return;

  Future<void> report(String method, bool enabled) async {
    try {
      await _channel.invokeMethod<void>(method, enabled);
    } on MissingPluginException {
      // An older native host or platform without this optional signal.
    } on PlatformException catch (error) {
      debugPrint('Remote background protection: ${error.code}');
    }
  }

  ref.listen(remoteBackgroundOptionsProvider.select((s) => s.value?.audio ?? false), (previous, enabled) {
    if (previous != null || enabled) unawaited(report('setRemoteAudio', enabled));
  }, fireImmediately: true);
  if (os == 'android') {
    ref.listen(remoteBackgroundOptionsProvider.select((s) => s.value?.location ?? false), (previous, enabled) {
      if (previous != null || enabled) unawaited(report('setRemoteLocation', enabled));
    }, fireImmediately: true);
  }

  var active = false;
  HostLink? boundLink;
  StreamSubscription<DshClient>? linkClients;
  DshClient? boundClient;
  StreamSubscription<DshConnectionState>? muxStates;
  StreamSubscription<MuxEventReceipt>? muxEvents;
  MuxGeneration? generation;
  final running = <String>{};
  Set<String>? touched;
  var workReported = false;
  var snapshotReady = false;
  String? idleHome;
  MobileSessionSnapshot? deferred;
  Timer? catchUp;
  void stopDeferring() {
    catchUp?.cancel();
    catchUp = null;
    idleHome = null;
  }

  final idle = os == 'android'
      ? RemoteIdle(ref, () {
          active = false;
          unawaited(report('setRemoteActive', false));
        }, onHidden: () => deferred?.release())
      : null;

  void checkIdle() {
    if (idle == null) return;
    final options = ref.read(remoteBackgroundOptionsProvider).value;
    // A paired computer may use the same remote tunnel as a relay host.
    final eligible =
        active && snapshotReady && running.isEmpty && options != null && !options.audio && !options.location;
    idle.consider(eligible ? boundClient?.remoteCarrier : null);
  }

  void publishWork() {
    checkIdle();
    final next = active && running.isNotEmpty;
    if (workReported == next) return;
    workReported = next;
    unawaited(report('setRemoteWorkActive', next));
  }

  Future<void> snapshot(DshClient expectedClient, MuxGeneration expected, Set<String> changes) async {
    try {
      final sessions = await MobileSessionSnapshot.read(expectedClient);
      if (!ref.mounted ||
          !identical(boundClient, expectedClient) ||
          !identical(expectedClient.mux.generation, expected) ||
          !identical(touched, changes)) {
        return;
      }
      running.addAll(sessions.where((s) => s.running && !changes.contains(s.sessionId)).map((s) => s.sessionId));
      snapshotReady = true;
      publishWork();
    } on DshException {
      // Keep only live edges if the initial snapshot could not be read.
    } finally {
      if (identical(touched, changes)) {
        touched = null;
        deferred = null;
        stopDeferring();
      }
    }
  }

  void syncGeneration() {
    final client = boundClient;
    final current = client?.mux.generation;
    if (identical(current, generation)) return;
    // Carry idle across flapping links only while the read is still queued.
    // A started read may have been triggered by work on the previous link.
    if (generation != null && (deferred == null || deferred!.released)) {
      idleHome = snapshotReady && running.isEmpty ? generation!.home : null;
    }
    deferred?.release(cancel: true);
    deferred = null;
    generation = current;
    snapshotReady = false;
    running.clear();
    touched = null;
    publishWork();
    if (client != null && current != null) {
      final session = client.remoteCarrier?.session;
      // Only an idle handoff on this same client and DSH home qualifies.
      // Never grant idle suspension until this generation has its own answer.
      // The interface hint can time out or still see the previous Wi-Fi.
      // Also defer over P2P/TURN, including when Wi-Fi uses those paths.
      if (idleHome == current.home &&
          idle != null &&
          !idle.hidden &&
          ref.read(agentBackendChoiceProvider) != null &&
          session != null &&
          (session.cellularRoute || session.transport == 'p2p' || session.transport == 'turn')) {
        deferred = MobileSessionSnapshot(client, current);
        // Repeated handoffs must not postpone silent completions forever.
        catchUp ??= Timer(const Duration(minutes: 2), () {
          stopDeferring();
          deferred?.release();
        });
      } else {
        stopDeferring();
      }
      final changes = <String>{};
      touched = changes;
      unawaited(snapshot(client, current, changes));
    }
  }

  void bindClient(DshClient? next) {
    if (identical(boundClient, next)) return;
    deferred?.release(cancel: true);
    deferred = null;
    stopDeferring();
    boundClient = next;
    unawaited(muxStates?.cancel());
    unawaited(muxEvents?.cancel());
    muxStates = null;
    muxEvents = null;
    generation = null;
    snapshotReady = false;
    running.clear();
    touched = null;
    publishWork();
    if (next == null) return;
    final mux = next.mux;
    muxStates = mux.states.listen((_) => syncGeneration());
    muxEvents = mux.hostEventReceipts.listen((receipt) {
      if (!receipt.provenance.current) return;
      syncGeneration();
      if (receipt.event
          case SessionStatusEvent(running: true) ||
              ApprovalRequestedEvent() ||
              UserQuestionRequestedEvent() ||
              SessionAddedEvent(summary: SessionSummary(running: true))) {
        deferred?.release();
      }
      final (id, isRunning) = switch (receipt.event) {
        SessionStatusEvent(:final sessionId, :final running) => (sessionId, running),
        SessionRemovedEvent(:final sessionId) => (sessionId, false),
        _ => (null, false),
      };
      if (id == null) return;
      touched?.add(id);
      if (isRunning) {
        running.add(id);
      } else {
        running.remove(id);
      }
      publishWork();
    });
    syncGeneration();
  }

  void syncClient() => bindClient(active ? boundLink?.currentClient : null);

  if (os == 'android') {
    ref.listen(agentBackendChoiceProvider, (_, choice) {
      if (choice == null) deferred?.release();
    });
    ref.listen(remoteBackgroundOptionsProvider, (_, next) {
      if (next.value case final options? when options.audio || options.location) idle!.resume();
      checkIdle();
    });
    ref.listen(_remoteHostLinkProvider, (_, next) {
      if (identical(boundLink, next)) return;
      idle!.resume();
      boundLink = next;
      unawaited(linkClients?.cancel());
      linkClients = next?.clients.listen((_) => syncClient());
      syncClient();
    }, fireImmediately: true);
  }

  ref.listen(_remotePhaseProvider, (previous, next) {
    final (host, phase) = next;
    // Keep protection through recovery on the same host, not through an initial dial.
    final armed =
        idle?.suspended != true &&
        (phase == HostLinkPhase.connected || phase == HostLinkPhase.reconnecting && active && previous?.$1 == host);
    if (active != armed) {
      active = armed;
      if (!active && os == 'android') syncClient();
      unawaited(report('setRemoteActive', active));
    }
    if (active && os == 'android') {
      // Reconnecting links temporarily hide currentClient. Keep listening
      // to its mux so the next ready reaches us before its passive readers.
      if (phase == HostLinkPhase.connected) syncClient();
      // A resumed mux can publish its new snapshot before the link status.
      publishWork();
    }
  }, fireImmediately: true);
  ref.onDispose(() {
    stopDeferring();
    deferred?.release(cancel: true);
    idle?.dispose();
    unawaited(linkClients?.cancel());
    unawaited(muxStates?.cancel());
    unawaited(muxEvents?.cancel());
    if (workReported) unawaited(report('setRemoteWorkActive', false));
    if (active) unawaited(report('setRemoteActive', false));
  });
});
