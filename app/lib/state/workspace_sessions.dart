import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'codex_workspaces.dart' show agentFolderKey;
import 'read_list_cache.dart';
import 'read_list_identity.dart';
import 'sessions_state.dart';
import 'workspaces_state.dart';

/// Matches two absolute directory paths for workspace membership, normalizing
/// trailing separators and Windows drive/UNC slash & case conventions.
bool sameWorkspacePath(String a, String b) {
  final left = _normalizeWorkspacePath(a);
  final right = _normalizeWorkspacePath(b);
  return left != null && left == right;
}

String? _normalizeWorkspacePath(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final isWindowsDrive =
      trimmed.length >= 3 &&
      _isAsciiLetter(trimmed.codeUnitAt(0)) &&
      trimmed.codeUnitAt(1) == 0x3A && // ':'
      (trimmed.codeUnitAt(2) == 0x5C || trimmed.codeUnitAt(2) == 0x2F);
  final isUnc = trimmed.startsWith(r'\\') || trimmed.startsWith('//');
  if (isWindowsDrive || isUnc || trimmed.startsWith('/')) return agentFolderKey(trimmed);
  return null;
}

bool _isAsciiLetter(int code) => (code >= 0x41 && code <= 0x5A) || (code >= 0x61 && code <= 0x7A);

/// True when `session/list` returned a cold row with no projections at all —
/// the signature of a session written by another DSH process (such as DSH
/// Desktop) after this `dsh web` loaded its startup caches.
bool isExternalColdSession(SessionSummary s) =>
    !s.agentAvailable && s.projectionsKind == null && s.projections.asOfSeq < 0 && s.raw['projections'] == null;

/// Remembers externally-created cold session ids per connection so opening one
/// in DSH Go (which activates `sequenced` projections without mutating the
/// stale `workspace/follow` snapshot) does not make it vanish from its workspace.
final _externalUnindexedProvider = Provider<Set<String>>((ref) {
  ref.watch(readListIdentityProvider);
  ref.watch(readListLiveConnectionProvider);
  return <String>{};
});

typedef WorkspaceSessions = ({
  List<SessionSummary> all,
  Map<String, List<SessionSummary>> groups,
  Map<String, List<SessionSummary>> unassigned,
  Map<String, Set<String>> missing,
});

/// A missing or relative cwd cannot identify an absolute directory.
String directoryKey(String? path) => path == null ? '' : _normalizeWorkspacePath(path) ?? '';

/// Only current, visible DSH rows can contribute to a workspace badge.
/// Build the groups in drawer order, before folding bots and reply versions.
final workspaceSessionsProvider = Provider<WorkspaceSessions?>((ref) {
  final rows = ref.watch(sessionsProvider).value;
  final identity = ref.watch(readListIdentityProvider);
  final client = ref.watch(readListLiveConnectionProvider)?.client;
  final cache = ref.watch(readListCacheProvider);
  if (rows == null || !cache.current(rows, identity, client)) return null;
  final registry = ref.watch(workspacesProvider);
  final ready = registry.ready && cache.current(registry, identity, client);
  final archived = ready ? registry.archivedSessionIds.toSet() : const <String>{};
  final external = ref.watch(_externalUnindexedProvider);
  final groups = <String, List<SessionSummary>>{};
  final unassigned = <String, List<SessionSummary>>{};
  final owners = <String, Set<String>>{};
  final folders = <String, List<String>>{};
  if (ready) {
    for (final w in registry.workspaces) {
      groups[w.workspaceId] = [];
      for (final id in w.sessionIds) {
        (owners[id] ??= {}).add(w.workspaceId);
      }
      final path = _normalizeWorkspacePath(w.path);
      if (path != null) (folders[path] ??= []).add(w.workspaceId);
    }
  }
  final all = <SessionSummary>[];
  for (final row in rows) {
    final id = row.sessionId;
    if (isExternalColdSession(row)) external.add(id);
    if (archived.contains(id)) continue;
    all.add(row);
    // A bare cwd never overrides registration or attaches ordinary old chats.
    final assigned = owners[id];
    if (assigned != null) {
      for (final owner in assigned) {
        groups[owner]!.add(row);
      }
    } else if (ready) {
      final key = directoryKey(row.cwd);
      final inferred = external.contains(id) ? folders[key] : null;
      if (inferred == null) {
        (unassigned[key] ??= []).add(row);
        continue;
      }
      for (final owner in inferred) {
        groups[owner]!.add(row);
      }
    }
  }
  final missing = <String, Set<String>>{};
  if (ready && owners.isNotEmpty) {
    for (final id in ref.read(sessionsProvider.notifier).missingWorkspaceRows(owners.keys)) {
      if (archived.contains(id)) continue;
      for (final owner in owners[id]!) {
        (missing[owner] ??= {}).add(id);
      }
    }
  }
  return (all: all, groups: groups, unassigned: unassigned, missing: missing);
});

enum WorkspaceRecovery { idle, loading, failed }

/// The drawer and switcher share one reader. A closed sheet never starts a
/// background scan of registrations outside the host catalogue.
final workspaceRecoveryProvider = Provider.autoDispose<WorkspaceRecovery>((ref) {
  final workspace = ref.watch(selectedWorkspaceProvider);
  if (workspace == null) return WorkspaceRecovery.idle;
  return ref.watch(workspaceMemberReadProvider(workspace.workspaceId));
});

final workspaceMemberReadProvider = Provider.autoDispose.family<WorkspaceRecovery, String>((ref, id) {
  final missing = ref.watch(workspaceSessionsProvider)?.missing[id];
  if (missing == null || missing.isEmpty) return WorkspaceRecovery.idle;
  final workspace = ref.watch(workspacesProvider).byId(id);
  if (workspace == null) return WorkspaceRecovery.idle;
  final controller = ref.watch(sessionsProvider.notifier);
  controller.readWorkspaceRows(workspace, missing);
  ref.onDispose(() => controller.stopWorkspaceRead(workspace));
  return controller.workspaceReadFailed(missing) ? WorkspaceRecovery.failed : WorkspaceRecovery.loading;
});
