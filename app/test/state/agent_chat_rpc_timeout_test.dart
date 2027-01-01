import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/agent_transcript_cache.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart' show RemoteTunnelCarrier;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Host extends ActiveHostController {
  @override
  HostRef build() => const HostRef.computer('timeout-host');
}

class _Relay extends ActiveHostController {
  _Relay(this.id, {this.computer = false});
  final String id;
  final bool computer;

  @override
  HostRef build() => computer ? HostRef.computer(id) : HostRef.relay(id);
}

// Exercise the real mux, channel and chat controller. The first link probe
// times out, then the Host answers via the per-session watch.
class _Carrier extends DshCarrier implements DshMuxLink {
  _Carrier({this.timeoutProbe = true});

  final bool timeoutProbe;
  bool silentProbe = false;
  final refusals = <String>[];
  final operations = <String>[];
  List<AgentEvent> events = const [];
  Completer<void>? acceptSubmit;
  Completer<bool>? queueReply;
  Completer<RpcResult>? tuningReply;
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
      item({
        'type': 'ready',
        'clientId': 'test',
        'host': {'home': '/w'},
      });
      return;
    }
    // A fake transport can be called inside tester.pump's async guard.
    if (endpoint != agentBackendsWatchEndpoint) throw StateError('Unexpected stream endpoint $endpoint');
    final request = (payload['args'] as Map)['request'] as Map;
    if (request.containsKey('node')) {
      operations.add('probe');
      if (silentProbe) return;
      if (timeoutProbe && operations.length == 1) {
        emit({
          'type': 'error',
          'error': {'code': 'RPC_TIMEOUT', 'message': 'stream open deadline'},
        });
      } else {
        item({'v': 0});
      }
      return;
    }
    final key = request['key'] as String;
    operations.add(key);
    _watch = streamId;
    if (refusals.isNotEmpty) {
      emit({
        'type': 'error',
        'error': {'code': refusals.removeAt(0), 'message': 'unavailable'},
      });
      return;
    }
    item({'key': key, 'backendId': 'codex', 'sessionId': key.split('/').last, 'cwd': '/w', 'events': events});
  }

  void dropWatch() => _frame({'streamId': _watch, 'type': 'end'});

  void push(List<AgentEvent> events, {int? turn}) => _frame({
    'streamId': _watch,
    'type': 'item',
    'value': {
      'op': 'events',
      'events': events,
      'instanceId': 'test',
      if (turn != null) 'activeTurn': {'turnToken': turn},
    },
  });

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    expect(endpoint, agentBackendsCallEndpoint);
    final request = args['request'] as Map;
    operations.add(request['op'] as String);
    if (request['op'] == 'model' || request['op'] == 'effort') return tuningReply!.future;
    if (request['op'] == 'queue-action') {
      final accepted = await queueReply!.future;
      return RpcOk({
        'ok': true,
        'result': {'accepted': accepted},
      });
    }
    final gate = acceptSubmit;
    if (gate != null && request['op'] == 'submit') {
      await gate.future;
      final input = request['input'] as Map;
      events = [
        {'type': 'user.message', 'seq': 1, 'id': input['clientMessageId'], 'text': input['text']},
      ];
      return const RpcOk({
        'ok': true,
        'result': {'accepted': true},
      });
    }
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

class _FallbackCarrier extends _Carrier implements RemoteTunnelCarrier {
  _FallbackCarrier() : super(timeoutProbe: false);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<ProviderContainer> _relay(String id, _Carrier carrier, {bool restore = false, bool computer = false}) async {
  SharedPreferences.setMockInitialValues({if (restore) 'agent_session.relay.$id.codex': 'codex/one'});
  final client = DshClient.withCarrier(carrier);
  addTearDown(client.close);
  final connection = HostConnection(
    client: client,
    isLocal: false,
    kind: computer ? HostKind.computer : HostKind.relay,
    hostId: id,
  );
  final container = ProviderContainer(
    overrides: [
      activeHostProvider.overrideWith(() => _Relay(id, computer: computer)),
      activeAgentBackendProvider.overrideWithValue('codex'),
      activeConnectionProvider.overrideWithValue(AsyncData<HostConnection?>(connection)),
      agentBackendsConnectionProvider.overrideWithValue(connection),
      agentTranscriptCacheProvider.overrideWithValue(
        AgentTranscriptCache(root: () async => throw UnsupportedError('no disk in this test')),
      ),
    ],
  );
  addTearDown(container.dispose);
  final listener = container.listen(agentChatProvider, (_, _) {});
  addTearDown(listener.close);
  await container.pump();
  return container;
}

Future<void> _until(bool Function() ready) async {
  final elapsed = Stopwatch()..start();
  while (!ready()) {
    if (elapsed.elapsed > const Duration(seconds: 9)) fail('watch state did not settle');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  void pause() {
    for (final state in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
      binding.handleAppLifecycleStateChanged(state);
    }
  }

  void foreground() {
    for (final state in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      binding.handleAppLifecycleStateChanged(state);
    }
  }

  setUp(() => binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
  const one = AgentSessionSummary(id: 'one', title: 'test', cwd: '/w');
  const switched = RpcOk({
    'ok': true,
    'result': {'kind': 'switched'},
  });

  test('background deltas publish once on return but turn completion is immediate', () async {
    final carrier = _Carrier(timeoutProbe: false);
    final container = await _relay('quiet-background', carrier);
    AgentChatView view() => container.read(agentChatProvider);
    await container.read(agentChatProvider.notifier).resume(one);
    await _until(() => view().attached);
    carrier.push([
      {'type': 'turn.start', 'turn': 1},
    ], turn: 1);
    await _until(() => view().running);
    final before = view().revision;
    pause();
    carrier.push([
      {'type': 'assistant.delta', 'text': 'first'},
    ], turn: 1);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(view().revision, before);
    foreground();
    expect(view().revision, before + 1);
    pause();
    carrier.push([
      {'type': 'assistant.delta', 'text': 'second'},
    ], turn: 1);
    carrier.push([
      {'type': 'turn.end', 'turn': 1},
    ]);
    await _until(() => !view().running);
    final ended = view().revision;
    expect(ended, before + 2);
    foreground();
    expect(view().revision, ended);
    expect(carrier.operations.where((op) => op == 'submit'), isEmpty);
  });

  test('a completed turn clears its live effort and ignores a late speed receipt', () async {
    final carrier = _Carrier(timeoutProbe: false)..tuningReply = (Completer<RpcResult>()..complete(switched));
    final container = await _relay('turn-tuning', carrier);
    final chat = container.read(agentChatProvider.notifier);
    AgentChatView view() => container.read(agentChatProvider);
    await chat.resume(one);
    await _until(() => view().attached);
    carrier.push([
      {'type': 'turn.start', 'turn': 1},
    ], turn: 1);
    await _until(() => view().running);
    await chat.setEffort('high');
    expect(view().effort, 'high');
    carrier.tuningReply = Completer<RpcResult>();
    final changing = chat.setModel('fast');
    await _until(() => carrier.operations.contains('model'));
    carrier.push([
      {'type': 'turn.end', 'turn': 1},
      {'type': 'effort.changed', 'effort': null},
      {'type': 'model.changed', 'model': 'follow'},
    ]);
    await _until(() => !view().running);
    carrier.tuningReply!.complete(switched);
    await changing;
    expect(view().effort, isNull);
    expect(view().model, 'follow');
  });

  test('a subagent turn does not invalidate the owner tuning receipt', () async {
    final carrier = _Carrier(timeoutProbe: false)..tuningReply = Completer<RpcResult>();
    final container = await _relay('lane-tuning', carrier);
    final chat = container.read(agentChatProvider.notifier);
    AgentChatView view() => container.read(agentChatProvider);
    await chat.resume(one);
    await _until(() => view().attached);
    final changing = chat.setModel('fast');
    await _until(() => carrier.operations.contains('model'));
    carrier.push([
      {'type': 'turn.start', 'turn': 1, 'parentCallId': 'child'},
      {'type': 'session.title', 'title': 'updated'},
    ]);
    await _until(() => view().title == 'updated');
    carrier.tuningReply!.complete(switched);
    await changing;
    expect(view().model, 'fast');
  });

  test('a batched turn change invalidates a tuning receipt even without an interrupt target', () async {
    final carrier = _Carrier(timeoutProbe: false)
      ..events = [
        {'type': 'turn.start', 'turn': 1},
      ]
      ..tuningReply = Completer<RpcResult>();
    final container = await _relay('observer-tuning', carrier);
    final chat = container.read(agentChatProvider.notifier);
    AgentChatView view() => container.read(agentChatProvider);
    await chat.resume(one);
    await _until(() => view().attached && view().running);
    final changing = chat.setEffort('high');
    await _until(() => carrier.operations.contains('effort'));
    carrier.push([
      {'type': 'turn.end', 'turn': 1},
      {'type': 'effort.changed', 'effort': 'low'},
      {'type': 'turn.start', 'turn': 2},
    ]);
    await _until(() => view().effort == 'low');
    carrier.tuningReply!.complete(switched);
    await changing;
    expect(view().running, isTrue);
    expect(view().effort, 'low');
  });

  for (final success in [true, false]) {
    test('tuning receipt for a previous chat cannot change the new chat, success=$success', () async {
      final carrier = _Carrier(timeoutProbe: false)..tuningReply = Completer<RpcResult>();
      final container = await _relay('switched-tuning-$success', carrier);
      final chat = container.read(agentChatProvider.notifier);
      AgentChatView view() => container.read(agentChatProvider);
      await chat.resume(one);
      await _until(() => view().attached);
      final changing = chat.setEffort('high');
      await _until(() => carrier.operations.contains('effort'));
      await chat.resume(const AgentSessionSummary(id: 'two', title: 'other', cwd: '/w'));
      await _until(() => view().attached && view().sessionId == 'two');
      carrier.tuningReply!.complete(success ? switched : const RpcError(DshRemoteException('RPC_TIMEOUT', 'lost')));
      await changing;
      expect(view().effort, isNull);
      expect(view().error, isNull);
    });
  }

  test('queue controls wait for a Host update and never redirect a stale row', () async {
    final carrier = _Carrier(timeoutProbe: false)
      ..events = [
        {
          'type': 'pending.changed',
          'items': [
            {'id': 'q', 'text': 'queued', 'canDelete': true},
          ],
        },
      ]
      ..queueReply = Completer<bool>();
    final container = await _relay('queue-actions', carrier);
    final chat = container.read(agentChatProvider.notifier);
    await chat.resume(one);
    await _until(() => container.read(agentChatProvider).attached);
    final item = container.read(agentChatProvider).transcript.queued.single;
    expect(await chat.queueAction(item, steer: true), isFalse);
    final first = chat.queueAction(item, steer: false);
    expect(await chat.queueAction(item, steer: false), isFalse);
    carrier.queueReply!.complete(false);
    expect(await first, isFalse);
    expect(container.read(agentChatProvider).transcript.queued.single, same(item));
    carrier.queueReply = Completer<bool>()..complete(true);
    expect(await chat.queueAction(item, steer: false), isTrue);
    expect(container.read(agentChatProvider).transcript.queued.single, same(item));
    await chat.resume(const AgentSessionSummary(id: 'two', title: 'other', cwd: '/w'));
    expect(await chat.queueAction(item, steer: false), isFalse);
    expect(carrier.operations.where((op) => op == 'queue-action'), hasLength(2));
  });

  test('a computer using the remote fallback recovers and keeps its watch over a short pause', () async {
    final carrier = _FallbackCarrier()..refusals.add('internal');
    final container = await _relay('fallback', carrier, computer: true);
    await container.read(agentChatProvider.notifier).resume(one);
    await _until(() => container.read(agentChatProvider).attached);
    pause();
    expect(container.read(agentChatProvider).attached, isTrue);
    foreground();
    expect(carrier.operations, ['probe', 'codex/one', 'codex/one']);
  });

  testWidgets('a silent link probe releases its stream and a fresh Codex watch can attach', (tester) async {
    final carrier = _Carrier(timeoutProbe: false)..silentProbe = true;
    final client = DshClient.withCarrier(carrier);
    final channel = client.openAgentChannel();
    final failed = expectLater(channel.attach('codex/one'), throwsA(isA<DshTransportException>()));
    await tester.pump();
    expect(carrier.operations, ['probe']);
    await tester.pump(const Duration(seconds: 90));
    expect(client.mux.activeStreamEndpoints, isNot(contains(agentBackendsWatchEndpoint)));
    await failed;

    carrier.silentProbe = false;
    final attachment = await channel.attach('codex/one');
    expect(attachment.session.key, 'codex/one');
    expect(carrier.operations, ['probe', 'probe', 'codex/one']);
    await channel.dispose();
    await client.close();
  });

  test('reopening a detached task retries a watch that was already reconnecting when detached', () async {
    final carrier = _Carrier(timeoutProbe: false);
    final container = await _relay('detach-during-reconnect', carrier);
    AgentChatView view() => container.read(agentChatProvider);
    await container.read(agentChatProvider.notifier).resume(one);
    pause();
    carrier.dropWatch();
    await _until(() => !view().connected);

    // The carrier delivers the timeout in a microtask, after the new Activity resumes.
    carrier.refusals.add('RPC_TIMEOUT');
    foreground();
    expect(carrier.operations, ['probe', 'codex/one', 'codex/one']);
    pause();
    binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);

    await _until(() => view().attached);
    expect(carrier.operations, ['probe', ...List.filled(3, 'codex/one')]);
  });

  test('a direct computer never opts in to remote watch retries', () async {
    final carrier = _Carrier(timeoutProbe: false)..refusals.add('internal');
    final container = await _relay('direct', carrier, computer: true);
    await container.read(agentChatProvider.notifier).resume(one);
    pause();
    foreground();
    await Future<void>.delayed(const Duration(milliseconds: 750));
    expect(carrier.operations, ['probe', 'codex/one']);
  });

  for (final beforeReceipt in [false, true]) {
    test('recover a lost echo with one submit, watch fails before receipt = $beforeReceipt', () async {
      final gate = Completer<void>();
      final carrier = _Carrier(timeoutProbe: false)..acceptSubmit = gate;
      final container = await _relay('echo-$beforeReceipt', carrier);
      final chat = container.read(agentChatProvider.notifier);
      AgentChatView view() => container.read(agentChatProvider);
      await chat.resume(one);
      final sending = chat.send('test message');
      await _until(() => carrier.operations.contains('submit'));
      if (!beforeReceipt) {
        gate.complete();
        expect(await sending, isTrue);
      }
      final id = view().pending!.requestId;
      carrier.refusals.add('internal');
      carrier.dropWatch();
      await _until(() => !view().connected);
      pause();
      foreground();
      await _until(() => view().retryable);
      if (beforeReceipt) {
        pause();
        foreground();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(carrier.operations, ['probe', 'codex/one', 'submit', 'codex/one']);
        gate.complete();
        expect(await sending, isTrue);
      }
      await _until(() => view().attached && view().pending == null);
      expect(view().transcript.recorded(id), isTrue);
      expect(carrier.operations, ['probe', 'codex/one', 'submit', 'codex/one', 'codex/one']);
    });
  }

  test('reattaching updates an interior image or caption but preserves equal chat rows', () async {
    const middle = 32;
    List<AgentEvent> snapshot(String image, String caption) => [
      for (var i = 0; i < 65; i++)
        {
          'type': 'user.message',
          'id': 'row-$i',
          'seq': i + 1,
          'text': i == middle ? caption : 'text-$i',
          if (i == middle)
            'images': [
              {'id': image},
            ],
        },
    ];
    final carrier = _Carrier(timeoutProbe: false)..events = snapshot('old', 'first');
    final container = await _relay('interior', carrier);
    AgentChatView view() => container.read(agentChatProvider);
    UserChatItem row() => view().items[middle] as UserChatItem;
    String picture() => view().transcript.imagesOf(row().key).single.id;
    Future<void> reconnect(List<AgentEvent> next) async {
      carrier.events = next;
      pause();
      carrier.dropWatch();
      await _until(() => !view().connected);
      foreground();
      await _until(() => view().attached);
    }

    await container.read(agentChatProvider.notifier).resume(one);
    expect(picture(), 'old');
    await reconnect(snapshot('new', 'first'));
    expect(picture(), 'new');
    expect(row().text, 'first');
    await reconnect(snapshot('new', 'corrected'));
    expect(row().text, 'corrected');
    expect(picture(), 'new');

    final unchanged = row();
    final reordered = snapshot('new', 'corrected');
    reordered[0] = Map.fromEntries(reordered.first.entries.toList().reversed);
    await reconnect(reordered);
    expect(row(), same(unchanged));
  });

  test('cold Codex restores only the selected watch and recovers when that watch later drops', () async {
    final carrier = _Carrier(timeoutProbe: false)..refusals.add('internal');
    final container = await _relay('cold', carrier, restore: true);
    await _until(() => container.read(agentChatProvider).attached);
    expect(carrier.operations, ['probe', 'codex/one', 'codex/one']);
    carrier.refusals.add('internal');
    carrier.dropWatch();
    await _until(() => carrier.operations.length >= 5 && container.read(agentChatProvider).attached);
    expect(carrier.operations, ['probe', 'codex/one', 'codex/one', 'codex/one', 'codex/one']);
  });

  test('connected but unavailable stops after three retries, then foreground reopens the watch', () async {
    final carrier = _Carrier(timeoutProbe: false)..refusals.addAll(List.filled(4, 'internal'));
    final container = await _relay('bounded', carrier);
    await container.read(agentChatProvider.notifier).resume(one);
    await _until(() => carrier.operations.length >= 5 && container.read(agentChatProvider).retryable);
    expect(container.read(agentChatProvider).connected, isTrue);
    expect(container.read(agentChatProvider).attached, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 650));
    expect(carrier.operations, ['probe', ...List.filled(4, 'codex/one')]);
    pause();
    foreground();
    await _until(() => container.read(agentChatProvider).attached);
    expect(carrier.operations, ['probe', ...List.filled(5, 'codex/one')]);
  });

  test('background cancels a pending watch retry and switching conversations discards it', () async {
    final carrier = _Carrier(timeoutProbe: false)..refusals.add('internal');
    final container = await _relay('switch', carrier);
    final chat = container.read(agentChatProvider.notifier);
    await chat.resume(one);
    pause();
    await Future<void>.delayed(const Duration(milliseconds: 750));
    expect(carrier.operations, ['probe', 'codex/one']);
    carrier.refusals.add('internal');
    foreground();
    await _until(() => carrier.operations.length >= 3 && container.read(agentChatProvider).retryable);
    await chat.resume(const AgentSessionSummary(id: 'two', title: 'other', cwd: '/w'));
    await Future<void>.delayed(const Duration(milliseconds: 750));
    expect(carrier.operations, ['probe', 'codex/one', 'codex/one', 'codex/two']);
    expect(container.read(agentChatProvider).sessionId, 'two');
  });

  for (final code in ['PERMISSION_DENIED', 'agent-backends/not-found', 'WORKSPACE_UNAVAILABLE']) {
    test('even an identical unavailable message never retries $code', () async {
      final carrier = _Carrier(timeoutProbe: false)..refusals.add(code);
      final container = await _relay(code, carrier);
      await container.read(agentChatProvider.notifier).resume(one);
      pause();
      foreground();
      await Future<void>.delayed(const Duration(milliseconds: 750));
      expect(carrier.operations, ['probe', 'codex/one']);
    });
  }

  test('RPC_TIMEOUT retries the watch but never replays an uncertain submit', () async {
    SharedPreferences.setMockInitialValues({});
    final carrier = _Carrier();
    final client = DshClient.withCarrier(carrier);
    addTearDown(client.close);
    final connection = HostConnection(client: client, isLocal: false, kind: HostKind.computer, hostId: 'timeout-host');
    final container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(_Host.new),
        activeAgentBackendProvider.overrideWithValue('codex'),
        agentBackendsConnectionProvider.overrideWithValue(connection),
        agentTranscriptCacheProvider.overrideWithValue(
          AgentTranscriptCache(root: () async => throw UnsupportedError('no disk in this test')),
        ),
      ],
    );
    addTearDown(container.dispose);
    // Keep the provider observed just as it is on the chat screen. Wait for
    // attachment delivery, not merely the instant its retry timer fires.
    final attached = Completer<void>();
    final reattached = Completer<void>();
    final sub = container.listen(agentChatProvider, (_, view) {
      if (!view.connected || view.session?.key != 'codex/one') return;
      final watches = carrier.operations.where((op) => op == 'codex/one').length;
      if (watches == 1 && !attached.isCompleted) attached.complete();
      if (watches == 2 && !reattached.isCompleted) reattached.complete();
    });
    addTearDown(sub.close);
    Future<void> waitForWatch(Completer<void> ready) => ready.future.timeout(
      const Duration(seconds: 8),
      onTimeout: () {
        final view = container.read(agentChatProvider);
        fail('Watch not attached: ${carrier.operations}, connected=${view.connected}, error=${view.error}');
      },
    );
    final chat = container.read(agentChatProvider.notifier);
    await container.pump();
    await chat.resume(const AgentSessionSummary(id: 'one', title: 'test', cwd: '/w'));
    expect(container.read(agentChatProvider).error, appL10n.agentOpenTimeout);
    expect(container.read(agentChatProvider).connected, isFalse);
    expect(carrier.operations, ['probe']);

    await waitForWatch(attached);
    expect(container.read(agentChatProvider).session?.key, 'codex/one');
    expect(carrier.operations, ['probe', 'probe', 'codex/one']);

    expect(await chat.send('once'), isTrue);
    expect(container.read(agentChatProvider).error, appL10n.agentSubmitUnsure);
    carrier.dropWatch();
    await waitForWatch(reattached);
    expect(container.read(agentChatProvider).connected, isTrue);
    expect(container.read(agentChatProvider).session?.key, 'codex/one');
    expect(carrier.operations, ['probe', 'probe', 'codex/one', 'submit', 'codex/one']);
  });
}
