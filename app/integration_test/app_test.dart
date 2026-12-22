import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:maru/api.dart';
import 'package:maru/main.dart';
import 'package:maru/screens/home.dart';
import 'package:maru/store.dart';
import 'package:maru/widgets/composer.dart';
import 'package:material_ui/material_ui.dart';

/// The whole app on a real device against a real server that has no email set up:
/// flutter test integration_test -d DEVICE --dart-define=SERVER=http://10.0.2.2:8080
const _server = String.fromEnvironment('SERVER', defaultValue: 'http://localhost:8080');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('sign up, talk, share a file and come back', (tester) async {
    Future<void> see(Finder f) async {
      final end = DateTime.now().add(const Duration(seconds: 30));
      while (f.evaluate().isEmpty) {
        if (DateTime.now().isAfter(end)) {
          final texts = tester.widgetList<Text>(find.byType(Text)).map((t) => t.data);
          fail('$f did not appear. On screen: ${texts.toList()}');
        }
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pump(const Duration(milliseconds: 400)); // let it slide in
    }

    Future<void> tap(Finder f) async {
      await see(f);
      await tester.ensureVisible(f.last);
      await tester.tap(f.last);
      await tester.pump(const Duration(milliseconds: 400));
    }

    Future<void> type(String label, String text) async {
      final field = find.widgetWithText(TextField, label);
      await see(field);
      await tester.enterText(field.last, text);
      await tester.pump();
    }

    var store = Store();
    await store.boot();
    if (store.me != null) await store.logout();
    await tester.pumpWidget(MaruApp(store: store));

    final run = DateTime.now().millisecondsSinceEpoch;
    await tap(find.text('새 계정 만들기'));
    await type('서버 주소', _server);
    await type('이름', '가람');
    await type('이메일', 'device$run@example.com');
    await type('비밀번호', 'password123');
    await tap(find.widgetWithText(FilledButton, '가입하기'));
    await type('새 워크스페이스 이름', '기기팀');
    await tap(find.widgetWithText(FilledButton, '만들기'));
    await see(find.byType(HomeScreen));
    await see(find.text('잡담'));

    // A message with a file, sent from here.
    await tap(find.text('잡담'));
    await see(find.byType(Composer));
    final composer = tester.state<ComposerState>(find.byType(Composer));
    await composer.addFiles([
      (name: '메모.txt', bytes: Uint8List.fromList(utf8.encode('안녕'))),
    ]);
    await tester.enterText(
      find.descendant(of: find.byType(Composer), matching: find.byType(TextField)),
      '기기에서 보냅니다 👍',
    );
    await tester.pump();
    await tap(find.byTooltip('보내기'));
    await see(find.textContaining('기기에서 보냅니다', findRichText: true));
    await see(find.textContaining('메모.txt'));
    final sent = store.history(store.channelId!).items.last;
    expect(utf8.decode(await store.api.download(sent.files.single.id)), '안녕');

    // Someone else answers, which arrives over the live connection.
    final other = Api();
    final account = await other.post('/auth/register', {
      'email': 'other$run@example.com',
      'password': 'password123',
      'display_name': '나래',
    });
    other.token = account['token'];
    await other.post('/workspaces/join', {'invite_code': store.workspace!.inviteCode});
    await other.post('/channels/${store.channelId}/messages', {'body': '잘 받았어요'});
    await see(find.textContaining('잘 받았어요', findRichText: true));

    // Started again, it is still signed in.
    await tester.pumpWidget(const SizedBox());
    store = Store();
    await tester.pumpWidget(MaruApp(store: store..boot()));
    await see(find.byType(HomeScreen));
    await see(find.text('잡담'));
    expect(store.me!.displayName, '가람');
    await store.logout();
    await see(find.text('새 계정 만들기'));
  }, timeout: const Timeout(Duration(minutes: 5)));
}
