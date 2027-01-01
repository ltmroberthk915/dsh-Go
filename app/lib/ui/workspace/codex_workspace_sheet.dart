import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/agent_backend_state.dart';
import '../../state/codex_workspaces.dart';
import '../../state/hosts_state.dart';
import '../../state/session_search.dart' show folderLabel;
import '../common/app_sheet.dart';
import '../common/empty_view.dart';
import '../common/list_page_row.dart';
import '../common/row_marks.dart';
import '../common/search_capsule.dart';
import '../common/sheet_title_bar.dart';
import '../shell/drawer/agent_session_list.dart';
import '../theme/app_icons.dart';
import 'directory_picker.dart';

/// Shares the drawer's unfiltered Codex read, including an in-flight one.
/// Opening this sheet must not start a native DSH session/list or create a
/// workspace on the Host.
class CodexWorkspaceSheet extends ConsumerStatefulWidget {
  const CodexWorkspaceSheet({super.key});

  @override
  ConsumerState<CodexWorkspaceSheet> createState() => _CodexWorkspaceSheetState();
}

class _CodexWorkspaceSheetState extends AgentHistoryState<CodexWorkspaceSheet> {
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _pick(Iterable<String> paths) {
    unawaited(ref.read(codexWorkspaceProvider.notifier).select(paths));
    Navigator.of(context).pop();
  }

  Future<void> _browse() async {
    final host = ref.read(activeHostProvider);
    final cwd = await showDirectoryPicker(context);
    if (!mounted ||
        cwd == null ||
        ref.read(activeHostProvider) != host ||
        ref.read(activeAgentBackendProvider) != 'codex') {
      return;
    }
    final rows = ref.read(agentSessionRowsProvider(null));
    final known = codexFolders(rows.map((row) => row.session))[agentFolderKey(cwd)];
    _pick(known?.paths ?? [cwd]);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final list = watchHistory(null);
    final controller = ref.read(agentSessionsProvider(null).notifier);
    final rows = ref.watch(agentSessionRowsProvider(null));
    final choice = ref.watch(codexWorkspaceProvider).asData?.value;
    final selected = choice?.firstOrNull;
    final selectedKey = agentFolderKey(selected);
    final folders = codexFolders(rows.map((row) => row.session));
    if (selected != null) {
      // A newly picked folder may not have a first conversation yet.
      folders.putIfAbsent(selectedKey, () => CodexFolder()..paths.add(selected));
    }
    final query = _search.text.trim().toLowerCase().replaceAll(r'\', '/');
    final matches = folders.values.where((f) => f.cwd.toLowerCase().replaceAll(r'\', '/').contains(query)).toList();
    const margin = EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 12);

    Widget row(CodexFolder? folder) {
      final cwd = folder?.cwd;
      final checked = selectedKey == agentFolderKey(cwd);
      return Semantics(
        selected: checked,
        child: ListPageRow(
          icon: cwd == null ? AppIcons.conversations : AppIcons.workspace,
          title: folderLabel(cwd) ?? l10n.remoteWorkspaceAllChats,
          subtitle: cwd,
          subtitleMaxLines: 2,
          meta: list.confirmed ? '${folder?.count ?? rows.length}' : null,
          trailing: RowCheck(visible: checked),
          onTap: choice == null ? null : () => _pick(folder?.paths ?? const <String>{}),
        ),
      );
    }

    return SafeArea(
      top: false,
      minimum: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.8,
        child: CustomScrollView(
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          slivers: [
            SliverList.list(
              children: [
                SheetTitleBar(
                  'Codex · ${l10n.remoteWorkspace}',
                  actions: [
                    if (ref.watch(agentBackendsConnectionProvider)?.hasDsh == true)
                      SheetIconButton(
                        icon: AppIcons.folderOpen,
                        tooltip: l10n.remoteDirectoryPickerTitle,
                        onPressed: choice == null || !controller.canRefresh ? null : _browse,
                      ),
                  ],
                ),
                Padding(
                  padding: margin,
                  child: SearchCapsule(
                    controller: _search,
                    hint: MaterialLocalizations.of(context).searchFieldLabel,
                    onChanged: (_) => setState(() {}),
                    onClear: () => setState(_search.clear),
                  ),
                ),
                if (query.isEmpty) SheetGroup(margin: margin, children: [row(null)]),
                if (list.failed)
                  AgentHistoryFailure(sessions: controller, retained: list.loaded)
                else if (!list.confirmed)
                  const LinearProgressIndicator()
                else if (matches.isEmpty)
                  EmptyView(
                    compact: true,
                    icon: query.isEmpty ? AppIcons.folderOpen : AppIcons.noResults,
                    title: query.isEmpty ? l10n.agentBackendHistoryEmpty : l10n.botsNoResults,
                  ),
              ],
            ),
            SliverPadding(
              padding: margin,
              sliver: SliverList.builder(itemCount: matches.length, itemBuilder: (_, index) => row(matches[index])),
            ),
          ],
        ),
      ),
    );
  }
}
