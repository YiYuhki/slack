import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../api.dart';
import '../clipboard.dart';
import '../format.dart';
import '../models.dart';
import '../notifier.dart';
import '../store.dart';
import 'common.dart';
import 'emoji_picker.dart';
import 'later.dart';
import 'poll.dart';
import 'voice.dart';

/// [child] with the [composer] below it, which scrolls once it needs more than all the room.
class AboveComposer extends StatelessWidget {
  const AboveComposer({super.key, required this.child, required this.composer});
  final Widget child;
  final Widget? composer;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (_, box) => Column(
      children: [
        Expanded(child: child),
        ConstrainedBox(
          constraints: BoxConstraints(maxHeight: box.maxHeight),
          child: SingleChildScrollView(reverse: true, child: composer),
        ),
      ],
    ),
  );
}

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
  State<Composer> createState() => ComposerState();
}

class ComposerState extends State<Composer> {
  static final _mention = RegExp(r'(?:^|\s)@([^\s@]*)$');

  late final Store _store = context.read<Store>();
  late final TextEditingController _text;
  final _focus = FocusNode();
  late final Uploads _uploads;
  late final void Function() _stopListening;
  final _picked = <String, String>{};
  bool _broadcast = false, _busy = false, _recording = false;

  /// Enter pressed while an IME was composing: the newline that follows means "send".
  bool _enterInComposition = false;
  List<(String name, String? id)> _suggestions = [];
  int _highlight = 0;
  final _card = GlobalKey();

  List<Upload> get _files => _uploads.files;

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
    _uploads = edited == null
        ? _store.uploads.putIfAbsent(_draftKey, Uploads.new)
        : Uploads();
    _uploads.addListener(_onUploads);
    _focus.onKeyEvent = _onKey;
    if (edited != null) {
      // `autofocus` does nothing while another field, such as the one below, has the focus.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focus.requestFocus();
      });
    }
    _stopListening = listenForPastedFiles((files) {
      if (_focus.hasFocus) addFiles(files);
    });
  }

  void _onUploads() => setState(() {});

  @override
  void dispose() {
    _uploads.removeListener(_onUploads);
    if (widget.editing == null) _store.drafts[_draftKey] = _text.text;
    _stopListening();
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
            for (final m in _store.people)
              if (m.name.toLowerCase().contains(query)) (m.name, m.id),
            if (channelMention.startsWith(query)) (channelMention, null),
          ].take(_room).toList();
    if (!listEquals(next, _suggestions)) {
      setState(() {
        _suggestions = next;
        _highlight = 0;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final card = _card.currentContext;
        if (card != null && card.mounted) Scrollable.ensureVisible(card);
      });
    }
  }

  /// How many suggestions fit; a phone on its side with its keyboard open leaves little.
  int get _room {
    // Not from MediaQuery, where the scaffold has taken the keyboard out already.
    final screen = MediaQueryData.fromView(View.of(context));
    return ((screen.size.height - screen.viewInsets.bottom - 180) ~/ 60).clamp(1, 6);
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
    final keys = HardwareKeyboard.instance;
    if (!kIsWeb &&
        !isMobile &&
        key == LogicalKeyboardKey.keyV &&
        (keys.isControlPressed || keys.isMetaPressed)) {
      _paste();
      return KeyEventResult.handled;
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

  void _insert(String text) {
    final sel = _text.selection;
    final end = _text.text.length;
    _replace(sel.isValid ? sel.start : end, sel.isValid ? sel.end : end, text);
  }

  Future<void> _addEmoji() async {
    final emoji = await pickEmoji(context);
    if (emoji != null) _insert(emoji);
  }

  /// Desktop only: attaches files and images, and pastes text as usual.
  Future<void> _paste() async {
    final files = await readPastedFiles();
    if (files.isNotEmpty) return addFiles(files);
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    if (text != null && mounted) _insert(text);
  }

  Future<void> _attach() async => addFiles([
    for (final f in await FilePicker.pickFiles())
      await pick(f.name, f.length(), f.readAsBytes),
  ]);

  Future<void> addFiles(List<PickedFile> files) async {
    if (!mounted || widget.editing != null) return;
    final uploads = [
      for (final f in files)
        if (f.bytes case final bytes? when bytes.length <= maxUpload)
          Upload(f.name, bytes),
    ];
    if (uploads.length < files.length) {
      _store.notices.add('${maxUpload >> 20}MB가 넘는 파일은 첨부할 수 없습니다');
    }
    _uploads.change(() => _files.addAll(uploads));
    _focus.requestFocus();
    for (final u in uploads) {
      if (!_files.contains(u)) continue; // removed again
      final ok = await _store.attempt(() async {
        u.file = await _store.api.upload(
          u.name,
          u.bytes,
          onProgress: (p) => _uploads.change(() => u.progress = p),
        );
      });
      _uploads.change(() {
        if (!ok) _files.remove(u);
      });
    }
  }

  void _record() {
    if (_store.call.active) {
      _store.notices.add('통화 중에는 녹음할 수 없습니다');
      return;
    }
    setState(() => _recording = true);
  }

  Future<void> _schedule() async {
    final body = encodeMentions(_text.text, _store.members.values, _picked);
    if (body.trim().isEmpty || _files.isNotEmpty) {
      _store.notices.add(_files.isEmpty ? '보낼 내용을 먼저 입력하세요' : '파일은 예약해서 보낼 수 없습니다');
      return;
    }
    final at = await pickMoment(context, '언제 보낼까요?');
    if (at == null) return;
    final ok = await _store.attempt(
      () => _store.schedule(widget.channelId, body, at, parentId: widget.parentId),
    );
    if (!ok) return;
    if (mounted) _text.clear();
    _store.notices.add('${momentLabel(at)}에 보내도록 예약했습니다');
  }

  Future<void> _submit() async {
    final raw = _text.text;
    if (_busy || (raw.trim().isEmpty && _files.isEmpty && widget.editing == null)) return;
    if (_files.any((f) => f.file == null)) {
      _store.notices.add('파일을 다 올리면 보낼 수 있습니다');
      return;
    }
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
    _uploads.change(_files.clear);
    final ok = await _store.attempt(
      () => _store.send(
        widget.channelId,
        body,
        parentId: widget.parentId,
        broadcast: _broadcast,
        files: [for (final f in files) f.file!],
      ),
    );
    _busy = false;
    if (!mounted) {
      if (ok) return;
      _store.drafts[_draftKey] = [raw, ?_store.drafts[_draftKey]].join('\n').trimRight();
      _uploads.change(() => _files.insertAll(0, files));
      return;
    }
    if (!ok) {
      _text.text = _text.text.isEmpty ? raw : '$raw\n${_text.text}';
      _uploads.change(() => _files.insertAll(0, files));
    } else if (_broadcast) {
      setState(() => _broadcast = false); // meant for that one reply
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
            key: _card,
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
                          avatar: f.file == null
                              ? CircularProgressIndicator(
                                  value: f.progress < 1 ? f.progress : null,
                                  strokeWidth: 2,
                                )
                              : f.file!.isImage
                              ? Image.memory(f.bytes, fit: BoxFit.cover, cacheHeight: 96)
                              : const Icon(Icons.insert_drive_file_outlined),
                          label: Text(f.name),
                          onDeleted: () => _uploads.change(() => _files.remove(f)),
                        ),
                    ],
                  ),
                ),
              if (_recording)
                VoiceRecorder(
                  onDone: (file) {
                    setState(() => _recording = false);
                    if (file != null) addFiles([file]);
                  },
                ),
              TextField(
                controller: _text,
                focusNode: _focus,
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
                    if (!editing)
                      PopupMenuButton<VoidCallback>(
                        tooltip: '더 보내기',
                        icon: const Icon(Icons.add_circle_outline, size: 20),
                        onSelected: (run) => run(),
                        itemBuilder: (_) => [
                          for (final (icon, label, run) in [
                            (Icons.mic_none, '음성 메시지', _record),
                            (
                              Icons.poll_outlined,
                              '투표 만들기',
                              () => showPollEditor(
                                context,
                                widget.channelId,
                                widget.parentId,
                              ),
                            ),
                            (Icons.schedule_send_outlined, '예약 전송', _schedule),
                          ])
                            PopupMenuItem(
                              value: run,
                              child: Row(
                                spacing: 12,
                                children: [Icon(icon), Text(label)],
                              ),
                            ),
                        ],
                      ),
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
