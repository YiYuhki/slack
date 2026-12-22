import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:maru/format.dart';
import 'package:maru/models.dart';
import 'package:maru/wav.dart';

const id = '0198f000-0000-7000-8000-000000000001';
const id2 = '0198f000-0000-7000-8000-000000000002';

Member member(String id, String name) => Member.fromJson({
  'id': id,
  'display_name': name,
  'email': '',
  'avatar_color': 0,
  'status_emoji': '',
  'status_text': '',
  'role': 'member',
  'online': false,
});

String render(String body) => parseMarkup(body, (_) => '철수').join('|');

void main() {
  test('markup', () {
    expect(render('a *b* _c_ ~d~'), 'a []|b[bold]| []|c[italic]| []|d[strike]');
    expect(render('*굵게*는'), '굵게[bold]|는[]');
    expect(render('*a _b_*'), 'a [bold]|b[bold, italic]');
    expect(render('snake_case_name 2*3*4'), 'snake_case_name 2*3*4[]');
    expect(render('`*x*`'), '*x*[code]');
    expect(render('```\na\n b\n```'), 'a\n b[codeBlock]');
    expect(render('(https://a.kr/b_c_d).'), '([]|https://a.kr/b_c_d[link]|).[]');
    expect(render('<@$id>님 <!channel>'), '@철수[mention]|님 []|@채널[mention]');
    String custom(String body) =>
        parseMarkup(body, (_) => '', const {}, {'곰', '30'}).join('|');
    expect(custom('안녕:곰: 10:30:15'), '안녕[]|곰[emoji]| 10:30:15[]');
    expect(custom('*:곰:* :x:'), '곰[bold, emoji]| :x:[]');
  });

  test('mentions survive a round trip', () {
    final members = [member(id, 'Ann'), member(id2, 'Ann Lee')];
    String encode(String s, [Map<String, String> picked = const {}]) =>
        encodeMentions(s, members, picked);
    expect(encode('@Ann Lee님, @Ann!'), '<@$id2>님, <@$id>!');
    expect(encode('@Annex a@Ann @채널'), '@Annex a@Ann <!channel>');
    expect(encode('@Ann', {'Ann': id2}), '<@$id2>');
    expect(decodeMentions('<@$id> <!channel>', (_) => 'Ann'), '@Ann @채널');
  });

  test('a caret stays with its text when others edit', () {
    expect(moveCaret('ab', 'xxab', 1), 3); // before it
    expect(moveCaret('ab', 'abxx', 1), 1); // after it
    expect(moveCaret('abcd', 'ad', 2), 1); // around it
    expect(moveCaret('', 'abc', 0), 0);
    expect(moveCaret('aa', 'aaa', 2), 2);
  });

  test('voice messages are valid WAV files', () {
    final file = wavFile(Uint8List(bytesPerSecond));
    final header = ByteData.sublistView(file);
    expect(String.fromCharCodes(file.take(4)), 'RIFF');
    expect(String.fromCharCodes(file.sublist(36, 40)), 'data');
    expect(header.getUint32(4, Endian.little), file.length - 8);
    expect(header.getUint32(40, Endian.little), file.length - 44);
  });
}
