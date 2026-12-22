import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../api.dart';
import '../models.dart';
import '../store.dart';
import 'common.dart';
import 'dialogs.dart';

Future<({String name, Uint8List bytes})?> pickImage(StreamSink<String> notices) async {
  final picked = await FilePicker.pickFiles(type: FileType.image);
  if (picked.isEmpty) return null;
  final f = picked.first;
  final (:name, :bytes) = await pick(f.name, f.length(), f.readAsBytes);
  if (bytes != null) return (name: name, bytes: bytes);
  notices.add('${maxUpload >> 20}MB가 넘는 파일은 쓸 수 없습니다');
  return null;
}

void showRename(BuildContext context) {
  final s = context.read<Store>();
  showDialog(
    context: context,
    builder: (_) => FormDialog(
      title: '워크스페이스 이름 변경',
      action: '저장',
      fields: [('이름', s.workspace!.name)],
      onSubmit: (v, _) => s.renameWorkspace(v[0]),
    ),
  );
}

Future<void> copyInvite(Store s) async {
  await Clipboard.setData(ClipboardData(text: s.workspace!.inviteCode));
  s.notices.add('초대 코드를 복사했습니다: ${s.workspace!.inviteCode}');
}

Future<void> confirmRotateInvite(BuildContext context) async {
  final s = context.read<Store>();
  if (!await confirm(context, '새 초대 코드를 만들까요? 기존 코드는 더 이상 쓸 수 없습니다.', '새로 만들기')) return;
  await s.attempt(() async {
    await s.rotateInvite();
    await s.reloadWorkspaces();
    await copyInvite(s);
  });
}

Future<void> exportWorkspace(BuildContext context) async {
  final s = context.read<Store>();
  final ok = await confirm(
    context,
    '데이터를 내보낼까요?',
    '내려받기',
    note:
        '공개 채널과 내가 참여 중인 비공개 채널의 메시지, 파일, 문서를 ZIP 파일 하나로 받습니다. '
        '다이렉트 메시지는 들어 있지 않습니다.',
  );
  if (!ok) return;
  await s.attempt(() async {
    // In the same tab, because browsers block new ones that do not open right on the click.
    await openLink('${await s.export()}', window: '_self');
  });
}

Future<void> confirmLeaveWorkspace(BuildContext context) async {
  final s = context.read<Store>();
  if (!await confirm(context, '${s.workspace!.name}에서 나갈까요?', '나가기')) return;
  await s.attempt(() async {
    await s.removeMember(s.me!.id);
    await s.reloadWorkspaces();
  });
}

const _roles = {'owner': '소유자', 'admin': '관리자', 'member': '멤버'};

void showWorkspaceMembers(BuildContext context) =>
    showDialog(context: context, builder: (_) => const _WorkspaceMembers());

class _WorkspaceMembers extends StatelessWidget {
  const _WorkspaceMembers();

  @override
  Widget build(BuildContext context) {
    final s = context.watch<Store>();
    Future<void> change(Future<void> Function() f) => s.attempt(() async {
      await f();
      await s.reloadMembers();
    });
    List<PopupMenuEntry<VoidCallback>> actions(Member m) => [
      if (s.isOwner)
        for (final MapEntry(key: role, value: label) in _roles.entries)
          CheckedPopupMenuItem(
            checked: m.role == role,
            value: () => change(() => s.setRole(m.id, role)),
            child: Text(label),
          ),
      if (s.isOwner || !m.isAdmin)
        PopupMenuItem(
          value: () async {
            if (await confirm(context, '${m.name}님을 워크스페이스에서 내보낼까요?', '내보내기')) {
              await change(() => s.removeMember(m.id));
            }
          },
          child: const Text('내보내기'),
        ),
    ];
    return AlertDialog(
      title: Text('멤버 ${s.people.length}명'),
      content: SizedBox(
        width: 440,
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final m in s.people)
              ListTile(
                leading: Avatar(m.id, size: 30, presence: true),
                title: Text(m.name),
                subtitle: Text(m.email),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(_roles[m.role] ?? ''),
                    if (!s.isMe(m.id) && s.isAdmin && actions(m).isNotEmpty)
                      PopupMenuButton<VoidCallback>(
                        tooltip: '관리',
                        onSelected: (run) => run(),
                        itemBuilder: (_) => actions(m),
                      ),
                  ],
                ),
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

void showEmojiManager(BuildContext context) {
  final s = context.read<Store>();
  showDialog(
    context: context,
    builder: (_) => ListDialog<String>(
      title: '커스텀 이모지',
      empty: '우리 팀만의 이모지를 추가해 보세요.',
      load: () async {
        await s.reloadEmoji();
        return [...s.emoji.keys];
      },
      addLabel: '이모지 추가',
      onAdd: (context, reload) async {
        final image = await pickImage(s.notices);
        if (image == null || !context.mounted) return;
        showDialog(
          context: context,
          builder: (_) => FormDialog(
            title: '이모지 추가',
            action: '추가',
            fields: const [('이름 (한글, 영문 소문자, 숫자, _, -)', '')],
            onSubmit: (v, _) async {
              await s.addEmoji(v[0], image.name, image.bytes);
              reload();
            },
          ),
        );
      },
      tile: (context, name, reload) => ListTile(
        leading: EmojiView(':$name:', size: 28),
        title: Text(':$name:'),
        trailing: IconButton(
          tooltip: '삭제',
          onPressed: () async {
            if (await s.attempt(() => s.deleteEmoji(name))) reload();
          },
          icon: const Icon(Icons.delete_outline),
        ),
      ),
    ),
  );
}

String _hookUrl(Webhook w) => '$apiBase/api/hooks/${w.secret}';

void showWebhooks(BuildContext context, Channel c) {
  final s = context.read<Store>();
  showDialog(
    context: context,
    builder: (_) => ListDialog<Webhook>(
      title: '연동 (웹훅)',
      empty: '외부 서비스(GitHub, CI 등)의 알림을 이 채널로 받거나, 채널의 메시지를 봇에게 보낼 수 있습니다.',
      load: () => s.webhooks(c.id),
      addLabel: '연동 추가',
      onAdd: (context, reload) => showDialog(
        context: context,
        builder: (_) => FormDialog(
          title: '연동 추가',
          action: '추가',
          fields: [
            const ('이름 (메시지에 표시)', ''),
            if (s.isAdmin) const ('봇 주소 (비워 두면 받기 전용)', ''),
          ],
          onSubmit: (v, _) async {
            await s.addWebhook(c.id, v[0], v.elementAtOrNull(1) ?? '');
            reload();
          },
        ),
      ),
      tile: (context, w, reload) => ListTile(
        leading: Icon(w.url == null ? Icons.call_received : Icons.smart_toy_outlined),
        title: Text(w.name),
        subtitle: Text(
          w.url == null ? _hookUrl(w) : '${w.url}\n서명 키: ${w.secret}',
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              tooltip: w.url == null ? '주소 복사' : '서명 키 복사',
              onPressed: () {
                Clipboard.setData(
                  ClipboardData(text: w.url == null ? _hookUrl(w) : w.secret),
                );
                s.notices.add('복사했습니다');
              },
              icon: const Icon(Icons.copy, size: 18),
            ),
            IconButton(
              tooltip: '삭제',
              onPressed: () async {
                if (await s.attempt(() => s.deleteWebhook(w.id))) reload();
              },
              icon: const Icon(Icons.delete_outline),
            ),
          ],
        ),
      ),
    ),
  );
}
