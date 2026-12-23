import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/agent_transcript_cache.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Host extends ActiveHostController {
  @override
  HostRef build() => const HostRef.computer('timeout-host');
}

// Exercise the real mux, channel and chat controller. The first link probe
// times out, then the Host answers via the per-session watch.
class _Carrier extends DshCarrier implements DshMuxLink {
  final operations = <String>[];
  late DshMuxFrameHandler _frame;
  late String _watch;

  @override
  String get kind => 'remote-test';

  @override
  DshTracer? get tracer => null;

  @override
  Future<DshMuxLink> openLink(MuxOptions options) async => this;

  @override
  void start({required DshMuxFrameHandler onFrame, required DshMuxLossHandler onLost}) => _frame = onFrame;

  @override
  void open(String streamId, String endpoint, Map<String, Object?> payload) {
    void emit(Map<String, Object?> frame) => scheduleMicrotask(() => _frame({'streamId': streamId, ...frame}));
    void item(Map<String, Object?> value) => emit({'type': 'item', 'value': value});
    if (endpoint == hostEventsEndpoint) {
      item({'type': 'ready', 'clientId': 'test', 'host': {'home': '/w'}});
      return;
    }
    expect(endpoint, agentBackendsWatchEndpoint);
    final request = (payload['args'] as Map)['request'] as Map;
    if (request.containsKey('node')) {
      operations.add('probe');
      if (operations.length == 1) {
        emit({'type': 'error', 'error': {'code': 'RPC_TIMEOUT', 'message': 'stream open deadline'}});
      } else {
        item({'v': 0});
      }
      return;
    }
    final key = request['key'] as String;
    operations.add(key);
    _watch = streamId;
    item({'key': key, 'backendId': 'codex', 'sessionId': 'one', 'cwd': '/w', 'events': []});
  }

  void dropWatch() => _frame({'streamId': _watch, 'type': 'end'});

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    expect(endpoint, agentBackendsCallEndpoint);
    operations.add((args['request'] as Map)['op'] as String);
    return const RpcError(DshRemoteException('RPC_TIMEOUT', 'unknown outcome'));
  }

  @override
  void cancel(String streamId) {}
  @override
  void sendItem(String streamId, Object? value) => fail('unexpected uplink');
  @override
  void endUplink(String streamId) => fail('unexpected uplink');
  @override
  Future<void> close([int? code, String? reason]) async {}
}

void main() {
  testWidgets('RPC_TIMEOUT retries the watch but never replays an uncertain submit', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final carrier = _Carrier();
    final client = DshClient.withCarrier(carrier);
    addTearDown(client.close);
    final connection = HostConnection(client: client, isLocal: false, kind: HostKind.computer, hostId: 'timeout-host');
    final container = ProviderContainer(overrides: [
      activeHostProvider.overrideWith(_Host.new),
      activeAgentBackendProvider.overrideWithValue('codex'),
      agentBackendsConnectionProvider.overrideWithValue(connection),
      agentTranscriptCacheProvider.overrideWithValue(
        AgentTranscriptCache(root: () async => throw UnsupportedError('no disk in this test')),
      ),
    ]);
    addTearDown(container.dispose);
    final chat = container.read(agentChatProvider.notifier);
    await tester.pump();
    await chat.resume(const AgentSessionSummary(id: 'one', title: 'test', cwd: '/w'));
    expect(container.read(agentChatProvider).error, appL10n.agentOpenTimeout);
    expect(container.read(agentChatProvider).connected, isFalse);
    expect(carrier.operations, ['probe']);

    await tester.pump(const Duration(seconds: 2));
    expect(container.read(agentChatProvider).session?.key, 'codex/one');
    expect(carrier.operations, ['probe', 'probe', 'codex/one']);

    expect(await chat.send('once'), isTrue);
    expect(container.read(agentChatProvider).error, appL10n.agentSubmitUnsure);
    carrier.dropWatch();
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    expect(container.read(agentChatProvider).connected, isTrue);
    expect(container.read(agentChatProvider).session?.key, 'codex/one');
    expect(carrier.operations, ['probe', 'probe', 'codex/one', 'submit', 'codex/one']);
  });
}
