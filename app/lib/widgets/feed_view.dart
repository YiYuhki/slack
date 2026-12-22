import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../format.dart';
import '../store.dart';
import 'ai.dart';
import 'common.dart';
import 'message_body.dart';
import 'message_tile.dart';
import 'search.dart';

class FeedView extends StatelessWidget {
  const FeedView({super.key, required this.feed, required this.wide});
  final Feed feed;
  final bool wide;

  @override
  Widget build(BuildContext context) {
    final s = context.watch<Store>();
    final t = Theme.of(context);
    final items = feed.items?.where((m) => !m.deleted).toList();
    return Column(
      children: [
        PaneHeader(
          title: Text(feed.title),
          subtitle: feed.search == null ? null : describeSearch(s, feed.search!),
          onBack: wide ? null : s.goHome,
          actions: [
            if (s.aiOn && (feed.search?.text ?? '').isNotEmpty)
              TextButton.icon(
                onPressed: () => s.openAnswer(feed.search!.text),
                icon: const Icon(Icons.auto_awesome_outlined, size: 18),
                label: const Text('AI에게 묻기'),
              ),
          ],
        ),
        // A long answer scrolls by itself and leaves room for its sources.
        if (feed.kind == FeedKind.answer)
          Flexible(
            flex: items?.isEmpty ?? true ? 1 : 0,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * .45,
              ),
              child: SingleChildScrollView(child: AnswerCard(feed)),
            ),
          ),
        Expanded(
          child: feed.kind == FeedKind.answer && (items?.isEmpty ?? true)
              ? const SizedBox()
              : items == null
              ? const Center(child: CircularProgressIndicator())
              : items.isEmpty
              ? Center(child: Text(_empty(feed.kind)))
              : ListView.separated(
                  padding: const EdgeInsets.all(12),
                  itemCount: items.length + (feed.complete ? 0 : 1),
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (_, i) {
                    if (i == items.length) {
                      return Center(
                        child: TextButton(
                          onPressed: feed.loading ? null : () => s.loadOlderInFeed(feed),
                          child: const Text('이전 메시지 보기'),
                        ),
                      );
                    }
                    final m = items[i];
                    final c = s.channelById(m.channelId);
                    final where = c == null ? '' : '${c.isDm ? '' : '#'}${s.titleOf(c)}';
                    return Card.outlined(
                      margin: EdgeInsets.zero,
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: () => s.openFromFeed(m),
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            spacing: 12,
                            children: [
                              AuthorAvatar(m, size: 32),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      '${s.authorOf(m)} · $where · ${momentLabel(m.createdAt)}',
                                      style: t.textTheme.labelMedium,
                                    ),
                                    if (m.body.isNotEmpty) MessageBody(m.body),
                                    for (final f in m.files) Text('📎 ${f.name}'),
                                    if (m.replyCount > 0)
                                      Text(
                                        '답글 ${m.replyCount}개',
                                        style: TextStyle(color: t.colorScheme.primary),
                                      ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  static String _empty(FeedKind kind) => switch (kind) {
    FeedKind.threads => '참여한 스레드가 여기에 모입니다.',
    FeedKind.mentions => '나를 멘션한 메시지가 여기에 모입니다.',
    FeedKind.saved => '나중에 다시 볼 메시지를 저장해 두세요.',
    FeedKind.pins => '이 대화에 고정된 메시지가 없습니다.',
    FeedKind.search => '참여 중인 대화에서 일치하는 메시지를 찾지 못했습니다.',
    FeedKind.answer => '',
  };
}
