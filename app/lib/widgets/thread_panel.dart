import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../models.dart';
import '../store.dart';
import 'ai.dart';
import 'common.dart';
import 'composer.dart';
import 'file_drop.dart';
import 'message_tile.dart';

class ThreadPanel extends StatefulWidget {
  const ThreadPanel({super.key, required this.wide});
  final bool wide;

  @override
  State<ThreadPanel> createState() => _ThreadPanelState();
}

class _ThreadPanelState extends State<ThreadPanel> {
  final _composer = GlobalKey<ComposerState>();

  /// Reply the view starts at after jumping to it; null when it sticks to the end.
  String? _anchor, _jumpedTo;

  /// Decided once per jump, or every new reply would move what is being read.
  void _follow(String? message, List<Message> replies) {
    if (message == _jumpedTo) return;
    final at = replies.indexWhere((m) => m.id == message);
    if (at < 0) return;
    _jumpedTo = message;
    // Close to the end it is in view anyway.
    _anchor = replies.length - at < 5 ? null : message;
  }

  @override
  Widget build(BuildContext context) {
    final s = context.watch<Store>();
    final root = s.thread?.firstOrNull;
    final replies = [...?s.thread?.skip(1).where((m) => !m.deleted)];
    final channel = root == null ? null : s.channelById(root.channelId);
    final wide = widget.wide;
    _follow(s.highlighted, replies);
    final at = replies.indexWhere((m) => m.id == _anchor);
    final newer = at < 0 ? 0 : replies.length - 1 - at;
    const centre = ValueKey('centre');
    Widget reply(int fromEnd) {
      final m = replies[replies.length - 1 - fromEnd];
      return MessageTile(m, key: ValueKey(m.id), inThread: true);
    }

    return FileDrop(
      onFiles: (files) => _composer.currentState?.addFiles(files),
      child: Column(
        children: [
          PaneHeader(
            title: const Text('스레드'),
            subtitle: channel == null
                ? null
                : '${channel.isDm ? '' : '#'}${s.titleOf(channel)}',
            onBack: wide ? null : s.closeThread,
            actions: [
              if (s.aiOn && replies.isNotEmpty)
                PopupMenuButton<void Function(BuildContext, AiRange)>(
                  tooltip: 'AI',
                  icon: const Icon(Icons.auto_awesome_outlined),
                  onSelected: (show) =>
                      show(context, AiRange(root!.channelId, thread: root.id)),
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: showSummary, child: Text('스레드 요약')),
                    PopupMenuItem(value: showTasks, child: Text('할 일 찾기')),
                  ],
                ),
              if (wide)
                IconButton(
                  tooltip: '닫기',
                  onPressed: s.closeThread,
                  icon: const Icon(Icons.close),
                ),
            ],
          ),
          Expanded(
            child: AboveComposer(
              composer: root == null || root.deleted
                  ? null
                  : Composer(
                      key: _composer,
                      channelId: root.channelId,
                      parentId: root.id,
                      hint: '답글 남기기',
                    ),
              child: root == null
                  ? const Center(child: CircularProgressIndicator())
                  : CustomScrollView(
                      key: ValueKey(_anchor),
                      // Reversed, so the newest reply is in view and stays there.
                      reverse: true,
                      center: centre,
                      anchor: at < 0 ? 0 : .3,
                      slivers: [
                        SliverList.builder(
                          itemCount: newer,
                          itemBuilder: (_, i) => reply(newer - 1 - i),
                        ),
                        SliverPadding(
                          key: centre,
                          padding: EdgeInsets.only(bottom: at < 0 ? 8 : 0),
                          sliver: SliverList.builder(
                            itemCount: replies.length - newer,
                            itemBuilder: (_, i) => reply(newer + i),
                          ),
                        ),
                        SliverList.list(
                          children: [
                            if (!s.threadComplete)
                              TextButton(
                                onPressed: s.loadOlderReplies,
                                child: const Text('이전 답글 보기'),
                              ),
                            Padding(
                              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                              child: Row(
                                spacing: 10,
                                children: [
                                  Text('답글 ${root.replyCount}개'),
                                  const Expanded(child: Divider()),
                                ],
                              ),
                            ),
                            MessageTile(root, key: ValueKey(root.id), inThread: true),
                            const SizedBox(height: 8),
                          ],
                        ),
                      ],
                    ),
            ),
          ),
        ],
      ),
    );
  }
}
