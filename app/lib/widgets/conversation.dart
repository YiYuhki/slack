import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../format.dart';
import '../models.dart';
import '../store.dart';
import 'admin.dart';
import 'ai.dart';
import 'common.dart';
import 'composer.dart';
import 'dialogs.dart';
import 'docs.dart';
import 'file_drop.dart';
import 'message_tile.dart';

class Conversation extends StatefulWidget {
  const Conversation({super.key, required this.channel, required this.wide});
  final Channel channel;
  final bool wide;

  @override
  State<Conversation> createState() => _ConversationState();
}

class _ConversationState extends State<Conversation> {
  final _composer = GlobalKey<ComposerState>();

  @override
  Widget build(BuildContext context) {
    final s = context.watch<Store>();
    final c = widget.channel;
    final title = s.titleOf(c);
    final callers = c.callUserIds;
    final inThisCall = s.call.channel?.id == c.id;
    return FileDrop(
      onFiles: (files) => _composer.currentState?.addFiles(files),
      child: Column(
        children: [
          PaneHeader(
            onBack: widget.wide ? null : s.goHome,
            title: Text(c.isDm ? title : '${c.isPrivate ? '🔒' : '#'} $title'),
            subtitle: c.topic,
            actions: [
              if (s.config.calls && !inThisCall)
                IconButton(
                  tooltip: callers.isEmpty ? '통화 시작' : '통화 참여',
                  onPressed: () => s.call.join(c),
                  icon: const Icon(Icons.call_outlined),
                ),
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
              IconButton(
                tooltip: '문서',
                onPressed: () => showDocs(context, c),
                icon: const Icon(Icons.article_outlined),
              ),
              PopupMenuButton<VoidCallback>(
                tooltip: '더보기',
                onSelected: (run) => run(),
                itemBuilder: (_) => [
                  for (final (level, label) in [
                    ('all', '모든 메시지 알림'),
                    if (!c.isDm) ('mentions', '멘션만 알림'),
                    ('none', '알림 끄기'),
                  ])
                    CheckedPopupMenuItem(
                      // A direct message always counts as a mention.
                      checked:
                          c.notify == level ||
                          c.isDm && level == 'all' && c.notify == 'mentions',
                      value: () => s.attempt(() => s.setNotify(c, level)),
                      child: Text(label),
                    ),
                  const PopupMenuDivider(),
                  if (s.aiOn) ...[
                    PopupMenuItem(
                      value: () => showSummary(context, AiRange(c.id)),
                      child: const Text('✨ 최근 대화 요약'),
                    ),
                    PopupMenuItem(
                      value: () => showTasks(context, AiRange(c.id)),
                      child: const Text('✨ 할 일 찾기'),
                    ),
                  ],
                  PopupMenuItem(
                    value: () => s.openFeed(FeedKind.pins),
                    child: const Text('고정된 메시지'),
                  ),
                  if (!c.isDm)
                    PopupMenuItem(
                      value: () => showWebhooks(context, c),
                      child: const Text('연동 (웹훅)'),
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
          if (callers.isNotEmpty && !inThisCall && s.config.calls) _OngoingCall(c),
          Expanded(
            child: AboveComposer(
              composer: Composer(
                key: _composer,
                channelId: c.id,
                hint: '${c.isDm ? title : '#$title'}에 메시지 보내기',
              ),
              child: _Messages(channel: c),
            ),
          ),
        ],
      ),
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
    Widget tile(int index) {
      final m = items[index];
      final prev = index > 0 ? items[index - 1] : null;
      final newDay = prev == null || !sameDay(prev.createdAt, m.createdAt);
      final compact =
          !newDay &&
          m.id != firstUnread &&
          !prev.deleted &&
          prev.userId == m.userId &&
          prev.botName == m.botName &&
          m.parentId == null &&
          m.createdAt.difference(prev.createdAt).inMinutes < 5;
      return Column(
        key: ValueKey(m.id),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (newDay) _Line(dayLabel(m.createdAt)),
          if (m.id == firstUnread)
            _Line(
              '새 메시지',
              highlight: true,
              action: !s.aiOn
                  ? null
                  : TextButton(
                      onPressed: () =>
                          showSummary(context, AiRange(channel.id, after: unreadFrom)),
                      child: const Text('✨ 요약'),
                    ),
            ),
          MessageTile(m, compact: compact),
        ],
      );
    }

    // The scroll view grows upwards from its centre: older messages above it, and below it
    // whatever is newer than the message jumped to. Neither moves what is being read.
    final at = h.anchor == null ? -1 : items.indexWhere((m) => m.id == h.anchor);
    final split = at < 0 ? items.length : at + 1;
    const centre = ValueKey('centre');
    bool load(ScrollMetrics metrics) {
      if (metrics.extentAfter < 400) s.loadOlder(channel.id);
      if (metrics.extentBefore < 400) s.loadNewer(channel.id);
      return false;
    }

    return Stack(
      children: [
        // Metrics also change on first layout, so a short first page loads until it fills.
        NotificationListener<ScrollMetricsNotification>(
          onNotification: (n) => load(n.metrics),
          child: NotificationListener<ScrollUpdateNotification>(
            onNotification: (n) => load(n.metrics),
            child: CustomScrollView(
              key: ValueKey(h.anchor),
              reverse: true,
              center: centre,
              anchor: at < 0 ? 0 : .3,
              slivers: [
                SliverList.builder(
                  itemCount: items.length - split,
                  itemBuilder: (_, i) => tile(split + i),
                ),
                SliverPadding(
                  key: centre,
                  padding: EdgeInsets.only(bottom: at < 0 ? 8 : 0),
                  sliver: SliverList.builder(
                    itemCount: split,
                    findChildIndexCallback: (key) {
                      final id = (key as ValueKey<String>).value;
                      final i = items.indexWhere((m) => m.id == id);
                      return i < 0 || i >= split ? null : split - 1 - i;
                    },
                    itemBuilder: (_, i) => tile(split - 1 - i),
                  ),
                ),
                SliverToBoxAdapter(child: _Start(channel, complete: h.atStart)),
              ],
            ),
          ),
        ),
        if (h.anchor != null)
          Positioned(
            bottom: 12,
            left: 0,
            right: 0,
            child: Center(
              child: FilledButton.icon(
                onPressed: () => s.showLatest(channel.id),
                icon: const Icon(Icons.arrow_downward, size: 16),
                label: const Text('최신 메시지로'),
              ),
            ),
          ),
      ],
    );
  }
}

class _OngoingCall extends StatelessWidget {
  const _OngoingCall(this.channel);
  final Channel channel;

  @override
  Widget build(BuildContext context) {
    final s = context.read<Store>();
    final scheme = Theme.of(context).colorScheme;
    return Container(
      color: scheme.primaryContainer,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Row(
        spacing: 10,
        children: [
          Icon(Icons.call, size: 18, color: scheme.primary),
          Expanded(
            child: Text(
              '통화 중: ${channel.callUserIds.map(s.nameOf).join(', ')}',
              overflow: TextOverflow.ellipsis,
            ),
          ),
          FilledButton(onPressed: () => s.call.join(channel), child: const Text('참여')),
        ],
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
      // Not a spinner: this exists, out of sight, for as long as the channel is open, and
      // animating it would keep the processor busy all that time.
      return const Padding(
        padding: EdgeInsets.all(16),
        child: Center(child: Text('이전 메시지를 불러오는 중…')),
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
  const _Line(this.label, {this.highlight = false, this.action});
  final String label;
  final bool highlight;
  final Widget? action;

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
          ?action,
          if (!highlight) const Expanded(child: Divider()),
        ],
      ),
    );
  }
}
