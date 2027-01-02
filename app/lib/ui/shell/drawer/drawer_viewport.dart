import 'package:flutter/widgets.dart';

import '../../../state/draft_store.dart' show ChatDraftOwner;
import '../../../state/drawer_view_state.dart' show DrawerFilter;

/// The scroll position belongs to the visible conversation list. A new
/// projection, reconnect or reorder within that list keeps the viewport.
class DrawerViewport extends StatefulWidget {
  DrawerViewport({
    required ChatDraftOwner owner,
    String? backend,
    String? workspaceId,
    String? directory,
    bool? projectTree,
    DrawerFilter? filter,
    required this.child,
  }) : super(key: _ViewportKey((owner, backend, workspaceId, directory, projectTree, filter)));

  final Widget child;

  @override
  State<DrawerViewport> createState() => _DrawerViewportState();
}

class _DrawerViewportState extends State<DrawerViewport> {
  // A shell's PageStorageKey must not restore the previous workspace's
  // offset, including when returning from a different workspace.
  final _storage = PageStorageBucket();

  @override
  Widget build(BuildContext context) => PageStorage(bucket: _storage, child: widget.child);
}

class _ViewportKey extends ValueKey<Record> {
  const _ViewportKey(super.value);

  @override
  String toString() => '[DrawerViewport]';
}
