import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/codex_workspaces.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/common/list_page_row.dart';
import 'package:dsh_app/ui/common/row_marks.dart';
import 'package:dsh_app/ui/common/search_capsule.dart';
import 'package:dsh_app/ui/shell/drawer/agent_session_list.dart';
import 'package:dsh_app/ui/workspace/workspace_switcher.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart' show goldenApp, usePhoneSurface;
import 'support.dart';

const _main = r'D:\main\DSH-Go';
const _tree = r'D:\worktrees\DSH-Go';
const _shared = r'D:\shared';
const _native = r'D:\sample-remote';

class _Host extends FakeWorkspaceHost {
  _Host(String id) : host = HostRef.relay(id);

  final HostRef host;
  final history = <Map<String, Object?>>[];
  final requests = <Map<String, Object?>>[];
  bool fail = false;
  Completer<void>? pending;

  void thread(String title, String path) {
    history.add({'id': title, 'title': title, 'cwd': path, 'updatedAt': 1800000000000 + history.length});
  }

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    if (endpoint != agentBackendsCallEndpoint) return super.call(endpoint, args, timeout: timeout);
    final request = (args['request'] as Map).cast<String, Object?>();
    requests.add(request);
    await pending?.future;
    if (fail) return const RpcOk({'ok': true, 'result': {}});
    final cwd = request['cwd'];
    return RpcOk({
      'ok': true,
      'result': {
        'sessions': [
          for (final row in history)
            if (cwd == null || row['cwd'] == cwd) row,
        ],
      },
    });
  }
}

class _SelectedHost extends ActiveHostController {
  _SelectedHost(this.host);
  final HostRef host;
  @override
  HostRef build() => host;
}

class _Chat extends AgentChatController {
  @override
  AgentChatView build() => AgentChatView(backendId: 'codex');
}

Future<ProviderContainer> _mount(WidgetTester tester, _Host carrier, {bool drawer = true}) async {
  await tester.pumpWidget(const SizedBox.shrink());
  final host = carrier.host;
  await AgentBackendChoiceController.preload(defaultHost: host);
  final client = DshClient.withCarrier(carrier);
  addTearDown(client.close);
  await client.mux.start();
  final connection = HostConnection(client: client, isLocal: false, kind: host.kind, hostId: host.id);
  await tester.pumpWidget(
    goldenApp(
      brightness: Brightness.light,
      overrides: [
        ...workspaceOverrides(carrier, connection: connection, livePrefs: true),
        activeHostProvider.overrideWith(() => _SelectedHost(host)),
        readListIdentityProvider.overrideWithValue(null),
        agentBackendsProvider.overrideWith((ref) async => const AgentBackendsSnapshot(backends: [], live: [])),
        agentChatProvider.overrideWith(_Chat.new),
      ],
      home: Scaffold(
        body: Consumer(
          builder: (context, ref, _) => Column(
            children: [
              WorkspaceSwitcher(onManage: () {}),
              if (drawer && ref.watch(activeAgentBackendProvider) != null)
                Expanded(child: AgentSessionDrawerList(onClose: () {})),
            ],
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return ProviderScope.containerOf(tester.element(find.byType(WorkspaceSwitcher)), listen: false);
}

Future<void> _open(WidgetTester tester) async {
  await tester.tap(find.descendant(of: find.byType(WorkspaceSwitcher), matching: find.byType(InkWell)));
  await tester.pumpAndSettle();
}

ListPageRow _row(WidgetTester tester, String? path) {
  final rows = tester.widgetList<ListPageRow>(find.byType(ListPageRow));
  return rows.singleWhere((row) => path == null ? row.title == appL10n.remoteWorkspaceAllChats : row.subtitle == path);
}

void _start(WidgetTester tester, List<_Host> hosts) {
  usePhoneSurface(tester);
  SharedPreferences.setMockInitialValues({
    for (final carrier in hosts) AgentBackendChoiceController.keyFor(carrier.host): 'codex',
    WorkspacePrefsController.keyFor(hosts.first.host): '{"selected":"ws-1"}',
  });
}

void main() {
  tearDown(AgentBackendChoiceController.resetPreload);

  testWidgets('same-named Codex folders start at the top and spelling aliases retain the offset', (tester) async {
    const mainAlias = 'd:/MAIN/DSH-Go/';
    const treeAlias = 'd:/WORKTREES/DSH-Go/';
    final host = _Host('scroll');
    for (var i = 0; i < 40; i++) {
      host.thread('main $i', i.isEven ? _main : mainAlias);
      host.thread('tree $i', i.isEven ? _tree : treeAlias);
    }
    _start(tester, [host]);
    final scope = await _mount(tester, host);
    final folders = scope.read(codexWorkspaceProvider.notifier);
    final scrollable = find.descendant(of: find.byType(AgentSessionDrawerList), matching: find.byType(Scrollable));
    ScrollPosition position() => tester.state<ScrollableState>(scrollable).position;

    await folders.select([_main, mainAlias]);
    await tester.pumpAndSettle();
    position().jumpTo(520);
    await tester.pump();
    await folders.select([mainAlias, _main]);
    await tester.pumpAndSettle();
    expect(position().pixels, 520);
    await folders.select([_tree, treeAlias]);
    await tester.pumpAndSettle();
    expect(position().pixels, 0);
    position().jumpTo(320);
    await tester.pump();
    await folders.select([]);
    await tester.pumpAndSettle();
    expect(position().pixels, 0);
    expect(host.requests, hasLength(1));
  });

  test('folder equality keeps worktrees and POSIX case distinct and preserves the newest raw cwd', () {
    const paths = [
      _main,
      'd:/MAIN/dsh-go/',
      r'\\?\D:\main\DSH-Go',
      _tree,
      _native,
      r'\\server\share\repo',
      '//SERVER/SHARE/repo/',
      r'\\?\UNC\server\share\repo',
      '/repo',
      '/Repo/',
      '',
      '~',
    ];
    final folders = codexFolders([for (final path in paths) AgentSessionSummary(id: path, title: path, cwd: path)]);
    expect(folders.values.map((item) => item.cwd), [_main, _tree, _native, paths[5], '/repo', '/Repo/']);
    expect(folders.values.map((item) => item.count), [3, 1, 1, 3, 1, 1]);
  });

  testWidgets('a retained first 100 rows never masquerade as full counts', (tester) async {
    final host = _Host('long')..pending = Completer<void>();
    for (var i = 0; i < 100; i++) {
      host.thread('thread $i', _main);
    }
    _start(tester, [host]);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'agent_sessions_v1.relay.long.codex',
      jsonEncode({
        '': {'rows': host.history},
      }),
    );
    host.thread('older directory', _tree);
    host.thread('read-only', '');
    await _mount(tester, host, drawer: false);
    await tester.tap(find.descendant(of: find.byType(WorkspaceSwitcher), matching: find.byType(InkWell)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    expect(_row(tester, null).meta, isNull);
    expect(_row(tester, _main).meta, isNull);
    host.pending!.complete();
    await tester.pumpAndSettle();
    expect(_row(tester, null).meta, '102');
    expect(_row(tester, _main).meta, '100');
    expect(_row(tester, _tree).meta, '1');
    expect(host.requests, hasLength(1));
  });

  testWidgets('Codex counts, path search, filter and new chat stay separate from the DSH registry', (tester) async {
    final host = _Host('catalog')
      ..seedWorkspace(_native, title: 'sample-remote', sessionIds: ['one', 'archived'])
      ..seedWorkspace(_shared, title: 'shared', sessionIds: ['two', 'three'])
      ..seedSession('one', 'native', DateTime.utc(2026))
      ..seedSession('two', 'native shared', DateTime.utc(2026))
      ..seedSession('three', 'also shared', DateTime.utc(2026))
      ..seedSession('archived', 'hidden', DateTime.utc(2026))
      ..archived.add('archived')
      ..thread('old', _main)
      ..thread('worktree', _tree)
      ..thread('common', _shared)
      ..thread('agent only', r'D:\solo')
      ..thread('tools', r'D:\tools')
      ..thread('latest', _main);
    _start(tester, [host]);
    final scope = await _mount(tester, host);
    expect(host.requests.single.containsKey('cwd'), isFalse);
    expect(scope.read(agentNewChatCwdProvider), isNull);
    await _open(tester);
    expect(_row(tester, null).meta, '6');
    expect(_row(tester, _main).title, 'DSH-Go');
    expect(_row(tester, _tree).title, 'DSH-Go');
    expect(_row(tester, _main).meta, '2');
    expect(_row(tester, _tree).meta, '1');
    expect(_row(tester, _shared).meta, '1');
    expect(find.text(_native), findsNothing);
    final reads = host.requests.length;
    await tester.enterText(find.byType(SearchCapsule), '  MAIN  ');
    await tester.pump();
    expect(find.text(_tree), findsNothing);
    expect(host.requests, hasLength(reads));
    await tester.tap(find.text(_main));
    await tester.pumpAndSettle();
    expect(host.requests.last['cwd'], _main);
    expect(scope.read(agentNewChatCwdProvider), _main);
    expect(tester.widgetList<AgentSessionTile>(find.byType(AgentSessionTile)).map((tile) => tile.row.session.id), [
      'latest',
      'old',
    ]);
    await _open(tester);
    expect((_row(tester, _main).trailing! as RowCheck).visible, isTrue);
    expect((_row(tester, _tree).trailing! as RowCheck).visible, isFalse);
    await tester.tap(find.text(_main));
    await tester.pumpAndSettle();
    expect(host.argsOf('session/list'), isEmpty);
    expect(host.requests.every((r) => r['op'] == 'sessions' && r['backend'] == 'codex'), isTrue);

    final choice = scope.read(agentBackendChoiceProvider.notifier);
    await choice.select(null);
    await tester.pumpAndSettle();
    expect(scope.read(selectedWorkspaceProvider)?.path, _native);
    await _open(tester);
    expect(_row(tester, null).meta, '3');
    expect(_row(tester, _native).meta, '1');
    expect(_row(tester, _shared).meta, '2');
    expect(find.text(_main), findsNothing);
    await tester.tap(find.text(_shared));
    await tester.pumpAndSettle();
    await choice.select('codex');
    await tester.pumpAndSettle();
    expect(scope.read(agentNewChatCwdProvider), _main);
    expect(scope.read(workspacePrefsProvider).selected, 'ws-2');
  });

  testWidgets('a fresh provider scope restores only this host’s Codex filter, including explicit all', (tester) async {
    final a = _Host('a')..thread('A history', _main);
    final b = _Host('b')..thread('B history', _tree);
    _start(tester, [a, b]);
    await _mount(tester, a);
    await _open(tester);
    await tester.tap(find.text(_main));
    await tester.pumpAndSettle();
    final other = await _mount(tester, b);
    expect(b.requests.single.containsKey('cwd'), isFalse);
    expect(other.read(agentNewChatCwdProvider), isNull);
    expect(find.text('B history'), findsOneWidget);
    expect(find.text('A history'), findsNothing);

    a.requests.clear();
    final restored = await _mount(tester, a);
    expect(a.requests.single['cwd'], _main);
    expect(restored.read(agentNewChatCwdProvider), _main);
    await _open(tester);
    await tester.tap(find.widgetWithText(ListPageRow, appL10n.remoteWorkspaceAllChats));
    await tester.pumpAndSettle();
    a.requests.clear();
    final all = await _mount(tester, a);
    expect(a.requests.single.containsKey('cwd'), isFalse);
    expect(all.read(agentNewChatCwdProvider), isNull);
    expect(await all.read(workspacePrefsProvider.notifier).selection(), 'ws-1');
  });

  testWidgets('mixed Windows spellings stay in one folder even on an exact-match host', (tester) async {
    final host = _Host('mixed')
      ..thread('first', 'd:/MAIN/DSH-Go/')
      ..thread('other', _tree)
      ..thread('second', _main);
    _start(tester, [host]);
    final scope = await _mount(tester, host);
    await _open(tester);
    expect(_row(tester, _main).meta, '2');
    await tester.tap(find.text(_main));
    await tester.pumpAndSettle();
    expect(scope.read(agentNewChatCwdProvider), _main);
    expect(find.byType(AgentSessionTile), findsNWidgets(2));
    expect(find.text('other'), findsNothing);
    expect(host.requests, hasLength(1));
    await _mount(tester, host);
    expect(find.text('first'), findsOneWidget);
    expect(find.text('second'), findsOneWidget);
    expect(find.text('other'), findsNothing);
    expect(host.requests, hasLength(2));
  });

  testWidgets('a picked Windows alias uses the confirmed catalog without an exact empty lookup', (tester) async {
    final host = _Host('picked-alias')
      ..thread('right', _main)
      ..thread('other', _tree);
    _start(tester, [host]);
    final scope = await _mount(tester, host);
    await scope.read(codexWorkspaceProvider.notifier).select(['d:/MAIN/dsh-go/']);
    await tester.pumpAndSettle();
    expect(find.text('right'), findsOneWidget);
    expect(find.text('other'), findsNothing);
    expect(host.requests, hasLength(1));
  });

  testWidgets('choosing a folder without history does not register or select a DSH workspace', (tester) async {
    final host = _Host('browse')..folders.add('/root/empty');
    _start(tester, [host]);
    final scope = await _mount(tester, host);
    await _open(tester);
    await tester.tap(find.byTooltip(appL10n.remoteDirectoryPickerTitle));
    await tester.pumpAndSettle();
    await tester.tap(find.text(appL10n.remoteDirectoryHome));
    await tester.pumpAndSettle();
    await tester.tap(find.text('empty'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(appL10n.remoteDirectoryConfirmFolder(appL10n.remoteDirectoryChoose, 'empty')));
    await tester.pumpAndSettle();
    expect(scope.read(agentNewChatCwdProvider), '/root/empty');
    expect(host.requests.last['cwd'], '/root/empty');
    expect(host.argsOf('workspace/create'), isEmpty);
    expect(scope.read(workspacePrefsProvider).selected, 'ws-1');
    await _open(tester);
    expect(_row(tester, '/root/empty').meta, '0');
    expect(_row(tester, null).meta, '0');
  });

  testWidgets('opening an empty or failed catalog never borrows native projects and retry reads Codex', (tester) async {
    final host = _Host('retry')
      ..seedWorkspace(_native, title: 'sample-remote')
      ..fail = true;
    _start(tester, [host]);
    await _mount(tester, host, drawer: false);
    expect(host.requests, isEmpty);
    await _open(tester);
    expect(find.text(_native), findsNothing);
    expect(find.text(appL10n.commonRetry), findsOneWidget);
    host.fail = false;
    await tester.tap(find.text(appL10n.commonRetry));
    await tester.pumpAndSettle();
    expect(host.requests, hasLength(2));
    expect(find.text(appL10n.commonRetry), findsNothing);
    expect(find.text(_native), findsNothing);
    expect(find.widgetWithText(ListPageRow, appL10n.remoteWorkspaceAllChats), findsOneWidget);
    expect(host.argsOf('session/list'), isEmpty);
  });
}
