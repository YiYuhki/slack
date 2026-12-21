import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../store.dart';
import 'common.dart';

/// One entry of assets/emoji/emoji.json, which is generated from emojibase (MIT).
class _Emoji {
  _Emoji(List<dynamic> j)
    : text = j[0],
      group = j[1],
      label = j[2],
      keywords = '${j[2]} ${j[3]}'.toLowerCase();
  final String text, label, keywords;
  final int group;
}

final Future<List<_Emoji>> _all = rootBundle
    .loadString('assets/emoji/emoji.json')
    .then((s) => [for (final e in jsonDecode(s) as List) _Emoji(e)]);

const _groups = [
  ('😀', '표정'),
  ('👋', '사람'),
  ('🐻', '동물과 자연'),
  ('🍔', '음식'),
  ('✈️', '여행과 장소'),
  ('⚽', '활동'),
  ('💡', '사물'),
  ('❤️', '기호'),
  ('🏁', '깃발'),
];

/// Kept while the app runs, newest first.
final _recent = <String>['👍', '❤️', '😂', '🎉', '👀', '✅', '🙏', '🔥'];

/// Returns an emoji character, or `:name:` for a custom one.
Future<String?> pickEmoji(BuildContext context) async {
  final picked = await showDialog<String>(
    context: context,
    builder: (_) => const _EmojiPicker(),
  );
  if (picked != null) {
    _recent
      ..remove(picked)
      ..insert(0, picked);
    if (_recent.length > 24) _recent.removeLast();
  }
  return picked;
}

class _EmojiPicker extends StatefulWidget {
  const _EmojiPicker();

  @override
  State<_EmojiPicker> createState() => _EmojiPickerState();
}

class _EmojiPickerState extends State<_EmojiPicker> {
  /// Index into [_groups], or -1 for recent and custom emoji.
  int _group = -1;
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final custom = context.read<Store>().emoji.keys;
    final scheme = Theme.of(context).colorScheme;
    return Dialog(
      child: SizedBox(
        width: 400,
        height: 440,
        child: FutureBuilder(
          future: _all,
          builder: (context, snap) {
            final words = _query.toLowerCase().split(RegExp(r'\s+'));
            bool matches(String text) => words.every(text.contains);
            final all = snap.data ?? const <_Emoji>[];
            // (emoji, label)
            final shown = <(String, String)>[
              if (_query.trim().isNotEmpty) ...[
                for (final name in custom)
                  if (matches(name)) (':$name:', name),
                for (final e in all)
                  if (matches(e.keywords)) (e.text, e.label),
              ] else if (_group < 0) ...[
                for (final e in _recent)
                  if (!e.startsWith(':') || custom.contains(e.replaceAll(':', '')))
                    (e, e),
                for (final name in custom)
                  if (!_recent.contains(':$name:')) (':$name:', name),
              ] else
                for (final e in all)
                  if (e.group == _group) (e.text, e.label),
            ];
            Widget tab(int i, String icon, String label) => Expanded(
              child: Tooltip(
                message: label,
                child: InkWell(
                  onTap: () => setState(() {
                    _group = i;
                    _query = '';
                  }),
                  child: Container(
                    height: 38,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      border: Border(
                        bottom: BorderSide(
                          width: 2,
                          color: _group == i && _query.isEmpty
                              ? scheme.primary
                              : Colors.transparent,
                        ),
                      ),
                    ),
                    child: Text(icon, style: const TextStyle(fontSize: 17)),
                  ),
                ),
              ),
            );
            return Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
                  child: TextField(
                    autofocus: true,
                    decoration: const InputDecoration(
                      isDense: true,
                      hintText: '이모지 검색 (한국어, 영어)',
                      prefixIcon: Icon(Icons.search, size: 18),
                    ),
                    onChanged: (v) => setState(() => _query = v),
                    onSubmitted: (_) {
                      if (shown.isNotEmpty) Navigator.pop(context, shown.first.$1);
                    },
                  ),
                ),
                Row(
                  children: [
                    tab(-1, '🕘', '최근 및 커스텀'),
                    for (final (i, (icon, label)) in _groups.indexed) tab(i, icon, label),
                  ],
                ),
                Expanded(
                  child: shown.isEmpty
                      ? Center(
                          child: snap.hasData
                              ? const Text('일치하는 이모지가 없습니다')
                              : const CircularProgressIndicator(),
                        )
                      : GridView.builder(
                          key: ValueKey('$_group$_query'),
                          padding: const EdgeInsets.all(8),
                          gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                            maxCrossAxisExtent: 46,
                          ),
                          itemCount: shown.length,
                          itemBuilder: (context, i) => Tooltip(
                            message: shown[i].$2,
                            child: InkWell(
                              borderRadius: BorderRadius.circular(8),
                              onTap: () => Navigator.pop(context, shown[i].$1),
                              child: Center(child: EmojiView(shown[i].$1, size: 24)),
                            ),
                          ),
                        ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
