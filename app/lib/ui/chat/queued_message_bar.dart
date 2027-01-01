import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/l10n.dart';
import '../common/app_dialog.dart';
import '../common/brief_notice.dart';
import '../theme/app_icons.dart';

/// Key this by the host's queue item id, never by the text or list index.
class QueuedMessageBar extends StatefulWidget {
  const QueuedMessageBar({
    super.key,
    required this.text,
    required this.imageCount,
    required this.onSteer,
    required this.onDelete,
    this.disabledReason,
  });

  final String text;
  final int imageCount;
  final Future<bool> Function()? onSteer;
  final Future<bool> Function()? onDelete;
  final String? disabledReason;

  @override
  State<QueuedMessageBar> createState() => _QueuedMessageBarState();
}

class _QueuedMessageBarState extends State<QueuedMessageBar> {
  bool _busy = false;

  Future<void> _run(Future<bool> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    var ok = false;
    try {
      ok = await action();
    } on Exception {
      // Keep host and transport details out of the chat.
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        if (!ok) ScaffoldMessenger.maybeOf(context)?.showBriefNotice(context.l10n.commonFailedTryAgain);
      }
    }
  }

  Future<void> _more() async {
    final l = context.l10n;
    final text = widget.text;
    final copy = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        scrollable: true,
        title: Text(l.chatQueued),
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (widget.imageCount > 0) Text('${l.chatImage} × ${widget.imageCount}'),
            if (text.isNotEmpty) SelectableText(text),
            if (widget.onSteer == null || widget.onDelete == null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(widget.disabledReason ?? l.remoteUnavailable),
              ),
          ],
        ),
        actions: [
          if (text.isNotEmpty) TextButton(onPressed: () => Navigator.pop(dialog, true), child: Text(l.commonCopy)),
          TextButton(onPressed: () => Navigator.pop(dialog), child: Text(l.commonClose)),
        ],
      ),
    );
    if (copy != true || !mounted) return;
    try {
      await Clipboard.setData(ClipboardData(text: text));
      if (mounted) ScaffoldMessenger.maybeOf(context)?.showBriefNotice(l.commonCopied);
    } on PlatformException {
      if (mounted) ScaffoldMessenger.maybeOf(context)?.showBriefNotice(l.commonFailedTryAgain);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final scheme = Theme.of(context).colorScheme;
    final unavailable = widget.disabledReason ?? l.remoteUnavailable;
    final steer = widget.onSteer;
    final remove = widget.onDelete;
    return Material(
      color: scheme.surfaceContainerHigh,
      shape: StadiumBorder(side: BorderSide(color: scheme.outlineVariant)),
      child: Row(
        children: [
          const SizedBox(width: 12),
          if (_busy)
            SizedBox.square(
              dimension: 16,
              child: CircularProgressIndicator(strokeWidth: 2, semanticsLabel: l.chatQueued),
            )
          else
            Icon(AppIcons.queued, size: 16, color: scheme.onSurfaceVariant, semanticLabel: l.chatQueued),
          if (widget.imageCount > 0) ...[
            const SizedBox(width: 6),
            Icon(
              AppIcons.image,
              size: 16,
              color: scheme.primary,
              semanticLabel: '${l.chatImage} × ${widget.imageCount}',
            ),
          ],
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              widget.text.isNotEmpty
                  ? widget.text
                  : widget.imageCount > 0
                  ? l.chatImage
                  : l.chatFile,
              style: Theme.of(context).textTheme.bodyMedium,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Tooltip(
            message: steer == null ? '${l.chatSteer} · $unavailable' : l.chatSteerHint,
            child: TextButton(
              style: TextButton.styleFrom(
                minimumSize: const Size(48, 40),
                padding: const EdgeInsets.symmetric(horizontal: 8),
              ),
              onPressed: _busy || steer == null ? null : () => _run(steer),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 84),
                child: Text(l.chatSteer, maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
            ),
          ),
          IconButton(
            tooltip: remove == null ? '${l.commonDelete} · $unavailable' : l.commonDelete,
            icon: const Icon(AppIcons.delete, size: 18),
            onPressed: _busy || remove == null ? null : () => _run(remove),
          ),
          IconButton(tooltip: l.commonMore, icon: const Icon(AppIcons.more, size: 20), onPressed: _more),
        ],
      ),
    );
  }
}
