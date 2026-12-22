import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../format.dart';
import '../models.dart';
import '../store.dart';
import 'dialogs.dart';

/// Asks for a moment in the future.
Future<DateTime?> pickMoment(BuildContext context, String title) {
  final now = DateTime.now();
  DateTime morning(int days) => DateTime(now.year, now.month, now.day + days, 9);
  final options = [
    ('20분 뒤', now.add(const Duration(minutes: 20))),
    ('1시간 뒤', now.add(const Duration(hours: 1))),
    ('3시간 뒤', now.add(const Duration(hours: 3))),
    ('내일 오전 9시', morning(1)),
    ('다음 주 월요일 오전 9시', morning(8 - now.weekday)),
  ];
  return showDialog<DateTime>(
    context: context,
    builder: (context) => SimpleDialog(
      title: Text(title),
      children: [
        for (final (label, at) in options)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, at),
            child: Text(label),
          ),
        SimpleDialogOption(
          onPressed: () async {
            final day = await showDatePicker(
              context: context,
              firstDate: now,
              lastDate: now.add(const Duration(days: 365)),
            );
            if (day == null || !context.mounted) return;
            final time = await showTimePicker(
              context: context,
              initialTime: TimeOfDay.fromDateTime(now.add(const Duration(hours: 1))),
            );
            if (time == null || !context.mounted) return;
            Navigator.pop(
              context,
              DateTime(day.year, day.month, day.day, time.hour, time.minute),
            );
          },
          child: const Text('날짜와 시간 직접 선택…'),
        ),
      ],
    ),
  );
}

Future<void> remindAbout(BuildContext context, Message m) async {
  final s = context.read<Store>();
  final at = await pickMoment(context, '언제 알려 드릴까요?');
  if (at == null) return;
  final text = s.plain(m);
  final ok = await s.attempt(
    () => s.remind(
      text.isEmpty ? '파일' : text.characters.take(200).string,
      at,
      messageId: m.id,
    ),
  );
  if (ok) s.notices.add('${momentLabel(at)}에 알려 드릴게요');
}

void _addReminder(BuildContext context, VoidCallback onAdded) {
  final s = context.read<Store>();
  showDialog(
    context: context,
    builder: (dialog) => FormDialog(
      title: '새 리마인더',
      action: '시간 선택',
      fields: const [('내용', '')],
      onSubmit: (v, _) async {
        final at = await pickMoment(dialog, '언제 알려 드릴까요?');
        if (at == null) return;
        await s.remind(v[0], at);
        onAdded();
      },
    ),
  );
}

/// Pending scheduled messages and all reminders.
void showLater(BuildContext context) {
  final s = context.read<Store>();
  showDialog(
    context: context,
    builder: (_) => ListDialog<Object>(
      title: '예약 및 리마인더',
      empty: '예약한 메시지나 리마인더가 없습니다.',
      load: () async => [...await s.scheduled(), ...await s.reminders()],
      onAdd: _addReminder,
      addLabel: '리마인더 추가',
      tile: (context, item, reload) {
        Widget cancel(Future<void> Function() f) => IconButton(
          tooltip: '삭제',
          onPressed: () async {
            if (await s.attempt(f)) reload();
          },
          icon: const Icon(Icons.delete_outline),
        );
        if (item is Scheduled) {
          final c = s.channelById(item.channelId);
          return ListTile(
            leading: const Icon(Icons.schedule_send),
            title: Text(
              decodeMentions(item.body, s.nameOf),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text(
              '${c == null ? '' : '${s.titleOf(c)} · '}${momentLabel(item.sendAt)} 전송',
            ),
            trailing: cancel(() => s.cancelScheduled(item.id)),
          );
        }
        final r = item as Reminder;
        return ListTile(
          leading: Icon(r.delivered ? Icons.alarm_on : Icons.alarm),
          title: Text(r.body, maxLines: 2, overflow: TextOverflow.ellipsis),
          subtitle: Text('${momentLabel(r.remindAt)}${r.delivered ? ' · 알림 완료' : ''}'),
          trailing: cancel(() => s.deleteReminder(r.id)),
          onTap: r.messageId == null
              ? null
              : () {
                  Navigator.pop(context);
                  s.openMessage(r.channelId!, r.messageId!, parentId: r.parentId);
                },
        );
      },
    ),
  );
}
