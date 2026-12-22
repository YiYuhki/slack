/// Message markup: `*bold*`, `_italic_`, `~strike~`, code, links and mentions.
library;

import 'package:intl/intl.dart';

import 'models.dart';

enum Style { bold, italic, strike, code, codeBlock, link, mention, emoji }

class Segment {
  Segment(this.text, [this.styles = const {}, this.userId]);
  final String text;
  final Set<Style> styles;

  /// Set for a mention of one person; null for `@채널`.
  final String? userId;

  @override
  String toString() => '$text${styles.map((s) => s.name).toList()}';
}

const channelMention = '채널';

final _token = RegExp(
  r'```\n?([\s\S]+?)\n?```' // 1: code block
  r'|`([^`\n]+)`' // 2: inline code
  r'|<@([0-9a-fA-F-]{36})>' // 3: person
  r'|(<!channel>)' // 4: everyone
  r'|(https?://[^\s<>]+[^\s<>.,!?;:)\]}"' // 5: link, without trailing punctuation
  "'"
  r'])'
  r'|(?<![\w*])\*(?!\s)([^*\n]+?)(?<!\s)\*(?![\w*])' // 6: bold
  r'|(?<![\w_])_(?!\s)([^_\n]+?)(?<!\s)_(?![\w_])' // 7: italic
  r'|(?<![\w~])~(?!\s)([^~\n]+?)(?<!\s)~(?![\w~])' // 8: strike
  r'|(?<![\w:]):([a-z0-9_\-가-힣]{1,32}):(?!\w)', // 9: custom emoji
);

List<Segment> parseMarkup(
  String body,
  String Function(String userId) nameOf, [
  Set<Style> outer = const {},
  Set<String> emoji = const {},
]) {
  final out = <Segment>[];
  var last = 0;
  for (final m in _token.allMatches(body)) {
    if (m[9] != null && !emoji.contains(m[9])) continue; // ordinary text
    if (m.start > last) out.add(Segment(body.substring(last, m.start), outer));
    last = m.end;
    void add(String text, Style style, [String? userId]) =>
        out.add(Segment(text, {...outer, style}, userId));
    void nest(String inner, Style style) =>
        out.addAll(parseMarkup(inner, nameOf, {...outer, style}, emoji));
    if (m[1] case final s?) {
      add(s, Style.codeBlock);
    } else if (m[2] case final s?) {
      add(s, Style.code);
    } else if (m[3] case final id?) {
      add('@${nameOf(id)}', Style.mention, id);
    } else if (m[4] != null) {
      add('@$channelMention', Style.mention);
    } else if (m[5] case final s?) {
      add(s, Style.link);
    } else if (m[6] case final s?) {
      nest(s, Style.bold);
    } else if (m[7] case final s?) {
      nest(s, Style.italic);
    } else if (m[8] case final s?) {
      nest(s, Style.strike);
    } else if (m[9] case final s?) {
      add(s, Style.emoji);
    }
  }
  if (last < body.length) out.add(Segment(body.substring(last), outer));
  return out;
}

/// `<@id>` -> `@Name`, for the composer and one-line previews.
String decodeMentions(String body, String Function(String) nameOf) => body
    .replaceAllMapped(RegExp('<@([0-9a-fA-F-]{36})>'), (m) => '@${nameOf(m[1]!)}')
    .replaceAll('<!channel>', '@$channelMention');

/// `@Name` -> `<@id>`. [picked] settles people who share a name.
String encodeMentions(String text, Iterable<Member> members, Map<String, String> picked) {
  final ids = {for (final m in members) m.name: m.id, ...picked};
  final names = [...ids.keys, channelMention]
    ..sort((a, b) => b.length.compareTo(a.length)); // "Ann Lee" before "Ann"
  final pattern = RegExp(
    '(?<![A-Za-z0-9_.<])@(${names.map(RegExp.escape).join('|')})(?![A-Za-z0-9_])',
  );
  return text.replaceAllMapped(pattern, (m) {
    final id = ids[m[1]!];
    return id == null ? '<!channel>' : '<@$id>';
  });
}

/// Where a caret at [offset] belongs after someone else changed [before] into [after].
int moveCaret(String before, String after, int offset) {
  final shorter = before.length < after.length ? before.length : after.length;
  var same = 0;
  while (same < shorter && before.codeUnitAt(same) == after.codeUnitAt(same)) {
    same++;
  }
  if (offset <= same) return offset;
  var tail = 0;
  while (tail < shorter - same &&
      before.codeUnitAt(before.length - 1 - tail) ==
          after.codeUnitAt(after.length - 1 - tail)) {
    tail++;
  }
  return offset >= before.length - tail ? offset + after.length - before.length : same;
}

/// 1:05
String clockLabel(Duration d) =>
    '${d.inMinutes}:${'${d.inSeconds % 60}'.padLeft(2, '0')}';

String timeLabel(DateTime t) => DateFormat('HH:mm').format(t);

bool sameDay(DateTime a, DateTime b) =>
    a.year == b.year && a.month == b.month && a.day == b.day;

String dayLabel(DateTime t) {
  final now = DateTime.now();
  if (sameDay(t, now)) return '오늘';
  if (sameDay(t, DateTime(now.year, now.month, now.day - 1))) return '어제';
  final weekday = '월화수목금토일'[t.weekday - 1];
  final year = t.year == now.year ? '' : '${t.year}년 ';
  return '$year${t.month}월 ${t.day}일 ($weekday)';
}

String momentLabel(DateTime t) =>
    sameDay(t, DateTime.now()) ? timeLabel(t) : '${dayLabel(t)} ${timeLabel(t)}';
