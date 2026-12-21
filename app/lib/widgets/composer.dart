import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../format.dart';
import '../models.dart';
import '../store.dart';
import 'common.dart';

/// Message input with mention completion. Also used, with [editing], to edit in place.
class Composer extends StatefulWidget {
  const Composer({
    super.key,
    required this.channelId,
    required this.hint,
    this.parentId,
    this.editing,
    this.onDone,
  });
  final String channelId, hint;
  final String? parentId;
  final Message? editing;
  final VoidCallback? onDone;

  @override
  State<Composer> createState() => _ComposerState();
}

class _ComposerState extends State<Composer> {
  static final _mention = RegExp(r'(?:^|\s)@([^\s@]*)$');

  late final Store _store = context.read<Store>();
  late final TextEditingController _text;
  final _focus = FocusNode();
  final _files = <Attachment>[];
  final _picked = <String, String>{};
  bool _broadcast = false, _busy = false;

  /// Enter pressed while an IME was composing: the newline that follows means "send".
  bool _enterInComposition = false;
  List<(String name, String? id)> _suggestions = [];
  int _highlight = 0;

  String get _draftKey => '${widget.channelId}|${widget.parentId}';

  @override
  void initState() {
    super.initState();
    final edited = widget.editing;
    if (edited != null) {
      for (final m in RegExp('<@([0-9a-fA-F-]{36})>').allMatches(edited.body)) {
        _picked[_store.nameOf(m[1]!)] = m[1]!;
      }
    }
    _text = TextEditingController(
      text: edited == null ? _store.drafts[_draftKey] : _store.plain(edited),
    )..addListener(_onText);
    _focus.onKeyEvent = _onKey;
  }

  @override
  void dispose() {
    if (widget.editing == null) _store.drafts[_draftKey] = _text.text;
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  bool get _composing =>
      _text.value.composing.isValid && !_text.value.composing.isCollapsed;

  void _onText() {
    final value = _text.value;
    final caret = value.selection.baseOffset;
    if (_enterInComposition && !_composing) {
      _enterInComposition = false;
      if (caret > 0 && value.text[caret - 1] == '\n') {
        _text.text = value.text.replaceRange(caret - 1, caret, '');
        _submit();
        return;
      }
    }
    final query = caret < 0
        ? null
        : _mention.firstMatch(value.text.substring(0, caret))?[1]?.toLowerCase();
    final next = query == null
        ? <(String, String?)>[]
        : [
            for (final m in _store.members.values)
              if (m.name.toLowerCase().contains(query)) (m.name, m.id),
            if (channelMention.startsWith(query)) (channelMention, null),
          ].take(6).toList();
    if (!listEquals(next, _suggestions)) {
      setState(() {
        _suggestions = next;
        _highlight = 0;
      });
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent e) {
    if (e is KeyUpEvent) return KeyEventResult.ignored;
    final key = e.logicalKey;
    final enter =
        key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter;
    if (_composing) {
      _enterInComposition = enter && !HardwareKeyboard.instance.isShiftPressed;
      return KeyEventResult.ignored;
    }
    _enterInComposition = false;
    if (_suggestions.isNotEmpty) {
      final step = switch (key) {
        LogicalKeyboardKey.arrowDown => 1,
        LogicalKeyboardKey.arrowUp => -1,
        _ => 0,
      };
      if (step != 0) {
        setState(() => _highlight = (_highlight + step) % _suggestions.length);
        return KeyEventResult.handled;
      }
      if (enter || key == LogicalKeyboardKey.tab) {
        _insertMention(_suggestions[_highlight]);
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.escape) {
        setState(() => _suggestions = []);
        return KeyEventResult.handled;
      }
    }
    if (enter && !HardwareKeyboard.instance.isShiftPressed) {
      _submit();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape && widget.editing != null) {
      widget.onDone?.call();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _insertMention((String, String?) who) {
    final (name, id) = who;
    if (id != null) _picked[name] = id;
    final caret = _text.selection.baseOffset;
    final start = _text.text.substring(0, caret).lastIndexOf('@');
    _replace(start, caret, '@$name ');
  }

  void _replace(int start, int end, String text) {
    _text.value = TextEditingValue(
      text: _text.text.replaceRange(start, end, text),
      selection: TextSelection.collapsed(offset: start + text.length),
    );
    _focus.requestFocus();
  }

  Future<void> _addEmoji() async {
    final emoji = await pickEmoji(context);
    if (emoji == null) return;
    final sel = _text.selection;
    final end = _text.text.length;
    _replace(sel.isValid ? sel.start : end, sel.isValid ? sel.end : end, emoji);
  }

  Future<void> _attach() async {
    final picked = await FilePicker.pickFiles();
    for (final f in picked) {
      final ok = await _store.attempt(() async {
        final a = await _store.api.upload(f.name, await f.readAsBytes());
        if (mounted) setState(() => _files.add(a));
      });
      if (!ok) break;
    }
  }

  Future<void> _submit() async {
    final raw = _text.text;
    if (_busy || (raw.trim().isEmpty && _files.isEmpty && widget.editing == null)) return;
    final body = encodeMentions(raw, _store.members.values, _picked);
    final files = [..._files];
    _busy = true;
    if (widget.editing case final m?) {
      if (await _store.attempt(() => _store.editMessage(m, body))) widget.onDone?.call();
      _busy = false;
      return;
    }
    // Clear first so typing can continue; restore the text if sending fails.
    _text.clear();
    setState(_files.clear);
    final ok = await _store.attempt(
      () => _store.send(
        widget.channelId,
        body,
        parentId: widget.parentId,
        broadcast: _broadcast,
        files: files,
      ),
    );
    _busy = false;
    if (!mounted) {
      if (!ok) _store.drafts[_draftKey] = raw;
      return;
    }
    if (!ok) {
      _text.text = _text.text.isEmpty ? raw : '$raw\n${_text.text}';
      setState(() => _files.insertAll(0, files));
    }
    _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final editing = widget.editing != null;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_suggestions.isNotEmpty)
          Card(
            margin: const EdgeInsets.fromLTRB(12, 0, 12, 4),
            child: Column(
              children: [
                for (final (i, who) in _suggestions.indexed)
                  ListTile(
                    dense: true,
                    selected: i == _highlight,
                    selectedTileColor: scheme.primaryContainer,
                    leading: who.$2 == null
                        ? const Icon(Icons.campaign_outlined)
                        : Avatar(who.$2!, size: 24),
                    title: Text(who.$1),
                    subtitle: who.$2 == null ? const Text('이 채널의 모두에게 알림') : null,
                    onTap: () => _insertMention(who),
                  ),
              ],
            ),
          ),
        Container(
          margin: EdgeInsets.fromLTRB(editing ? 0 : 12, 0, editing ? 0 : 12, 4),
          decoration: BoxDecoration(
            border: Border.all(color: scheme.outline.withValues(alpha: .6)),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_files.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(10, 8, 10, 0),
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final f in _files)
                        InputChip(
                          label: Text(f.name),
                          onDeleted: () => setState(() => _files.remove(f)),
                        ),
                    ],
                  ),
                ),
              TextField(
                controller: _text,
                focusNode: _focus,
                autofocus: editing,
                minLines: 1,
                maxLines: 10,
                keyboardType: TextInputType.multiline,
                onChanged: (_) {
                  if (!editing) _store.sendTyping(widget.channelId, widget.parentId);
                },
                decoration: InputDecoration(
                  hintText: widget.hint,
                  border: InputBorder.none,
                  contentPadding: const EdgeInsets.fromLTRB(14, 12, 14, 6),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 0, 6, 4),
                child: Row(
                  children: [
                    if (!editing)
                      IconButton(
                        tooltip: '파일 첨부',
                        onPressed: _attach,
                        icon: const Icon(Icons.attach_file, size: 20),
                      ),
                    IconButton(
                      tooltip: '이모지',
                      onPressed: _addEmoji,
                      icon: const Icon(Icons.mood, size: 20),
                    ),
                    if (widget.parentId != null)
                      Expanded(
                        child: InkWell(
                          onTap: () => setState(() => _broadcast = !_broadcast),
                          child: Row(
                            children: [
                              Checkbox(
                                value: _broadcast,
                                onChanged: (v) => setState(() => _broadcast = v!),
                              ),
                              const Flexible(
                                child: Text('채널에도 보내기', overflow: TextOverflow.ellipsis),
                              ),
                            ],
                          ),
                        ),
                      ),
                    if (widget.parentId == null) const Spacer(),
                    if (editing)
                      TextButton(onPressed: widget.onDone, child: const Text('취소')),
                    IconButton.filled(
                      tooltip: editing ? '저장' : '보내기',
                      onPressed: _submit,
                      icon: Icon(editing ? Icons.check : Icons.arrow_upward, size: 18),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        if (!editing) _TypingLine(widget.channelId, widget.parentId),
      ],
    );
  }
}

class _TypingLine extends StatelessWidget {
  const _TypingLine(this.channelId, this.parentId);
  final String channelId;
  final String? parentId;

  @override
  Widget build(BuildContext context) {
    final names = context.watch<Store>().typingNames(channelId, parentId);
    return Container(
      height: 20,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Text(switch (names.length) {
        0 => '',
        1 || 2 => '${names.join(', ')}님이 입력 중…',
        _ => '여러 명이 입력 중…',
      }, style: Theme.of(context).textTheme.bodySmall),
    );
  }
}
