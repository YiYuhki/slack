import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../format.dart';
import '../models.dart';
import '../store.dart';
import 'common.dart';
import 'composer.dart';
import 'dialogs.dart';
import 'message_tile.dart';

class Conversation extends StatelessWidget {
  const Conversation({super.key, required this.channel, required this.wide});
  final Channel channel;
  final bool wide;

  @override
  Widget build(BuildContext context) {
    final s = context.watch<Store>();
    final c = channel;
    final title = s.titleOf(c);
    return Column(
      children: [
        PaneHeader(
          onBack: wide ? null : s.goHome,
          title: Text(c.isDm ? title : '${c.isPrivate ? '🔒' : '#'} $title'),
          subtitle: c.topic,
          actions: [
            IconButton(
              tooltip: c.starred ? '즐겨찾기 해제' : '즐겨찾기',
              onPressed: () => s.attempt(() => s.toggleStar(c)),
              icon: Icon(
                c.starred ? Icons.star : Icons.star_border,
                color: c.starred ? Theme.of(context).colorScheme.tertiary : null,
              ),
            ),
            IconButton(
              tooltip: '멤버',
              onPressed: () => showChannelMembers(context, c),
              icon: const Icon(Icons.people_outline),
            ),
            PopupMenuButton<VoidCallback>(
              tooltip: '더보기',
              onSelected: (run) => run(),
              itemBuilder: (_) => [
                PopupMenuItem(
                  value: () => s.openFeed(FeedKind.pins),
                  child: const Text('고정된 메시지'),
                ),
                if (!c.isDm)
                  PopupMenuItem(
                    value: () => showChannelEditor(context, c),
                    child: const Text('채널 정보 수정'),
                  ),
                if (!c.isDm && !c.isDefault)
                  PopupMenuItem(
                    value: () async {
                      if (await confirm(context, '#$title 채널에서 나갈까요?', '나가기')) {
                        s.attempt(() => s.leaveChannel(c));
                      }
                    },
                    child: const Text('채널 나가기'),
                  ),
              ],
            ),
          ],
        ),
        Expanded(child: _Messages(channel: c)),
        Composer(channelId: c.id, hint: '${c.isDm ? title : '#$title'}에 메시지 보내기'),
      ],
    );
  }
}

class _Messages extends StatelessWidget {
  const _Messages({required this.channel});
  final Channel channel;

  @override
  Widget build(BuildContext context) {
    final s = context.watch<Store>();
    final h = s.history(channel.id);
    if (!h.loaded) return const Center(child: CircularProgressIndicator());
    // Deleted messages remain only as the root of a thread.
    final items = [...h.items.where((m) => !m.deleted || m.replyCount > 0)];
    final unreadFrom = s.unreadFrom;
    final firstUnread = unreadFrom == null
        ? null
        : items
              .where((m) => m.createdAt.isAfter(unreadFrom) && !s.isMe(m.userId))
              .firstOrNull
              ?.id;
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (n) {
        // Also fires on first layout, so a short first page keeps loading until it fills.
        if (n.metrics.extentAfter < 400) s.loadOlder(channel.id);
        return false;
      },
      child: NotificationListener<ScrollUpdateNotification>(
        onNotification: (n) {
          if (n.metrics.extentAfter < 400) s.loadOlder(channel.id);
          return false;
        },
        child: ListView.builder(
          reverse: true,
          padding: const EdgeInsets.only(top: 40, bottom: 8),
          itemCount: items.length + 1,
          findChildIndexCallback: (key) {
            final id = (key as ValueKey<String>).value;
            final i = items.indexWhere((m) => m.id == id);
            return i < 0 ? null : items.length - 1 - i;
          },
          itemBuilder: (context, i) {
            if (i == items.length) return _Start(channel, complete: h.complete);
            final index = items.length - 1 - i;
            final m = items[index];
            final prev = index > 0 ? items[index - 1] : null;
            final newDay = prev == null || !sameDay(prev.createdAt, m.createdAt);
            final compact =
                !newDay &&
                m.id != firstUnread &&
                !prev.deleted &&
                prev.userId == m.userId &&
                m.parentId == null &&
                m.createdAt.difference(prev.createdAt).inMinutes < 5;
            return Column(
              key: ValueKey(m.id),
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (newDay) _Line(dayLabel(m.createdAt)),
                if (m.id == firstUnread) const _Line('새 메시지', highlight: true),
                MessageTile(m, compact: compact),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _Start extends StatelessWidget {
  const _Start(this.channel, {required this.complete});
  final Channel channel;
  final bool complete;

  @override
  Widget build(BuildContext context) {
    if (!complete) {
      return const Padding(
        padding: EdgeInsets.all(16),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    final title = context.read<Store>().titleOf(channel);
    final t = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 24, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(channel.isDm ? title : '# $title', style: t.headlineSmall),
          Text('대화가 여기서 시작됩니다.', style: t.bodyMedium),
        ],
      ),
    );
  }
}

class _Line extends StatelessWidget {
  const _Line(this.label, {this.highlight = false});
  final String label;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final color = highlight ? t.colorScheme.tertiary : null;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        spacing: 12,
        children: [
          Expanded(child: Divider(color: color)),
          Text(label, style: t.textTheme.labelMedium?.copyWith(color: color)),
          if (!highlight) const Expanded(child: Divider()),
        ],
      ),
    );
  }
}
