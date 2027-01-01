import 'dart:async';
import 'dart:io';

import 'package:dsh_app/notify/chat_alerts.dart';
import 'package:dsh_app/remote/link_status.dart';
import 'package:dsh_app/remote/remote_background.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/session_list_refresh.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart' show RemoteHostSession, RemoteTunnelCarrier;
import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../packages/dsh_client/test/support/companion_signal_host.dart';
import '../remote/traffic/fake_host.dart';
import '../state/read_list_refresh_test.dart' show SwitchWorkspaces;

const _host = HostRef.ssh('remote');
const _channel = MethodChannel('io.github.ccch1mneyyy.dsh_app/remote_background');

class _Client extends DshClient {
  _Client(this.source, {DshCarrier? transport}) : super.withCarrier(transport ?? source.carrier);
  final DshClient source;
  final snapshots = <Completer<List<SessionSummary>>>[];

  @override
  DshMux get mux => source.mux;

  @override
  Future<List<SessionSummary>> listSessions() {
    final read = Completer<List<SessionSummary>>();
    snapshots.add(read);
    return read.future;
  }
}

class _Tunnel implements RemoteTunnelCarrier {
  int sleeps = 0;
  int wakes = 0;

  @override
  RemoteHostSession? get session => null;

  @override
  bool suspendIfIdle() {
    sleeps++;
    return true;
  }

  @override
  void resume() => wakes++;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Mobile extends Fake implements RemoteHostSession {
  @override
  bool cellularRoute = false;

  @override
  String transport = 'lan';
}

class _Handoff extends FakeTunnelCarrier implements RemoteTunnelCarrier {
  _Handoff(super.host);

  @override
  final _Mobile session = _Mobile();
  int lists = 0;

  @override
  Set<String> get peerCapabilities => const {'remote.session.events.v1'};

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    if (endpoint == 'session/list') {
      lists++;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return super.call(endpoint, args, timeout: timeout);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Link implements HostLink {
  final _statuses = StreamController<HostLinkStatus>.broadcast();
  final _clients = StreamController<DshClient>.broadcast();
  HostLinkStatus _status = HostLinkStatus.idle;
  DshClient? _client;

  @override
  HostLinkStatus get status => _status;
  @override
  Stream<HostLinkStatus> get statuses => _statuses.stream;
  @override
  DshClient? get currentClient => _status.isConnected ? _client : null;
  @override
  Stream<DshClient> get clients => _clients.stream;

  void setPhase(HostLinkPhase phase, {DshClient? client}) {
    if (client != null) _client = client;
    _status = HostLinkStatus(phase);
    _statuses.add(_status);
  }

  void replaceClient(DshClient client) {
    _client = client;
    _clients.add(client);
  }

  @override
  Future<DshClient> open() => Future.error(UnimplementedError());
  @override
  void kick() {}
  @override
  void retry() {}
  @override
  Future<void> close() async {
    await _statuses.close();
    await _clients.close();
  }
}

List<SessionSummary> _running(String id) => [
  SessionSummary.fromJson({'sessionId': id, 'running': true}),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final demand in [
    'wifi',
    'search',
    'archive',
    'DSH',
    'refresh',
    'alerts',
    'pending turn',
    'repeat idle',
    'P2P without hint',
    'turn without hint',
    'work',
    'hidden',
    'deadline',
    'running',
    'computer',
    'fast DSH',
  ]) {
    test(
      'Codex mobile handoff shares one DSH snapshot on $demand',
      () => fakeAsync((clock) {
        final relay = demand == 'computer' ? const HostRef.computer('mobile') : const HostRef.relay('mobile');
        SharedPreferences.setMockInitialValues({ActiveHostController.prefsKey: relay.encode()});
        final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(_channel, (_) async => null);
        addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
        final lifecycle = TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged;
        lifecycle(AppLifecycleState.resumed);
        final host = FakeHost(topLevel: 1, subagents: 0, resident: 1, longTurns: 1);
        host.sessions['S0']!.running = demand == 'running';
        final tunnel = _Handoff(host);
        final client = DshClient.withCarrier(tunnel);
        final link = _Link();
        final connection = HostConnection(client: client, isLocal: false, kind: relay.kind, hostId: relay.id);
        final scope = ProviderContainer(
          overrides: [
            operatingSystemProvider.overrideWithValue('android'),
            hostLinkProvider(relay).overrideWithValue(link),
            activeConnectionProvider.overrideWithValue(AsyncData(connection)),
            readListIdentityProvider.overrideWithValue(null),
            workspacesProvider.overrideWith(
              () => SwitchWorkspaces(const WorkspacesState(status: WorkspacesStatus.ready)),
            ),
          ],
        );
        final alerts = HostAlertTracker(
          host: relay,
          androidTunnel: true,
          source: DshAlertSource(client),
          onAlert: (_) {},
          onWithdraw: (_, _, _) {},
          onSessionGone: (_, _) {},
        );
        try {
          scope.listen(remoteBackgroundProvider, (_, _) {});
          clock.flushMicrotasks();
          unawaited(scope.read(agentBackendChoiceProvider.notifier).select('codex'));
          clock.flushMicrotasks();
          link.setPhase(HostLinkPhase.connected, client: client);
          clock.elapse(Duration.zero);
          unawaited(client.mux.start());
          clock.elapse(const Duration(milliseconds: 1));
          expect(client.mux.generation, isNotNull);
          alerts.start();
          scope.listen(sessionsProvider, (_, _) {});
          clock.elapse(const Duration(seconds: 1));
          final baseline = tunnel.lists;
          expect(baseline, greaterThan(0));

          void reconnect({required bool mobile}) {
            final old = client.mux.generation;
            tunnel.session.cellularRoute = mobile && !demand.endsWith('without hint');
            tunnel.session.transport = !mobile
                ? 'lan'
                : demand == 'turn without hint'
                ? 'turn'
                : 'p2p';
            link.setPhase(HostLinkPhase.reconnecting);
            clock.elapse(Duration.zero);
            client.mux.reconnect();
            clock.elapse(const Duration(milliseconds: 5));
            link.setPhase(HostLinkPhase.connected);
            clock.elapse(demand == 'fast DSH' ? const Duration(milliseconds: 30) : const Duration(seconds: 1));
            expect(client.mux.generation, isNotNull);
            expect(client.mux.generation, isNot(same(old)));
            expect(scope.read(activeAgentBackendProvider), 'codex');
          }

          host.sessions['S0']!.title = 'changed while away';
          if (demand == 'pending turn') alerts.markPromptActivity('S0');
          reconnect(mobile: true);
          if (demand != 'running' && demand != 'pending turn') {
            if (demand == 'repeat idle') {
              host.emit('api-session/status', ['S0', false]);
              clock.elapse(const Duration(seconds: 2));
            }
            expect(tunnel.lists, baseline);
            if (demand == 'deadline') clock.elapse(const Duration(seconds: 90));
            reconnect(mobile: true);
            expect(tunnel.lists, baseline);
          }
          switch (demand) {
            case 'wifi' || 'repeat idle' || 'P2P without hint' || 'turn without hint':
              reconnect(mobile: false);
            case 'search':
              scope.listen(sessionListRefreshProvider(null), (_, _) {});
            case 'archive':
              scope.listen(sessionListRefreshProvider(SessionArchiveFilter.archived), (_, _) {});
            case 'DSH' || 'fast DSH':
              unawaited(scope.read(agentBackendChoiceProvider.notifier).select(null));
            case 'refresh':
              unawaited(scope.read(sessionsProvider.notifier).refresh());
            case 'alerts':
              unawaited(alerts.resync());
            case 'work':
              host.emit('api-session/status', ['S0', true]);
            case 'hidden':
              lifecycle(AppLifecycleState.inactive);
              lifecycle(AppLifecycleState.hidden);
            case 'deadline' || 'computer':
              clock.elapse(Duration(seconds: demand == 'deadline' ? 30 : 120));
            case 'running' || 'pending turn':
              break;
          }
          clock.elapse(const Duration(seconds: 1));
          expect(tunnel.lists, baseline + 1);
          expect(scope.read(sessionsProvider).requireValue.single.title, 'changed while away');
          expect(scope.read(agentBackendChoiceProvider), demand.endsWith('DSH') ? isNull : 'codex');
        } finally {
          scope.dispose();
          unawaited(alerts.dispose());
          unawaited(client.close());
          unawaited(link.close());
          clock.flushMicrotasks();
        }
      }),
    );
  }

  testWidgets('only a confirmed idle snapshot without background opt-ins releases the remote service', (tester) async {
    const relay = HostRef.relay('idle');
    SharedPreferences.setMockInitialValues({ActiveHostController.prefsKey: relay.encode()});
    final calls = <String>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_channel, (call) async => calls.add('${call.method}:${call.arguments}'));
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
    final lifecycle = tester.binding.handleAppLifecycleStateChanged;
    lifecycle(AppLifecycleState.resumed);
    final host = FakeHost(topLevel: 1, subagents: 0, resident: 1, longTurns: 1);
    final source = DshClient.withCarrier(FakeTunnelCarrier(host));
    final tunnel = _Tunnel();
    final client = _Client(source, transport: tunnel);
    final link = _Link();
    final scope = ProviderContainer(
      overrides: [
        operatingSystemProvider.overrideWithValue('android'),
        hostLinkProvider(relay).overrideWithValue(link),
      ],
    );
    scope.listen(remoteBackgroundProvider, (_, _) {});
    final ready = source.mux.ready();
    await tester.pump(const Duration(milliseconds: 1));
    await ready;
    await scope.read(activeHostProvider.notifier).ready;
    link.setPhase(HostLinkPhase.connected, client: client);
    await tester.pump(const Duration(milliseconds: 1));
    expect(calls, ['setRemoteActive:true']);
    expect(client.snapshots, hasLength(1));
    lifecycle(AppLifecycleState.inactive);
    lifecycle(AppLifecycleState.hidden);
    lifecycle(AppLifecycleState.paused);
    await tester.pump(const Duration(minutes: 2));
    expect(tunnel.sleeps, 0);
    client.snapshots.single.complete(_running('S0'));
    await tester.pump(const Duration(minutes: 2));
    expect(tunnel.sleeps, 0);
    final options = scope.read(remoteBackgroundOptionsProvider.notifier);
    await options.setAudio(true);
    host.emit('api-session/status', ['S0', false]);
    await tester.pump(const Duration(minutes: 2));
    expect(tunnel.sleeps, 0);
    await options.setAudio(false);
    await tester.pump(const Duration(seconds: 80));
    expect(tunnel.sleeps, 1);
    expect(calls.last, 'setRemoteActive:false');
    link.setPhase(HostLinkPhase.reconnecting);
    await tester.pump(const Duration(milliseconds: 1));
    lifecycle(AppLifecycleState.hidden);
    lifecycle(AppLifecycleState.inactive);
    // Android can show the Activity behind a system dialog without giving it focus.
    expect(tunnel.wakes, 1);
    lifecycle(AppLifecycleState.resumed);
    expect(tunnel.wakes, 1);
    link.setPhase(HostLinkPhase.connected);
    await tester.pump(const Duration(milliseconds: 1));
    expect(calls.last, 'setRemoteActive:true');
    scope.dispose();
    await tester.runAsync(source.close);
    await tester.runAsync(link.close);
    await tester.pump();
  });

  test('remote enhancements are opt-in and independent of the remote link signal', () async {
    SharedPreferences.setMockInitialValues({});
    final calls = <String>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add('${call.method}:${call.arguments}');
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
    final container = ProviderContainer(overrides: [operatingSystemProvider.overrideWithValue('android')]);
    addTearDown(container.dispose);
    container.listen(remoteBackgroundProvider, (_, _) {});
    expect(await container.read(remoteBackgroundOptionsProvider.future), (audio: false, location: false));
    expect(calls, isEmpty);

    final options = container.read(remoteBackgroundOptionsProvider.notifier);
    await options.setAudio(true);
    await options.setLocation(true);
    await options.setAudio(false);
    await container.pump();
    expect(calls, ['setRemoteAudio:true', 'setRemoteLocation:true', 'setRemoteAudio:false']);
    expect(container.read(remoteBackgroundOptionsProvider).value, (audio: false, location: true));
  });

  test('HarmonyOS keeps the remote link with background audio unless turned off', () async {
    SharedPreferences.setMockInitialValues({});
    final calls = <String>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add('${call.method}:${call.arguments}');
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
    final container = ProviderContainer(overrides: [operatingSystemProvider.overrideWithValue('ohos')]);
    addTearDown(container.dispose);
    container.listen(remoteBackgroundProvider, (_, _) {});
    expect(await container.read(remoteBackgroundOptionsProvider.future), (audio: true, location: false));
    await container.pump();
    expect(calls, ['setRemoteAudio:true']);

    await container.read(remoteBackgroundOptionsProvider.notifier).setAudio(false);
    await container.pump();
    expect(calls, ['setRemoteAudio:true', 'setRemoteAudio:false']);
    expect(container.read(remoteBackgroundOptionsProvider).value?.audio, isFalse);
  });

  test('arms only after the remote link connects, keeps recovery armed, then releases', () async {
    SharedPreferences.setMockInitialValues({ActiveHostController.prefsKey: _host.encode()});
    final signals = <bool>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      expect(call.method, 'setRemoteActive');
      signals.add(call.arguments as bool);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
    final statuses = StreamController<HostLinkStatus>();
    addTearDown(statuses.close);
    final container = ProviderContainer(
      overrides: [
        operatingSystemProvider.overrideWithValue('android'),
        hostLinkStatusProvider(_host).overrideWith((ref) => statuses.stream),
      ],
    );
    addTearDown(container.dispose);
    container.listen(remoteBackgroundProvider, (_, _) {});
    await container.read(activeHostProvider.notifier).ready;

    Future<void> phase(HostLinkPhase phase) async {
      statuses.add(HostLinkStatus(phase));
      await Future<void>.delayed(Duration.zero);
      await container.pump();
    }

    await phase(HostLinkPhase.reconnecting);
    expect(signals, isEmpty);
    await phase(HostLinkPhase.connected);
    expect(signals, [true]);
    await phase(HostLinkPhase.reconnecting);
    expect(signals, [true]);
    await phase(HostLinkPhase.failed);
    expect(signals, [true, false]);

    await phase(HostLinkPhase.connected);
    container.read(activeHostProvider.notifier).select(HostRef.local);
    await container.pump();
    expect(signals, [true, false, true, false]);
  });

  test('reports setRemoteWorkActive only for active remote turns, never for idle connected state', () async {
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previousOverrides);

    SharedPreferences.setMockInitialValues({ActiveHostController.prefsKey: _host.encode()});
    final calls = <String>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add('${call.method}:${call.arguments}');
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));

    final host = await CompanionSignalTestHost.start();
    addTearDown(host.close);
    final host2 = await CompanionSignalTestHost.start();
    addTearDown(host2.close);
    final first = _Client(await host.connect());
    final second = _Client(await host2.connect());
    final link = _Link();
    addTearDown(link.close);

    final container = ProviderContainer(
      overrides: [
        operatingSystemProvider.overrideWithValue('android'),
        hostLinkProvider(_host).overrideWithValue(link),
      ],
    );
    addTearDown(container.dispose);
    container.listen(remoteBackgroundProvider, (_, _) {});
    await container.read(activeHostProvider.notifier).ready;

    // Connecting with zero running turns arms setRemoteActive only, never setRemoteWorkActive.
    link.setPhase(HostLinkPhase.connected, client: first);
    await Future<void>.delayed(Duration.zero);
    await container.pump();
    expect(first.snapshots, hasLength(1));
    first.snapshots[0].complete(const []);
    await container.pump();
    expect(calls, ['setRemoteActive:true']);

    // Live turn start/end transitions setRemoteWorkActive cleanly.
    await host.proof(first, session: 's1', running: true);
    expect(calls, ['setRemoteActive:true', 'setRemoteWorkActive:true']);
    await host.proof(first, session: 's1');
    expect(calls, ['setRemoteActive:true', 'setRemoteWorkActive:true', 'setRemoteWorkActive:false']);

    // Replacement client carries a running turn from initial snapshot, then releases on disconnect.
    link.replaceClient(second);
    await Future<void>.delayed(Duration.zero);
    await container.pump();
    expect(second.snapshots, hasLength(1));
    second.snapshots[0].complete(_running('s2'));
    await container.pump();
    expect(calls.last, 'setRemoteWorkActive:true');

    // Late finished turn on first client is ignored; failing the link releases work before active.
    await host.proof(first, session: 'stale', running: true);
    link.setPhase(HostLinkPhase.failed);
    await Future<void>.delayed(Duration.zero);
    await container.pump();
    expect(calls.sublist(calls.length - 2), ['setRemoteWorkActive:false', 'setRemoteActive:false']);
  });

  test('ignores a stale snapshot from before a Remote -> Local -> Remote rebind of the same client', () async {
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previousOverrides);

    SharedPreferences.setMockInitialValues({ActiveHostController.prefsKey: _host.encode()});
    final calls = <String>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add('${call.method}:${call.arguments}');
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));

    final host = await CompanionSignalTestHost.start();
    addTearDown(host.close);
    final client = _Client(await host.connect());
    final link = _Link();
    addTearDown(link.close);

    final container = ProviderContainer(
      overrides: [
        operatingSystemProvider.overrideWithValue('android'),
        hostLinkProvider(_host).overrideWithValue(link),
      ],
    );
    addTearDown(container.dispose);
    container.listen(remoteBackgroundProvider, (_, _) {});
    await container.read(activeHostProvider.notifier).ready;

    // 1. Connected to Remote Host A: snapshot1 starts and remains in flight.
    link.setPhase(HostLinkPhase.connected, client: client);
    await Future<void>.delayed(Duration.zero);
    await container.pump();
    expect(client.snapshots, hasLength(1));

    // 2. Switch Remote -> Local -> Remote while the same client/generation stays alive.
    final activeHost = container.read(activeHostProvider.notifier);
    activeHost.select(HostRef.local);
    await container.pump();
    activeHost.select(_host);
    await Future<void>.delayed(Duration.zero);
    await container.pump();
    expect(client.snapshots, hasLength(2));

    // 3. Session s1 finishes and snapshot2 completes idle.
    await host.proof(client, session: 's1', running: false);
    client.snapshots[1].complete(const []);
    await container.pump();
    expect(calls.where((c) => c.startsWith('setRemoteWorkActive')), isEmpty);

    // 4. Late snapshot1 resolves claiming s1 was running: must NOT pin WakeLock.
    client.snapshots[0].complete(_running('s1'));
    await container.pump();
    expect(calls.where((c) => c.startsWith('setRemoteWorkActive')), isEmpty);
  });

  test('ignores MissingPluginException on setRemoteWorkActive and skips it on ohos', () async {
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previousOverrides);

    SharedPreferences.setMockInitialValues({ActiveHostController.prefsKey: _host.encode()});
    final calls = <String>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add('${call.method}:${call.arguments}');
      if (call.method == 'setRemoteWorkActive') throw MissingPluginException();
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));

    final host = await CompanionSignalTestHost.start();
    addTearDown(host.close);
    final client = _Client(await host.connect());
    final link = _Link();
    addTearDown(link.close);

    final ohosContainer = ProviderContainer(
      overrides: [operatingSystemProvider.overrideWithValue('ohos'), hostLinkProvider(_host).overrideWithValue(link)],
    );
    ohosContainer.listen(remoteBackgroundProvider, (_, _) {});
    await ohosContainer.read(activeHostProvider.notifier).ready;
    link.setPhase(HostLinkPhase.connected, client: client);
    await Future<void>.delayed(Duration.zero);
    await ohosContainer.pump();
    await host.proof(client, session: 'ohos-turn', running: true);
    expect(calls, ['setRemoteAudio:true', 'setRemoteActive:true']);
    ohosContainer.dispose();
    await Future<void>.delayed(Duration.zero);
    expect(calls, ['setRemoteAudio:true', 'setRemoteActive:true', 'setRemoteActive:false']);

    calls.clear();
    final androidContainer = ProviderContainer(
      overrides: [
        operatingSystemProvider.overrideWithValue('android'),
        hostLinkProvider(_host).overrideWithValue(link),
      ],
    );
    addTearDown(androidContainer.dispose);
    androidContainer.listen(remoteBackgroundProvider, (_, _) {});
    await androidContainer.read(activeHostProvider.notifier).ready;
    link.setPhase(HostLinkPhase.connected, client: client);
    await Future<void>.delayed(Duration.zero);
    await androidContainer.pump();
    client.snapshots.single.complete(const []);
    await host.proof(client, session: 'android-turn', running: true);
    expect(calls, ['setRemoteActive:true', 'setRemoteWorkActive:true']);
  });
}
