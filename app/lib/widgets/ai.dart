import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../format.dart';
import '../models.dart';
import '../store.dart';
import 'dialogs.dart';
import 'later.dart';
import 'message_body.dart';

void showAsk(BuildContext context) {
  final s = context.read<Store>();
  showDialog(
    context: context,
    builder: (dialog) => FormDialog(
      title: 'AI에게 묻기',
      note: '참여 중인 대화에서 찾아 답하고, 근거가 된 메시지를 함께 보여 줍니다.',
      action: '묻기',
      fields: const [('예: 이번 배포 날짜가 언제로 정해졌지?', '')],
      // The answer takes a while and appears in the main pane.
      onSubmit: (v, _) async {
        if (v[0].trim().isNotEmpty) s.openAnswer(v[0].trim());
      },
    ),
  );
}

Future<void> toggleAi(BuildContext context) async {
  final s = context.read<Store>();
  final on = s.workspace!.aiEnabled;
  final ok = on
      ? await confirm(context, 'AI 기능을 끌까요?', '끄기')
      : await confirm(
          context,
          'AI 기능을 켤까요?',
          '켜기',
          note:
              'AI 검색, 요약, 할 일 찾기, 번역을 쓸 수 있습니다. 누군가 이 기능을 쓸 때마다 '
              '필요한 메시지가 Anthropic의 서버로 전송됩니다. 본인이 볼 수 있는 대화만 쓰입니다.',
        );
  if (ok) await s.attempt(() => s.setAi(!on));
}

/// What to read: a whole thread, what is new since [after], or the latest messages.
class AiRange {
  const AiRange(this.channel, {this.after, this.thread});
  final String channel;
  final DateTime? after;
  final String? thread;

  String get label => thread != null
      ? '이 스레드'
      : after != null
      ? '새 메시지'
      : '최근 대화';
}

void showSummary(BuildContext context, AiRange range) {
  final s = context.read<Store>();
  showDialog(
    context: context,
    builder: (_) => _AiDialog(
      title: '${range.label} 요약',
      load: () => s.summarize(range.channel, after: range.after, thread: range.thread),
      builder: (ChatSummary r) => (r.count, r.partial, MessageBody(r.text)),
    ),
  );
}

void showTasks(BuildContext context, AiRange range) {
  final s = context.read<Store>();
  showDialog(
    context: context,
    builder: (_) => _AiDialog(
      title: '${range.label}의 할 일',
      load: () => s.findTasks(range.channel, after: range.after, thread: range.thread),
      builder: (TaskList r) => (
        r.count,
        r.partial,
        r.tasks.isEmpty
            ? const Text('할 일을 찾지 못했습니다.')
            : Column(
                mainAxisSize: MainAxisSize.min,
                children: [for (final t in r.tasks) _TaskTile(t)],
              ),
      ),
    ),
  );
}

class _AiDialog<T> extends StatefulWidget {
  const _AiDialog({
    super.key,
    required this.title,
    required this.load,
    required this.builder,
  });
  final String title;
  final Future<T> Function() load;

  /// Messages read, whether older ones were left out, and what came of it.
  final (int, bool, Widget) Function(T) builder;

  @override
  State<_AiDialog<T>> createState() => _AiDialogState<T>();
}

class _AiDialogState<T> extends State<_AiDialog<T>> {
  T? _result;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final ok = await context.read<Store>().attempt(() async {
      final result = await widget.load();
      if (mounted) setState(() => _result = result);
    });
    if (!ok && mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final result = _result;
    final Widget content;
    if (result == null) {
      content = const _Thinking();
    } else {
      final (count, partial, child) = widget.builder(result);
      content = SelectionArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 12,
            children: [
              child,
              AiNote('메시지 $count개${partial ? '(오래된 것 제외)' : ''}를 읽었습니다.'),
            ],
          ),
        ),
      );
    }
    return AlertDialog(
      title: Text(widget.title),
      content: SizedBox(width: 480, child: content),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('닫기')),
      ],
    );
  }
}

class _Thinking extends StatelessWidget {
  const _Thinking();

  @override
  Widget build(BuildContext context) => const Padding(
    padding: EdgeInsets.symmetric(vertical: 16),
    child: Row(
      spacing: 16,
      children: [
        SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2)),
        Flexible(child: Text('AI가 대화를 읽고 있습니다…')),
      ],
    ),
  );
}

class AiNote extends StatelessWidget {
  const AiNote(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Text(
    '✨ $text AI의 답은 틀릴 수 있으니 원문을 확인하세요.',
    style: Theme.of(context).textTheme.bodySmall,
  );
}

class _TaskTile extends StatefulWidget {
  const _TaskTile(this.task);
  final FoundTask task;

  @override
  State<_TaskTile> createState() => _TaskTileState();
}

class _TaskTileState extends State<_TaskTile> {
  bool _added = false;

  Future<void> _remind(Store s) async {
    final t = widget.task;
    final due = t.due;
    final at = due != null && due.isAfter(DateTime.now())
        ? due
        : await pickMoment(context, '언제 알려 드릴까요?');
    if (at == null) return;
    final ok = await s.attempt(
      () => s.remind(t.title.characters.take(200).string, at, messageId: t.messageId),
    );
    if (!ok) return;
    if (mounted) setState(() => _added = true);
    s.notices.add('${momentLabel(at)}에 알려 드릴게요');
  }

  @override
  Widget build(BuildContext context) {
    final s = context.read<Store>();
    final t = widget.task;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(t.title),
      subtitle: Text(
        [t.assignee ?? '담당자 없음', if (t.due case final d?) momentLabel(d)].join(' · '),
      ),
      trailing: IconButton(
        tooltip: _added ? '리마인더에 넣음' : '리마인더에 넣기',
        onPressed: _added ? null : () => _remind(s),
        icon: Icon(_added ? Icons.alarm_on : Icons.alarm_add),
      ),
      onTap: () {
        Navigator.pop(context);
        s.openMessage(t.channelId, t.messageId, parentId: t.parentId);
      },
    );
  }
}

/// The answer above the messages it is based on.
class AnswerCard extends StatelessWidget {
  const AnswerCard(this.feed, {super.key});
  final Feed feed;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 12, 12, 0),
      padding: const EdgeInsets.all(14),
      width: double.infinity,
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
      ),
      child: feed.items == null
          ? const _Thinking()
          : SelectionArea(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 10,
                children: [
                  MessageBody(feed.answer ?? '답을 받지 못했습니다. 잠시 후 다시 물어보세요.'),
                  if (feed.items!.isNotEmpty) const AiNote('아래 메시지를 근거로 답했습니다.'),
                ],
              ),
            ),
    );
  }
}

/// Marks what the reader did not write but asked for.
class TranslationView extends StatelessWidget {
  const TranslationView(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Container(
      margin: const EdgeInsets.only(top: 4),
      padding: const EdgeInsets.fromLTRB(10, 4, 10, 4),
      decoration: BoxDecoration(
        border: Border(left: BorderSide(color: t.colorScheme.tertiary, width: 3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('✨ 번역', style: t.textTheme.labelSmall),
          MessageBody(text),
        ],
      ),
    );
  }
}
