import 'package:dsh_app/remote/remote_idle.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_remote/dsh_remote.dart' show RemoteTunnelCarrier;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Carrier implements RemoteTunnelCarrier {
  int sleeps = 0;
  int wakes = 0;
  bool busy = false;

  @override
  bool suspendIfIdle() {
    if (busy) return false;
    sleeps++;
    return true;
  }

  @override
  void resume() => wakes++;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Agent extends AgentChatController {
  @override
  AgentChatView build() => AgentChatView(backendId: 'codex', opening: true);

  void finish() => state = AgentChatView(backendId: 'codex');
}

void main() {
  late ProviderContainer scope;
  late RemoteIdle idle;
  late _Carrier carrier;
  late int stops;
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final lifecycle = binding.handleAppLifecycleStateChanged;

  void hide() {
    lifecycle(AppLifecycleState.inactive);
    lifecycle(AppLifecycleState.hidden);
    lifecycle(AppLifecycleState.paused);
  }

  void resume() {
    lifecycle(AppLifecycleState.hidden);
    lifecycle(AppLifecycleState.inactive);
    lifecycle(AppLifecycleState.resumed);
  }

  setUp(() {
    lifecycle(AppLifecycleState.resumed);
    carrier = _Carrier();
    stops = 0;
    scope = ProviderContainer(overrides: [agentChatProvider.overrideWith(_Agent.new)]);
    idle = scope.read(Provider((ref) => RemoteIdle(ref, () => stops++)));
    idle.consider(carrier);
  });
  tearDown(() {
    idle.dispose();
    scope.dispose();
  });

  testWidgets('brief pause and new work cancel sleep, long idle suspends and resumes only once', (tester) async {
    hide();
    await tester.pump(const Duration(seconds: 60));
    resume();
    await tester.pump(const Duration(minutes: 2));
    expect(carrier.sleeps, 0);
    hide();
    idle.consider(null);
    await tester.pump(const Duration(minutes: 3));
    expect(carrier.sleeps, 0);
    idle.consider(carrier);
    await tester.pump(const Duration(minutes: 3));
    expect(carrier.sleeps, 1);
    expect(stops, 1);
    expect(idle.suspended, isTrue);
    resume();
    expect(carrier.wakes, 1);
    expect(idle.suspended, isFalse);
  });

  testWidgets('removing a task accelerates sleep but never interrupts agents, web or transfers', (tester) async {
    final agent = scope.read(agentChatProvider.notifier) as _Agent;
    hide();
    lifecycle(AppLifecycleState.detached);
    await tester.pump(const Duration(seconds: 20));
    expect(carrier.sleeps, 0);
    agent.finish();
    final web = scope.listen(remoteWebOpenProvider(carrier), (_, _) {});
    await tester.pump(const Duration(seconds: 80));
    expect(carrier.sleeps, 0);
    web.close();
    await tester.pump();
    carrier.busy = true;
    await tester.pump(const Duration(seconds: 80));
    expect(carrier.sleeps, 0);
    carrier.busy = false;
    await tester.pump(const Duration(seconds: 80));
    expect(carrier.sleeps, 1);
    lifecycle(AppLifecycleState.resumed);
    expect(carrier.wakes, 1);
  });

  testWidgets('a detached idle task gives up its sockets after a short grace', (tester) async {
    hide();
    lifecycle(AppLifecycleState.detached);
    await tester.pump(const Duration(seconds: 16));
    expect(carrier.sleeps, 1);
    lifecycle(AppLifecycleState.resumed);
    expect(carrier.wakes, 1);
  });
}
