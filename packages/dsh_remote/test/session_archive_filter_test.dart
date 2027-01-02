import 'dart:convert';

import 'package:dsh_remote/dsh_remote.dart';
import 'package:test/test.dart';

import 'support/fake_remote.dart';
import 'support/fake_rtc.dart';

void main() {
  late FakeRemoteServer server;
  late FakeRemoteHost host;
  late RemoteAccount account;

  setUp(() async {
    server = await FakeRemoteServer.start();
    host = await FakeRemoteHost.start(server);
    host.handlers['session/list'] = (_) {
      final filter = host.unaryRequests.last['archivedFilter'];
      return {
        'ok': true,
        'value': {
          'items': [
            if (filter != 'archived') {'sessionId': 'live'},
            if (filter != 'active') {'sessionId': 'old'},
          ],
        },
      };
    };
    account = RemoteAccount(secrets: MemorySecretStore(), serverUrl: server.url);
    await account.loginWithPassword(FakeRemoteServer.account, FakeRemoteServer.password);
  });

  tearDown(() async {
    await account.close();
    await host.close();
    await server.close();
    expect(server.protocolErrors, isEmpty);
  });

  Map<String, Object?> request([String? filter]) => {
    'endpoint': 'session/list',
    'payload': {
      'args': {'_request': <String, Object?>{}},
    },
    'archivedFilter': ?filter,
  };

  for (final capabilities in [
    <String>[],
    [ScopedSessionListCarrier.capability],
    [SessionArchiveFilter.capability],
  ]) {
    test('incomplete scope negotiation sends no directory request ($capabilities)', () async {
      host.capabilities.addAll(capabilities);
      final client = await account.connectHost((await account.listHosts()).single);
      expect(await client.scopedSessionList(), isNull);
      expect(await client.scopedSessionList(workspaceId: 'w'), isNull);
      expect(host.unaryRequests, isEmpty);
    });
  }

  test('scoped reads keep the workspace on direct and chunked requests without mixing Go formats', () async {
    host.capabilities.addAll([
      ScopedSessionListCarrier.capability,
      SessionArchiveFilter.capability,
      'remote.session.list.compact.v1',
      'remote.session.list.gzip.v1',
    ]);
    host.handlers['session/list'] = (_) {
      final scope = host.unaryRequests.last['sessionListScope'] as Map<String, Object?>;
      return {
        'ok': true,
        'value': {
          'items': [
            {'sessionId': scope['workspaceId'] ?? 'global'},
          ],
          'truncated': scope.isEmpty,
        },
      };
    };
    final client = await account.connectHost((await account.listHosts()).single);
    final global = (await client.scopedSessionList())!;
    expect(global.items.single.sessionId, 'global');
    expect(global.truncated, isTrue);
    host.directResponseLimit = 1;
    final rows = (await client.scopedSessionList(workspaceId: 'w'))!;
    expect(rows.items.single.sessionId, 'w');
    expect(rows.truncated, isFalse);
    final scoped = {
      ...request('active'),
      'sessionListScope': {'workspaceId': 'w'},
    };
    expect(host.unaryRequests, [
      {...request('active'), 'sessionListScope': <String, Object?>{}},
      scoped,
      scoped,
    ]);
    expect(host.rpcMethods.where((m) => m == 'harness.remote.transfer.commit'), hasLength(1));
    await client.remoteCarrier!.session!.rpc.call('harness.transport.describe', const {});
  });

  test('scoped transfer allows the full 2 MiB value plus envelope but rejects oversized descriptors', () async {
    host.capabilities.addAll([ScopedSessionListCarrier.capability, SessionArchiveFilter.capability]);
    final row = {'sessionId': 's', 'padding': ''};
    final value = {
      'items': [row],
      'truncated': false,
    };
    row['padding'] = 'x' * (2 * 1024 * 1024 - utf8.encode(jsonEncode(value)).length);
    host.directResponseLimit = 1;
    host.handlers['session/list'] = (_) => {'ok': true, 'value': value};
    final client = await account.connectHost((await account.listHosts()).single);
    expect((await client.scopedSessionList())!.items.single.sessionId, 's');
    final reads = host.rpcMethods.where((m) => m == 'harness.remote.transfer.read');
    expect(reads.length, 5);
    row['padding'] = '${row['padding']}${'x' * 128}';
    await expectLater(client.scopedSessionList(), throwsA(isA<DshProtocolException>()));
    expect(reads.length, 5);
    await client.remoteCarrier!.session!.rpc.call('harness.transport.describe', const {});
  });

  test('unfiltered calls stay complete; active and archived narrow only the outer envelope', () async {
    host.capabilities.add('remote.session.list.archive-filter.v1');
    final client = await account.connectHost((await account.listHosts()).single);
    expect((await client.listSessions()).map((s) => s.sessionId), ['live', 'old']);
    expect((await client.listSessionsFor(SessionArchiveFilter.active)).single.sessionId, 'live');
    host.directResponseLimit = 1;
    expect((await client.listSessionsFor(SessionArchiveFilter.archived)).single.sessionId, 'old');
    expect(host.unaryRequests, [request(), request('active'), request('archived'), request('archived')]);
    expect(host.rpcMethods.where((m) => m == 'harness.remote.transfer.commit'), hasLength(1));
    // Drain the asynchronous transfer.close reply before tearing down the relay.
    await client.remoteCarrier!.session!.rpc.call('harness.transport.describe', const {});
  });

  test('a Relay Host may offer compact directories independently of archive filtering', () async {
    host.capabilities.addAll(['remote.session.list.compact.v1', SessionArchiveFilter.capability]);
    final client = await account.connectHost((await account.listHosts()).single);
    expect((await client.listSessionsFor(SessionArchiveFilter.active)).single.sessionId, 'live');
    expect(host.unaryRequests.single, {...request('active'), 'compactSessionList': true});
    await client.rpc.call('session/list', {
      '_request': {'cursor': 'next'},
    });
    expect(host.unaryRequests.last, isNot(contains('compactSessionList')));
  });

  test('negotiated gzip takes precedence over a compact projection', () async {
    host.capabilities.addAll(['remote.session.list.compact.v1', 'remote.session.list.gzip.v1']);
    final client = await account.connectHost((await account.listHosts()).single);
    expect(await client.listSessions(), hasLength(2));
    expect(host.unaryRequests.single, {
      ...request(),
      'goCatalogue': {'version': 1},
    });
  });

  test('a direct transport ignores a stale compact directory capability', () async {
    final network = FakeRtcNetwork();
    server.webrtc = true;
    host
      ..webrtc = true
      ..rtcNetwork = network
      ..capabilities.add('remote.session.list.compact.v1');
    await host.goOffline();
    await host.goOnline();
    account.peerConnector = network.connector;
    final client = await account.connectHost((await account.listHosts()).single);
    expect(await client.listSessions(), hasLength(2));
    expect(client.remoteCarrier!.session!.transport, isNot('relay'));
    expect(host.unaryRequests.single, request());
  });

  test('legacy Host receives no filter even when the caller selects a single view', () async {
    final client = await account.connectHost((await account.listHosts()).single);
    for (final filter in SessionArchiveFilter.values) {
      expect((await client.listSessionsFor(filter)).map((s) => s.sessionId), ['live', 'old']);
    }
    expect(host.unaryRequests, [request(), request()]);
  });
}
