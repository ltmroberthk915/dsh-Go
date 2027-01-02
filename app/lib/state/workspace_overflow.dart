part of 'sessions_state.dart';

/// A registration is not a visible chat. The global list wins, then the
/// workspace list (when negotiated), then an individual projection on older
/// Hosts. Both the drawer and badges consume the same connection-local rows.
class _WorkspaceCatalogue {
  static const legacyLimit = 2048;
  final rows = <String, SessionSummary>{};
  final hidden = <String>{};
  // The Host checks each workspace's execution root separately. A single ID
  // can be registered in two roots and match only one of them.
  final membership = <String, Map<String, bool>>{};
  final failed = <String>{};
  final failedScopes = <String>{};
  final demands = <String, ({Workspace workspace, Set<String> ids})>{};
  final fetching = <String>{};
  final listedScopes = <String>{};
  Object? generation;
  Object epoch = Object();
  bool capped = false;
  bool scoped = false;

  void clear() {
    epoch = Object();
    generation = null;
    capped = scoped = false;
    rows.clear();
    hidden.clear();
    membership.clear();
    failed.clear();
    failedScopes.clear();
    demands.clear();
    listedScopes.clear();
    fetching.clear();
  }

  void catalogue(DshClient client, HostKind? kind, int size, List<SessionSummary> listed) {
    if (generation != null && !identical(generation, client.mux.generation)) clear();
    final caps = client.carrier.peerCapabilities;
    final canScope =
        client.carrier is ScopedSessionListCarrier &&
        caps?.contains(ScopedSessionListCarrier.capability) == true &&
        caps?.contains(SessionArchiveFilter.capability) == true;
    // A byte budget can truncate a scoped Host before the old row limit.
    if ((!canScope && size < legacyLimit) || (kind != HostKind.relay && kind != HostKind.computer)) {
      clear();
      return;
    }
    scoped = canScope;
    capped = true;
    generation = client.mux.generation;
    final known = listed.map((s) => s.sessionId).toSet();
    for (final id in known) {
      rows.remove(id);
      membership.remove(id);
      hidden.remove(id);
      failed.remove(id);
    }
    for (final demand in demands.values) {
      demand.ids.removeAll(known);
    }
  }

  void forget(String id) {
    rows.remove(id);
    membership.remove(id);
    hidden.remove(id);
    failed.remove(id);
    for (final demand in demands.values) {
      demand.ids.remove(id);
    }
  }

  bool retain(WorkspacesState registry) {
    if (!capped) return false;
    final members = {
      if (registry.ready)
        for (final w in registry.workspaces) ...w.sessionIds,
    };
    final before = rows.length;
    rows.removeWhere((id, _) => !members.contains(id));
    membership.removeWhere((id, _) => !members.contains(id));
    hidden.retainAll(members);
    failed.retainAll(members);
    for (final entry in demands.entries) {
      final selected = registry.byId(entry.key);
      entry.value.ids.removeWhere(
        (id) => selected?.sessionIds.contains(id) != true || registry.archivedSessionIds.contains(id),
      );
    }
    return before != rows.length;
  }

  bool resolved(String key, String id) =>
      hidden.contains(id) || (membership[id]?.containsKey(key) ?? rows.containsKey(id));

  bool pausePending(_TitleReads reads) {
    final before = failed.length;
    for (final entry in demands.entries) {
      if (fetching.contains(entry.key)) continue;
      failed.addAll(entry.value.ids.where((id) => !reads.overflowReads.contains(id) && !resolved(entry.key, id)));
    }
    return failed.length != before;
  }

  // Visible sheets and the selected workspace may coexist. A disappearing
  // consumer only withdraws its own pending work. In-flight reads share the
  // title reader's concurrency budget across all workspaces.
  _WorkspaceRead? next(_TitleReads reads) {
    for (final demand in demands.values) {
      final key = demand.workspace.workspaceId;
      if (fetching.contains(key) || failedScopes.contains(key)) continue;
      final ids = demand.ids;
      ids.removeWhere((id) => failed.contains(id) || resolved(key, id));
      if (ids.isEmpty) continue;
      if (scoped && !listedScopes.contains(key)) {
        fetching.add(key);
        return _WorkspaceRead(demand.workspace, null, Set.of(ids));
      }
      for (final id in ids) {
        if (reads.running.containsKey(id) || !reads.overflowReads.add(id)) continue;
        return _WorkspaceRead(demand.workspace, id, const {});
      }
    }
    return null;
  }
}

class _WorkspaceRead {
  const _WorkspaceRead(this.workspace, this.id, this.scope);
  final Workspace workspace;
  final String? id;
  final Set<String> scope;
}

extension WorkspaceOverflowReads on SessionsController {
  bool matchesWorkspace(String key, String id) {
    final matches = _overflow.membership[id];
    return matches == null || matches[key] == true;
  }

  Map<String, Set<String>> missingWorkspaceRows(Map<String, Set<String>> owners, Set<String> archived) {
    final reads = _titleReads;
    if (!_overflow.capped || reads == null) return const {};
    final known = {
      for (final s in _all) s.sessionId,
      ...archived,
      ..._archived,
      ..._deleted,
      ..._overflow.hidden,
      for (final archive in _archives) ...archive.ids,
    };
    final companion = reads.ref.read(companionSessionFilterProvider);
    final host = reads.ref.read(activeHostProvider);
    final missing = <String, Set<String>>{};
    for (final id in owners.keys) {
      if (id.isEmpty || known.contains(id) || companion(host, id)) continue;
      for (final key in owners[id]!) {
        if (!_overflow.resolved(key, id)) (missing[key] ??= {}).add(id);
      }
    }
    return missing;
  }

  bool workspaceReadFailed(String key, Set<String> missing) =>
      missing.isNotEmpty && (_overflow.failedScopes.contains(key) || missing.every(_overflow.failed.contains));

  void retryWorkspaceReads() {
    final reads = _titleReads;
    if (reads == null) return;
    _overflow.failed.clear();
    _overflow.failedScopes.clear();
    _titlesChanged(reads.ref);
  }

  void stopWorkspaceRead(Workspace workspace) {
    _overflow.demands.remove(workspace.workspaceId);
  }

  void readWorkspaceRows(Workspace workspace, Set<String> missing) {
    final reads = _titleReads;
    if (reads == null || missing.isEmpty || !_overflow.capped) return;
    _overflow.demands[workspace.workspaceId] = (workspace: workspace, ids: Set.of(missing));
    _nextTitles(reads);
  }

  Future<void> _readWorkspaceRow(_TitleReads reads, _WorkspaceRead request) async {
    final client = reads.client;
    final generation = client.mux.generation;
    final epoch = _overflow.epoch;
    final workspace = request.workspace;
    final key = workspace.workspaceId;
    final id = request.id;
    bool current() =>
        !reads.retired &&
        reads.ref.mounted &&
        _overflow.capped &&
        identical(epoch, _overflow.epoch) &&
        identical(generation, client.mux.generation) &&
        identical(reads.ref.read(readListLiveConnectionProvider)?.client, client);
    bool missing(String member) =>
        reads.ref.read(workspacesProvider).byId(key)?.sessionIds.contains(member) == true &&
        !_deleted.contains(member) &&
        !_archived.contains(member) &&
        !_all.any((s) => s.sessionId == member) &&
        !_overflow.resolved(key, member);
    try {
      if (id == null) {
        final result = await client.scopedSessionList(workspaceId: key);
        if (!current()) return;
        if (result == null) {
          _overflow.scoped = false;
          return;
        }
        _overflow.listedScopes.add(key);
        final requested = request.scope.where(missing).toSet();
        for (final row in result.items) {
          if (!requested.remove(row.sessionId)) continue;
          (_overflow.membership[row.sessionId] ??= {})[key] = true;
          _overflow.rows[row.sessionId] = row;
        }
        // Only a complete response proves that an absent registration is
        // stale. A partial scope continues with the unresolved IDs only.
        if (!result.truncated) {
          for (final member in requested) {
            (_overflow.membership[member] ??= {})[key] = false;
          }
        }
        return;
      }

      final projection = await client.projections(id);
      if (!current() || !missing(id)) return;
      if (projection == null || projection.blank == true || projection.subagentIdentity != null) {
        _overflow.hidden.add(id);
      } else {
        _overflow.membership[id]?[key] = true;
        final metadata = projection.values['sessionListMetadata'];
        final time = metadata is Map ? metadata['lastPromptAt'] : null;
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
    } catch (error) {
      if (!current()) return;
      final code = switch (error) {
        DshRemoteException(:final code) => switch (code) {
          'METHOD_NOT_ALLOWED' ||
          'RATE_LIMITED' ||
          'AUTH_INVALID' ||
          'gateway/method-not-found' ||
          'gateway/internal' ||
          'INVALID_MESSAGE' ||
          'INTERNAL_ERROR' ||
          'FEATURE_NOT_SUPPORTED' => code,
          _ => 'remote-error',
        },
        DshHttpException(:final statusCode) => 'http-$statusCode',
        DshProtocolException() => 'protocol',
        DshTransportException() => 'transport',
        DshCarrierLostException() => 'disconnected',
        TimeoutException() => 'timeout',
        RangeError() => 'range',
        FormatException() => 'format',
        TypeError() => 'type',
        _ => 'unexpected',
      };
      // Never include IDs, paths, request/response data, or remote messages.
      final position = id == null ? 0 : workspace.sessionIds.indexOf(id) + 1;
      debugPrint('workspace-catalogue size=${workspace.sessionIds.length} member=$position code=$code');
      if (id == null) {
        _overflow.failedScopes.add(key);
      } else if (missing(id)) {
        _overflow.failed.add(id);
        // Pause a broken transport or an explicit refusal. A single bad
        // projection must not strand the remaining workspace registrations.
        if (error is DshCarrierLostException ||
            error is DshTransportException ||
            error is DshHttpException && {401, 403, 429}.contains(error.statusCode) ||
            const {'METHOD_NOT_ALLOWED', 'RATE_LIMITED', 'AUTH_INVALID', 'gateway/method-not-found'}.contains(code)) {
          _overflow.pausePending(reads);
        }
      }
    } finally {
      if (id == null && identical(epoch, _overflow.epoch)) _overflow.fetching.remove(key);
      _finishRead(reads, id);
      if (!reads.retired && reads.ref.mounted) {
        _titlesChanged(reads.ref);
        _nextTitles(reads);
      }
    }
  }
}
