import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dsh_remote/dsh_remote.dart';
import 'package:dsh_remote/src/util/bytes.dart' show JsonMap;
import 'package:test/test.dart';

import 'support/fake_remote.dart';

const _id = '0095945d-0043-409f-a9d8-0e4716c527c8';
const _capability = 'remote.session.list.gzip.v1';
const _pageBytes = 64 * 1024;

// Node zlib.gzipSync(level: 2), UTF-8 JSON with 10k lines. Captured from
// the Host encoder so this test also exercises the wire across implementations.
const _fixture =
    'H4sIAAAAAAAACu3UsQkCQQAEwF42toLrwBrUzBMO9IW/E4TnO7ACM8HWBMswtYiJNl92Z0kb9dJTdkt67b1dp+0xJad2H7e5ZpPR'
    'xrmm5PN+fl+P/ST1YAd+wAEOcIADHOAABzjAAQ5wgAMc4AAHOMABDnCAAxzgAAc4wAEOcIADHOAABzjAAQ5wgAMc4AAHOMABDnCA'
    'AxzgAAc4wAEOcIADHOAABzjAAQ5wgAMc4AAHOMABDnCAAxzgAAc4wAEOcIADHOAABzjAAQ5wgAMc4AAHOMABDnCAAxzgAAc4wAEO'
    'cIADHOAABzjAAQ5wgAMc4AAHOMABDnCAAxzgAAc4wAEOcIADHOAABzjAAQ5wgAMc4AAHOMABDnCAAxzgAAc4wAEOcIADHOAABzjA'
    'AQ5wgAMc4AAHOMABDnCAAxzgAAc4wAEOcIADHOAABzjAAQ5wgAMc4AAHOMABDnCAAxzgAAc4wAEOcIADHOAABzjAAQ5wgAMc4AAH'
    'OMABDnCAAxzgAAc4wAEOcIADHOAABzjAAQ5wgAMc4AAHOMABDnCAAxzgAAc4wAEOcIADHOAABzjAAQ5wgAMc4AAHOMABDnCAAxzg'
    'AAc4wAEOcIADHOAABzjAAQ5wgAMc4AAHOMABDnCAAxzgAAc4wAEOcIADHOAABzjAAQ5wgAMc4AAHOMABDvw7kPWw/gCKIetVrjgB'
    'AA==';

JsonMap _ok(Object value) => {'ok': true, 'value': value};

JsonMap _directory([String id = 'live']) => {
  'items': [
    {'sessionId': id, 'updatedAt': 1234},
  ],
};

JsonMap _page(List<int> bytes, int size, {int index = 0, JsonMap overrides = const {}}) {
  final start = index * _pageBytes;
  return _ok({
    'goCatalogue': {
      'version': 1,
      'id': _id,
      'index': index,
      'count': (bytes.length + _pageBytes - 1) ~/ _pageBytes,
      'size': size,
      'bytes': bytes.length,
      'data': base64Encode(bytes.sublist(start, min(start + _pageBytes, bytes.length))),
      ...overrides,
    },
  });
}

void main() {
  late FakeRemoteServer server;
  late FakeRemoteHost host;
  late RemoteAccount account;
  late DshClient client;

  setUp(() async {
    server = await FakeRemoteServer.start();
    host = await FakeRemoteHost.start(server);
    host.capabilities.addAll([_capability, SessionArchiveFilter.capability]);
    host.capabilities.add('remote.plugin.list.gzip.v1');
    host.handlers['session/list'] = (_) => _ok(_directory());
    account = RemoteAccount(secrets: MemorySecretStore(), serverUrl: server.url);
    await account.loginWithPassword(FakeRemoteServer.account, FakeRemoteServer.password);
    client = await account.connectHost(
      (await account.listHosts()).single,
      muxOptions: const MuxOptions(readyTimeout: Duration(seconds: 3), retryCaps: [Duration(milliseconds: 30)]),
    );
  });

  tearDown(() async {
    await account.close();
    await host.close();
    await server.close();
    expect(server.protocolErrors, isEmpty);
  });

  test('four overlapping consumers share one complete read, never a completed result', () async {
    final reads = await Future.wait(List.generate(4, (_) => client.sessionSnapshot()));
    expect(reads.map((rows) => rows.single.sessionId), everyElement('live'));
    expect(host.unaryRequests, hasLength(1));
    expect(host.unaryRequests.single['goCatalogue'], {'version': 1});
    // A fresh snapshot joins the same unfiltered in-flight list on 2.4.
    // The active filter must still get its own scan and response.
    host.handlers['session/list'] = (_) => _ok(_directory('updated'));
    final next = await Future.wait([
      client.sessionSnapshot(),
      client.listSessions(),
      client.listSessionsFor(SessionArchiveFilter.active),
    ]);
    expect(next.map((rows) => rows.single.sessionId), everyElement('updated'));
    expect(host.unaryRequests.map((request) => request['archivedFilter']), [null, null, 'active']);
  });

  test('status edges supersede a snapshot and late completion does not clear its successor', () async {
    final gates = [Completer<void>(), Completer<void>()];
    final arrivals = [Completer<void>(), Completer<void>()];
    var index = 0;
    host.handlers['session/list'] = (_) => _ok(_directory(index == 0 ? 'before' : 'after'));
    host.beforeUnaryResponse = (_) {
      arrivals[index].complete();
      return gates[index++].future;
    };
    final before = client.sessionSnapshot();
    await arrivals[0].future;
    final status = client.hostEvents.firstWhere((e) => e is SessionStatusEvent);
    host.emitHostEvent({
      'type': 'emit',
      'event': 'api-session/status',
      'args': ['live', true],
    });
    await status;
    final after = client.sessionSnapshot();
    expect(after, isNot(same(before)));
    gates[0].complete();
    expect((await before).single.sessionId, 'before');
    await arrivals[1].future;
    expect(client.sessionSnapshot(), same(after));
    gates[1].complete();
    expect((await after).single.sessionId, 'after');
    expect(host.unaryRequests, hasLength(2));
  });

  test('a connection loss retires in-flight snapshots and never reuses the old ID', () async {
    final hold = Completer<void>();
    final started = Completer<void>();
    final compressed = Uint8List(_pageBytes * 2 + 1);
    host.handlers['session/list'] = (_) => _page(compressed, 200000, index: host.unaryRequests.length - 1);
    host.beforeUnaryResponse = (_) {
      if (host.unaryRequests.length == 1) return Future<void>.value();
      started.complete();
      return hold.future;
    };
    final pending = client.sessionSnapshot();
    final failed = expectLater(pending, throwsA(isA<DshException>()));
    await started.future;
    final ready = client.mux.generations.firstWhere((g) => g.number > 1);
    host.dropClients();
    host.beforeUnaryResponse = null;
    host.handlers['session/list'] = (_) => _ok(_directory());
    hold.complete();
    await failed;
    await ready;
    expect((await client.sessionSnapshot()).single.sessionId, 'live');
    expect(host.unaryRequests, hasLength(3));
    expect(host.unaryRequests[1]['goCatalogue'], {'version': 1, 'id': _id, 'index': 1});
    expect(host.unaryRequests.last['goCatalogue'], {'version': 1});
  });

  test('the compressed Host fixture preserves UTF-8 and every newline', () async {
    host.handlers['session/list'] = (_) => _page(base64Decode(_fixture), 80046);
    final rows = await client.sessionSnapshot();
    expect(rows.single.sessionId, 'fixture');
    expect(rows.single.raw['title'], '多行\n' * 10000);
  });

  test('a rejected continuation cannot replay the listing on the legacy transfer path', () async {
    final split = Uint8List(_pageBytes + 1);
    host.handlers['session/list'] = (_) => _page(split, 90000, index: host.unaryRequests.length - 1);
    host.beforeUnaryResponse = (_) async {
      if (host.unaryRequests.length == 2) host.directResponseLimit = 1;
    };
    await expectLater(client.sessionSnapshot(), throwsA(isA<DshProtocolException>()));
    expect(host.unaryRequests, hasLength(2));
    expect(host.rpcMethods, isNot(contains('harness.remote.transfer.open')));
  });

  test('bundle arrays negotiate independently and nonstandard payloads use the legacy path', () async {
    const bundles = [
      {'name': 'bundle', 'enabled': true},
    ];
    final raw = utf8.encode(jsonEncode(bundles));
    host.handlers['pluginManager/listBundles'] = (_) => _page(gzip.encode(raw), raw.length);
    expect(await client.rpc.call('pluginManager/listBundles'), bundles);
    expect(host.unaryRequests.single['goCatalogue'], {'version': 1});
    host.handlers['pluginManager/listBundles'] = (_) => _ok(bundles);
    expect(await client.rpc.call('pluginManager/listBundles', {'custom': true}), bundles);
    expect(host.unaryRequests.last.containsKey('goCatalogue'), isFalse);
    await client.rpc.call('session/list', {
      '_request': {'custom': true},
    });
    expect(host.unaryRequests.last.containsKey('goCatalogue'), isFalse);
  });

  test('pulls one full page at a time and retains filter, search, order and exact values', () async {
    final random = Random(42);
    final value = {
      'items': List.generate(
        300,
        (i) => {
          'sessionId': 'id-$i',
          'projections': {
            'kind': 'hot',
            'values': {
              'title': '会话 $i',
              'turnOutline': [
                {'prompt': '问题\n$i', 'response': base64Encode(List.generate(640, (_) => random.nextInt(256)))},
              ],
            },
          },
        },
      ),
    };
    final raw = utf8.encode(jsonEncode(value));
    final compressed = gzip.encode(raw);
    expect(compressed.length, greaterThan(_pageBytes * 2));
    host.handlers['session/list'] = (_) => _page(compressed, raw.length, index: host.unaryRequests.length - 1);
    final requestsStart = host.rpcMethods.length;
    final firstStarted = Completer<void>();
    final release = Completer<void>();
    host.beforeUnaryResponse = (_) {
      if (firstStarted.isCompleted) return Future<void>.value();
      firstStarted.complete();
      return release.future;
    };
    final pending = client.listSessionsFor(SessionArchiveFilter.archived);
    await firstStarted.future;
    final probe = client.remoteCarrier!.probe();
    release.complete();
    expect(await probe, isTrue);
    final rows = await pending;
    expect(host.rpcMethods.skip(requestsStart).take(3), [
      'harness.remote.call',
      'harness.transport.describe',
      'harness.remote.call',
    ]);
    expect(rows.map((row) => row.raw), value['items']);
    final requests = host.unaryRequests;
    expect(requests, hasLength((compressed.length + _pageBytes - 1) ~/ _pageBytes));
    for (var i = 0; i < requests.length; i++) {
      expect(requests[i]['goCatalogue'], {
        'version': 1,
        if (i != 0) ...{'index': i, 'id': _id},
      });
      expect(requests[i]['archivedFilter'], 'archived');
    }
  });

  test('mixed snapshots and invalid pages fail closed without caching failure or returning partial data', () async {
    final split = Uint8List(_pageBytes + 1);
    host.handlers['session/list'] = (_) => host.unaryRequests.length == 1
        ? _page(split, 90000)
        : _page(split, 90000, index: 1, overrides: {'id': '2095945d-0043-409f-a9d8-0e4716c527c8'});
    await expectLater(client.sessionSnapshot(), throwsA(isA<DshProtocolException>()));
    final bytes = base64Decode(_fixture);
    for (final fields in <JsonMap>[
      {'count': 2},
      {'index': 1},
      {'size': 8 * 1024 * 1024 + 1},
      {'bytes': 8 * 1024 * 1024 + 1},
      {'version': 2},
      {'data': '!'},
      {'data': base64Encode(Uint8List(bytes.length))},
      {'data': base64Encode(Uint8List.fromList(bytes)..[bytes.length - 8] ^= 1)},
    ]) {
      host.handlers['session/list'] = (_) => _page(bytes, 80046, overrides: fields);
      await expectLater(client.sessionSnapshot(), throwsA(isA<DshProtocolException>()));
    }
    // A dishonest trailer must not be enough to bypass the streaming cap.
    ByteData.sublistView(bytes).setUint32(bytes.length - 4, 10, Endian.little);
    host.handlers['session/list'] = (_) => _page(bytes, 10);
    await expectLater(client.sessionSnapshot(), throwsA(isA<DshProtocolException>()));
    host.handlers['session/list'] = (_) => _ok(_directory('recovered'));
    expect((await client.sessionSnapshot()).single.sessionId, 'recovered');
  });
}
