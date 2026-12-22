import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../models.dart';
import '../store.dart';

class PollView extends StatelessWidget {
  const PollView(this.message, {super.key});
  final Message message;

  @override
  Widget build(BuildContext context) {
    final s = context.watch<Store>();
    final t = Theme.of(context);
    final scheme = t.colorScheme;
    final poll = message.poll!;
    final voters = {for (final o in poll.options) ...o.userIds}.length;
    Widget option(int i, PollOption o) {
      final mine = o.userIds.any(s.isMe);
      final share = voters == 0 ? 0.0 : o.userIds.length / voters;
      return Tooltip(
        message: o.userIds.map(s.nameOf).join(', '),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: poll.closed ? null : () => s.attempt(() => s.vote(message, i)),
          child: Container(
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(
              border: Border.all(color: mine ? scheme.primary : scheme.outlineVariant),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Stack(
              children: [
                Positioned.fill(
                  child: FractionallySizedBox(
                    alignment: Alignment.centerLeft,
                    widthFactor: share,
                    child: ColoredBox(color: scheme.primaryContainer),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  child: Row(
                    spacing: 8,
                    children: [
                      Icon(
                        switch ((poll.multiple, mine)) {
                          (true, true) => Icons.check_box,
                          (true, false) => Icons.check_box_outline_blank,
                          (false, true) => Icons.radio_button_checked,
                          (false, false) => Icons.radio_button_unchecked,
                        },
                        size: 18,
                        color: mine ? scheme.primary : null,
                      ),
                      Expanded(child: Text(o.text)),
                      Text('${o.userIds.length}', style: t.textTheme.labelLarge),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      constraints: const BoxConstraints(maxWidth: 420),
      padding: const EdgeInsets.only(top: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6,
        children: [
          for (final (i, o) in poll.options.indexed) option(i, o),
          Row(
            children: [
              Expanded(
                child: Text(
                  [
                    if (poll.closed) '마감됨',
                    '$voters명 참여',
                    if (poll.multiple) '여러 개 선택 가능',
                  ].join(' · '),
                  style: t.textTheme.bodySmall,
                ),
              ),
              if (s.isMe(message.userId) || s.isAdmin)
                TextButton(
                  onPressed: () => s.attempt(() => s.closePoll(message, !poll.closed)),
                  child: Text(poll.closed ? '다시 열기' : '마감'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

void showPollEditor(BuildContext context, String channelId, String? parentId) =>
    showDialog(context: context, builder: (_) => _PollEditor(channelId, parentId));

class _PollEditor extends StatefulWidget {
  const _PollEditor(this.channelId, this.parentId);
  final String channelId;
  final String? parentId;

  @override
  State<_PollEditor> createState() => _PollEditorState();
}

class _PollEditorState extends State<_PollEditor> {
  final _question = TextEditingController();
  final _options = [for (var i = 0; i < 3; i++) TextEditingController()];
  bool _multiple = false, _busy = false;

  @override
  void dispose() {
    for (final c in [_question, ..._options]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _submit() async {
    final s = context.read<Store>();
    final options = [
      for (final c in _options)
        if (c.text.trim().isNotEmpty) c.text.trim(),
    ];
    if (_question.text.trim().isEmpty || options.length < 2) {
      s.notices.add('질문과 항목 2개 이상을 입력하세요');
      return;
    }
    setState(() => _busy = true);
    final ok = await s.attempt(
      () => s.send(
        widget.channelId,
        _question.text.trim(),
        parentId: widget.parentId,
        poll: {'options': options, 'multiple': _multiple},
      ),
    );
    if (!mounted) return;
    ok ? Navigator.pop(context) : setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('투표 만들기'),
    content: SizedBox(
      width: 380,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 12,
          children: [
            TextField(
              controller: _question,
              autofocus: true,
              decoration: const InputDecoration(labelText: '질문'),
            ),
            for (final (i, c) in _options.indexed)
              TextField(
                controller: c,
                maxLength: 100,
                decoration: InputDecoration(labelText: '항목 ${i + 1}', counterText: ''),
              ),
            if (_options.length < 10)
              TextButton.icon(
                onPressed: () => setState(() => _options.add(TextEditingController())),
                icon: const Icon(Icons.add),
                label: const Text('항목 추가'),
              ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('여러 개 선택 가능'),
              value: _multiple,
              onChanged: (v) => setState(() => _multiple = v),
            ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('취소')),
      FilledButton(onPressed: _busy ? null : _submit, child: const Text('올리기')),
    ],
  );
}
