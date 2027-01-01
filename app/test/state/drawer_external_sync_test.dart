import 'package:dsh_app/state/drawer_view_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/workspace_sessions.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/workspace/workspace_actions.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'read_list_refresh_test.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('sameWorkspacePath', () {
    test('normalizes Windows drive paths, slashes, trailing separators, and case', () {
      expect(sameWorkspacePath(r'D:\Code\dsh-go\', 'd:/code/dsh-go'), isTrue);
      expect(sameWorkspacePath(r'C:\', 'c:/'), isTrue);
      expect(sameWorkspacePath(r'\\server\share\repo\', '//SERVER/Share/repo'), isTrue);
      expect(sameWorkspacePath(r'D:\Code\dsh-go', r'D:\Code\other'), isFalse);
      expect(sameWorkspacePath(r'\\?\D:\Code\repo\', 'd:/code/repo'), isTrue);
      expect(sameWorkspacePath(r'\\?\UNC\Server\share\Repo', '//server/share/repo'), isTrue);
    });

    test('normalizes POSIX trailing slashes while keeping case sensitivity', () {
      expect(sameWorkspacePath('/home/agent/repo/', '/home/agent/repo'), isTrue);
      expect(sameWorkspacePath('/', '/'), isTrue);
      expect(sameWorkspacePath('/home/Agent', '/home/agent'), isFalse);
      expect(sameWorkspacePath('relative/path', 'relative/path'), isFalse);
      expect(sameWorkspacePath('', ''), isFalse);
    });
  });

  group('drawerScopeProvider external workspace fallback', () {
    test('a full remote catalogue counts only visible members and updates when registration arrives', () async {
      final host = ListHost('remote');
      host.carrier.handlers['session/list'] = (_) => ListHost.sessions('remote', count: 2048);
      const project = Workspace(
        workspaceId: 'registered',
        path: r'D:\repo',
        title: 'Repo',
        sessionIds: ['remote-0', 'remote-2047', 'not-in-catalogue', 'remote-0'],
      );
      final registry = SwitchWorkspaces(const WorkspacesState(status: WorkspacesStatus.loading));
      final prefs = SwitchWorkspacePrefs(const WorkspacePrefs(loaded: true, selected: 'registered'));
      final c = ProviderContainer(
        overrides: listOverrides(host, workspaces: registry, prefs: prefs),
      );
      addTearDown(c.dispose);
      await c.read(sessionsProvider.future);
      expect(c.read(workspaceCountsProvider), {null: 2048});
      expect(c.read(drawerScopeProvider), isNull);
      registry.set(const WorkspacesState(status: WorkspacesStatus.ready, workspaces: [project]));
      expect(c.read(workspaceCountsProvider), {null: 2048, 'registered': 2});
      expect(c.read(drawerScopeProvider)!.sessions.map((s) => s.sessionId), ['remote-0', 'remote-2047']);
      prefs.set(null);
      expect(c.read(drawerScopeProvider)!.sessions, hasLength(2048));
      registry.set(
        const WorkspacesState(status: WorkspacesStatus.ready, workspaces: [project], archivedSessionIds: ['remote-0']),
      );
      prefs.set('registered');
      expect(c.read(workspaceCountsProvider), {null: 2047, 'registered': 1});
      expect(c.read(drawerScopeProvider)!.sessions.single.sessionId, 'remote-2047');
      expect(host.carrier.argsOf('session/list'), hasLength(1));
    });

    test('shows externally-created cold sessions matching workspace path and keeps them after opening', () async {
      final host = ListHost('win');
      const wsA = Workspace(workspaceId: 'w-a', path: r'D:\code\repo-a', title: 'Repo A', sessionIds: ['known-1']);
      const wsB = Workspace(workspaceId: 'w-b', path: r'D:\code\repo-b', title: 'Repo B', sessionIds: ['claimed-b']);
      final registry = SwitchWorkspaces(
        const WorkspacesState(
          status: WorkspacesStatus.ready,
          workspaces: [wsA, wsB],
          archivedSessionIds: ['archived-ext'],
        ),
      );
      final prefs = SwitchWorkspacePrefs(const WorkspacePrefs(loaded: true, selected: 'w-a'));

      host.carrier.handlers['session/list'] = (_) => {
        'items': [
          {
            'sessionId': 'known-1',
            'updatedAt': 1793000001000,
            'running': false,
            'blank': false,
            'agentAvailable': false,
            'cwd': r'D:\code\repo-a',
            'projections': {
              'kind': 'cached',
              'asOfSeq': 10,
              'values': {'title': 'Known session'},
            },
          },
          // Created in DSH Desktop after `dsh web` started: missing from workspace.sessionIds and no projections.
          {
            'sessionId': 'ext-desktop-1',
            'updatedAt': 1793000005000,
            'running': false,
            'blank': false,
            'agentAvailable': false,
            'cwd': 'd:/code/repo-a/',
          },
          // External session in another workspace directory: must stay out of Repo A.
          {
            'sessionId': 'ext-other-dir',
            'updatedAt': 1793000006000,
            'running': false,
            'blank': false,
            'agentAvailable': false,
            'cwd': r'D:\code\repo-b',
          },
          // Archived external session in Repo A: must stay hidden.
          {
            'sessionId': 'archived-ext',
            'updatedAt': 1793000007000,
            'running': false,
            'blank': false,
            'agentAvailable': false,
            'cwd': r'D:\code\repo-a',
          },
          // Already explicitly attached to wsB: must never leak into wsA even if cwd matches.
          {
            'sessionId': 'claimed-b',
            'updatedAt': 1793000008000,
            'running': false,
            'blank': false,
            'agentAvailable': false,
            'cwd': r'D:\code\repo-a',
          },
          // Pre-existing unattached session WITH cached projections: must stay hidden (#52 contract).
          {
            'sessionId': 'preexisting-unattached',
            'updatedAt': 1793000009000,
            'running': false,
            'blank': false,
            'agentAvailable': false,
            'cwd': r'D:\code\repo-a',
            'projections': {
              'kind': 'hints',
              'asOfSeq': 3,
              'values': {'title': 'Earlier unattached'},
            },
          },
        ],
      };

      final c = ProviderContainer(
        overrides: listOverrides(host, workspaces: registry, prefs: prefs),
      );
      addTearDown(c.dispose);
      expect(c.read(workspaceCountsProvider), isEmpty, reason: 'membership is unknown during the first read');
      await c.read(sessionsProvider.future);

      expect(c.read(workspaceCountsProvider), {null: 5, 'w-a': 2, 'w-b': 2});
      final beforeOpen = c.read(drawerScopeProvider)!;
      expect(beforeOpen.sessions.map((s) => s.sessionId), ['ext-desktop-1', 'known-1']);
      prefs.set('w-b');
      expect(c.read(drawerScopeProvider)!.sessions.map((s) => s.sessionId), ['claimed-b', 'ext-other-dir']);
      prefs.set(null);
      expect(c.read(drawerScopeProvider)!.sessions, hasLength(5));
      final folders = c.read(workspaceSessionsProvider)!.unassigned;
      expect(folders.keys, ['d:/code/repo-a']);
      await prefs.filterDirectory(r'\\?\D:\CODE\repo-a\');
      expect(c.read(drawerScopeProvider)!.scoped, isTrue);
      expect(c.read(drawerScopeProvider)!.sessions.map((s) => s.sessionId), ['preexisting-unattached']);
      expect(c.read(workspaceCountsProvider), {null: 5, 'w-a': 2, 'w-b': 2});
      await prefs.filterDirectory('');
      expect(c.read(drawerScopeProvider)!.sessions, isEmpty);
      await prefs.select(null);
      expect(c.read(drawerScopeProvider)!.sessions, hasLength(5));
      prefs.set('w-a');

      // Opening ext-desktop-1 in DSH Go activates it in `dsh web` (agentAvailable=true, sequenced projections)
      // while the stale workspace/follow snapshot still lacks ext-desktop-1. It must remain visible.
      host.carrier.handlers['session/list'] = (_) => {
        'items': [
          {
            'sessionId': 'known-1',
            'updatedAt': 1793000001000,
            'running': false,
            'blank': false,
            'agentAvailable': false,
            'cwd': r'D:\code\repo-a',
            'projections': {
              'kind': 'cached',
              'asOfSeq': 10,
              'values': {'title': 'Known session'},
            },
          },
          {
            'sessionId': 'ext-desktop-1',
            'updatedAt': 1793000010000,
            'running': false,
            'blank': false,
            'agentAvailable': true,
            'cwd': 'd:/code/repo-a/',
            'projections': {
              'kind': 'sequenced',
              'asOfSeq': 12,
              'values': {'title': 'Desktop chat'},
            },
          },
        ],
      };
      await c.read(sessionsProvider.notifier).refresh();

      final afterOpen = c.read(drawerScopeProvider)!;
      expect(afterOpen.sessions.map((s) => s.sessionId), ['ext-desktop-1', 'known-1']);
      expect(c.read(workspaceCountsProvider), {null: 2, 'w-a': 2, 'w-b': 0});
      c.read(switchConnectionProvider.notifier).set(null);
      await c.read(sessionsProvider.future);
      expect(c.read(workspaceCountsProvider), isEmpty);
    });
  });
}
