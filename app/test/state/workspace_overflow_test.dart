import 'dart:async';

import 'package:dsh_app/state/agent_backend_state.dart' show activeAgentBackendProvider;
import 'package:dsh_app/state/bots_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/drawer_view_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/workspace_sessions.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/common/list_page_row.dart';
import 'package:dsh_app/ui/workspace/workspace_actions.dart';
import 'package:dsh_app/ui/workspace/workspace_switcher.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../plugins/support/fake_plugin_host.dart';
import '../shell/golden_harness.dart';
import 'read_list_refresh_test.dart' show ListHost, SwitchWorkspacePrefs, SwitchWorkspaces;

class _ScopedHost extends FakePluginCarrier implements ScopedSessionListCarrier {
  _ScopedHost({required this.truncated}) : super(allowInstall: false);
  final bool truncated;
  final scopes = <String?>[];
  String? failingWorkspace;

  @override
  Set<String> get peerCapabilities => {ScopedSessionListCarrier.capability, SessionArchiveFilter.capability};

  @override
  Future<RpcResult> callScopedSessionList({String? workspaceId}) async {
    scopes.add(workspaceId);
    if (workspaceId != null && workspaceId == failingWorkspace) {
      return const RpcError(DshRemoteException('unknown-private-code', 'not available'));
    }
    return RpcOk({
      'truncated': truncated,
      'items': [
        if (workspaceId == 'a') {'sessionId': 'old', 'cwd': '/a', 'title': 'Actual'},
        {'sessionId': 'outside', 'cwd': '/b'},
        {'sessionId': 'archived', 'cwd': '/a'},
      ],
    });
  }
}

class _RemoteHost extends ActiveHostController {
  _RemoteHost(this.host);
  final HostRef host;

  @override
  HostRef build() => host;
}

void main() {
  late FakePluginCarrier carrier;
  late ProviderContainer container;
  late SwitchWorkspacePrefs prefs;

  List<String> reads() => [
    for (final args in carrier.argsOf('session/projections')) (args['request'] as Map)['sessionId'] as String,
  ];
  List<String> visible() => container.read(drawerScopeProvider)!.sessions.map((s) => s.sessionId).toList();

  Future<void> settle() async {
    for (var i = 0; i < 8; i++) {
      await Future<void>.delayed(Duration.zero);
      await container.pump();
    }
  }

  Future<void> start(
    List<String> ids, {
    int count = 2048,
    bool computer = false,
    List<Workspace>? projects,
    FakePluginCarrier? source,
    Completer<Object?>? titles,
  }) async {
    SharedPreferences.setMockInitialValues({});
    carrier = source ?? FakePluginCarrier(allowInstall: false);
    final client = DshClient.withCarrier(carrier);
    addTearDown(client.close);
    final host = computer ? const HostRef.computer('pc') : const HostRef.relay('pc');
    final connection = HostConnection(client: client, isLocal: false, kind: host.kind, hostId: host.id);
    final registry = SwitchWorkspaces(
      WorkspacesState(
        status: WorkspacesStatus.ready,
        workspaces:
            projects ??
            [
              Workspace(workspaceId: 'a', path: '/a', title: 'A', sessionIds: ids),
              const Workspace(workspaceId: 'b', path: '/b', title: 'B', sessionIds: ['other']),
            ],
        archivedSessionIds: const ['archived', 'listed-3'],
      ),
    );
    prefs = SwitchWorkspacePrefs(const WorkspacePrefs(loaded: true, selected: 'a'));
    carrier.handlers['session/list'] = (_) {
      final result = ListHost.sessions('listed', count: count);
      final rows = result['items'] as List;
      (rows[1] as Map)['blank'] = true;
      (rows[2] as Map)['origin'] = 'subagent';
      if (titles != null) {
        for (final row in rows.cast<Map>()) {
          row.remove('projections');
        }
      }
      return result;
    };
    carrier.handlers['session/projections'] = (args) {
      final id = (args['request'] as Map)['sessionId'] as String;
      if (titles != null && id.startsWith('listed-')) return titles.future;
      if (id == 'unknown') return null;
      if (id == 'failed') throw const DshRemoteException('gateway/internal', 'temporary');
      return {
        'asOfSeq': 7,
        'values': {
          'title': 'Title $id',
          'sessionListMetadata': {'blank': id.startsWith('blank'), 'lastPromptAt': 1792500000000},
          'subagent': id == 'child' ? {'mode': 'one-shot', 'seq': 1} : null,
        },
      };
    };
    container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _RemoteHost(host)),
        activeConnectionProvider.overrideWith((ref) => AsyncData(connection)),
        activeAgentBackendProvider.overrideWithValue(null),
        readListIdentityProvider.overrideWithValue(ReadListIdentity.of(['pc'])),
        workspacesProvider.overrideWith(() => registry),
        workspacePrefsProvider.overrideWith(() => prefs),
        dsBotOwnedSessionsProvider.overrideWithValue(const {}),
      ],
    );
    addTearDown(container.dispose);
    await container.read(sessionsProvider.future);
    expect(container.read(readListLiveConnectionProvider)?.kind, host.kind);
  }

  // Aggregate distribution, with synthetic identifiers and titles only.
  const registered = [33, 105, 40, 44, 7, 3, 15, 7, 1, 7, 4, 17, 5, 1, 6, 1, 2, 10, 2, 2];
  const nonempty = [32, 105, 19, 43, 6, 1, 14, 6, 1, 6, 3, 17, 4, 0, 6, 1, 1, 9, 1, 1];
  final projects = [
    for (var i = 0; i < registered.length; i++)
      Workspace(
        workspaceId: 'p$i',
        path: '/p$i',
        title: 'Project-$i',
        sessionIds: [for (var j = 0; j < registered[i]; j++) '${j < nonempty[i] ? "row" : "blank"}-$i-$j'],
      ),
  ];

  test('all twenty filters converge to nonempty counts and never reread the same registration', () async {
    await start([], projects: projects);
    container.listen(workspaceRecoveryProvider, (_, _) {});
    for (var i = 0; i < projects.length; i++) {
      final p = projects[i];
      prefs.set(p.workspaceId);
      await settle();
      expect(visible(), unorderedEquals(p.sessionIds.take(nonempty[i])));
      expect(container.read(workspaceCountsProvider)[p.workspaceId], nonempty[i]);
    }
    expect(reads().length, 312);
    expect(reads().toSet().length, 312);
    final counts = container.read(workspaceCountsProvider);
    expect(counts[null], 2045 + 276);
    expect(counts.entries.where((e) => e.key != null).fold(0, (total, e) => total + e.value), 276);
  });

  testWidgets('only visible badges load and a searched workspace drops blank members before selection', (tester) async {
    usePhoneSurface(tester);
    await start([], projects: projects);
    container.read(workspacePrefsProvider);
    prefs.set(null);
    await tester.pumpWidget(
      goldenApp(
        brightness: Brightness.light,
        home: Scaffold(
          body: UncontrolledProviderScope(container: container, child: const WorkspaceSheet()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(reads(), isNot(contains('row-19-0')));
    await tester.enterText(find.byType(EditableText), 'Project-19');
    await tester.pumpAndSettle();
    final result = find.widgetWithText(ListPageRow, 'Project-19');
    expect(result, findsOneWidget);
    expect(tester.widget<ListPageRow>(result).meta, '1');
    expect(container.read(workspaceCountsProvider)['p19'], 1);
    expect(reads().where((id) => id.endsWith('-19-0') || id.endsWith('-19-1')), hasLength(2));
    expect(reads(), isNot(contains('row-18-0')));
  });

  test('relay counts unique registrations and verifies only missing members of the selected workspace', () async {
    await start([
      'listed-0',
      'listed-1',
      'listed-2',
      'listed-3',
      'listed-0',
      'archived',
      'old',
      'old',
      'unknown',
      'blank',
      'child',
    ]);
    expect(container.read(workspaceCountsProvider), {null: 2045, 'a': 5, 'b': 1});
    await settle();
    expect(reads(), isEmpty);
    container.listen(workspaceRecoveryProvider, (_, _) {});
    await settle();
    expect(reads(), unorderedEquals(['old', 'unknown', 'blank', 'child']));
    expect(container.read(workspaceCountsProvider), {null: 2046, 'a': 2, 'b': 1});
    expect(visible(), unorderedEquals(['listed-0', 'old']));
    expect(container.read(sessionsProvider).requireValue.singleWhere((s) => s.sessionId == 'old').title, 'Title old');
    expect(carrier.argsOf('session/create'), isEmpty);
  });

  test('computer reuses verified rows when switching workspaces and refreshing the capped list', () async {
    await start(['old'], computer: true);
    container.listen(workspaceRecoveryProvider, (_, _) {});
    await settle();
    expect(visible(), ['old']);
    expect(reads(), ['old']);
    prefs.set('b');
    await settle();
    expect(visible(), ['other']);
    prefs.set('a');
    await settle();
    expect(reads(), ['old', 'other']);
    await container.read(sessionsProvider.notifier).refresh();
    await settle();
    expect(visible(), ['old']);
    expect(reads(), ['old', 'other']);
    expect(container.read(workspaceCountsProvider), {null: 2047, 'a': 1, 'b': 1});
  });

  test('a transient projection failure keeps the registered count without inventing a row', () async {
    await start(['failed']);
    container.listen(workspaceRecoveryProvider, (_, _) {});
    await settle();
    expect(reads(), ['failed']);
    expect(container.read(workspaceCountsProvider)['a'], 1);
    expect(visible(), isEmpty);
  });

  test('one broken projection cannot cut off the other 104 and retry only reads the gap', () async {
    // Both slots are occupied. The former queue was cleared by the 50th
    // item while its neighbour landed, leaving 50 visible out of 105.
    final ids = List.generate(105, (i) => i == 49 ? 'failed' : 'row-$i');
    await start(ids);
    container.listen(workspaceRecoveryProvider, (_, _) {});
    await settle();
    expect(visible(), unorderedEquals(ids.where((id) => id != 'failed')));
    expect(reads(), unorderedEquals(ids));
    expect(container.read(workspaceRecoveryProvider), WorkspaceRecovery.failed);
    carrier.handlers['session/projections'] = (_) => {
      'asOfSeq': 8,
      'values': {'title': 'recovered'},
    };
    container.read(sessionsProvider.notifier).retryWorkspaceReads();
    await settle();
    expect(visible(), unorderedEquals(ids));
    expect(reads().skip(105), ['failed']);
    expect(container.read(workspaceRecoveryProvider), WorkspaceRecovery.idle);
    expect(container.read(workspaceCountsProvider)['a'], 105);
  });

  test('a failed project cannot block another visible project or keep it queued after close', () async {
    await start(['failed', 'still-valid']);
    final selected = container.listen(workspaceRecoveryProvider, (_, _) {});
    final second = container.listen(workspaceMemberReadProvider('b'), (_, _) {});
    await settle();
    expect(reads(), unorderedEquals(['failed', 'still-valid', 'other']));
    expect(selected.read(), WorkspaceRecovery.failed);
    expect(second.read(), WorkspaceRecovery.idle);
    expect(container.read(workspaceCountsProvider)['b'], 1);
    expect(visible(), ['still-valid']);
    selected.close();
    second.close();
  });

  test('a complete negotiated workspace excludes missing registrations even below the global row cap', () async {
    final source = _ScopedHost(truncated: false);
    await start(['old', 'gone', 'archived'], source: source, count: 10);
    container.listen(workspaceRecoveryProvider, (_, _) {});
    await settle();
    expect(source.scopes, ['a']);
    expect(visible(), ['old']);
    expect(container.read(workspaceCountsProvider)['a'], 1);
    expect(reads(), isEmpty);
    expect(container.read(sessionsProvider).requireValue.any((s) => s.sessionId == 'outside'), isFalse);
  });

  test('a truncated workspace only verifies remaining registrations', () async {
    final source = _ScopedHost(truncated: true);
    await start(['old', 'tail', 'blank', 'archived'], source: source);
    container.listen(workspaceRecoveryProvider, (_, _) {});
    await settle();
    expect(source.scopes, ['a']);
    expect(visible(), unorderedEquals(['old', 'tail']));
    expect(reads(), unorderedEquals(['tail', 'blank']));
    expect(container.read(workspaceCountsProvider)['a'], 2);
  });

  test('unsupported title reads release both slots to the pending workspace snapshot', () async {
    final titles = Completer<Object?>();
    final source = _ScopedHost(truncated: false);
    await start(['old'], source: source, count: 10, titles: titles);
    final recovery = container.listen(workspaceRecoveryProvider, (_, _) {});
    expect(reads(), hasLength(2));
    expect(source.scopes, isEmpty);
    titles.completeError(const DshRemoteException('METHOD_NOT_ALLOWED', 'not supported'));
    await settle();
    expect(reads(), hasLength(2));
    expect(source.scopes, ['a']);
    expect(recovery.read(), WorkspaceRecovery.idle);
    expect(visible(), ['old']);
  });

  test('a lost transport releases waiting workspace reads for explicit retry', () async {
    final titles = Completer<Object?>();
    await start(['old'], titles: titles);
    final recovery = container.listen(workspaceRecoveryProvider, (_, _) {});
    expect(reads(), hasLength(2));
    titles.completeError(const DshTransportException('offline'));
    await settle();
    expect(recovery.read(), WorkspaceRecovery.failed);
    expect(reads(), hasLength(2));
    container.read(sessionsProvider.notifier).retryWorkspaceReads();
    await settle();
    expect(reads().skip(2), ['old']);
    expect(visible(), ['old']);
  });

  test('a failed snapshot does not block the same registration in another workspace', () async {
    final source = _ScopedHost(truncated: false)..failingWorkspace = 'b';
    await start(
      [],
      count: 10,
      source: source,
      projects: const [
        Workspace(workspaceId: 'a', path: '/a', title: 'A', sessionIds: ['old']),
        Workspace(workspaceId: 'b', path: '/b', title: 'B', sessionIds: ['old']),
      ],
    );
    container.read(workspacePrefsProvider);
    prefs.set('b');
    final recovery = container.listen(workspaceRecoveryProvider, (_, _) {});
    await settle();
    expect(recovery.read(), WorkspaceRecovery.failed);
    prefs.set('a');
    await settle();
    expect(visible(), ['old']);
    expect(source.scopes, ['b', 'a']);
    source.failingWorkspace = null;
    prefs.set('b');
    await settle();
    container.read(sessionsProvider.notifier).retryWorkspaceReads();
    await settle();
    expect(source.scopes, ['b', 'a', 'b']);
    expect(recovery.read(), WorkspaceRecovery.idle);
    expect(visible(), isEmpty);
  });

  for (final first in ['a', 'b']) {
    test('a scoped match or omission stays with its own workspace ($first first)', () async {
      final source = _ScopedHost(truncated: false);
      await start(
        [],
        count: 10,
        source: source,
        projects: const [
          Workspace(workspaceId: 'a', path: '/a', title: 'A', sessionIds: ['old']),
          Workspace(workspaceId: 'b', path: '/b', title: 'B', sessionIds: ['old']),
        ],
      );
      final second = first == 'a' ? 'b' : 'a';
      container.read(workspacePrefsProvider);
      prefs.set(first);
      container.listen(workspaceRecoveryProvider, (_, _) {});
      await settle();
      expect(source.scopes, [first]);
      prefs.set(second);
      await settle();
      expect(source.scopes, [first, second]);
      expect(container.read(workspaceCountsProvider)['a'], 1);
      expect(container.read(workspaceCountsProvider)['b'], 0);
      expect(visible(), second == 'a' ? ['old'] : isEmpty);
      expect(reads(), isEmpty);
    });
  }

  test('a shorter directory ignores stale registrations without projection requests', () async {
    await start(['listed-0', 'old'], count: 2047);
    container.listen(workspaceRecoveryProvider, (_, _) {});
    await settle();
    expect(container.read(workspaceCountsProvider), {null: 2044, 'a': 1, 'b': 0});
    expect(visible(), ['listed-0']);
    expect(reads(), isEmpty);
  });
}
