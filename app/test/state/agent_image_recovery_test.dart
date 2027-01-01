import 'dart:async';

import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/chat/agent/agent_images.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

const _a = HostRef.relay('a');
const _b = HostRef.relay('b');

class _Host extends ActiveHostController {
  @override
  HostRef build() => _a;

  void switchTo(HostRef host) => state = host;
}

AgentChatView _view({String id = 'one', bool connected = true, bool opening = false, int revision = 0}) =>
    AgentChatView(
      backendId: 'codex',
      connected: connected,
      opening: opening,
      revision: revision,
      session: AgentLiveSession(key: 'codex/$id', backendId: 'codex', sessionId: id, cwd: '/work', status: 'idle'),
    );

class _Chat extends AgentChatController {
  final requests = <(HostRef, String, String)>[];
  Future<List<int>?> Function() loadPicture = () async => null;

  @override
  AgentChatView build() => _view(connected: false);

  void show(AgentChatView view) => state = view;

  @override
  Future<List<int>?> image(String id) {
    requests.add((ref.read(activeHostProvider), state.session!.key, id));
    return loadPicture();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Host host;
  late _Chat chat;
  late ProviderContainer container;
  final picture = agentImageProvider((_a, 'codex/one', 'picture'));

  setUp(() {
    host = _Host();
    chat = _Chat();
    // No network: _Chat handles all image reads.
    final client = DshClient(DshConnection(Uri.parse('http://127.0.0.1:9')));
    addTearDown(client.close);
    container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => host),
        agentChatProvider.overrideWith(() => chat),
        agentBackendsConnectionProvider.overrideWith((ref) {
          final current = ref.watch(activeHostProvider);
          return HostConnection(client: client, isLocal: false, kind: current.kind, hostId: current.id);
        }),
      ],
    );
    addTearDown(container.dispose);
    container.listen(picture, (_, _) {});
  });

  test('waits for attachment, retries a miss only after recovery and keeps successful bytes', () async {
    expect(await container.read(picture.future), isNull);
    chat.show(_view(opening: true));
    await container.pump();
    expect(chat.requests, isEmpty);

    chat.show(_view());
    await container.pump();
    expect(await container.read(picture.future), isNull);
    chat.show(_view(revision: 10));
    await container.pump();
    expect(chat.requests, [(_a, 'codex/one', 'picture')]);

    chat.loadPicture = () async => [1, 2];
    chat.show(_view(connected: false));
    await container.pump();
    chat.show(_view());
    await container.pump();
    expect(await container.read(picture.future), [1, 2]);
    chat.show(_view(connected: false));
    await container.pump();
    chat.show(_view());
    await container.pump();
    expect(await container.read(picture.future), [1, 2]);
    expect(chat.requests, hasLength(2));
  });

  test('opening a missing picture retries once, shares an in-flight read and then uses the bytes', () async {
    const key = (_a, 'codex/one', 'picture');
    expect(await readAgentImage(container, key), isNull);
    expect(chat.requests, isEmpty);
    chat.show(_view());
    await container.pump();
    expect(await container.read(picture.future), isNull);
    final pending = Completer<List<int>?>();
    chat.loadPicture = () => pending.future;
    final first = readAgentImage(container, key);
    final second = readAgentImage(container, key);
    expect(chat.requests, hasLength(2));
    pending.complete([4, 5]);
    expect(await first, [4, 5]);
    expect(await second, [4, 5]);
    expect(await readAgentImage(container, key), [4, 5]);
    expect(chat.requests, hasLength(2));
  });

  test('isolates identical session and image ids across hosts', () async {
    chat.loadPicture = () async => [1];
    chat.show(_view());
    await container.pump();
    expect(await container.read(picture.future), [1]);
    host.switchTo(_b);
    chat.loadPicture = () async => [2];
    await container.pump();
    final other = agentImageProvider((_b, 'codex/one', 'picture'));
    container.listen(other, (_, _) {});
    expect(await container.read(other.future), [2]);
    expect(chat.requests, [(_a, 'codex/one', 'picture'), (_b, 'codex/one', 'picture')]);
  });

  test('drops a late reply when the session changes and never requests the old id from its successor', () async {
    final pending = Completer<List<int>?>();
    chat.loadPicture = () => pending.future;
    chat.show(_view());
    await container.pump();
    expect(chat.requests, hasLength(1));
    chat.show(_view(id: 'two'));
    await container.pump();
    pending.complete([3]);
    await container.pump();
    expect(await container.read(picture.future), isNull);
    expect(chat.requests, [(_a, 'codex/one', 'picture')]);
  });
}
