import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../format.dart';
import '../store.dart';

/// "보낸 사람: 철수 · 파일 있음", for the header of the results.
String describeSearch(Store s, SearchQuery q) => [
  if (q.text.isNotEmpty) '"${q.text}"',
  if (q.from case final id?) '보낸 사람: ${s.nameOf(id)}',
  if (q.channel case final id?)
    if (s.channelById(id) case final c?) '대화: ${s.titleOf(c)}',
  if (q.after case final d?) '${dayLabel(d)}부터',
  if (q.before case final d?) '${dayLabel(d.subtract(const Duration(days: 1)))}까지',
  if (q.hasFile) '파일 있음',
].join(' · ');

void showSearchFilters(BuildContext context, String text) => showDialog(
  context: context,
  builder: (_) => _SearchFilters(text, context.read<Store>().feed?.search),
);

class _SearchFilters extends StatefulWidget {
  const _SearchFilters(this.text, this.last);
  final String text;
  final SearchQuery? last;

  @override
  State<_SearchFilters> createState() => _SearchFiltersState();
}

class _SearchFiltersState extends State<_SearchFilters> {
  late final _text = TextEditingController(text: widget.text);
  late String? _from = widget.last?.from, _channel = widget.last?.channel;
  late DateTime? _after = widget.last?.after, _before = widget.last?.before;
  late bool _hasFile = widget.last?.hasFile ?? false;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _search() {
    Navigator.pop(context);
    context.read<Store>().openFeed(
      FeedKind.search,
      search: SearchQuery(
        text: _text.text.trim(),
        from: _from,
        channel: _channel,
        after: _after,
        before: _before,
        hasFile: _hasFile,
      ),
    );
  }

  Widget _choice(
    String label,
    String? value,
    Map<String, String> options,
    void Function(String?) onChanged,
  ) => DropdownButtonFormField<String?>(
    isExpanded: true,
    initialValue: options.containsKey(value) ? value : null,
    decoration: InputDecoration(labelText: label),
    items: [
      const DropdownMenuItem(child: Text('전체')),
      for (final e in options.entries)
        DropdownMenuItem(
          value: e.key,
          child: Text(e.value, overflow: TextOverflow.ellipsis),
        ),
    ],
    onChanged: onChanged,
  );

  /// [offset] turns the last day searched into the exclusive end the server expects.
  Widget _date(
    String label,
    DateTime? value,
    void Function(DateTime?) onChanged, {
    int offset = 0,
  }) => Expanded(
    child: OutlinedButton(
      onPressed: () async {
        final now = DateTime.now();
        final day = await showDatePicker(
          context: context,
          firstDate: DateTime(now.year - 10),
          lastDate: now,
        );
        setState(
          () => onChanged(
            day == null ? null : DateTime(day.year, day.month, day.day + offset),
          ),
        );
      },
      child: Text(
        value == null
            ? label
            : '$label: ${dayLabel(DateTime(value.year, value.month, value.day - offset))}',
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final s = context.read<Store>();
    return AlertDialog(
      title: const Text('상세 검색'),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 14,
          children: [
            TextField(
              controller: _text,
              autofocus: true,
              decoration: const InputDecoration(labelText: '검색어 (비워 둘 수 있음)'),
              onSubmitted: (_) => _search(),
            ),
            _choice('보낸 사람', _from, {
              for (final m in s.members.values) m.id: m.name,
            }, (v) => _from = v),
            _choice('대화', _channel, {
              for (final c in s.channels) c.id: '${c.isDm ? '' : '# '}${s.titleOf(c)}',
            }, (v) => _channel = v),
            Row(
              spacing: 8,
              children: [
                _date('시작일', _after, (d) => _after = d),
                _date('종료일', _before, (d) => _before = d, offset: 1),
              ],
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('파일이 있는 메시지만'),
              value: _hasFile,
              onChanged: (v) => setState(() => _hasFile = v),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('취소')),
        FilledButton(onPressed: _search, child: const Text('검색')),
      ],
    );
  }
}
