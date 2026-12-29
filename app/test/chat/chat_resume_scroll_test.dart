import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/ui/chat/agent_chat_list.dart';
import 'package:dsh_app/ui/chat/chat_list.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';
import 'support/sample_chat.dart';

void _away(WidgetTester tester, {required bool detach}) {
  for (final state in [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
    if (detach) AppLifecycleState.detached,
  ]) {
    tester.binding.handleAppLifecycleStateChanged(state);
  }
}

void _resume(WidgetTester tester) {
  if (tester.binding.lifecycleState == AppLifecycleState.paused) {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  }
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
}

ScrollPosition _position(WidgetTester tester) =>
    tester.widget<CustomScrollView>(find.byType(CustomScrollView)).controller!.position;

typedef _Publish = void Function(int count, {bool syncing});

Future<_Publish> _open(WidgetTester tester, {required bool agent}) async {
  _resume(tester);
  usePhoneView(tester);
  final items = [for (int i = 1; i <= 36; i++) user(i, 'Message $i')];
  final visible = ValueNotifier(ChatState(loading: false, items: items.take(30).toList()));
  addTearDown(visible.dispose);
  final harness = ChatHarness(session: 's', states: {'s': visible.value});
  final list = agent
      ? ValueListenableBuilder<ChatState>(
          valueListenable: visible,
          builder: (_, state, _) =>
              AgentChatList(items: state.items, syncing: state.syncing, turns: const [], running: false),
        )
      : const ChatList(sessionId: 's', topInset: 0, bottomInset: 0);
  await tester.pumpWidget(
    testApp(
      Scaffold(body: AppMotionScope(fluid: true, child: list)),
      overrides: harness.overrides,
    ),
  );
  await pumpFrames(tester, 10);
  return (count, {bool syncing = false}) {
    visible.value = ChatState(loading: false, items: items.take(count).toList(), syncing: syncing);
    if (!agent) harness.controllers['s']!.emit(visible.value);
  };
}

void main() {
  for (final agent in [false, true]) {
    final kind = agent ? 'Agent' : 'DSH';

    testWidgets('$kind resumes pinned without replaying the background batch', (tester) async {
      final publish = await _open(tester, agent: agent);
      for (final (count, detach, delayed) in [(32, false, false), (34, true, false), (35, true, true)]) {
        _away(tester, detach: detach);
        if (delayed) {
          publish(count - 1, syncing: true);
        } else {
          publish(count);
        }
        _resume(tester);
        await tester.pump(const Duration(seconds: 3));
        if (delayed) {
          publish(count);
          await tester.pump();
        }
        final row = find.byKey(ValueKey('u$count'));
        final initial = tester.getRect(row);
        expect(initial.height, greaterThan(24));
        for (var frame = 0; frame < 32; frame++) {
          await tester.pump(const Duration(milliseconds: 16));
          expect(tester.getRect(row), initial, reason: 'frame $frame');
          expect(_position(tester).extentAfter, lessThan(.5));
        }
      }

      // A live arrival once back on screen still eases in.
      publish(36);
      await tester.pump();
      final row = find.byKey(const ValueKey('u36'));
      final initial = tester.getSize(row).height;
      await pumpFrames(tester, 40);
      expect(tester.getSize(row).height, greaterThan(initial));
    });

    testWidgets('$kind stops the old fling and preserves the reading position after detaching', (tester) async {
      final publish = await _open(tester, agent: agent);
      await tester.fling(find.byType(CustomScrollView), const Offset(0, 160), 1700);
      await tester.pump(const Duration(milliseconds: 16));
      final pos = _position(tester);
      expect(pos.isScrollingNotifier.value, isTrue);
      expect(pos.extentAfter, greaterThan(24));
      final offset = pos.pixels;
      _away(tester, detach: true);
      publish(35);
      _resume(tester);
      await tester.pump(const Duration(seconds: 3));
      await pumpFrames(tester, 30);
      expect(_position(tester).pixels, closeTo(offset, .5));
      expect(_position(tester).isScrollingNotifier.value, isFalse);
    });
  }
}
