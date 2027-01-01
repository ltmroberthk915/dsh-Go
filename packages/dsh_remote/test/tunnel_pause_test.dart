import 'dart:async';

import 'package:dsh_remote/dsh_remote.dart';
import 'package:test/test.dart';

import 'support/fake_remote.dart';

const _guard = Duration(seconds: 5);

void main() {
  late FakeRemoteServer server;
  late FakeRemoteHost host;
  late RemoteAccount account;
  late DshClient client;
  late RemoteTunnelCarrier carrier;

  setUp(() async {
    server = await FakeRemoteServer.start();
    host = await FakeRemoteHost.start(server);
    host.handlers['session/list'] = (_) => {
      'ok': true,
      'value': {'items': <Object?>[]},
    };
    host.handlers['session/create'] = (_) => {
      'ok': true,
      'value': {'sessionId': 'created', 'agentPreset': 'standard'},
    };
    account = RemoteAccount(secrets: MemorySecretStore(), serverUrl: server.url);
    await account.loginWithPassword(FakeRemoteServer.account, FakeRemoteServer.password);
    client = await account.connectHost(
      (await account.listHosts()).single,
      muxOptions: const MuxOptions(retryCaps: [Duration(milliseconds: 10)]),
    );
    carrier = client.remoteCarrier!;
  });

  tearDown(() async {
    await account.close();
    await host.close();
    await server.close();
    expect(server.protocolErrors, isEmpty);
  });

  test('sleep releases the socket, rejects writes and restores observers once on wake', () async {
    final original = carrier.session!;
    final oldGeneration = client.mux.generation!;
    var snapshots = 0;
    host.onOpen = (observer) {
      if (observer.endpoint == 'sessionAutoResume/watch') {
        observer.push({'previousRun': 'run-${++snapshots}', 'selectionLimit': 1, 'items': [], 'earlierRuns': []});
      }
    };
    final views = StreamIterator(client.watchSessionAutoResume());
    addTearDown(views.cancel);
    expect(await views.moveNext().timeout(_guard), isTrue);
    expect(views.current?.previousRun, 'run-1');
    final refreshed = views.moveNext();
    final stream = client.mux.open('workspace/follow', const {});
    final lost = expectLater(stream.items, emitsError(isA<DshCarrierLostException>()));
    await client.listSessions();
    final controls = server.controlConnects;

    expect(carrier.suspendIfIdle(), isTrue);
    expect(carrier.suspendIfIdle(), isFalse);
    await lost.timeout(_guard);
    expect(carrier.isSuspended, isTrue);
    expect(original.isClosed, isTrue);
    expect(carrier.session, isNull);
    carrier.reconnect();
    await expectLater(client.createSession(), throwsA(isA<DshTransportException>()));
    final ready = client.mux.ready(timeout: _guard);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(server.controlConnects, controls, reason: 'backoff and a network kick must not dial while parked');
    carrier.resume();
    carrier.resume();
    expect((await ready).number, oldGeneration.number + 1);
    expect(carrier.isSuspended, isFalse);
    expect(carrier.session, isNot(same(original)));
    expect(await refreshed.timeout(_guard), isTrue);
    expect(views.current?.previousRun, 'run-2');
    expect(snapshots, 2);
    expect(await client.listSessions(), isEmpty);
    expect(server.controlConnects, controls + 1);
    expect(host.handshakes, hasLength(2));
    expect(host.calls.where((call) => call.$1 == 'session/create'), isEmpty);
  });

  test('in-flight calls, active terminal and voice streams prevent suspension', () async {
    final writing = client.createSession();
    expect(carrier.reselectRouteIfIdle(), isFalse);
    expect(carrier.suspendIfIdle(), isFalse);
    await writing;
    for (final endpoint in ['terminal/retain', 'hostTerminal/follow', 'speech/follow']) {
      final stream = client.mux.open(endpoint, const {});
      await client.listSessions();
      expect(carrier.suspendIfIdle(), isFalse, reason: endpoint);
      expect(carrier.reselectRouteIfIdle(), isFalse, reason: endpoint);
      await stream.cancel();
    }
    await client.listSessions();
    expect(host.calls.where((call) => call.$1 == 'session/create'), hasLength(1));
    expect(carrier.suspendIfIdle(), isTrue);
  });

  test('an outstanding approval cannot be parked', () async {
    final approval = client.mux.hostEvents.firstWhere((event) => event is ApprovalRequestedEvent);
    host.emitHostEvent({
      'type': 'waterfall',
      'event': 'approval/request',
      'eventId': 'evt-1',
      'agentId': 'session-1',
      'request': {'toolName': 'bash', 'callId': 'call-1', 'reason': 'escalate'},
    });
    await approval.timeout(_guard);
    expect(carrier.reselectRouteIfIdle(), isFalse);
    expect(carrier.suspendIfIdle(), isFalse);
    expect(await client.listSessions(), isEmpty);
  });

  test('closing while parked releases the waiter and a late wake cannot redial', () async {
    final controls = server.controlConnects;
    expect(carrier.suspendIfIdle(), isTrue);
    final ready = expectLater(client.mux.ready(), throwsA(isA<DshClosedException>()));
    await Future<void>.delayed(const Duration(milliseconds: 80));
    await client.close().timeout(_guard);
    await ready.timeout(_guard);
    carrier.resume();
    expect(carrier.isSuspended, isFalse);
    expect(carrier.isClosed, isTrue);
    expect(server.controlConnects, controls);
  });
}
