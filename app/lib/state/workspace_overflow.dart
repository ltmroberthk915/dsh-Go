part of 'sessions_state.dart';

// The Remote catalogue limits the account, not each workspace. Registration
// survives that limit. Keep the supplement separate so a fresh list always
// wins, including a hidden row, and a complete list drops it altogether.
class _WorkspaceOverflow {
  static const remoteLimit = 2048;
  final rows = <String, SessionSummary>{};
  final hidden = <String>{};
  final queue = ListQueue<String>();
  final failed = <String>{};
  Object? generation;
  bool capped = false;
  Workspace? target;

  void clear() {
    capped = false;
    rows.clear();
    hidden.clear();
    failed.clear();
    queue.clear();
    target = null;
  }

  void catalogue(DshClient client, HostKind? kind, int size, List<SessionSummary> listed) {
    // The first list can beat the mux's initial ready event.
    if (generation != null && !identical(generation, client.mux.generation)) clear();
    if (size < remoteLimit || (kind != HostKind.relay && kind != HostKind.computer)) {
      clear();
      return;
    }
    capped = true;
    generation = client.mux.generation;
    if (rows.isEmpty && hidden.isEmpty && queue.isEmpty && failed.isEmpty) return;
    final known = listed.map((s) => s.sessionId).toSet();
    rows.removeWhere((id, _) => known.contains(id));
    hidden.removeAll(known);
    failed.removeAll(known);
    queue.removeWhere(known.contains);
  }

  void forget(String id) {
    rows.remove(id);
    hidden.remove(id);
    failed.remove(id);
    queue.remove(id);
  }

  bool retain(WorkspacesState registry) {
    if (!capped) return false;
    final members = {
      if (registry.ready)
        for (final w in registry.workspaces) ...w.sessionIds,
    };
    final before = rows.length;
    rows.removeWhere((id, _) => !members.contains(id));
    hidden.retainAll(members);
    failed.retainAll(members);
    final selected = registry.byId(target?.workspaceId);
    queue.removeWhere((id) => selected?.sessionIds.contains(id) != true || registry.archivedSessionIds.contains(id));
    return before != rows.length;
  }
}

extension WorkspaceOverflowReads on SessionsController {
  /// Exclude the entire wire list, including its blanks and subagents. The
  /// visible list may have fewer than 2048 rows even when the cap was hit.
  Set<String> missingWorkspaceRows(Iterable<String> registered) {
    final reads = _titleReads;
    if (!_overflow.capped || reads == null) return const {};
    final known = {
      for (final s in _inventory) s.sessionId,
      ..._archived,
      ..._deleted,
      ..._overflow.hidden,
      for (final archive in _archives) ...archive.ids,
    };
    final companion = reads.ref.read(companionSessionFilterProvider);
    final host = reads.ref.read(activeHostProvider);
    return {
      for (final id in registered)
        if (id.isNotEmpty && !known.contains(id) && !companion(host, id)) id,
    };
  }

  bool workspaceReadFailed(Set<String> missing) => missing.any(_overflow.failed.contains);

  void retryWorkspaceReads() {
    final reads = _titleReads;
    if (reads == null) return;
    _overflow.failed.clear();
    _titlesChanged(reads.ref);
  }

  void stopWorkspaceRead(Workspace workspace) {
    if (_overflow.target != workspace) return;
    _overflow.queue.clear();
    _overflow.target = null;
  }

  void readWorkspaceRows(Workspace workspace, Set<String> missing) {
    final reads = _titleReads;
    _overflow.queue.clear();
    _overflow.target = workspace;
    if (reads == null || missing.isEmpty || !_overflow.capped || workspaceReadFailed(missing)) {
      return;
    }
    if (identical(_titlesUnsupported, reads.client)) {
      if (!_overflow.failed.containsAll(missing)) {
        _overflow.failed.addAll(missing);
        _titlesChanged(reads.ref);
      }
      return;
    }
    _overflow.queue.addAll(
      missing.where(
        (id) => !reads.overflowReads.contains(id) && !reads.running.containsKey(id) && !_overflow.failed.contains(id),
      ),
    );
    _nextTitles(reads);
  }

  Future<void> _readWorkspaceRow(_TitleReads reads, String id) async {
    final client = reads.client;
    final generation = client.mux.generation;
    final workspace = _overflow.target!;
    bool current() =>
        !reads.retired &&
        reads.ref.mounted &&
        _overflow.capped &&
        identical(generation, client.mux.generation) &&
        identical(reads.ref.read(readListLiveConnectionProvider)?.client, client) &&
        reads.ref.read(workspacesProvider).byId(workspace.workspaceId)?.sessionIds.contains(id) == true &&
        !_deleted.contains(id) &&
        !_archived.contains(id) &&
        !_all.any((s) => s.sessionId == id);
    try {
      final projection = await client.projections(id);
      if (!current()) return;
      if (projection == null || projection.blank == true || projection.subagentIdentity != null) {
        _overflow.hidden.add(id);
      } else {
        final metadata = projection.values['sessionListMetadata'];
        final time = metadata is Map ? metadata['lastPromptAt'] : null;
        // Keep only list hints. In particular don't retain inboxes or todos.
        _overflow.rows[id] = SessionSummary(
          sessionId: id,
          cwd: workspace.path,
          updatedAt: time is int
              ? DateTime.fromMillisecondsSinceEpoch(time)
              : DateTime.tryParse('$time') ?? DateTime.fromMillisecondsSinceEpoch(0),
          running: false,
          agentAvailable: false,
          blank: false,
          projectionsKind: 'cached',
          projections: SessionProjections(projection.asOfSeq, {'title': projection.title}),
        );
      }
    } catch (_) {
      if (current()) {
        _overflow.failed.add(id);
        if (_overflow.target == workspace) _overflow.queue.clear();
      }
    } finally {
      _finishRead(reads, id);
      if (!reads.retired && reads.ref.mounted) {
        _titlesChanged(reads.ref);
        _nextTitles(reads);
      }
    }
  }
}
