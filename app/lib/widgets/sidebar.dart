import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../models.dart';
import '../store.dart';
import 'ai.dart';
import 'common.dart';
import 'dialogs.dart';
import 'later.dart';

class Sidebar extends StatelessWidget {
  const Sidebar({super.key});

  @override
  Widget build(BuildContext context) {
    final s = context.watch<Store>();
    final starred = [...s.channels.where((c) => c.starred)];
    final rooms = [...s.channels.where((c) => !c.starred && !c.isDm)];
    final dms = [...s.channels.where((c) => !c.starred && c.isDm)];
    Widget feed(FeedKind kind, IconData icon, String label) => _Row(
      icon: Icon(icon, size: 18),
      label: label,
      selected: s.feed?.kind == kind,
      onTap: () => s.openFeed(kind),
    );
    return Material(
      color: Theme.of(context).colorScheme.surfaceContainerLow,
      child: ListView(
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 8),
        children: [
          feed(FeedKind.threads, Icons.forum_outlined, '스레드'),
          feed(FeedKind.mentions, Icons.alternate_email, '나를 멘션'),
          feed(FeedKind.saved, Icons.bookmark_border, '저장한 메시지'),
          _Row(
            icon: const Icon(Icons.schedule, size: 18),
            label: '예약 및 리마인더',
            selected: false,
            onTap: () => showLater(context),
          ),
          if (s.aiOn)
            _Row(
              icon: const Icon(Icons.auto_awesome_outlined, size: 18),
              label: 'AI에게 묻기',
              selected: s.feed?.kind == FeedKind.answer,
              onTap: () => showAsk(context),
            ),
          if (starred.isNotEmpty) const _Heading('즐겨찾기'),
          for (final c in starred) _ChannelRow(c),
          _Heading(
            '채널',
            actions: [
              IconButton(
                tooltip: '채널 둘러보기',
                iconSize: 18,
                onPressed: () => showChannelBrowser(context),
                icon: const Icon(Icons.travel_explore),
              ),
              IconButton(
                tooltip: '채널 만들기',
                iconSize: 18,
                onPressed: () => showChannelEditor(context),
                icon: const Icon(Icons.add),
              ),
            ],
          ),
          for (final c in rooms) _ChannelRow(c),
          _Heading(
            '다이렉트 메시지',
            actions: [
              IconButton(
                tooltip: '새 메시지',
                iconSize: 18,
                onPressed: () => showNewDm(context),
                icon: const Icon(Icons.add),
              ),
            ],
          ),
          for (final c in dms) _ChannelRow(c),
        ],
      ),
    );
  }
}

class _Heading extends StatelessWidget {
  const _Heading(this.text, {this.actions = const []});
  final String text;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(left: 10, top: 12),
    child: SizedBox(
      height: 32,
      child: Row(
        children: [
          Expanded(
            child: Text(
              text,
              style: Theme.of(context).textTheme.labelMedium
                  ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
            ),
          ),
          ...actions,
        ],
      ),
    ),
  );
}

class _ChannelRow extends StatelessWidget {
  const _ChannelRow(this.channel);
  final Channel channel;

  @override
  Widget build(BuildContext context) {
    final s = context.watch<Store>();
    final others = s.dmOthers(channel);
    final Widget icon = !channel.isDm
        ? Icon(channelIcon(channel), size: 18)
        : others.length > 1
        ? const Icon(Icons.group_outlined, size: 18)
        : Avatar(others.firstOrNull ?? s.me!.id, size: 20, presence: true);
    return _Row(
      icon: icon,
      label: s.titleOf(channel),
      trailing: others.length == 1 ? s.members[others.first]?.statusEmoji : null,
      selected: s.channelId == channel.id,
      unread: !channel.muted && (channel.unread > 0 || channel.mentions > 0),
      muted: channel.muted,
      inCall: channel.callUserIds.isNotEmpty,
      badge: channel.badge,
      onTap: () => s.openChannel(channel.id),
    );
  }
}

class _Row extends StatelessWidget {
  const _Row({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.trailing,
    this.unread = false,
    this.muted = false,
    this.inCall = false,
    this.badge = 0,
  });
  final Widget icon;
  final String label;
  final String? trailing;
  final bool selected, unread, muted, inCall;
  final int badge;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = selected
        ? scheme.onPrimaryContainer
        : scheme.onSurface.withValues(alpha: muted ? .5 : 1);
    return Material(
      color: selected ? scheme.primaryContainer : Colors.transparent,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          child: Row(
            children: [
              SizedBox(width: 22, child: Center(child: icon)),
              const SizedBox(width: 8),
              Expanded(
                child: Row(
                  children: [
                    Flexible(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: color,
                          fontWeight: unread ? FontWeight.w800 : FontWeight.w400,
                        ),
                      ),
                    ),
                    if (trailing != null && trailing!.isNotEmpty) Text(' $trailing'),
                  ],
                ),
              ),
              if (inCall)
                Tooltip(
                  message: '통화 중',
                  child: Icon(Icons.call, size: 15, color: scheme.primary),
                ),
              if (muted) Icon(Icons.notifications_off_outlined, size: 15, color: color),
              if (badge > 0)
                Badge(
                  backgroundColor: scheme.tertiary,
                  textColor: scheme.onTertiary,
                  label: Text(badge > 99 ? '99+' : '$badge'),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
