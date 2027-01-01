import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'hosts_state.dart';

/// Codex exposes working directories, not DSH workspace IDs. In particular
/// the old DSH selection says nothing about the first Codex selection.
class CodexWorkspaceController extends AsyncNotifier<List<String>> {
  static String keyFor(HostRef host) => 'codex_workspace.${host.kind.name}.${host.id}';

  @override
  Future<List<String>> build() async {
    final key = keyFor(ref.watch(activeHostProvider));
    try {
      return (await SharedPreferences.getInstance()).getStringList(key) ?? const [];
    } catch (_) {
      return const [];
    }
  }

  Future<void> select(Iterable<String> paths) async {
    final key = keyFor(ref.read(activeHostProvider));
    final selected = List<String>.unmodifiable(paths);
    state = AsyncData(selected);
    try {
      final prefs = await SharedPreferences.getInstance();
      selected.isEmpty ? await prefs.remove(key) : await prefs.setStringList(key, selected);
    } catch (_) {
      // The in-memory selection remains usable for this run.
    }
  }
}

final codexWorkspaceProvider = AsyncNotifierProvider<CodexWorkspaceController, List<String>>(
  CodexWorkspaceController.new,
);

/// Only for equality. Listing, opening and resuming use the original cwd.
String agentFolderKey(String? path) {
  var value = path ?? '';
  if (RegExp(r'^[a-zA-Z]:[/\\]|^[/\\]{2}').hasMatch(value)) {
    value = value.replaceAll(r'\', '/').toLowerCase();
    value = value.replaceFirst(RegExp(r'^//[?.]/unc/'), '//').replaceFirst(RegExp(r'^//[?.]/(?=[a-z]:/)'), '');
  }
  return value == '/' ? value : value.replaceAll(RegExp(r'/+$'), '');
}

class CodexFolder {
  final paths = <String>{};
  int count = 0;
  String get cwd => paths.first;
}

/// Input is newest first. Prefer the newest spelling of a Windows path.
/// The host may omit cwd on read-only history. It still belongs in All.
Map<String, CodexFolder> codexFolders(Iterable<AgentSessionSummary> sessions) {
  final folders = <String, CodexFolder>{};
  for (final session in sessions) {
    final cwd = session.cwd;
    if (cwd.trim().isEmpty || cwd == '~') continue;
    final key = agentFolderKey(cwd);
    final folder = folders.putIfAbsent(key, CodexFolder.new);
    folder.paths.add(cwd);
    folder.count++;
  }
  return folders;
}
