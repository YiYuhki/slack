import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../api.dart';
import '../format.dart';
import '../store.dart';
import 'admin.dart';
import 'dialogs.dart';

void showAvatarEditor(BuildContext context) {
  final s = context.read<Store>();
  showDialog(
    context: context,
    builder: (context) => SimpleDialog(
      title: const Text('프로필 사진'),
      children: [
        SimpleDialogOption(
          child: const Text('사진 선택'),
          onPressed: () async {
            Navigator.pop(context);
            final image = await pickImage(s.notices);
            if (image != null) await s.attempt(() => s.setAvatar(image));
          },
        ),
        SimpleDialogOption(
          child: const Text('사진 없애기'),
          onPressed: () {
            Navigator.pop(context);
            s.attempt(() => s.setAvatar(null));
          },
        ),
      ],
    ),
  );
}

void showPasswordEditor(BuildContext context) {
  final s = context.read<Store>();
  showDialog(
    context: context,
    builder: (_) => FormDialog(
      title: '비밀번호 변경',
      action: '변경',
      obscure: true,
      fields: const [('현재 비밀번호', ''), ('새 비밀번호 (8자 이상)', ''), ('새 비밀번호 확인', '')],
      onSubmit: (v, _) async {
        if (v[1] != v[2]) throw ApiException(0, '새 비밀번호가 서로 다릅니다');
        await s.changePassword(v[0], v[1]);
        s.notices.add('변경했습니다. 다른 기기에서는 로그아웃됩니다');
      },
    ),
  );
}

void showDeleteAccount(BuildContext context) {
  final s = context.read<Store>();
  final byPassword = s.me!.hasPassword;
  showDialog(
    context: context,
    builder: (_) => FormDialog(
      title: '계정 삭제',
      note:
          '되돌릴 수 없습니다. 프로필과 로그인 정보, 저장한 메시지와 리마인더가 지워집니다. '
          '이미 보낸 메시지는 "탈퇴한 사용자"의 이름으로 남고, 나 혼자 쓰던 워크스페이스는 통째로 삭제됩니다.',
      action: '영구 삭제',
      obscure: byPassword,
      fields: [(byPassword ? '비밀번호' : '확인을 위해 이메일 주소(${s.me!.email})를 입력하세요', '')],
      onSubmit: (v, _) => s.deleteAccount(v[0]),
    ),
  );
}

void showNotificationSettings(BuildContext context) =>
    showDialog(context: context, builder: (_) => const _NotificationSettings());

class _NotificationSettings extends StatelessWidget {
  const _NotificationSettings();

  @override
  Widget build(BuildContext context) {
    final s = context.watch<Store>();
    final me = s.me;
    if (me == null) return const SizedBox();
    final start = me.quietStart, end = me.quietEnd;
    final snoozed = me.snoozeUntil?.isAfter(DateTime.now()) ?? false;
    TimeOfDay time(int m) => TimeOfDay(hour: m ~/ 60, minute: m % 60);
    void quiet(int? start, int? end) =>
        s.attempt(() => s.setQuiet(start: start, end: end, snoozeUntil: me.snoozeUntil));
    void snooze(DateTime? until) =>
        s.attempt(() => s.setQuiet(start: start, end: end, snoozeUntil: until));
    Widget timeButton(int value, void Function(int) onPicked) => OutlinedButton(
      onPressed: () async {
        final t = await showTimePicker(context: context, initialTime: time(value));
        if (t != null) onPicked(t.hour * 60 + t.minute);
      },
      child: Text(
        '${'${value ~/ 60}'.padLeft(2, '0')}:${'${value % 60}'.padLeft(2, '0')}',
      ),
    );
    final now = DateTime.now();
    return AlertDialog(
      scrollable: true,
      title: const Text('알림 설정'),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8,
          children: [
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('이 기기의 알림'),
              subtitle: const Text('시스템 알림을 표시하도록 허용합니다'),
              trailing: OutlinedButton(
                onPressed: s.notifier.requestPermission,
                child: const Text('허용'),
              ),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('매일 방해 금지 시간'),
              value: start != null,
              onChanged: (on) => on ? quiet(22 * 60, 8 * 60) : quiet(null, null),
            ),
            if (start != null && end != null)
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  timeButton(start, (v) => quiet(v, end)),
                  const Text('~'),
                  timeButton(end, (v) => quiet(start, v)),
                ],
              ),
            const Divider(height: 20),
            Text(snoozed ? '${momentLabel(me.snoozeUntil!)}까지 알림을 잠시 껐습니다' : '알림 잠시 끄기'),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: snoozed
                  ? [
                      FilledButton(
                        onPressed: () => snooze(null),
                        child: const Text('다시 켜기'),
                      ),
                    ]
                  : [
                      for (final (label, until) in [
                        ('30분', now.add(const Duration(minutes: 30))),
                        ('2시간', now.add(const Duration(hours: 2))),
                        ('내일 아침까지', DateTime(now.year, now.month, now.day + 1, 9)),
                      ])
                        OutlinedButton(
                          onPressed: () => snooze(until),
                          child: Text(label),
                        ),
                    ],
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('닫기')),
      ],
    );
  }
}
