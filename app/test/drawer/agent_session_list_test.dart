import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/codex_workspaces.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/chat/agent/agent_history_sheet.dart';
import 'package:dsh_app/ui/features/feature_format.dart' show formatWhen;
import 'package:dsh_app/ui/shell/drawer/agent_session_list.dart';
import 'package:dsh_app/ui/shell/drawer/session_tile.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../plugins/support/fake_plugin_host.dart' show FakeMuxLink;

class _HistoryLink extends FakeMuxLink {
  late DshMuxLossHandler lose;

  @override
  void start({required DshMuxFrameHandler onFrame, required DshMuxLossHandler onLost}) {
    lose = onLost;
    super.start(onFrame: onFrame, onLost: onLost);
  }
}

class _MobileHistory extends _SessionsCarrier {
  _MobileHistory() : super([]);
  late _HistoryLink link;
  final requests = <Map>[];
  Completer<RpcResult>? pending;

  @override
  Future<DshMuxLink> openLink(MuxOptions options) async => link = _HistoryLink();

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    if (endpoint == agentBackendsCallEndpoint) {
      requests.add(args['request'] as Map);
      if (pending != null) return pending!.future;
    }
    return super.call(endpoint, args, timeout: timeout);
  }

  void disconnect() => link.lose(const DshCarrierLostException('mobile handover'), StackTrace.current);
}

class _Projects extends WorkspacesController {
  @override
  WorkspacesState build() => const WorkspacesState(
    status: WorkspacesStatus.ready,
    workspaces: [Workspace(workspaceId: 'old', path: r'D:\old-checkout', title: 'old-checkout', sessionIds: [])],
  );
}

Future<DshClient> _mountHistory(
  WidgetTester tester,
  _MobileHistory carrier,
  String hostId, {
  bool sheet = false,
  String backend = 'codex',
  String? project,
  ReadListIdentity? Function()? identity,
  ValueNotifier<bool>? shown,
}) async {
  final host = HostRef.relay(hostId);
  if (project != null) {
    SharedPreferences.setMockInitialValues({
      if (backend == 'codex')
        CodexWorkspaceController.keyFor(host): [project]
      else
        WorkspacePrefsController.keyFor(host): jsonEncode({'selected': project}),
    });
  }
  final client = DshClient.withCarrier(carrier, muxOptions: const MuxOptions(autoReconnect: false));
  addTearDown(client.close);
  await client.mux.start();
  final conn = HostConnection(client: client, isLocal: false, kind: host.kind, hostId: host.id);
  final body = sheet ? AgentHistorySheet(label: 'Codex', onPick: (_) {}) : AgentSessionDrawerList(onClose: () {});
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        activeHostProvider.overrideWith(() => _FixedHost(host)),
        if (identity != null) readListIdentityProvider.overrideWith((_) => identity()),
        activeConnectionProvider.overrideWithValue(AsyncData<HostConnection?>(conn)),
        activeAgentBackendProvider.overrideWithValue(backend),
        agentBackendsProvider.overrideWith((ref) async => const AgentBackendsSnapshot(backends: [], live: [])),
        agentChatProvider.overrideWith(() => _FixedAgentChat(AgentChatView(backendId: backend))),
        workspacesProvider.overrideWith(_Projects.new),
      ],
      child: MaterialApp(
        theme: buildLightTheme(),
        locale: AppLocale.zhCN,
        supportedLocales: AppLocale.supported,
        localizationsDelegates: const [L10n.delegate, ...GlobalMaterialLocalizations.delegates],
        home: Scaffold(
          body: shown == null
              ? body
              : ValueListenableBuilder<bool>(
                  valueListenable: shown,
                  builder: (_, visible, child) => TickerMode(enabled: visible, child: child!),
                  child: body,
                ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump();
  return client;
}

class _SessionsCarrier extends DshCarrier {
  _SessionsCarrier(this.sessions);

  final List<Map<String, Object?>> sessions;

  @override
  String get kind => 'remote-test';

  @override
  DshTracer? get tracer => null;

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    if (endpoint == agentBackendsCallEndpoint) {
      return RpcOk({'ok': true, 'result': {'sessions': sessions}});
    }
    return const RpcOk({});
  }

  @override
  Future<DshMuxLink> openLink(MuxOptions options) => Future.error(const DshTransportException('no mux'));

  @override
  Future<void> close() async {}
}

class _FixedHost extends ActiveHostController {
  _FixedHost(this._host);
  final HostRef _host;
  @override
  HostRef build() => _host;
}

class _FixedAgentChat extends AgentChatController {
  _FixedAgentChat(this._view);
  final AgentChatView _view;
  @override
  AgentChatView build() => _view;
}

Widget _tileHost(AgentSessionRow row, {bool folder = true, Locale locale = AppLocale.zhCN}) => MaterialApp(
  theme: buildLightTheme(),
  locale: locale,
  supportedLocales: AppLocale.supported,
  localizationsDelegates: const [L10n.delegate, ...GlobalMaterialLocalizations.delegates],
  home: Scaffold(
    body: Center(
      child: SizedBox(
        width: 300,
        child: AgentSessionTile(row: row, folder: folder, onTap: () {}),
      ),
    ),
  ),
);

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    AppLocale.use(AppLocale.zhCN);
  });
  tearDown(() => AppLocale.use(AppLocale.zhCN));

  for (final sheet in [false, true]) {
    testWidgets('new ready on the same client replaces a pending history read, sheet=$sheet', (tester) async {
      final first = Completer<RpcResult>();
      final carrier = _MobileHistory()..pending = first;
      final client = await _mountHistory(tester, carrier, 'pending-$sheet', sheet: sheet);
      expect(carrier.requests, hasLength(1));
      carrier.disconnect();
      await tester.pump();
      await tester.pump();
      expect(find.text(appL10n.agentBackendHistoryEmpty), findsNothing);
      expect(find.text(appL10n.agentBackendHistoryFailed), findsOneWidget);
      carrier.pending = null;
      carrier.sessions.add({'id': 'new', 'title': 'latest over mobile'});
      await client.mux.start();
      await tester.pumpAndSettle();
      expect(carrier.requests, hasLength(2));
      expect(find.text('latest over mobile'), findsOneWidget);
      if (sheet) {
        first.completeError(const DshTransportException('late failure'));
      } else {
        first.complete(
          const RpcOk({
            'ok': true,
            'result': {'sessions': []},
          }),
        );
      }
      await tester.pumpAndSettle();
      expect(find.text('latest over mobile'), findsOneWidget);
      expect(find.text(appL10n.agentBackendHistoryFailed), findsNothing);
      expect(carrier.requests.every((request) => request['op'] == 'sessions'), isTrue);
    });
  }

  testWidgets('closed drawer stays quiet, empty cache and a new generation each allow a fresh read', (tester) async {
    final shown = ValueNotifier(false);
    addTearDown(shown.dispose);
    final carrier = _MobileHistory();
    final client = await _mountHistory(tester, carrier, 'closed-history', shown: shown);
    expect(carrier.requests, isEmpty);
    shown.value = true;
    await tester.pumpAndSettle();
    expect(find.text(appL10n.agentBackendHistoryEmpty), findsOneWidget);
    shown.value = false;
    await tester.pump();
    carrier.sessions.add({'id': 'saved', 'title': 'recent'});
    shown.value = true;
    await tester.pumpAndSettle();
    expect(find.text('recent'), findsOneWidget);
    shown.value = false;
    await tester.pump();
    carrier.disconnect();
    await client.mux.start();
    await tester.pumpAndSettle();
    expect(carrier.requests, hasLength(2));
    shown.value = true;
    await tester.pumpAndSettle();
    expect(carrier.requests, hasLength(3));
  });

  testWidgets('foregrounding the open drawer refreshes without polling in background', (tester) async {
    final carrier = _MobileHistory()..sessions.add({'id': 'cached', 'title': 'before'});
    await _mountHistory(tester, carrier, 'foreground-history');
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(minutes: 2));
    expect(carrier.requests, hasLength(1));
    carrier.sessions.add({'id': 'new', 'title': 'after'});
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(carrier.requests, hasLength(2));
    expect(find.text('after'), findsOneWidget);
  });

  testWidgets('only a verified owner can view offline history and reconnect refreshes it', (tester) async {
    final carrier = _MobileHistory()..sessions.add({'id': 'saved', 'title': 'trusted history', 'cwd': '/dev'});
    var owner = const ReadListIdentity('first');
    final client = await _mountHistory(tester, carrier, 'trusted', identity: () => owner);
    await tester.pumpAndSettle();
    expect(find.text('trusted history'), findsOneWidget);
    carrier.disconnect();
    await tester.pumpAndSettle();
    expect(find.text(appL10n.readListOffline), findsOneWidget);
    expect(tester.widget<AgentSessionTile>(find.byType(AgentSessionTile)).onTap, isNull);
    final scope = ProviderScope.containerOf(tester.element(find.byType(AgentSessionDrawerList)), listen: false);
    expect(scope.read(agentSessionsProvider(null)).confirmed, isFalse);
    owner = const ReadListIdentity('second');
    scope.invalidate(readListIdentityProvider);
    await tester.pumpAndSettle();
    expect(find.text('trusted history'), findsNothing);
    expect(scope.read(agentSessionsProvider(null)).sessions, isEmpty);
    expect(carrier.requests, hasLength(1));
    carrier.sessions.clear();
    await client.mux.start();
    await tester.pumpAndSettle();
    expect(carrier.requests, hasLength(2));
    expect(find.text('trusted history'), findsNothing);
  });

  testWidgets('waits for the project, then opens all folders only on explicit selection', (tester) async {
    final carrier = _MobileHistory();
    await _mountHistory(tester, carrier, 'project-history', project: r'D:\old-checkout');
    await tester.pumpAndSettle();
    expect(carrier.requests.single['cwd'], r'D:\old-checkout');
    expect(find.text(appL10n.agentBackendHistoryEmpty), findsNothing);
    expect(find.text(appL10n.shellWorkspaceNoChats), findsOneWidget);
    carrier.sessions.add({'id': 'latest', 'title': 'another checkout', 'cwd': r'D:\new-checkout'});
    await tester.tap(find.text(appL10n.remoteWorkspaceAllChats));
    await tester.pumpAndSettle();
    expect(carrier.requests, hasLength(2));
    expect(carrier.requests.last.containsKey('cwd'), isFalse);
    expect(find.text('another checkout'), findsOneWidget);
  });

  testWidgets('a missing registry project never silently queries all sessions for other agents', (tester) async {
    final carrier = _MobileHistory();
    await _mountHistory(tester, carrier, 'missing-project', backend: 'claude', project: 'gone');
    await tester.pumpAndSettle();
    expect(carrier.requests, isEmpty);
    expect(find.text(appL10n.agentBackendHistoryFailed), findsOneWidget);
    await tester.tap(find.text(appL10n.remoteWorkspaceAllChats));
    await tester.pumpAndSettle();
    expect(carrier.requests.single.containsKey('cwd'), isFalse);
  });

  testWidgets('a failed read with cached rows stays visible and retryable', (tester) async {
    final carrier = _MobileHistory()..sessions.add({'id': 'kept', 'title': 'cached chat'});
    await _mountHistory(tester, carrier, 'retry-history');
    await tester.pumpAndSettle();
    carrier.pending = Completer<RpcResult>()..complete(const RpcOk({'ok': true, 'result': {}}));
    final indicator = tester.widget<RefreshIndicator>(find.byType(RefreshIndicator));
    await indicator.onRefresh();
    await tester.pumpAndSettle();
    expect(find.text('cached chat'), findsOneWidget);
    expect(find.text(appL10n.agentBackendHistoryFailed), findsOneWidget);
    carrier.pending = null;
    await tester.tap(find.text(appL10n.commonRetry));
    await tester.pumpAndSettle();
    expect(find.text(appL10n.agentBackendHistoryFailed), findsNothing);
    expect(carrier.requests, hasLength(3));
  });

  test('Windows casing and separators match the open chat, different checkouts stay separate', () {
    final container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _FixedHost(const HostRef.relay('no-connection'))),
        activeConnectionProvider.overrideWithValue(const AsyncData<HostConnection?>(null)),
        activeAgentBackendProvider.overrideWithValue('codex'),
        agentBackendsProvider.overrideWith((ref) async => const AgentBackendsSnapshot(backends: [], live: [])),
        agentChatProvider.overrideWith(
          () => _FixedAgentChat(
            AgentChatView(backendId: 'codex', saved: (sessionId: 'open', cwd: r'D:\New-Checkout', title: 'chat')),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    expect(container.read(agentSessionsProvider(null)).failed, isTrue);
    expect(container.read(agentSessionRowsProvider('d:/new-checkout/')).single.current, isTrue);
    expect(container.read(agentSessionRowsProvider(r'D:\old-checkout')), isEmpty);
  });

  group('agentSessionTitle & agentSessionDetail', () {
    final validTime = DateTime(2025, 3, 5, 9, 15);
    final epochZero = DateTime.fromMillisecondsSinceEpoch(0);
    final beforeEpoch = DateTime.fromMillisecondsSinceEpoch(-1000);

    test('localizes default-workspace in title and folder and deduplicates matching subtitle', () {
      const bare = AgentSessionSummary(id: 's1', title: 'default-workspace', cwd: '/home/dev/.dsh/default-workspace');
      expect(agentSessionTitle(bare), '默认工作区');
      expect(agentSessionDetail(bare), '');

      final withTime = AgentSessionSummary(
        id: 's2',
        title: 'default-workspace',
        cwd: '/home/dev/.dsh/default-workspace/',
        updatedAt: validTime,
      );
      expect(agentSessionTitle(withTime), '默认工作区');
      expect(agentSessionDetail(withTime), formatWhen(validTime));

      final namedInDefault = AgentSessionSummary(
        id: 's3',
        title: '排查登录问题',
        cwd: '/home/dev/.dsh/default-workspace',
        updatedAt: validTime,
      );
      expect(agentSessionTitle(namedInDefault), '排查登录问题');
      expect(agentSessionDetail(namedInDefault), '${formatWhen(validTime)} · 默认工作区');
      expect(agentSessionDetail(namedInDefault, folder: false), formatWhen(validTime));

      const emptyTitle = AgentSessionSummary(id: 's4', title: '', cwd: '/home/dev/.dsh/default-workspace');
      expect(agentSessionTitle(emptyTitle), appL10n.commonNewChat);
      expect(agentSessionDetail(emptyTitle), '默认工作区');

      AppLocale.use(AppLocale.en);
      expect(agentSessionTitle(bare), 'Default workspace');
      expect(agentSessionDetail(bare), '');
      expect(agentSessionDetail(namedInDefault), '${formatWhen(validTime)} · Default workspace');
    });

    test('suppresses non-positive timestamps and deduplicates basename titles', () {
      final zeroDup = AgentSessionSummary(
        id: 's1',
        title: 'my-repo',
        cwd: '/work/my-repo',
        updatedAt: epochZero,
      );
      expect(agentSessionDetail(zeroDup), '');

      final timedDup = AgentSessionSummary(
        id: 's2',
        title: 'my-repo',
        cwd: '/work/my-repo',
        updatedAt: validTime,
      );
      expect(agentSessionDetail(timedDup), formatWhen(validTime));

      final negativeTime = AgentSessionSummary(
        id: 's3',
        title: '修复构建',
        cwd: '/work/my-repo',
        updatedAt: beforeEpoch,
      );
      expect(agentSessionDetail(negativeTime), 'my-repo');
      expect(agentSessionDetail(negativeTime, folder: false), '');

      final fullPath = AgentSessionSummary(
        id: 's4',
        title: 'my-repo',
        cwd: '/work/my-repo',
        updatedAt: epochZero,
      );
      expect(agentSessionDetail(fullPath, path: true), '/work/my-repo');
    });
  });

  group('AgentSessionTile', () {
    testWidgets('hides 1970 timestamp, localizes default-workspace, and compacts to single-line height', (tester) async {
      final row = (
        session: AgentSessionSummary(
          id: 's1',
          title: 'default-workspace',
          cwd: '/home/dev/.dsh/default-workspace',
          updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
        ),
        running: false,
        current: false,
      );

      await tester.pumpWidget(_tileHost(row));
      await tester.pumpAndSettle();

      expect(find.text('默认工作区'), findsOneWidget);
      expect(find.textContaining('default-workspace'), findsNothing);
      expect(find.textContaining('1970'), findsNothing);
      expect(tester.getSize(find.byType(AgentSessionTile)).height, closeTo(SessionTile.height, 0.01));
    });

    testWidgets('keeps time-only subtitle when default-workspace title matches folder', (tester) async {
      final validTime = DateTime(2025, 3, 5, 9, 15);
      final row = (
        session: AgentSessionSummary(
          id: 's2',
          title: 'default-workspace',
          cwd: '/home/dev/.dsh/default-workspace',
          updatedAt: validTime,
        ),
        running: false,
        current: false,
      );

      await tester.pumpWidget(_tileHost(row));
      await tester.pumpAndSettle();

      expect(find.text('默认工作区'), findsOneWidget);
      expect(find.text(formatWhen(validTime)), findsOneWidget);
      expect(tester.getSize(find.byType(AgentSessionTile)).height, closeTo(AgentSessionTile.height, 0.01));
    });

    testWidgets('localizes default-workspace in English and compacts duplicate folder row', (tester) async {
      AppLocale.use(AppLocale.en);
      final row = (
        session: const AgentSessionSummary(
          id: 's3',
          title: 'default-workspace',
          cwd: '/home/dev/.dsh/default-workspace',
        ),
        running: false,
        current: false,
      );

      await tester.pumpWidget(_tileHost(row, locale: AppLocale.en));
      await tester.pumpAndSettle();

      expect(find.text('Default workspace'), findsOneWidget);
      expect(find.textContaining('default-workspace'), findsNothing);
      expect(tester.getSize(find.byType(AgentSessionTile)).height, closeTo(SessionTile.height, 0.01));
    });
  });

  group('sorting with null and non-positive timestamps', () {
    test('AgentSessionsController and agentSessionRowsProvider sort cleanly without 1970 persistence', () async {
      final tOld = DateTime(2025, 1, 10, 8, 0).millisecondsSinceEpoch;
      final tNew = DateTime(2025, 6, 20, 12, 0).millisecondsSinceEpoch;
      final carrier = _SessionsCarrier([
        {'id': 'zero', 'title': 'default-workspace', 'cwd': '/w/default-workspace', 'updatedAt': 0},
        {'id': 'older', 'title': 'Old', 'cwd': '/w/proj', 'updatedAt': tOld},
        {'id': 'missing', 'title': 'None', 'cwd': '/w/proj'},
        {'id': 'newer', 'title': 'New', 'cwd': '/w/proj', 'updatedAt': tNew},
      ]);
      final client = DshClient.withCarrier(carrier);
      addTearDown(client.close);
      final conn = HostConnection(client: client, isLocal: false, kind: HostKind.computer, hostId: 'sort-test-host');
      final container = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(() => _FixedHost(const HostRef.computer('sort-test-host'))),
          activeConnectionProvider.overrideWithValue(AsyncData<HostConnection?>(conn)),
          activeAgentBackendProvider.overrideWithValue('acp:dsh'),
          agentBackendsProvider.overrideWith((ref) async => const AgentBackendsSnapshot(backends: [], live: [])),
          agentChatProvider.overrideWith(
            () => _FixedAgentChat(
              AgentChatView(
                backendId: 'acp:dsh',
                saved: (sessionId: 'zero', cwd: '/w/default-workspace', title: 'default-workspace'),
              ),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      container.listen(agentSessionsProvider(null), (_, _) {});
      await container.read(agentSessionsProvider(null).notifier).refresh();

      final storedList = container.read(agentSessionsProvider(null)).sessions;
      expect(storedList.take(2).map((s) => s.id), ['newer', 'older']);
      expect(storedList.skip(2).map((s) => s.updatedAt), [null, null]);

      // Untimestamped current session sorts first; valid timestamps follow newest-first; others last.
      final rows = container.read(agentSessionRowsProvider(null));
      expect(rows.map((r) => r.session.id), ['zero', 'newer', 'older', 'missing']);
      expect(rows.first.current, isTrue);
      expect(rows.first.session.updatedAt, isNull);

      // Persisted cache must not store updatedAt: 0.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('agent_sessions_v1.computer.sort-test-host.acp:dsh');
      expect(raw, isNotNull);
      final cachedRows = ((jsonDecode(raw!) as Map)[''] as Map)['rows'] as List;
      final zeroRow = cachedRows.cast<Map>().singleWhere((r) => r['id'] == 'zero');
      expect(zeroRow.containsKey('updatedAt'), isFalse);
    });
  });
}
