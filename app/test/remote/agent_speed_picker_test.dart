import 'dart:async';

import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/ui/chat/agent/agent_model_sheet.dart';
import 'package:dsh_app/ui/chat/model_sheet.dart';
import 'package:dsh_app/ui/common/segmented_pill.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';

class _Chat extends AgentChatController {
  final receipt = Completer<void>();
  final requests = <String?>[];

  @override
  AgentChatView build() => AgentChatView(
    backendId: 'codex',
    session: const AgentLiveSession(key: 'codex/1', backendId: 'codex', sessionId: '1', cwd: '/w', status: 'idle'),
    capabilities: const AgentSessionCapabilities(
      model: 'route-b',
      models: [
        AgentOption(id: 'route-a', label: 'A', speedGroup: 'one', speedLabel: 'Standard', effortIds: ['low', 'high']),
        AgentOption(id: 'route-b', label: 'B', speedGroup: 'one', speedLabel: 'Fast', effortIds: ['low', 'high']),
        AgentOption(id: 'other', label: 'Legacy'),
        AgentOption(id: 'fixed', label: 'Fixed', effortIds: []),
      ],
      effort: 'low',
      efforts: [
        AgentOption(id: 'low', label: 'Low'),
        AgentOption(id: 'high', label: 'High'),
        AgentOption(id: 'max', label: 'Max'),
      ],
    ),
  );

  @override
  Future<void> setModel(String model) async {
    requests.add(model);
    await receipt.future;
    state = state.withCapabilities(state.capabilities.copyWith(model: model));
  }

  @override
  Future<void> setEffort(String? effort) async {
    requests.add(effort);
    state = state.withCapabilities(state.capabilities.copyWith(effort: effort));
  }
}

void main() {
  setUpAll(loadTestFonts);

  testWidgets('speed and effort use independent Host options and wait for the confirmed selection', (tester) async {
    SharedPreferences.setMockInitialValues({});
    usePhoneView(tester);
    final chat = _Chat();
    await tester.pumpWidget(
      testApp(
        overrides: [
          agentBackendsProvider.overrideWith((ref) async => null),
          agentChatProvider.overrideWith(() => chat),
        ],
        Builder(
          builder: (context) => Scaffold(
            body: FilledButton(onPressed: () => unawaited(showAgentModelSheet(context)), child: const Text('open')),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await pumpFrames(tester);
    SegmentedPill<String> speed() => tester.widget(find.byType(SegmentedPill<String>));
    SegmentedPill<String?> effort() => tester.widget(find.byType(SegmentedPill<String?>));
    final grid = tester.widget<ModelCardGrid<String>>(find.byType(ModelCardGrid<String>));
    expect(grid.entries.map((entry) => entry.value), ['route-b', 'other', 'fixed']);
    expect(speed().selected, 'route-b');
    expect(effort().segments.map((segment) => segment.value), [null, 'low', 'high']);

    await tester.tap(find.text('Standard'));
    await tester.pump();
    expect(speed().selected, 'route-b');
    await tester.tap(find.text(effort().segments.last.label));
    expect(chat.requests, ['route-a']);
    chat.receipt.complete();
    await pumpFrames(tester);
    expect(speed().selected, 'route-a');
    expect(effort().selected, 'low');
    await tester.tap(find.text(effort().segments.last.label));
    await pumpFrames(tester);
    expect(chat.requests, ['route-a', 'high']);
    expect(speed().selected, 'route-a');
    expect(effort().selected, 'high');

    await chat.setModel('fixed');
    await pumpFrames(tester);
    expect(find.byType(SegmentedPill<String?>), findsNothing);
    await chat.setModel('other');
    await pumpFrames(tester);
    expect(effort().segments.map((segment) => segment.value), [null, 'low', 'high', 'max']);
  });
}
