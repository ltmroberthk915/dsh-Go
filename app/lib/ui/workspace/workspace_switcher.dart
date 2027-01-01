// The drawer's workspace switcher: one quiet row above the conversations
// (「全部对话 ⌄」 / 「dsh-app ⌄」) that opens a sheet of the host's workspaces —
// pinned first, then groups, then the rest — with 「添加工作区」 and
// 「管理工作区」. Picking one filters the drawer and new conversations start
// there (official sidebar: `dsh-client-ui-workspace`).

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../state/agent_backend_state.dart';
import '../../state/connection_state.dart';
import '../../state/drawer_view_state.dart';
import '../../state/hosts_state.dart';
import '../../state/session_search.dart' show folderLabel;
import '../../state/workspace_sessions.dart';
import '../../state/workspaces_state.dart';
import '../common/app_sheet.dart';
import '../common/empty_view.dart';
import '../common/list_page_row.dart';
import '../common/row_marks.dart';
import '../common/search_capsule.dart';
import '../common/sheet_title_bar.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'codex_workspace_sheet.dart';
import 'workspace_actions.dart';
import 'workspace_format.dart';

final workspaceSwitcherVisibleProvider = Provider<bool>((ref) {
  return ref.watch(activeAgentBackendProvider) == 'codex' ||
      ref.watch(workspacesProvider.select((s) => s.status != WorkspacesStatus.offline)) ||
      ref.watch(drawerScopeProvider)?.readOnly == true;
});

/// Codex history is independent of the DSH workspace registry.
class WorkspaceSwitcher extends ConsumerWidget {
  const WorkspaceSwitcher({super.key, required this.onManage});

  /// Opens the management page (the drawer closes behind it).
  final VoidCallback onManage;

  /// Row height; the label sits on the drawer's 20 text line, the pressed
  /// highlight on its 10 edge line.
  static const height = 36.0;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final codex = ref.watch(activeAgentBackendProvider) == 'codex';
    if (!codex) {
      final status = ref.watch(workspacesProvider.select((s) => s.status));
      if (status == WorkspacesStatus.loading || status == WorkspacesStatus.failed) {
        final failed = status == WorkspacesStatus.failed;
        return Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            icon: Icon(failed ? AppIcons.reconnecting : AppIcons.workspace, size: 18),
            onPressed: failed ? () => ref.invalidate(workspacesProvider) : null,
            label: Text(
              failed
                  ? '${l10n.remoteWorkspaceErrLoad} · ${l10n.commonRetry}'
                  : '${l10n.remoteWorkspace} · ${l10n.remoteLoading}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        );
      }
    }
    final ready = codex || ref.watch(workspacesProvider.select((s) => s.ready));
    final scope = !ready ? ref.watch(drawerScopeProvider) : null;
    final retained = scope?.readOnly == true ? scope : null;
    if (!ready && retained == null) return const SizedBox(width: double.infinity);
    final selected = codex ? null : ref.watch(selectedWorkspaceProvider);
    final directory = codex ? null : ref.watch(workspacePrefsProvider.select((p) => p.directory));
    final folder = codex
        ? folderLabel(ref.watch(agentWorkspaceCwdProvider))
        : directory == null
        ? null
        : folderLabel(directory) ?? l10n.commonNotSet;
    final theme = Theme.of(context);
    final tertiary = DshColors.of(context).textTertiary;
    final retainedLabel = retained?.workspaceLabel;
    final label = retainedLabel != null
        ? retainedLabel == 'default-workspace'
              ? defaultWorkspaceTitle
              : retainedLabel
        : selected == null
        ? folder ?? l10n.remoteWorkspaceAllChats
        : workspaceTitle(selected);
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 0, 10, 0),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Semantics(
          button: true,
          enabled: ready,
          label: l10n.remoteWorkspaceSwitcherSemantics(label),
          excludeSemantics: true,
          child: InkWell(
            onTap: ready ? () => showWorkspaceSheet(context, onManage: onManage) : null,
            customBorder: Squircle.border(AppShape.md),
            child: SizedBox(
              height: height,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      selected == null && folder == null && retained?.scoped != true
                          ? AppIcons.conversations
                          : AppIcons.workspace,
                      size: 18,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleSmall,
                      ),
                    ),
                    const SizedBox(width: 2),
                    Icon(AppIcons.expand, size: 18, color: tertiary),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

enum _SheetAction { add, manage }

/// 「工作区」: 全部对话, the host's workspaces, 「添加工作区」, 「管理工作区」.
Future<void> showWorkspaceSheet(BuildContext context, {required VoidCallback onManage}) async {
  final action = await showAppSheet<_SheetAction>(
    context,
    isScrollControlled: true,
    builder: (_) => const WorkspaceSheet(),
  );
  if (!context.mounted) return;
  switch (action) {
    case _SheetAction.add:
      await addWorkspace(context);
    case _SheetAction.manage:
      onManage();
    case null:
      break;
  }
}

class WorkspaceSheet extends ConsumerStatefulWidget {
  const WorkspaceSheet({super.key});

  @override
  ConsumerState<WorkspaceSheet> createState() => _WorkspaceSheetState();
}

class _WorkspaceSheetState extends ConsumerState<WorkspaceSheet> {
  final _search = TextEditingController();
  final _viewport = GlobalKey();
  final _pending = <String, GlobalKey>{};
  String? _reading;

  // Only resolve badges the user can see. A Column builds the whole list,
  // including offscreen projects with hundreds of historical sessions.
  void _checkViewport() {
    if (!mounted) return;
    final view = _viewport.currentContext?.findRenderObject() as RenderBox?;
    if (view == null || !view.hasSize) return;
    String? next;
    for (final entry in _pending.entries) {
      final box = entry.value.currentContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) continue;
      final top = box.localToGlobal(Offset.zero, ancestor: view).dy;
      if (top < view.size.height && top + box.size.height > 0) {
        next = entry.key;
        break;
      }
    }
    if (_reading != next) setState(() => _reading = next);
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (ref.watch(activeAgentBackendProvider) == 'codex') {
      return CodexWorkspaceSheet(key: ValueKey(ref.watch(activeHostProvider)));
    }
    final l10n = context.l10n;
    final registry = ref.watch(workspacesProvider);
    if (!registry.ready) {
      final failed = registry.status == WorkspacesStatus.failed;
      return SafeArea(
        child: EmptyView(
          compact: true,
          title: failed
              ? l10n.remoteWorkspaceErrLoad
              : registry.status == WorkspacesStatus.offline
              ? l10n.commonNotConnected
              : l10n.remoteLoading,
          actionLabel: failed ? l10n.commonRetry : null,
          onAction: failed ? () => ref.invalidate(workspacesProvider) : null,
        ),
      );
    }
    final workspaces = registry.workspaces;
    final visible = ref.watch(workspaceSessionsProvider);
    final directory = ref.watch(workspacePrefsProvider.select((p) => p.directory));
    final showDirectories =
        ref.watch(activeHostProvider).kind == HostKind.relay && ref.watch(activeAgentBackendProvider) == null;
    final folders = (showDirectories ? visible?.unassigned.entries : null)?.toList() ?? [];
    final searchable = workspaces.length + folders.length >= 5 || _search.text.isNotEmpty;
    final query = _search.text.trim().toLowerCase();
    var sections = ref.watch(workspaceSectionsProvider);
    final selected = ref.watch(selectedWorkspaceProvider)?.workspaceId;
    final counts = ref.watch(workspaceCountsProvider);
    final total = visible?.all.length;
    final local = ref.watch(activeConnectionProvider.select((c) => c.value?.isLocal ?? true));
    final prefs = ref.read(workspacePrefsProvider.notifier);

    if (query.isNotEmpty) {
      // Filtering before grouping could reorder groups. Pinned rows still match their saved group.
      final groups = ref.watch(workspacePrefsProvider.select((p) => p.groups));
      bool matches(String? text) =>
          text?.toLowerCase().replaceAll(r'\', '/').contains(query.replaceAll(r'\', '/')) ?? false;
      folders.removeWhere(
        (folder) => !matches(folder.key) && !matches(folder.key.isEmpty ? l10n.commonNotSet : folder.value.first.cwd),
      );
      final filtered = <WorkspaceSection>[];
      for (final section in sections) {
        final items = [
          for (final w in section.items)
            if (matches(workspaceTitle(w)) ||
                matches(w.path) ||
                matches(displayPath(w.path, local: local)) ||
                matches(groups[w.workspaceId]))
              w,
        ];
        if (items.isNotEmpty) filtered.add(WorkspaceSection(section.kind, section.title, items));
      }
      sections = filtered;
    }

    final pending = visible?.missing;
    if (_pending.isNotEmpty || pending?.isNotEmpty == true) {
      _pending.removeWhere((id, _) => pending?.containsKey(id) != true);
      WidgetsBinding.instance.addPostFrameCallback((_) => _checkViewport());
    }
    if (_reading != null && ModalRoute.isCurrentOf(context) != false && TickerMode.valuesOf(context).enabled) {
      ref.watch(workspaceMemberReadProvider(_reading!));
    }

    void pick(String? id) {
      prefs.select(id);
      Navigator.of(context).pop();
    }

    const margin = EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 12);
    final height = MediaQuery.sizeOf(context).height * 0.8;
    return SafeArea(
      top: false,
      minimum: EdgeInsets.only(bottom: searchable ? MediaQuery.viewInsetsOf(context).bottom : 0),
      child: ConstrainedBox(
        // Keep the field still as the result list shrinks.
        constraints: BoxConstraints(minHeight: searchable ? height : 0, maxHeight: height),
        child: NotificationListener<ScrollEndNotification>(
          key: _viewport,
          onNotification: (_) {
            WidgetsBinding.instance.addPostFrameCallback((_) => _checkViewport());
            return false;
          },
          child: SingleChildScrollView(
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SheetTitleBar(l10n.remoteWorkspace),
                if (searchable)
                  Padding(
                    padding: margin,
                    child: SearchCapsule(
                      controller: _search,
                      hint: MaterialLocalizations.of(context).searchFieldLabel,
                      onChanged: (_) => setState(() {}),
                      onClear: () => setState(_search.clear),
                    ),
                  ),
                if (query.isEmpty)
                  SheetGroup(
                    margin: margin,
                    children: [
                      _ChoiceRow(
                        icon: AppIcons.conversations,
                        title: l10n.remoteWorkspaceAllChats,
                        count: total,
                        selected: selected == null && directory == null,
                        onTap: () => pick(null),
                      ),
                    ],
                  )
                else if (sections.isEmpty && folders.isEmpty)
                  EmptyView(
                    icon: AppIcons.noResults,
                    title: l10n.botsNoResults,
                    compact: true,
                    padding: const EdgeInsets.symmetric(vertical: 24),
                  ),
                if (folders.isNotEmpty)
                  SheetGroup(
                    title: '${l10n.botsWorkingFolder} · ${l10n.remoteWorkspaceUngrouped}',
                    margin: margin,
                    children: [
                      for (final folder in folders)
                        _ChoiceRow(
                          icon: AppIcons.folderOpen,
                          title: folder.key.isEmpty ? l10n.commonNotSet : folderLabel(folder.value.first.cwd)!,
                          subtitle: folder.key.isEmpty ? null : folder.value.first.cwd,
                          count: folder.value.length,
                          selected: directory != null && directoryKey(directory) == folder.key,
                          onTap: () {
                            prefs.filterDirectory(folder.key.isEmpty ? '' : folder.value.first.cwd!);
                            Navigator.of(context).pop();
                          },
                        ),
                    ],
                  ),
                for (final section in sections)
                  SheetGroup(
                    title: section.title,
                    margin: margin,
                    children: [
                      for (final w in section.items)
                        _ChoiceRow(
                          key: pending?.containsKey(w.workspaceId) == true
                              ? _pending.putIfAbsent(w.workspaceId, GlobalKey.new)
                              : null,
                          icon: AppIcons.workspace,
                          title: workspaceTitle(w),
                          subtitle: displayPath(w.path, local: local),
                          count: counts[w.workspaceId],
                          pending: pending?.containsKey(w.workspaceId) == true,
                          selected: selected == w.workspaceId,
                          onTap: () => pick(w.workspaceId),
                          onLongPress: feelPress(() => showWorkspaceActions(context, w)),
                        ),
                    ],
                  ),
                SheetGroup(
                  margin: margin,
                  children: [
                    ListPageRow(
                      icon: AppIcons.newFolder,
                      title: l10n.remoteWorkspaceAdd,
                      chevron: false,
                      onTap: () => Navigator.of(context).pop(_SheetAction.add),
                    ),
                    if (workspaces.isNotEmpty)
                      ListPageRow(
                        icon: AppIcons.configure,
                        title: l10n.remoteWorkspaceManage,
                        onTap: () => Navigator.of(context).pop(_SheetAction.manage),
                      ),
                  ],
                ),
                const SizedBox(height: 4),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A row of the switcher: glyph, title (+ path), conversation count, and a
/// check on the one shown.
class _ChoiceRow extends StatelessWidget {
  const _ChoiceRow({
    super.key,
    this.pending = false,
    required this.icon,
    required this.title,
    required this.count,
    required this.selected,
    required this.onTap,
    this.subtitle,
    this.onLongPress,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final int? count;
  final bool pending;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      selected: selected,
      child: GestureDetector(
        onLongPress: onLongPress,
        child: ListPageRow(
          icon: icon,
          title: title,
          subtitle: subtitle,
          meta: pending && count != null ? '≤$count' : count?.toString(),
          // The ✓'s ink ends on the edge 「管理工作区」's › ends on.
          trailing: RowCheck(visible: selected),
          onTap: onTap,
        ),
      ),
    );
  }
}
