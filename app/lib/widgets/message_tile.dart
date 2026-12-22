import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../format.dart';
import '../models.dart';
import '../store.dart';
import 'ai.dart';
import 'common.dart';
import 'composer.dart';
import 'dialogs.dart';
import 'emoji_picker.dart';
import 'later.dart';
import 'message_body.dart';
import 'poll.dart';
import 'voice.dart';

class MessageTile extends StatefulWidget {
  const MessageTile(
    this.message, {
    super.key,
    this.compact = false,
    this.inThread = false,
  });
  final Message message;

  /// Hides avatar and name for follow-ups by the same person.
  final bool compact;
  final bool inThread;

  @override
  State<MessageTile> createState() => _MessageTileState();
}

typedef _Action = (IconData icon, String label, VoidCallback run);

class _MessageTileState extends State<MessageTile> {
  bool _hover = false, _editing = false;

  Message get m => widget.message;

  List<_Action> _actions(Store s) {
    final saved = s.savedIds.contains(m.id);
    void run(Future<void> Function() f) => s.attempt(f);
    return [
      (
        Icons.add_reaction_outlined,
        '반응 추가',
        () async {
          final emoji = await pickEmoji(context);
          if (emoji != null) run(() => s.react(m, emoji));
        },
      ),
      if (!widget.inThread)
        (Icons.reply, '스레드에 답글', () => s.openThread(m.parentId ?? m.id)),
      (
        saved ? Icons.bookmark : Icons.bookmark_border,
        saved ? '저장 취소' : '저장',
        () => run(() => s.toggleSaved(m)),
      ),
      (Icons.alarm_add, '나중에 알림', () => remindAbout(context, m)),
      (
        m.pinned ? Icons.push_pin : Icons.push_pin_outlined,
        m.pinned ? '고정 해제' : '채널에 고정',
        () => run(() => s.togglePin(m)),
      ),
      if (s.aiOn && m.body.isNotEmpty)
        (
          Icons.translate,
          s.translationOf(m) == null ? '번역' : '번역 숨기기',
          () => run(() => s.toggleTranslation(m)),
        ),
      (Icons.copy, '텍스트 복사', () => Clipboard.setData(ClipboardData(text: s.plain(m)))),
      if (s.isMine(m)) (Icons.edit_outlined, '편집', () => setState(() => _editing = true)),
      if (s.isMe(m.userId) || s.isAdmin)
        (
          Icons.delete_outline,
          '삭제',
          () async {
            if (await confirm(context, '이 메시지를 삭제할까요?', '삭제')) {
              run(() => s.deleteMessage(m));
            }
          },
        ),
    ];
  }

  void _openSheet(Store s) => showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    builder: (sheet) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final (icon, label, run) in _actions(s))
            ListTile(
              leading: Icon(icon),
              title: Text(label),
              onTap: () {
                Navigator.pop(sheet);
                run();
              },
            ),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final s = context.watch<Store>();
    final t = Theme.of(context);
    final scheme = t.colorScheme;
    if (m.deleted) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(62, 6, 16, 6),
        child: Text('삭제된 메시지입니다', style: t.textTheme.bodySmall),
      );
    }
    final author = m.botName == null ? s.members[m.userId] : null;
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (m.pinned)
          Text('📌 고정됨', style: t.textTheme.labelSmall?.copyWith(color: scheme.tertiary)),
        if (m.parentId != null && !widget.inThread)
          InkWell(
            onTap: () => s.openThread(m.parentId!),
            child: Text(
              '스레드에 남긴 답글',
              style: t.textTheme.labelSmall?.copyWith(color: scheme.primary),
            ),
          ),
        if (!widget.compact)
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Flexible(
                child: Text(
                  s.authorOf(m),
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
                ),
              ),
              if (m.botName != null)
                Text(
                  '  봇',
                  style: t.textTheme.labelSmall?.copyWith(color: scheme.primary),
                ),
              if (author != null && author.statusEmoji.isNotEmpty)
                Tooltip(
                  message: author.statusText,
                  child: Text(' ${author.statusEmoji}'),
                ),
              const SizedBox(width: 8),
              Text(timeLabel(m.createdAt), style: t.textTheme.bodySmall),
            ],
          ),
        if (_editing)
          Composer(
            channelId: m.channelId,
            hint: '메시지 편집',
            editing: m,
            onDone: () => setState(() => _editing = false),
          )
        else if (m.body.isNotEmpty)
          MessageBody(m.body, edited: m.edited),
        if (s.translationOf(m) case final text?) TranslationView(text),
        if (m.poll != null) PollView(m),
        for (final f in m.files) _AttachmentView(f, key: ValueKey(f.id)),
        for (final p in m.previews) _PreviewCard(p),
        if (m.reactions.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [for (final r in m.reactions) _ReactionChip(m, r)],
            ),
          ),
        if (m.replyCount > 0 && !widget.inThread)
          InkWell(
            onTap: () => s.openThread(m.id),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Text.rich(
                TextSpan(
                  text: '답글 ${m.replyCount}개',
                  style: TextStyle(color: scheme.primary, fontWeight: FontWeight.w700),
                  children: [
                    if (m.lastReplyAt != null)
                      TextSpan(
                        text: '  마지막 답글 ${momentLabel(m.lastReplyAt!)}',
                        style: t.textTheme.bodySmall,
                      ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onLongPress: () => _openSheet(s),
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Container(
              color: s.highlighted == m.id
                  ? scheme.tertiary.withValues(alpha: .13)
                  : _hover
                  ? scheme.surfaceContainerLow.withValues(alpha: .6)
                  // Without any colour the container would drop a layer and rebuild all below.
                  : Colors.transparent,
              padding: EdgeInsets.fromLTRB(14, widget.compact ? 2 : 8, 16, 2),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: 48,
                    child: widget.compact
                        ? Padding(
                            padding: const EdgeInsets.only(top: 5),
                            child: Text(
                              _hover ? timeLabel(m.createdAt) : '',
                              style: t.textTheme.labelSmall,
                            ),
                          )
                        : Align(alignment: Alignment.topLeft, child: AuthorAvatar(m)),
                  ),
                  Expanded(child: content),
                ],
              ),
            ),
            if (_hover && !_editing)
              Positioned(
                top: 0,
                right: 12,
                child: Material(
                  elevation: 1,
                  color: scheme.surface,
                  borderRadius: BorderRadius.circular(8),
                  child: Row(
                    children: [
                      for (final (icon, label, run) in _actions(s))
                        IconButton(
                          tooltip: label,
                          iconSize: 17,
                          constraints: const BoxConstraints.tightFor(
                            width: 30,
                            height: 28,
                          ),
                          padding: EdgeInsets.zero,
                          onPressed: run,
                          icon: Icon(icon),
                        ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _ReactionChip extends StatelessWidget {
  const _ReactionChip(this.message, this.reaction);
  final Message message;
  final Reaction reaction;

  @override
  Widget build(BuildContext context) {
    final s = context.watch<Store>();
    final scheme = Theme.of(context).colorScheme;
    final mine = reaction.userIds.any(s.isMe);
    return Tooltip(
      message: reaction.userIds.map(s.nameOf).join(', '),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () => s.attempt(() => s.react(message, reaction.emoji)),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color: mine ? scheme.primaryContainer : scheme.surfaceContainerLow,
            border: Border.all(color: mine ? scheme.primary : scheme.outlineVariant),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 5,
            children: [
              EmojiView(reaction.emoji, size: 14),
              Text('${reaction.userIds.length}'),
            ],
          ),
        ),
      ),
    );
  }
}

class AuthorAvatar extends StatelessWidget {
  const AuthorAvatar(this.message, {super.key, this.size = 36});
  final Message message;
  final double size;

  @override
  Widget build(BuildContext context) {
    if (message.botName == null) return Avatar(message.userId, size: size);
    final scheme = Theme.of(context).colorScheme;
    return CircleAvatar(
      radius: size / 2,
      backgroundColor: scheme.primaryContainer,
      child: Icon(Icons.smart_toy_outlined, size: size * .55, color: scheme.primary),
    );
  }
}

class _PreviewCard extends StatelessWidget {
  const _PreviewCard(this.preview);
  final Preview preview;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return InkWell(
      onTap: () => openLink(preview.url),
      child: Container(
        margin: const EdgeInsets.only(top: 6),
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
        constraints: const BoxConstraints(maxWidth: 480),
        decoration: BoxDecoration(
          border: Border(left: BorderSide(color: t.colorScheme.primary, width: 3)),
          color: t.colorScheme.surfaceContainerLow,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(preview.site, style: t.textTheme.labelSmall),
            Text(
              preview.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: t.colorScheme.primary, fontWeight: FontWeight.w700),
            ),
            if (preview.description.isNotEmpty)
              Text(
                preview.description,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: t.textTheme.bodySmall,
              ),
          ],
        ),
      ),
    );
  }
}

class _AttachmentView extends StatelessWidget {
  const _AttachmentView(this.file, {super.key});
  final Attachment file;

  Future<void> _save(Store s) => s.attempt(() async {
    final bytes = await s.file(file.id);
    await FilePicker.saveFile(fileName: file.name, bytes: bytes, mimeType: file.type);
  });

  @override
  Widget build(BuildContext context) {
    final s = context.read<Store>();
    final scheme = Theme.of(context).colorScheme;
    final card = InkWell(
      onTap: () => _save(s),
      child: Container(
        margin: const EdgeInsets.only(top: 6),
        padding: const EdgeInsets.all(10),
        constraints: const BoxConstraints(maxWidth: 340),
        decoration: BoxDecoration(
          border: Border.all(color: scheme.outlineVariant),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 10,
          children: [
            Icon(Icons.insert_drive_file_outlined, color: scheme.primary),
            Flexible(child: Text(file.name, overflow: TextOverflow.ellipsis)),
            Text(file.sizeLabel, style: Theme.of(context).textTheme.bodySmall),
          ],
        ),
      ),
    );
    if (file.isAudio) return VoiceView(file, onSave: () => _save(s));
    if (!file.isImage) return card;
    return FutureBuilder<Uint8List>(
      future: s.file(file.id),
      builder: (context, snap) {
        if (snap.hasError) return card;
        // Reserving the most it can take keeps the list from jumping when a photo arrives.
        return Container(
          constraints: const BoxConstraints(maxHeight: 220),
          margin: const EdgeInsets.only(top: 6),
          child: !snap.hasData
              ? const SizedBox(
                  height: 220,
                  child: Center(widthFactor: 1, child: CircularProgressIndicator()),
                )
              : Tooltip(
                  message: '${file.name} (${file.sizeLabel})',
                  child: InkWell(
                    onTap: () => showDialog(
                      context: context,
                      builder: (_) => Dialog(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: InteractiveViewer(
                                maxScale: 8,
                                child: Image.memory(snap.data!, cacheHeight: 4096),
                              ),
                            ),
                            TextButton.icon(
                              onPressed: () => _save(s),
                              icon: const Icon(Icons.download),
                              label: Text(file.name),
                            ),
                          ],
                        ),
                      ),
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: Image.memory(
                        snap.data!,
                        cacheHeight: (220 * MediaQuery.devicePixelRatioOf(context))
                            .round(),
                        errorBuilder: (_, _, _) => card,
                      ),
                    ),
                  ),
                ),
        );
      },
    );
  }
}
