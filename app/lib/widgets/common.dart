import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../models.dart';
import '../store.dart';
import '../theme.dart';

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
    return SizedBox.square(
      dimension: size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Container(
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

IconData channelIcon(Channel c) => c.isPrivate ? Icons.lock_outline : Icons.tag;

const _emoji = [
  '👍', '👎', '👏', '🙏', '🙌', '💪', '👀', '✅', '❌', '❤️', '🔥', '🎉', //
  '😀', '😂', '🤣', '😊', '😍', '😎', '🤔', '😅', '😢', '😭', '😡', '😱', //
  '🥳', '😴', '🤯', '🤝', '👋', '🫡', '💯', '⭐', '✨', '⚡', '💡', '📌', //
  '🚀', '🐛', '🔧', '📝', '📅', '📈', '⏰', '☕', '🍕', '🍺', '🎂', '🎁', //
  '🌞', '🌧️', '🏠', '🚌', '🌴', '🤒', '🎧', '💻', '❓', '❗', '➕', '🆗',
];

Future<String?> pickEmoji(BuildContext context) => showDialog<String>(
  context: context,
  builder: (context) => Dialog(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 380),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Wrap(
          children: [
            for (final e in _emoji)
              InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () => Navigator.pop(context, e),
                child: SizedBox.square(
                  dimension: 44,
                  child: Center(child: Text(e, style: const TextStyle(fontSize: 22))),
                ),
              ),
          ],
        ),
      ),
    ),
  ),
);
