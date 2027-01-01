import 'dart:convert';

import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/notify_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/ui/shell/home_shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'golden_harness.dart';

const _host = HostRef.relay('desktop');

Future<ProviderContainer> _launch(WidgetTester tester, {String? startup, bool legacy = false}) async {
  SharedPreferences.setMockInitialValues({
    ActiveHostController.prefsKey: _host.encode(),
    AgentBackendChoiceController.keyFor(_host): 'codex',
    StartupAgentController.keyFor(_host): ?startup,
    if (legacy)
      'last_session_id': 'old'
    else
      'last_session_selection': jsonEncode({'host': 'relay:desktop', 'sessionId': 'old'}),
  });
  await AgentBackendChoiceController.preload(defaultHost: HostRef.local);
  addTearDown(AgentBackendChoiceController.resetPreload);
  usePhoneSurface(tester);
  await tester.pumpWidget(
    goldenApp(
      home: HomeShell(chatBuilder: (_) => const SizedBox.expand()),
      brightness: Brightness.light,
      overrides: [
        defaultHostProvider.overrideWithValue(HostRef.local),
        hostLinkProvider(_host).overrideWithValue(null),
        activeConnectionProvider.overrideWithValue(const AsyncData(null)),
        localRuntimeProvider.overrideWith(
          () => FakeRuntime(const LocalRuntimeState(loaded: true, status: runningStatus)),
        ),
        settingsProvider.overrideWith(() => FakeSettings(const AppSettings(loaded: true))),
        sessionsProvider.overrideWith(() => FakeSessions(sampleSessions())),
      ],
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
  final scope = ProviderScope.containerOf(tester.element(find.byType(HomeShell)));
  expect(scope.read(activeHostProvider), _host);
  expect(scope.read(currentSessionProvider), 'old');
  return scope;
}

void main() {
  test('leaving a host before its first read completes does not consume its startup engine', () async {
    SharedPreferences.setMockInitialValues({StartupAgentController.keyFor(_host): 'codex'});
    final scope = ProviderContainer();
    addTearDown(scope.dispose);
    final hosts = scope.read(activeHostProvider.notifier);
    hosts.select(_host);
    scope.read(agentBackendChoiceProvider);
    hosts.select(HostRef.local);
    scope.read(agentBackendChoiceProvider);
    hosts.select(_host);
    scope.read(agentBackendChoiceProvider);
    // Drain both the preference read and the async last-used write.
    await Future<void>.delayed(Duration.zero);
    expect(scope.read(agentBackendChoiceProvider), 'codex');
    expect((await SharedPreferences.getInstance()).getString(AgentBackendChoiceController.keyFor(_host)), 'codex');
  });

  test('returning to last used never rewrites another host after switching', () async {
    final otherKey = AgentBackendChoiceController.keyFor(_host);
    SharedPreferences.setMockInitialValues({otherKey: 'codex'});
    final scope = ProviderContainer();
    addTearDown(scope.dispose);
    final changing = scope.read(startupAgentProvider.notifier).set(null);
    scope.read(activeHostProvider.notifier).select(_host);
    await changing;
    await scope.pump();
    expect((await SharedPreferences.getInstance()).getString(otherKey), 'codex');
  });

  test('an in-flight startup preference cannot overwrite a newer explicit engine choice', () async {
    const host = HostRef.local;
    final key = AgentBackendChoiceController.keyFor(host);
    SharedPreferences.setMockInitialValues({key: 'other', StartupAgentController.keyFor(host): dshStartupAgentId});
    final scope = ProviderContainer();
    addTearDown(scope.dispose);
    scope.read(agentBackendChoiceProvider);
    await scope.read(agentBackendChoiceProvider.notifier).select('codex');
    await scope.pump();
    expect(scope.read(agentBackendChoiceProvider), 'codex');
    expect((await SharedPreferences.getInstance()).getString(key), 'codex');
  });

  for (final legacy in [false, true]) {
    testWidgets('restoring a hidden DSH session preserves Codex (legacy: $legacy)', (tester) async {
      final scope = await _launch(tester, legacy: legacy);
      expect(scope.read(activeAgentBackendProvider), 'codex');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(AgentBackendChoiceController.keyFor(_host)), 'codex');
      expect(scope.read(viewedChatProvider), isNull);
      scope.read(currentSessionProvider.notifier).select(null);
      expect(scope.read(activeAgentBackendProvider), 'codex');
      scope.read(currentSessionProvider.notifier).select('other');
      await tester.pump();
      expect(scope.read(activeAgentBackendProvider), isNull);
      expect(prefs.getString(AgentBackendChoiceController.keyFor(_host)), isNull);
    });
  }

  testWidgets('a notification can reopen the same DSH ID under Codex', (tester) async {
    final scope = await _launch(tester);
    await scope.read(agentBackendChoiceProvider.notifier).select('codex');
    await tester.pump();
    scope.read(chatAlertsProvider.notifier).open(_host, 'old');
    await tester.pump();
    expect(scope.read(activeAgentBackendProvider), isNull);
    expect(scope.read(currentSessionProvider), 'old');
    expect(scope.read(viewedChatProvider), (host: _host, sessionId: 'old'));
  });

  testWidgets('a configured DSH startup still takes precedence over last used Codex', (tester) async {
    final scope = await _launch(tester, startup: dshStartupAgentId);
    expect(scope.read(activeAgentBackendProvider), isNull);
    expect(scope.read(viewedChatProvider)?.sessionId, 'old');
  });
}
