import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../api.dart';
import '../format.dart';
import '../models.dart';
import '../store.dart';
import 'dialogs.dart';
import 'message_body.dart';

void showDocs(BuildContext context, Channel c) {
  final s = context.read<Store>();
  final navigator = Navigator.of(context);
  void open(Doc d, {bool edit = false}) => navigator.push(
    MaterialPageRoute<void>(
      builder: (_) => DocScreen(d.id, channelId: c.id, edit: edit),
    ),
  );
  showDialog(
    context: context,
    builder: (_) => ListDialog<Doc>(
      title: '문서',
      empty: '회의록이나 공지를 문서로 남겨 보세요. 이 대화의 모두가 함께 고칠 수 있습니다.',
      load: () => s.docs(c.id),
      addLabel: '새 문서',
      onAdd: (dialog, _) async {
        Doc? created;
        await showDialog<void>(
          context: dialog,
          builder: (_) => FormDialog(
            title: '새 문서',
            action: '만들기',
            fields: const [('제목', '')],
            onSubmit: (v, _) async => created = await s.createDoc(c.id, v[0]),
          ),
        );
        if (created == null || !dialog.mounted) return;
        Navigator.pop(dialog);
        open(created!, edit: true);
      },
      tile: (context, d, _) => ListTile(
        leading: const Icon(Icons.article_outlined),
        title: Text(d.title),
        subtitle: Text('${s.nameOf(d.updatedBy)} · ${momentLabel(d.updatedAt)}'),
        onTap: () {
          Navigator.pop(context);
          open(d);
        },
      ),
    ),
  );
}

/// Shows and edits one document. Changes are saved shortly after typing stops, along with the
/// text they were made to, so that the server can merge them with what others did meanwhile.
class DocScreen extends StatefulWidget {
  const DocScreen(this.id, {super.key, required this.channelId, this.edit = false});
  final String id, channelId;
  final bool edit;

  @override
  State<DocScreen> createState() => _DocScreenState();
}

class _DocScreenState extends State<DocScreen> {
  static const _delay = Duration(milliseconds: 1200);

  late final Store _store = context.read<Store>();
  final _text = TextEditingController();
  final _focus = FocusNode();
  late final StreamSubscription<String> _changes;
  Timer? _timer;
  Doc? _doc;
  late bool _editing = widget.edit;

  /// The last text shared with the server; [_text] differs from it by what is not saved yet.
  String _base = '';

  /// A newer text to show once it does not interrupt typing.
  String? _incoming;

  /// Someone changed the same lines.
  bool _conflict = false;
  bool _failed = false;

  /// Whether the title bar says that there is something to save.
  bool _shownDirty = false;
  Future<void>? _syncing;

  bool get _dirty => _doc != null && _text.text != _base;
  bool get _composing =>
      _text.value.composing.isValid && !_text.value.composing.isCollapsed;

  @override
  void initState() {
    super.initState();
    _changes = _store.docChanges.stream.where((id) => id == widget.id).listen((_) {
      if (!_conflict) _sync();
    });
    _text.addListener(_onText);
    _store.addListener(_onStore);
    _sync();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _changes.cancel();
    _store.removeListener(_onStore);
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _onStore() {
    if (_store.me == null || _store.workspace == null) {
      Navigator.of(context).popUntil((r) => r.isFirst);
    }
  }

  void _onText() {
    if (_dirty != _shownDirty) setState(() => _shownDirty = _dirty);
    if (_dirty) {
      _incoming = null; // saving brings it back, merged
      if (!_conflict) _saveSoon();
    } else if (_incoming != null && !_composing) {
      final next = _incoming!;
      // Not from within the notification about the present text.
      scheduleMicrotask(() {
        if (mounted && _incoming == next && !_dirty) _show(next);
      });
    }
  }

  void _saveSoon() {
    _timer?.cancel();
    _timer = Timer(_delay, _sync);
  }

  /// One at a time; whoever calls meanwhile waits for another round.
  Future<void> _sync() async {
    while (_syncing != null) {
      await _syncing;
    }
    if (!mounted) return;
    await (_syncing = _exchange().whenComplete(() => _syncing = null));
  }

  Future<void> _exchange() async {
    _timer?.cancel();
    final sent = _text.text, base = _base, first = _doc == null;
    final saving = _dirty;
    var ok = false;
    await _store.attempt(() async {
      try {
        final doc = saving
            ? await _store.saveDoc(widget.id, base: base, body: sent)
            : await _store.doc(widget.id);
        ok = true;
        if (mounted) _accept(doc, sent);
      } on ApiException catch (e) {
        if (e.status != 409) rethrow;
        ok = true;
        if (mounted) setState(() => _conflict = true);
      }
    });
    if (!mounted) return;
    if (first && !ok) return Navigator.pop(context); // deleted, most likely
    setState(() => _failed = !ok);
  }

  void _accept(Doc doc, String sent) {
    _doc = doc;
    // What was typed while waiting builds on what was sent, not on what came back.
    _base = sent;
    if (_text.text != sent) {
      _saveSoon();
    } else if (doc.body != sent) {
      _composing ? _incoming = doc.body : _show(doc.body);
    }
  }

  void _show(String body) {
    _incoming = null;
    _base = body;
    final caret = _text.selection.baseOffset;
    _text.value = TextEditingValue(
      text: body,
      selection: TextSelection.collapsed(
        offset: caret < 0 ? body.length : moveCaret(_text.text, body, caret),
      ),
    );
    setState(() {});
  }

  /// Nothing is lost either way: their text stays in the history, mine goes to the clipboard.
  Future<void> _resolve({required bool mine}) => _store.attempt(() async {
    final theirs = await _store.doc(widget.id);
    if (!mounted) return;
    setState(() => _conflict = false);
    if (mine) {
      _base = theirs.body;
      await _sync();
    } else {
      await Clipboard.setData(ClipboardData(text: _text.text));
      _doc = theirs;
      _show(theirs.body);
      _store.notices.add('내가 쓴 글은 클립보드에 복사해 두었습니다');
    }
  });

  Future<void> _leave() async {
    if (_dirty && !_conflict) await _sync();
    if (!mounted) return;
    if (_dirty && !await confirm(context, '저장하지 못한 내용이 있습니다. 그래도 나갈까요?', '나가기')) return;
    if (mounted) Navigator.pop(context);
  }

  void _rename() => showDialog(
    context: context,
    builder: (_) => FormDialog(
      title: '제목 변경',
      action: '저장',
      fields: [('제목', _doc!.title)],
      onSubmit: (v, _) async {
        // Leaves the text alone, whatever it is by now.
        final doc = await _store.saveDoc(widget.id, title: v[0], base: '', body: '');
        if (mounted) setState(() => _doc = doc);
      },
    ),
  );

  Future<void> _delete() async {
    if (!await confirm(context, '"${_doc!.title}" 문서를 삭제할까요?', '삭제')) return;
    final ok = await _store.attempt(() => _store.deleteDoc(widget.id));
    if (ok && mounted) Navigator.pop(context);
  }

  Future<void> _history() async {
    if (_dirty && !_conflict) await _sync();
    if (!mounted) return;
    final old = await showDialog<String>(
      context: context,
      builder: (_) => _History(widget.id),
    );
    if (old == null || !mounted) return;
    setState(() => _editing = true);
    _text.text = old;
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final doc = _doc;
    const padding = EdgeInsets.symmetric(horizontal: 20, vertical: 16);
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _leave();
      },
      child: Scaffold(
        appBar: AppBar(
          leading: IconButton(
            tooltip: '뒤로',
            onPressed: _leave,
            icon: const Icon(Icons.arrow_back),
          ),
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(doc?.title ?? '', style: t.textTheme.titleMedium),
              if (doc != null)
                Text(
                  _failed || _conflict
                      ? '저장하지 못했습니다'
                      : _dirty
                      ? '저장 중…'
                      : '${_store.nameOf(doc.updatedBy)} · ${momentLabel(doc.updatedAt)} 저장됨',
                  style: t.textTheme.bodySmall,
                ),
            ],
          ),
          actions: [
            if (doc != null) ...[
              TextButton.icon(
                onPressed: () {
                  setState(() => _editing = !_editing);
                  if (_editing) _focus.requestFocus(); // the button has it otherwise
                },
                icon: Icon(_editing ? Icons.visibility_outlined : Icons.edit_outlined),
                label: Text(_editing ? '보기' : '편집'),
              ),
              PopupMenuButton<VoidCallback>(
                tooltip: '문서 메뉴',
                onSelected: (run) => run(),
                itemBuilder: (_) => [
                  PopupMenuItem(value: _rename, child: const Text('제목 변경')),
                  PopupMenuItem(value: _history, child: const Text('이전 내용')),
                  if (_store.isMe(doc.createdBy) || _store.isAdmin)
                    PopupMenuItem(value: _delete, child: const Text('삭제')),
                ],
              ),
            ],
          ],
        ),
        body: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_conflict)
                MaterialBanner(
                  content: const Text('다른 사람이 같은 부분을 먼저 고쳤습니다. 어느 쪽을 남길까요?'),
                  actions: [
                    TextButton(
                      onPressed: () => _resolve(mine: false),
                      child: const Text('상대방 글'),
                    ),
                    TextButton(
                      onPressed: () => _resolve(mine: true),
                      child: const Text('내 글'),
                    ),
                  ],
                ),
              if (_failed && _dirty)
                MaterialBanner(
                  content: const Text('저장하지 못했습니다. 연결을 확인하세요.'),
                  actions: [TextButton(onPressed: _sync, child: const Text('다시 저장'))],
                ),
              Expanded(
                child: doc == null
                    ? const Center(child: CircularProgressIndicator())
                    : _editing
                    ? TextField(
                        controller: _text,
                        focusNode: _focus,
                        autofocus: true,
                        expands: true,
                        maxLines: null,
                        textAlignVertical: TextAlignVertical.top,
                        style: const TextStyle(fontSize: 15, height: 1.6),
                        decoration: const InputDecoration(
                          hintText: '내용을 입력하세요. 자동으로 저장됩니다.',
                          border: InputBorder.none,
                          contentPadding: padding,
                        ),
                      )
                    : SelectionArea(
                        child: SingleChildScrollView(
                          padding: padding,
                          child: Align(
                            alignment: Alignment.topLeft,
                            child: MessageBody(
                              _text.text.isEmpty ? '아직 내용이 없습니다.' : _text.text,
                            ),
                          ),
                        ),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Pops with the text to go back to.
class _History extends StatefulWidget {
  const _History(this.id);
  final String id;

  @override
  State<_History> createState() => _HistoryState();
}

class _HistoryState extends State<_History> {
  List<DocRevision>? _items;
  DocRevision? _shown;
  String _body = '';

  @override
  void initState() {
    super.initState();
    final s = context.read<Store>();
    s
        .attempt(() async {
          final items = await s.docHistory(widget.id);
          if (mounted) setState(() => _items = items);
        })
        .then((ok) {
          if (!ok && mounted) Navigator.pop(context);
        });
  }

  Future<void> _open(DocRevision r) async {
    final s = context.read<Store>();
    await s.attempt(() async {
      final body = await s.docRevision(widget.id, r.id);
      if (!mounted) return;
      setState(() {
        _shown = r;
        _body = body;
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = context.read<Store>();
    final shown = _shown;
    String label(DocRevision r) => '${s.nameOf(r.userId)} · ${momentLabel(r.updatedAt)}';
    return AlertDialog(
      title: Text(shown == null ? '이전 내용' : label(shown)),
      content: SizedBox(
        width: 520,
        child: switch (_items) {
          null => const SizedBox(
            height: 80,
            child: Center(child: CircularProgressIndicator()),
          ),
          [] => const Text('저장된 내용이 없습니다.'),
          _ when shown != null => SingleChildScrollView(child: SelectableText(_body)),
          final items => ListView(
            shrinkWrap: true,
            children: [
              for (final r in items)
                ListTile(
                  title: Text(label(r)),
                  subtitle: Text(r.preview, maxLines: 1, overflow: TextOverflow.ellipsis),
                  onTap: () => _open(r),
                ),
            ],
          ),
        },
      ),
      actions: [
        if (shown != null) ...[
          TextButton(
            onPressed: () => setState(() => _shown = null),
            child: const Text('목록'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, _body),
            child: const Text('이 내용으로 되돌리기'),
          ),
        ] else
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('닫기')),
      ],
    );
  }
}
