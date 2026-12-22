import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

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

  @override
  Widget build(BuildContext context) {
    final s = context.watch<Store>();
    final root = s.thread?.firstOrNull;
    final replies = [...?s.thread?.skip(1).where((m) => !m.deleted)];
    final channel = root == null ? null : s.channelById(root.channelId);
    final wide = widget.wide;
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
            child: root == null
                ? const Center(child: CircularProgressIndicator())
                : ListView(
                    // Reversed, so the newest reply is in view and stays there.
                    reverse: true,
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    children: [
                      for (final m in replies.reversed)
                        MessageTile(m, key: ValueKey(m.id), inThread: true),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                        child: Row(
                          spacing: 10,
                          children: [
                            Text('답글 ${replies.length}개'),
                            const Expanded(child: Divider()),
                          ],
                        ),
                      ),
                      MessageTile(root, key: ValueKey(root.id), inThread: true),
                    ],
                  ),
          ),
          if (root != null && !root.deleted)
            Composer(
              key: _composer,
              channelId: root.channelId,
              parentId: root.id,
              hint: '답글 남기기',
            ),
        ],
      ),
    );
  }
}
