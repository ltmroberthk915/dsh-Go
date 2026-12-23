import 'dart:async';
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../state/agent_backend_state.dart';
import '../../../state/hosts_state.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../dsh_ui/dsh_ui_blocks.dart' show ViewerPicture;
import '../media/media_viewer.dart' show openPictureViewer;

// The cached transcript can mount before the Host has registered its image
// references. Only the attached conversation owns a usable image endpoint.
final _imageReady = Provider.autoDispose.family<bool, (HostRef, String)>((ref, scope) {
  final (host, session) = scope;
  if (ref.watch(activeHostProvider) != host || session.isEmpty) return false;
  final attached = ref.watch(agentChatProvider.select((v) => v.attached && v.session?.key == session));
  if (!attached || host.isLocal) return attached;
  final connection = ref.watch(agentBackendsConnectionProvider);
  return connection != null && connection.kind == host.kind && connection.hostId == host.id;
});

/// Retry a missing picture once per attachment, never on a text delta.
/// A completed image remains cached across reconnects to the same Host.
final agentImageProvider = FutureProvider.autoDispose.family<Uint8List?, (HostRef, String, String)>((ref, key) async {
  final (host, session, id) = key;
  final ready = ref.listen(_imageReady((host, session)), (_, next) => ref.invalidateSelf());
  if (!ready.read()) return null;
  final bytes = await ref.read(agentChatProvider.notifier).image(id);
  if (!ref.mounted || bytes == null || !ready.read()) return null;
  ready.close();
  // Keep recently viewed thumbnails during a quick scroll or reconnection.
  // After the grace period only mounted rows keep their bytes alive.
  final lease = ref.keepAlive();
  final expiry = Timer(const Duration(minutes: 1), lease.close);
  ref.onDispose(expiry.cancel);
  return Uint8List.fromList(bytes);
});

/// Opening a missing thumbnail can retry its read. Further taps share that
/// request. Never look up an old thumbnail against the new chat or Host.
Future<Uint8List?> readAgentImage(ProviderContainer container, (HostRef, String, String) key) {
  final provider = agentImageProvider(key);
  final current = container.read(provider);
  if (!current.isLoading && current.value == null && container.read(_imageReady((key.$1, key.$2)))) {
    return container.refresh(provider.future);
  }
  return container.read(provider.future);
}

/// A row of an agent message's pictures; a tap opens the app's viewer.
class AgentImageStrip extends ConsumerWidget {
  const AgentImageStrip({super.key, required this.images});

  final List<AgentImage> images;

  static const _height = 132.0;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final host = ref.watch(activeHostProvider);
    final session = ref.watch(agentChatProvider.select((v) => v.conversationKey)) ?? '';
    return SizedBox(
      height: _height,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: images.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) => _Thumb(
          host: host,
          session: session,
          image: images[index],
          onTap: () => unawaited(_open(context, ref, host, session, index)),
        ),
      ),
    );
  }

  Future<void> _open(BuildContext context, WidgetRef ref, HostRef host, String session, int index) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final selected = await readAgentImage(container, (host, session, images[index].id));
    if (selected == null ||
        !context.mounted ||
        ref.read(activeHostProvider) != host ||
        ref.read(agentChatProvider).conversationKey != session) {
      return;
    }
    final pictures = <ViewerPicture>[];
    var start = 0;
    for (final (i, image) in images.indexed) {
      final bytes = i == index ? selected : ref.read(agentImageProvider((host, session, image.id))).value;
      if (bytes == null) continue;
      if (i == index) start = pictures.length;
      pictures.add(
        ViewerPicture(image: MemoryImage(bytes), name: image.name ?? '${image.id}.png', bytes: () async => bytes),
      );
    }
    if (pictures.isEmpty) return;
    unawaited(openPictureViewer(context, pictures: pictures, index: start));
  }
}

class _Thumb extends ConsumerWidget {
  const _Thumb({required this.host, required this.session, required this.image, required this.onTap});

  final HostRef host;
  final String session;
  final AgentImage image;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final bytes = ref.watch(agentImageProvider((host, session, image.id)));
    final ratio = (image.width ?? 4) / (image.height ?? 3);
    final width = (AgentImageStrip._height * ratio).clamp(72.0, 240.0);
    return GestureDetector(
      onTap: onTap,
      child: ClipRSuperellipse(
        borderRadius: AppShape.radiusMd,
        child: Container(
          width: width,
          color: scheme.onSurface.withValues(alpha: 0.05),
          child: switch (bytes) {
            AsyncData(value: final data?) => Image.memory(data, fit: BoxFit.cover, gaplessPlayback: true),
            AsyncLoading() => const SizedBox.shrink(),
            _ => Center(child: Icon(AppIcons.imageBroken, color: DshColors.of(context).textTertiary)),
          },
        ),
      ),
    );
  }
}
