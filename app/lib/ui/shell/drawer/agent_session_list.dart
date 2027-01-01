import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart' show RemoteDshClient;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../desktop/platform.dart';
import '../../../desktop/ui/desktop_bits.dart' show desktopHoverFill;
import '../../../feel/feel.dart';
import '../../../l10n/l10n.dart';
import '../../../state/agent_backend_state.dart';
import '../../../state/codex_workspaces.dart';
import '../../../state/connection_state.dart';
import '../../../state/hosts_state.dart';
import '../../../state/read_list_identity.dart';
import '../../../state/session_search.dart' show folderLabel;
import '../../../state/workspaces_state.dart';
import '../../common/empty_view.dart';
import '../../common/pressable.dart';
import '../../common/status_dot.dart';
import '../../features/feature_format.dart' show formatWhen;
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../sessions_drawer.dart' show sessionSelectionColor;
import 'session_tile.dart';

typedef _HistorySource = ({DshClient client, MuxGeneration? generation});

// A computer can serve agents without DSH. Keep the direct desktop route
// and allow carriers that don't use a mux, but reject a previous host/client.
final _historySourceProvider = Provider.autoDispose<_HistorySource?>((ref) {
  final host = ref.watch(activeHostProvider);
  final connection = ref.watch(agentBackendsConnectionProvider);
  if (connection == null) return null;
  final desktopFallback = connection.isThisComputer && host.isLocal;
  if (!desktopFallback && (host.kind != connection.kind || (!host.isLocal && host.id != connection.hostId))) {
    return null;
  }
  if (!connection.isThisComputer) {
    final current = ref.watch(activeConnectionProvider);
    if (current.isLoading || current.hasError) return null;
  }
  final client = connection.client;
  // Direct desktop agents can answer HTTP even when the DSH mux never starts.
  if (host.kind != HostKind.relay && !client.isRemote) return (client: client, generation: null);
  final mux = watchReadListMux(ref, client);
  if (mux.generation == null || mux.state != DshConnectionState.connected) return null;
  return (client: client, generation: mux.generation);
});

// A device id alone does not authorize replay of another account's history.
final _codexOwnerProvider = Provider.autoDispose<String?>((ref) {
  if (ref.watch(activeAgentBackendProvider) != 'codex' || ref.watch(activeHostProvider).kind != HostKind.relay) {
    return null;
  }
  return ref.watch(readListIdentityProvider)?.digest;
});

/// An external agent's saved sessions on the active Host, as last read.
@immutable
class AgentSessionsState {
  const AgentSessionsState({
    this.sessions = const [],
    this.loaded = false,
    this.confirmed = false,
    this.refreshing = false,
    this.failed = false,
  });

  /// Newest first.
  final List<AgentSessionSummary> sessions;

  /// A list is in hand: the Host's, or the one kept from last time.
  final bool loaded;

  /// Only a completed Host read can supply workspace counts. Preferences
  /// contain at most the first 100 rows, even on a successful prior launch.
  final bool confirmed;

  /// The Host is being asked.
  final bool refreshing;

  /// The last ask failed (what was in hand stays).
  final bool failed;
}

/// The saved sessions of the chat's agent on the active Host, in one folder
/// (the family's argument; null: every folder).
///
/// What was last read is there at once (kept in memory, and across launches
/// in the preferences). The Host is only asked when whoever shows the list
/// says so: as the drawer opens ([refreshIfStale]), a second after a turn
/// ends in front of it ([refreshSoon]) and on a pull ([refresh]). Never by
/// itself: for an ACP agent, reading its sessions starts it on the Host.
class AgentSessionsController extends Notifier<AgentSessionsState> {
  AgentSessionsController(this.cwd);

  final String? cwd;

  static const _prefix = 'agent_sessions_v1';

  /// Rows kept of one list, and folders' lists kept of one agent.
  static const _keptRows = 100;
  static const _keptLists = 6;

  /// By [_id]: the lists as last read, and when the Host was last asked for
  /// each (absent: it has changed since, see [markStale]).
  static final _memory = <String, List<AgentSessionSummary>>{};
  // A fresh list on Wi-Fi says nothing about a replacement connection.
  static final _freshness = Expando<Map<String, DateTime>>();
  Map<String, DateTime> _askedAt = {};

  /// How long a list is fresh enough for the drawer opening again.
  static const _fresh = Duration(seconds: 10);

  /// The list this build is of (null: there is none to read), and where it
  /// is kept.
  String? _id;
  String _prefName = '';
  _HistorySource? _source;
  String _backend = '';
  String? _owner;
  Future<void>? _asking;
  Timer? _soon;

  @override
  AgentSessionsState build() {
    final source = _source = ref.watch(_historySourceProvider);
    final backend = ref.watch(activeAgentBackendProvider);
    final host = ref.watch(activeHostProvider);
    ref.onDispose(() => _soon?.cancel());
    _asking = null;
    _backend = backend ?? '';
    final ownerId = _owner = ref.watch(_codexOwnerProvider);
    if (backend == null || (source == null && ownerId == null)) {
      _id = null;
      return const AgentSessionsState(failed: true);
    }
    _askedAt = source == null ? {} : (_freshness[source.generation ?? source.client] ??= {});
    _prefName = '$_prefix.${host.kind.name}.${host.id}.$backend';
    final id = _id = '$_prefName\n$ownerId\n${cwd ?? ''}';
    final kept = _memory[id];
    if (kept != null) {
      return AgentSessionsState(
        sessions: kept,
        loaded: kept.isNotEmpty,
        confirmed: _askedAt.containsKey(id),
        failed: source == null,
      );
    }
    final owner = ref;
    unawaited(Future.microtask(() => _recall(owner, id)));
    return AgentSessionsState(failed: source == null);
  }

  /// The list kept from the last launch.
  Future<void> _recall(Ref owner, String id) async {
    try {
      if (!owner.mounted) return;
      final stored = (await SharedPreferences.getInstance()).getString(_prefName);
      final rows = stored == null ? null : (jsonDecode(stored) as Map)[cwd ?? ''];
      if (!owner.mounted || id != _id || state.loaded || rows is! Map || rows['owner'] != _owner) return;
      final sessions = [for (final row in rows['rows'] as List) AgentSessionSummary.fromJson(row)];
      if (sessions.isEmpty) return;
      _memory[id] = sessions;
      state = AgentSessionsState(sessions: sessions, loaded: true, refreshing: state.refreshing, failed: state.failed);
    } catch (_) {
      // No preferences here, or an unreadable value: the Host's list will do.
    }
  }

  /// Asks the Host (one ask at a time).
  Future<void> refresh() {
    final asking = _asking;
    if (asking != null) return asking;
    late final Future<void> mine;
    mine = _ask().whenComplete(() {
      if (identical(_asking, mine)) _asking = null;
    });
    return _asking = mine;
  }

  /// Empty results are never a reason to skip the next visible read.
  void refreshIfStale() {
    if (_id == null || _source == null) return;
    final at = _askedAt[_id];
    if (state.sessions.isEmpty || at == null || DateTime.now().difference(at) > _fresh) unawaited(refresh());
  }

  /// [refresh] in a second (what just happened has reached the agent's
  /// files): a turn ended in front of the list.
  void refreshSoon(bool Function() stillShown) {
    _soon?.cancel();
    _soon = Timer(const Duration(seconds: 1), () {
      if (ref.mounted && stillShown()) unawaited(refresh());
    });
  }

  /// A turn ended with the list out of sight: it is read when next shown.
  void markStale() => _askedAt.remove(_id);

  /// Reconnecting will refresh automatically. Offer a manual read only when
  /// it can actually reach a source.
  bool get canRefresh => _source != null && _id != null;

  Future<void> _ask() async {
    final id = _id;
    final source = _source;
    final backend = _backend;
    if (id == null || source == null) return;
    final owner = ref;
    final client = source.client;
    bool current() =>
        owner.mounted &&
        id == _id &&
        source == _source &&
        (source.generation == null || client.mux.generation == source.generation);
    if (!state.refreshing) state = AgentSessionsState(sessions: state.sessions, loaded: state.loaded, refreshing: true);
    final lang = appL10n.localeName.startsWith('zh') ? 'zh' : 'en';
    try {
      final listed = await client.agentBackendSessions(backend, cwd: cwd, lang: lang);
      if (!current()) return;
      final sessions = [...listed]
        ..sort(
          (a, b) =>
              (_validUpdatedAt(b.updatedAt) ?? DateTime(0)).compareTo(_validUpdatedAt(a.updatedAt) ?? DateTime(0)),
        );
      _memory[id] = sessions;
      // Stamp freshness only after a completed fetch so a cancelled or disposed request never
      // suppresses the next mount's load and leaves the skeleton stuck.
      if (sessions.isEmpty) {
        _askedAt.remove(id);
      } else {
        _askedAt[id] = DateTime.now();
      }
      state = AgentSessionsState(sessions: sessions, loaded: true, confirmed: true);
      unawaited(_keep(sessions));
    } catch (_) {
      if (!current()) return;
      _askedAt.remove(id);
      state = AgentSessionsState(sessions: state.sessions, loaded: state.loaded, failed: true);
    }
  }

  /// Into the preferences, beside this agent's other folders' lists.
  Future<void> _keep(List<AgentSessionSummary> sessions) async {
    final name = _prefName;
    final owner = _owner;
    try {
      final prefs = await SharedPreferences.getInstance();
      final stored = prefs.getString(name);
      final lists = <String, Object?>{...?(stored == null ? null : jsonDecode(stored) as Map<String, Object?>?)};
      lists[cwd ?? ''] = {
        'owner': ?owner,
        'at': DateTime.now().millisecondsSinceEpoch,
        'rows': [
          for (final session in sessions.take(_keptRows))
            {
              'id': session.id,
              'title': session.title,
              'cwd': session.cwd,
              'updatedAt': ?_validUpdatedAt(session.updatedAt)?.millisecondsSinceEpoch,
              'model': ?session.model,
            },
        ],
      };
      // The folders looked at longest ago go.
      final byAge = lists.keys.toList()
        ..sort((a, b) => ((lists[b] as Map)['at'] as int).compareTo((lists[a] as Map)['at'] as int));
      byAge.skip(_keptLists).forEach(lists.remove);
      await prefs.setString(name, jsonEncode(lists));
    } catch (_) {}
  }
}

final agentSessionsProvider = NotifierProvider.autoDispose.family<AgentSessionsController, AgentSessionsState, String?>(
  AgentSessionsController.new,
);

/// A row of an agent's session list.
typedef AgentSessionRow = ({AgentSessionSummary session, bool running, bool current});

DateTime? _validUpdatedAt(DateTime? at) => at != null && at.millisecondsSinceEpoch > 0 ? at : null;

/// [agentSessionsProvider]'s list as it reads now: with the conversation on
/// screen as the chat has it (its title, its last turn, whether it runs; a
/// new one is there as soon as it has a session), newest first.
final agentSessionRowsProvider = Provider.autoDispose.family<List<AgentSessionRow>, String?>((ref, cwd) {
  final list = ref.watch(agentSessionsProvider(cwd));
  final backend = ref.watch(activeAgentBackendProvider);
  final view = ref.watch(
    agentChatProvider.select(
      (v) => (
        id: v.sessionId,
        title: v.title ?? '',
        cwd: v.cwd,
        running: v.running,
        at: v.turns.lastOrNull?.end ?? v.turns.lastOrNull?.start,
      ),
    ),
  );
  // The other sessions running on the Host, as it said when it was last
  // asked which agents it has (asking again would detect them all again).
  final live = ref.watch(
    agentBackendsProvider.select(
      (s) => {
        for (final session in s.value?.live ?? const <AgentLiveSession>[])
          if (session.backendId == backend) session.sessionId: session.status,
      },
    ),
  );
  final sessions = [...list.sessions];
  final current = view.id;
  if (current != null) {
    final at = sessions.indexWhere((s) => s.id == current);
    final listed = at < 0 ? null : sessions[at];
    if (listed != null || cwd == null || agentFolderKey(view.cwd) == agentFolderKey(cwd)) {
      final seen = _validUpdatedAt(listed?.updatedAt);
      final turnAt = _validUpdatedAt(view.at);
      final now = AgentSessionSummary(
        id: current,
        title: view.title.isNotEmpty ? view.title : listed?.title ?? '',
        cwd: listed?.cwd ?? view.cwd ?? '',
        updatedAt: turnAt != null && (seen == null || turnAt.isAfter(seen)) ? turnAt : seen,
        model: listed?.model,
      );
      listed == null ? sessions.add(now) : sessions[at] = now;
      // One that has not had a turn yet is the newest there is.
      DateTime when(AgentSessionSummary s) =>
          _validUpdatedAt(s.updatedAt) ?? (s.id == current ? DateTime(9999) : DateTime(0));
      sessions.sort((a, b) => when(b).compareTo(when(a)));
    }
  }
  return [
    for (final session in sessions)
      (
        session: session,
        current: session.id == current,
        running: session.id == current
            ? view.running
            : live[session.id] == 'running' || live[session.id] == 'requires-action',
      ),
  ];
});

/// Both the drawer (which stays mounted while closed) and the history sheet
/// can outlive a transport. Read once when visible on a new connection.
abstract class AgentHistoryState<T extends ConsumerStatefulWidget> extends ConsumerState<T>
    with WidgetsBindingObserver {
  bool _foreground = true;
  bool _resumed = false;
  Object? _visible;

  @override
  void initState() {
    super.initState();
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground = lifecycle != AppLifecycleState.paused && lifecycle != AppLifecycleState.hidden;
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (!_foreground) setState(() => _foreground = true);
    } else if (state != AppLifecycleState.inactive) {
      _foreground = false;
      _resumed = true;
      _visible = null;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  AgentSessionsState watchHistory(String? cwd) {
    final source = ref.watch(_historySourceProvider);
    final list = ref.watch(agentSessionsProvider(cwd));
    final shown = _foreground && TickerMode.valuesOf(context).enabled && ModalRoute.isCurrentOf(context) != false;
    final which = (ref.watch(activeHostProvider), source, ref.watch(activeAgentBackendProvider), cwd, ref.watch(_codexOwnerProvider));
    bool stillShown() => mounted && _visible == which;
    if (shown && source != null && which != _visible) {
      final resumed = _resumed;
      _resumed = false;
      scheduleMicrotask(() {
        if (!stillShown() || ref.read(_historySourceProvider) != source) return;
        final sessions = ref.read(agentSessionsProvider(cwd).notifier);
        if (resumed) sessions.markStale();
        sessions.refreshIfStale();
      });
    }
    _visible = shown ? which : null;
    ref.listen(agentChatProvider.select((v) => v.running), (was, running) {
      if (was != true || running) return;
      final sessions = ref.read(agentSessionsProvider(cwd).notifier);
      sessions.markStale();
      if (stillShown()) sessions.refreshSoon(stillShown);
    });
    return list;
  }
}

/// A disconnected history source needs a link retry, not another history RPC.
class AgentHistoryFailure extends ConsumerWidget {
  const AgentHistoryFailure({super.key, required this.sessions, required this.retained});

  final AgentSessionsController sessions;
  final bool retained;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final host = ref.watch(activeHostProvider);
    final reconnect = !sessions.canRefresh && host.kind == HostKind.relay;
    final error = reconnect ? ref.watch(hostLinkStatusProvider(host)).value?.error : null;
    return EmptyView(
      compact: true,
      icon: AppIcons.offline,
      title: reconnect && retained ? l10n.readListOffline : l10n.agentBackendHistoryFailed,
      message: error?.message,
      actionLabel: sessions.canRefresh || (reconnect && error?.retryable != false) ? l10n.commonRetry : null,
      onAction: reconnect
          ? () => ref.read(remoteConnectionProvider(host).notifier).retry()
          : () => unawaited(sessions.refresh()),
    );
  }
}

/// The drawer's conversation list while an external agent engine is in use.
class AgentSessionDrawerList extends ConsumerStatefulWidget {
  const AgentSessionDrawerList({super.key, required this.onClose});

  final VoidCallback onClose;

  @override
  ConsumerState<AgentSessionDrawerList> createState() => _AgentSessionDrawerListState();
}

class _AgentSessionDrawerListState extends AgentHistoryState<AgentSessionDrawerList> {
  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final backend = ref.watch(activeAgentBackendProvider)!;
    final codex = backend == 'codex';
    final cwd = ref.watch(agentWorkspaceCwdProvider);
    final label = ref.watch(
      agentBackendsProvider.select((s) => s.value?.backends.where((b) => b.id == backend).firstOrNull?.label),
    );
    void showAll() {
      ref.read(agentSessionsProvider(null).notifier).markStale();
      if (codex) {
        unawaited(ref.read(codexWorkspaceProvider.notifier).select(const []));
      } else {
        unawaited(ref.read(workspacePrefsProvider.notifier).select(null));
      }
    }

    // A selected folder without its registry entry isn't an all-folders request.
    final paths = codex ? ref.watch(codexWorkspaceProvider).asData?.value : null;
    final prefs = codex
        ? (loaded: paths != null, selected: cwd)
        : ref.watch(workspacePrefsProvider.select((p) => (loaded: p.loaded, selected: p.selected)));
    if (!prefs.loaded || (prefs.selected != null && cwd == null)) {
      _visible = null;
      if (!prefs.loaded || ref.watch(workspaceFilterPendingProvider)) return const AgentSessionSkeleton();
      return EmptyView(
        compact: true,
        icon: AppIcons.folderOpen,
        title: l10n.agentBackendHistoryFailed,
        actionLabel: l10n.remoteWorkspaceAllChats,
        onAction: showAll,
      );
    }
    // The Host can filter by one exact cwd only. For a Windows folder with
    // multiple spellings use the same catalog as the sheet, also on restart.
    final offline = codex && ref.watch(_historySourceProvider) == null;
    var historyCwd = offline || (paths != null && paths.length > 1) ? null : cwd;
    if (codex && historyCwd != null) {
      // A saved or browsed path may differ from the Host's exact spelling.
      // Reuse a verified catalog if available, without starting a global read.
      final catalog = ref.watch(agentSessionsProvider(null));
      if (catalog.confirmed) {
        final key = agentFolderKey(cwd);
        if (catalog.sessions.any((s) => s.cwd != cwd && agentFolderKey(s.cwd) == key)) historyCwd = null;
      }
    }
    final list = watchHistory(historyCwd);
    var rows = ref.watch(agentSessionRowsProvider(historyCwd));
    if (codex && cwd != null) {
      final key = agentFolderKey(cwd);
      rows = rows.where((row) => agentFolderKey(row.session.cwd) == key).toList();
    }
    final sessions = ref.read(agentSessionsProvider(historyCwd).notifier);
    if (rows.isEmpty && (!list.loaded || list.refreshing) && !list.failed) return const AgentSessionSkeleton();

    return RefreshIndicator(
      onRefresh: sessions.refresh,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(10, 0, 10, 16),
        children: [
          DrawerEyebrow(l10n.agentBackendHistoryTitle(label ?? backend)),
          if (list.failed)
            AgentHistoryFailure(sessions: sessions, retained: list.loaded)
          else if (cwd != null && rows.isEmpty)
            EmptyView(
              compact: true,
              icon: AppIcons.folderOpen,
              title: l10n.shellWorkspaceNoChats,
              message: l10n.shellWorkspaceNewChatsHint,
              actionLabel: l10n.remoteWorkspaceAllChats,
              onAction: showAll,
            )
          else if (rows.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
              child: Text(
                l10n.agentBackendHistoryEmpty,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
              ),
            ),
          if (cwd != null && rows.isNotEmpty)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton(onPressed: showAll, child: Text(l10n.remoteWorkspaceAllChats)),
            ),
          for (final row in rows)
            AgentSessionTile(
              key: ValueKey(row.session.id),
              row: row,
              // Inside one folder every row would say the same.
              folder: cwd == null,
              onTap: !sessions.canRefresh ? null : () {
                if (!row.current) unawaited(ref.read(agentChatProvider.notifier).resume(row.session));
                widget.onClose();
              },
            ),
        ],
      ),
    );
  }
}

String _localizeWorkspaceName(String name) => name == 'default-workspace' ? defaultWorkspaceTitle : name;

String? _sessionFolderLabel(String cwd) => switch (folderLabel(cwd)) {
  final label? => _localizeWorkspaceName(label),
  null => null,
};

/// Display title of [session]: localized for `default-workspace`, else [empty]
/// (defaulting to `commonNewChat`) when blank.
String agentSessionTitle(AgentSessionSummary session, {String? empty}) {
  final title = session.title.trim();
  if (title.isEmpty) return empty ?? appL10n.commonNewChat;
  return _localizeWorkspaceName(title);
}

/// [AgentSessionSummary]'s second line: when it last moved, and where it runs.
String agentSessionDetail(AgentSessionSummary session, {bool folder = true, bool path = false}) {
  final updatedAt = _validUpdatedAt(session.updatedAt);
  final rawLocation = folder && session.cwd.isNotEmpty ? (path ? session.cwd : _sessionFolderLabel(session.cwd)) : null;
  final title = session.title.trim();
  final displayTitle = title.isEmpty ? null : _localizeWorkspaceName(title);
  final location = rawLocation != null && rawLocation != displayTitle ? rawLocation : null;
  return [if (updatedAt != null) formatWhen(updatedAt), ?location].join(' · ');
}

/// One of an agent's sessions in the drawer: [SessionTile]'s row with a quiet
/// line under the title (时间 · 文件夹).
class AgentSessionTile extends StatelessWidget {
  const AgentSessionTile({super.key, required this.row, required this.onTap, this.folder = true});

  final AgentSessionRow row;
  final VoidCallback? onTap;

  /// Whether the second line names the folder.
  final bool folder;

  static const height = 56.0;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final shape = Squircle.border(AppShape.md);
    final title = agentSessionTitle(row.session, empty: l10n.commonNewChat);
    final detail = agentSessionDetail(row.session, folder: folder);
    final tap = onTap == null ? null : feelTap(onTap!);
    final desktop = isDesktop;
    final dark = theme.brightness == Brightness.dark;
    return Semantics(
      selected: row.current,
      label: [
        title,
        if (row.running) l10n.shellCurrentlyRunning,
        if (detail.isNotEmpty) detail,
      ].join(l10n.shellSemanticsSeparator),
      button: true,
      onTap: tap,
      excludeSemantics: true,
      child: Pressable(
        scale: 0.985,
        behavior: HitTestBehavior.translucent,
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: tap,
            customBorder: shape,
            mouseCursor: desktop ? SystemMouseCursors.click : null,
            hoverColor: desktop ? desktopHoverFill(context) : null,
            highlightColor: desktop ? desktopHoverFill(context, pressed: true) : null,
            // Ink, so the splash draws over the fill; the fill fades in and out.
            child: TweenAnimationBuilder<double>(
              tween: Tween(end: row.current ? 1 : 0),
              duration: AppMotion.of(context, AppMotion.quick),
              curve: AppMotion.std,
              builder: (context, t, child) {
                final fill = sessionSelectionColor(context);
                final activeShape = desktop && t > 0
                    ? RoundedSuperellipseBorder(
                        borderRadius: AppShape.radiusMd,
                        side: BorderSide(
                          color: scheme.primary.withValues(alpha: (dark ? 0.22 : 0.14) * t),
                          width: 0.5,
                        ),
                      )
                    : shape;
                return Ink(
                  decoration: ShapeDecoration(
                    color: fill.withValues(alpha: fill.a * t),
                    shape: activeShape,
                  ),
                  height: detail.isEmpty ? SessionTile.height : height,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: child,
                );
              },
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        AnimatedDefaultTextStyle(
                          duration: AppMotion.of(context, AppMotion.quick),
                          curve: AppMotion.std,
                          style: theme.textTheme.bodyLarge!.copyWith(
                            fontSize: 15,
                            height: 1.4,
                            color: scheme.onSurface,
                            fontWeight: row.current ? FontWeight.w600 : FontWeight.w400,
                          ),
                          child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
                        ),
                        if (detail.isNotEmpty)
                          Text(
                            detail,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              fontSize: 12,
                              height: 1.35,
                              color: DshColors.of(context).textTertiary,
                            ),
                          ),
                      ],
                    ),
                  ),
                  AnimatedSwitcher(
                    duration: AppMotion.of(context, AppMotion.quick),
                    child: row.running
                        ? const Padding(
                            key: ValueKey('running'),
                            padding: EdgeInsets.only(left: 10),
                            child: StatusDot(tone: StatusTone.busy, size: SessionTile.dot),
                          )
                        : const SizedBox.shrink(key: ValueKey('none')),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The list before any of it is in hand: a few quiet placeholder rows on the
/// rows' grid, breathing slowly (still under reduced motion), as the drawer's
/// own conversations load.
class AgentSessionSkeleton extends StatefulWidget {
  const AgentSessionSkeleton({super.key, this.shrinkWrap = false});

  /// For a sheet that is as tall as its rows.
  final bool shrinkWrap;

  @override
  State<AgentSessionSkeleton> createState() => _AgentSessionSkeletonState();
}

class _AgentSessionSkeletonState extends State<AgentSessionSkeleton> with SingleTickerProviderStateMixin {
  late final AnimationController _breath = AnimationController(vsync: this, duration: AppMotion.breath);
  late final Animation<double> _opacity = _breath.drive(
    Tween(begin: 0.55, end: 1.0).chain(CurveTween(curve: AppMotion.std)),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (AppMotion.reduced(context)) {
      _breath
        ..stop()
        ..value = 1;
    } else if (!_breath.isAnimating) {
      unawaited(_breath.repeat(reverse: true));
    }
  }

  @override
  void dispose() {
    _breath.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fill = scheme.onSurface.withValues(alpha: scheme.brightness == Brightness.dark ? 0.09 : 0.07);
    Widget bar(double width, double height) => Container(
      width: width,
      height: height,
      decoration: ShapeDecoration(color: fill, shape: const StadiumBorder()),
    );
    const widths = [0.72, 0.5, 0.64, 0.42, 0.58];
    return Semantics(
      label: context.l10n.shellLoadingChats,
      child: FadeTransition(
        opacity: _opacity,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final row = constraints.maxWidth - 40;
            return ListView(
              shrinkWrap: widget.shrinkWrap,
              physics: const NeverScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 19, bottom: 9),
                  child: Align(alignment: Alignment.centerLeft, child: bar(28, 8)),
                ),
                for (final w in widths)
                  SizedBox(
                    height: AgentSessionTile.height,
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [bar(row * w, 10), const SizedBox(height: 10), bar(row * w * 0.45, 8)],
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}
