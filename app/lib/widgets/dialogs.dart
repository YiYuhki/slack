import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../models.dart';
import '../screens/welcome.dart';
import '../store.dart';
import 'common.dart';

void showAddWorkspace(BuildContext context) => showDialog(
  context: context,
  builder: (context) => AlertDialog(
    scrollable: true,
    title: const Text('워크스페이스 추가'),
    content: SizedBox(
      width: 360,
      child: WorkspaceForms(onDone: () => Navigator.pop(context)),
    ),
  ),
);

/// A small form dialog: closes only when [onSubmit] succeeds.
class FormDialog extends StatefulWidget {
  const FormDialog({
    super.key,
    required this.title,
    required this.action,
    required this.fields,
    required this.onSubmit,
    this.note,
    this.toggle,
    this.obscure = false,
  });

  final String title, action;
  final String? note;

  /// Label and initial text of each field.
  final List<(String, String)> fields;
  final (String, String)? toggle;
  final bool obscure;
  final Future<void> Function(List<String> values, bool toggled) onSubmit;

  @override
  State<FormDialog> createState() => _FormDialogState();
}

class _FormDialogState extends State<FormDialog> {
  late final _controllers = [
    for (final f in widget.fields) TextEditingController(text: f.$2),
  ];
  bool _toggled = false, _busy = false;

  @override
  void dispose() {
    for (final c in _controllers) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() => _busy = true);
    final ok = await context.read<Store>().attempt(
      () => widget.onSubmit([for (final c in _controllers) c.text], _toggled),
    );
    if (!mounted) return;
    ok ? Navigator.pop(context) : setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true, // a keyboard leaves little room
    title: Text(widget.title),
    content: SizedBox(
      width: 380,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 12,
        children: [
          if (widget.note case final note?) Text(note),
          for (final (i, f) in widget.fields.indexed)
            TextField(
              controller: _controllers[i],
              autofocus: i == 0,
              obscureText: widget.obscure,
              decoration: InputDecoration(labelText: f.$1),
              onSubmitted: (_) => _submit(),
            ),
          if (widget.toggle case (final title, final subtitle))
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(title),
              subtitle: Text(subtitle),
              value: _toggled,
              onChanged: (v) => setState(() => _toggled = v),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('취소')),
      FilledButton(onPressed: _busy ? null : _submit, child: Text(widget.action)),
    ],
  );
}

/// A list fetched when the dialog opens and again after each change to it.
class ListDialog<T> extends StatefulWidget {
  const ListDialog({
    super.key,
    required this.title,
    required this.empty,
    required this.load,
    required this.tile,
    required this.onAdd,
    required this.addLabel,
  });
  final String title, empty, addLabel;
  final Future<List<T>> Function() load;
  final Widget Function(BuildContext, T item, VoidCallback reload) tile;
  final void Function(BuildContext, VoidCallback reload) onAdd;

  @override
  State<ListDialog<T>> createState() => _ListDialogState<T>();
}

class _ListDialogState<T> extends State<ListDialog<T>> {
  List<T>? _items;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final ok = await context.read<Store>().attempt(() async {
      final items = await widget.load();
      if (mounted) setState(() => _items = items);
    });
    if (!ok && mounted && _items == null) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: SizedBox(
      width: 460,
      child: switch (_items) {
        null => const SizedBox(
          height: 80,
          child: Center(child: CircularProgressIndicator()),
        ),
        [] => Text(widget.empty),
        final items => ListView(
          shrinkWrap: true,
          children: [for (final i in items) widget.tile(context, i, _load)],
        ),
      },
    ),
    actions: [
      TextButton(
        onPressed: () => widget.onAdd(context, _load),
        child: Text(widget.addLabel),
      ),
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('닫기')),
    ],
  );
}

void showChannelEditor(BuildContext context, [Channel? channel]) {
  final s = context.read<Store>();
  showDialog(
    context: context,
    builder: (_) => FormDialog(
      title: channel == null ? '채널 만들기' : '채널 정보 수정',
      action: channel == null ? '만들기' : '저장',
      fields: [('이름', channel?.name ?? ''), ('주제 (선택)', channel?.topic ?? '')],
      toggle: channel == null ? ('비공개 채널', '초대받은 사람만 볼 수 있습니다') : null,
      onSubmit: (v, private) => channel == null
          ? s.createChannel(v[0], v[1], private)
          : s.updateChannel(channel, v[0], v[1]),
    ),
  );
}

void showProfileEditor(BuildContext context) {
  final s = context.read<Store>();
  final me = s.me!;
  showDialog(
    context: context,
    builder: (_) => FormDialog(
      title: '프로필 및 상태',
      action: '저장',
      fields: [
        ('이름', me.displayName),
        ('상태 이모지', me.statusEmoji),
        ('상태 메시지', me.statusText),
      ],
      onSubmit: (v, _) => s.updateMe(v[0], v[1], v[2]),
    ),
  );
}

void showNewDm(BuildContext context) {
  final s = context.read<Store>();
  showDialog(
    context: context,
    builder: (_) => _PeoplePicker(
      title: '새 메시지',
      action: '대화 시작',
      people: [...s.people],
      onSubmit: s.openDm,
    ),
  );
}

Future<void> showChannelMembers(BuildContext context, Channel c) async {
  final s = context.read<Store>();
  var ids = <String>[];
  if (!await s.attempt(() async => ids = await s.channelMembers(c.id))) return;
  if (!context.mounted) return;
  final outside = [...s.people.where((m) => !ids.contains(m.id))];
  showDialog(
    context: context,
    builder: (context) => AlertDialog(
      title: Text('멤버 ${ids.length}명'),
      content: SizedBox(
        width: 380,
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final id in ids)
              if (s.members[id] case final m? when !m.isFormer) _PersonTile(m),
          ],
        ),
      ),
      actions: [
        if (!c.isDm && outside.isNotEmpty)
          TextButton(
            onPressed: () {
              Navigator.pop(context);
              showDialog(
                context: context,
                builder: (_) => _PeoplePicker(
                  title: '멤버 추가',
                  action: '추가',
                  people: outside,
                  onSubmit: (users) => s.addMembers(c.id, users),
                ),
              );
            },
            child: const Text('멤버 추가'),
          ),
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('닫기')),
      ],
    ),
  );
}

class _PersonTile extends StatelessWidget {
  const _PersonTile(this.member, {this.trailing, this.onTap});
  final Member member;
  final Widget? trailing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final status = '${member.statusEmoji} ${member.statusText}'.trim();
    return ListTile(
      leading: Avatar(member.id, size: 30, presence: true),
      title: Text(member.name),
      subtitle: Text(status.isEmpty ? member.email : status),
      trailing: trailing,
      onTap: onTap,
    );
  }
}

/// Returns the id of one person.
Future<String?> pickPerson(BuildContext context, String title, List<Member> people) =>
    showDialog<String>(
      context: context,
      builder: (_) => _PeoplePicker(title: title, people: people),
    );

/// Picks several people for [action], or without one a single person to return.
class _PeoplePicker extends StatefulWidget {
  const _PeoplePicker({
    required this.title,
    required this.people,
    this.action,
    this.onSubmit,
  });
  final String title;
  final String? action;
  final List<Member> people;
  final Future<void> Function(List<String>)? onSubmit;

  @override
  State<_PeoplePicker> createState() => _PeoplePickerState();
}

class _PeoplePickerState extends State<_PeoplePicker> {
  final _selected = <String>{};
  String _query = '';

  Future<void> _submit() async {
    final ok = await context.read<Store>().attempt(
      () => widget.onSubmit!([..._selected]),
    );
    if (ok && mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final q = _query.toLowerCase();
    final shown = [
      ...widget.people.where(
        (m) => m.name.toLowerCase().contains(q) || m.email.toLowerCase().contains(q),
      ),
    ];
    final media = MediaQuery.of(context);
    final room = media.size.height - media.viewInsets.bottom - 230;
    return AlertDialog(
      scrollable: true,
      title: Text(widget.title),
      content: SizedBox(
        width: 380,
        height: room.clamp(140, 360),
        child: Column(
          children: [
            TextField(
              autofocus: true,
              decoration: const InputDecoration(hintText: '이름 또는 이메일'),
              onChanged: (v) => setState(() => _query = v),
            ),
            Expanded(
              child: ListView.builder(
                itemCount: shown.length,
                itemBuilder: (_, i) {
                  final m = shown[i];
                  return _PersonTile(
                    m,
                    trailing: widget.action == null
                        ? null
                        : Icon(
                            _selected.contains(m.id)
                                ? Icons.check_circle
                                : Icons.circle_outlined,
                          ),
                    onTap: widget.action == null
                        ? () => Navigator.pop(context, m.id)
                        : () => setState(() {
                            if (!_selected.remove(m.id)) _selected.add(m.id);
                          }),
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('취소')),
        if (widget.action case final action?)
          FilledButton(
            onPressed: _selected.isEmpty ? null : _submit,
            child: Text(action),
          ),
      ],
    );
  }
}

Future<void> showChannelBrowser(BuildContext context) async {
  final s = context.read<Store>();
  var list = <PublicChannel>[];
  if (!await s.attempt(() async => list = await s.browseChannels())) return;
  if (!context.mounted) return;
  showDialog(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('채널 둘러보기'),
      content: SizedBox(
        width: 460,
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final c in list)
              ListTile(
                leading: const Icon(Icons.tag),
                title: Text(c.name),
                subtitle: Text(
                  ['멤버 ${c.memberCount}명', if (c.topic.isNotEmpty) c.topic].join(' · '),
                ),
                trailing: Text(c.joined ? '열기' : '참여'),
                onTap: () {
                  Navigator.pop(context);
                  s.attempt(() => c.joined ? s.openChannel(c.id) : s.joinChannel(c.id));
                },
              ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('닫기')),
      ],
    ),
  );
}

void showQuickSwitcher(BuildContext context) =>
    showDialog(context: context, builder: (_) => const _QuickSwitcher());

class _QuickSwitcher extends StatefulWidget {
  const _QuickSwitcher();

  @override
  State<_QuickSwitcher> createState() => _QuickSwitcherState();
}

class _QuickSwitcherState extends State<_QuickSwitcher> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final s = context.read<Store>();
    final q = _query.trim().toLowerCase();
    // Unread conversations first, then people without an open DM.
    final channels = [...s.channels.where((c) => s.titleOf(c).toLowerCase().contains(q))]
      ..sort((a, b) => (b.unread > 0 ? 1 : 0) - (a.unread > 0 ? 1 : 0));
    final inDm = {
      for (final c in s.channels)
        if (c.isDm && s.dmOthers(c).length == 1) s.dmOthers(c).first,
    };
    final people = s.people.where(
      (m) => !s.isMe(m.id) && !inDm.contains(m.id) && m.name.toLowerCase().contains(q),
    );
    final results = <(Widget, String, VoidCallback)>[
      for (final c in channels)
        (
          Icon(c.isDm ? Icons.chat_bubble_outline : channelIcon(c)),
          s.titleOf(c),
          () => s.openChannel(c.id),
        ),
      for (final m in people)
        (Avatar(m.id, size: 24), m.name, () => s.attempt(() => s.openDm([m.id]))),
    ];
    void go(VoidCallback open) {
      Navigator.pop(context);
      open();
    }

    return Dialog(
      alignment: const Alignment(0, -.5),
      child: SizedBox(
        width: 480,
        height: 380,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.all(12),
              child: TextField(
                autofocus: true,
                decoration: const InputDecoration(hintText: '대화 또는 사람 찾기'),
                onChanged: (v) => setState(() => _query = v),
                onSubmitted: (_) {
                  if (results.isNotEmpty) go(results.first.$3);
                },
              ),
            ),
            Expanded(
              child: ListView(
                children: [
                  for (final (icon, title, open) in results)
                    ListTile(leading: icon, title: Text(title), onTap: () => go(open)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

Future<bool> confirm(
  BuildContext context,
  String title,
  String action, {
  String? note,
}) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: note == null ? null : SizedBox(width: 400, child: Text(note)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(action),
          ),
        ],
      ),
    ) ??
    false;
