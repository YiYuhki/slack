import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models.dart';
import '../store.dart';
import '../theme.dart';

/// Closes the dialog or screen that [context] is in, unless that has happened already: an answer
/// may come in just after it was dismissed, and a plain pop would then close what is below.
void close<T>(BuildContext context, [T? result]) {
  final route = ModalRoute.of(context);
  if (route == null || !route.isActive) return;
  if (route.isCurrent) return Navigator.pop(context, result);
  Navigator.of(context).removeRoute(route, result);
}

class Avatar extends StatelessWidget {
  const Avatar(this.userId, {super.key, this.size = 36, this.presence = false});
  final String userId;
  final double size;
  final bool presence;

  @override
  Widget build(BuildContext context) {
    final m = context.select<Store, Member?>((s) => s.members[userId]);
    final online = context.select<Store, bool>((s) => s.members[userId]?.online ?? false);
    final name = m?.name ?? '?';
    final scheme = Theme.of(context).colorScheme;
    final initial = Container(
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: avatarColor(m?.color ?? 7),
        shape: BoxShape.circle,
      ),
      child: Text(
        name.characters.first.toUpperCase(),
        style: TextStyle(
          color: Colors.white,
          fontSize: size * .44,
          height: 1,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
    return SizedBox.square(
      dimension: size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          m?.avatarFile == null
              ? initial
              : ClipOval(
                  child: ServerImage(m!.avatarFile!, size: size, placeholder: initial),
                ),
          if (presence)
            Positioned(
              right: -2,
              bottom: -2,
              child: Container(
                width: size * .4,
                height: size * .4,
                decoration: BoxDecoration(
                  color: online ? const Color(0xFF3FA66B) : scheme.outline,
                  shape: BoxShape.circle,
                  border: Border.all(color: scheme.surfaceContainerLow, width: 2),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Title bar of a pane; shows a back button when the pane covers the whole screen.
class PaneHeader extends StatelessWidget {
  const PaneHeader({
    super.key,
    required this.title,
    this.subtitle,
    this.onBack,
    this.actions = const [],
  });
  final Widget title;
  final String? subtitle;
  final VoidCallback? onBack;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Container(
      height: 56,
      padding: EdgeInsets.only(left: onBack == null ? 16 : 4, right: 8),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: t.colorScheme.outlineVariant)),
      ),
      child: Row(
        children: [
          if (onBack != null)
            IconButton(
              tooltip: '뒤로',
              onPressed: onBack,
              icon: const Icon(Icons.arrow_back),
            ),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                DefaultTextStyle.merge(
                  style: t.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  child: title,
                ),
                if (subtitle != null && subtitle!.isNotEmpty)
                  Text(
                    subtitle!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: t.textTheme.bodySmall,
                  ),
              ],
            ),
          ),
          ...actions,
        ],
      ),
    );
  }
}

/// Opens an address from a message, which may be malformed or have nothing to open it.
Future<void> openLink(String address, {String? window}) async {
  final uri = Uri.tryParse(address);
  if (uri == null || !uri.isScheme('http') && !uri.isScheme('https')) return;
  try {
    await launchUrl(uri, mode: LaunchMode.externalApplication, webOnlyWindowName: window);
  } catch (e) {
    debugPrint('open $uri: $e');
  }
}

IconData channelIcon(Channel c) => c.isPrivate ? Icons.lock_outline : Icons.tag;

/// A small square image stored on the server.
class ServerImage extends StatelessWidget {
  const ServerImage(
    this.fileId, {
    super.key,
    required this.size,
    this.placeholder = const SizedBox(),
    this.fit = BoxFit.cover,
  });
  final String fileId;
  final double size;
  final Widget placeholder;
  final BoxFit fit;

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List>(
    future: context.read<Store>().file(fileId),
    builder: (_, snap) => !snap.hasData
        ? SizedBox.square(dimension: size, child: placeholder)
        : Image.memory(
            snap.data!,
            width: size,
            height: size,
            fit: fit,
            // Decoded no larger than needed (twice the size leaves room for cropping).
            cacheHeight: (size * 2 * MediaQuery.devicePixelRatioOf(context)).round(),
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => placeholder,
          ),
  );
}

/// An emoji character, or the picture behind a custom `:name:`.
class EmojiView extends StatelessWidget {
  const EmojiView(this.emoji, {super.key, this.size = 16});
  final String emoji;
  final double size;

  @override
  Widget build(BuildContext context) {
    final file = emoji.startsWith(':')
        ? context.select<Store, String?>((s) => s.emoji[emoji.replaceAll(':', '')])
        : null;
    return file == null
        ? Text(emoji, style: TextStyle(fontSize: size))
        : ServerImage(file, size: size * 1.25, fit: BoxFit.contain);
  }
}
