import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/app_notes.dart';
import '../../state/chat_state.dart';
import 'dsh_ui/dsh_ui.dart' show dshUiReplyChip;
import 'queued_message_bar.dart';

/// Only a host-confirmed inbox entry can be steered or removed. Keep local
/// drafts, failed sends and engine notices in their existing transcript rows.
class DshQueuedMessages extends ConsumerWidget {
  const DshQueuedMessages({super.key, required this.sessionId});

  final String sessionId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final provider = chatProvider(sessionId);
    final (pending, running, ready) = ref.watch(provider.select((s) => (s.pending, s.running, s.controlReady)));
    final items = pending.where(
      (p) => !p.isAutomatic && !p.failed && p.inboxId != null && p.slot == InboxSlot.nextTurn,
    );
    if (items.isEmpty) return const SizedBox.shrink();
    final chat = ref.read(provider.notifier);
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 112),
      child: SingleChildScrollView(
        primary: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final p in items)
              Padding(
                key: ValueKey((sessionId, p.inboxId)),
                padding: const EdgeInsets.only(bottom: 6),
                child: QueuedMessageBar(
                  text: dshUiReplyChip(p.text) ?? withoutAppNotes(p.text),
                  imageCount: p.attachments.where((a) => a.isImage).length,
                  onSteer: ready && running ? () => chat.steerQueued(p) : null,
                  onDelete: ready ? () => chat.withdrawQueued(p) : null,
                  disabledReason: ready ? context.l10n.chatUnsent : context.l10n.stateChatSynchronizing,
                ),
              ),
          ],
        ),
      ),
    );
  }
}
