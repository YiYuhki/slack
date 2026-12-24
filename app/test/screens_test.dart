import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:maru/api.dart';
import 'package:maru/main.dart';
import 'package:maru/models.dart';
import 'package:maru/screens/home.dart';
import 'package:maru/store.dart';
import 'package:maru/widgets/composer.dart';
import 'package:maru/widgets/dialogs.dart';
import 'package:maru/widgets/emoji_picker.dart';
import 'package:maru/widgets/message_tile.dart';
import 'package:maru/widgets/poll.dart';
import 'package:maru/widgets/search.dart';
import 'package:maru/widgets/settings.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_server.dart';

class _SlowUploads extends Api {
  _SlowUploads(MockClientHandler server) : super(client: MockClient(server));
  final done = Completer<Attachment>();

  @override
  Future<Attachment> upload(
    String name,
    Uint8List bytes, {
    void Function(double fraction)? onProgress,
  }) => done.future;
}

Future<Store> _open(
  WidgetTester tester,
  Size size,
  MockClientHandler server, {
  Api? api,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  tester.view.viewInsets = FakeViewPadding.zero;
  addTearDown(tester.view.reset);
  SharedPreferences.setMockInitialValues({'token': 't'});
  final store = Store(api: api ?? Api(client: MockClient(server)))..boot();
  await tester.pumpWidget(MaruApp(store: store));
  await _settle(tester);
  return store;
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 200));
  }
}

Future<void> _close(WidgetTester tester, Store store) async {
  await tester.pumpWidget(const SizedBox());
  await store.logout();
}

http.Response _json(Object body, [int status = 200]) =>
    http.Response.bytes(utf8.encode(jsonEncode(body)), status);

void main() {
  final dialogs = <String, void Function(BuildContext)>{
    'password': showPasswordEditor,
    'profile': showProfileEditor,
    'account deletion': showDeleteAccount,
    'notifications': showNotificationSettings,
    'channel': showChannelEditor,
    'search': (c) => showSearchFilters(c, 'x'),
    'workspace': showAddWorkspace,
    'poll': (c) => showPollEditor(c, 'c1', null),
    'quick switcher': showQuickSwitcher,
    'new message': showNewDm,
    'emoji': pickEmoji,
    'avatar': showAvatarEditor,
  };
  for (final MapEntry(key: name, value: show) in dialogs.entries) {
    testWidgets('the $name dialog fits a phone with its keyboard open', (tester) async {
      for (final (size, keyboard) in [
        (const Size(360, 640), 0.0),
        (const Size(360, 640), 300.0),
        (const Size(740, 360), 200.0),
      ]) {
        final store = await _open(tester, size, (req) async {
          final res = await fakeServer(req);
          if (req.url.path != '/api/me') return res;
          return _json({
            ...jsonDecode(utf8.decode(res.bodyBytes)) as Map,
            'quiet_start': 60,
            'quiet_end': 120,
          });
        });
        show(tester.element(find.byType(HomeScreen)));
        await _settle(tester);
        tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
        await _settle(tester);
        expect(tester.takeException(), isNull, reason: '$size, keyboard $keyboard');
        await _close(tester, store);
      }
    });
  }

  testWidgets('starting without a connection keeps the session', (tester) async {
    var online = false;
    final store = await _open(
      tester,
      const Size(360, 640),
      (req) => online ? fakeServer(req) : throw http.ClientException('offline'),
    );
    expect(find.text('다시 시도'), findsOneWidget);
    expect(find.text('비밀번호'), findsNothing);
    online = true;
    await tester.tap(find.text('다시 시도'));
    await _settle(tester);
    expect(find.byType(HomeScreen), findsOneWidget);
    await _close(tester, store);
  });

  testWidgets('a jump to an old reply loads and shows it', (tester) async {
    Json reply(int i) => {...message(i), 'id': 'r$i', 'parent_id': 'm1', 'body': '답글 $i'};
    final root = {...message(1), 'reply_count': 450};
    final store = await _open(tester, const Size(1280, 800), (req) async {
      if (!req.url.path.endsWith('/thread')) return fakeServer(req);
      final before = req.url.queryParameters['before'];
      final end = before == null ? 450 : int.parse(before.substring(1));
      return _json([
        root,
        for (var i = end < 200 ? 0 : end - 200; i < end; i++) reply(i),
      ]);
    });
    store.openMessage('c1', 'r100', parentId: 'm1');
    await _settle(tester);
    expect(store.threadComplete, isFalse);
    expect(store.thread, hasLength(401));
    expect(find.text('답글 100'), findsOneWidget);
    expect(find.text('답글 449'), findsNothing);
    await store.loadOlderReplies();
    await _settle(tester);
    expect(store.threadComplete, isTrue);
    expect([store.thread![1].body, store.thread!.length], ['답글 0', 451]);
    expect(find.text('답글 100'), findsOneWidget, reason: 'must not move');
    await _close(tester, store);
  });

  testWidgets('files of a draft wait while another conversation is open', (tester) async {
    Future<http.Response> server(http.Request req) async {
      final res = await fakeServer(req);
      if (!req.url.path.endsWith('/channels')) return res;
      final [channel as Map] = jsonDecode(utf8.decode(res.bodyBytes));
      return _json([
        channel,
        {...channel, 'id': 'c2', 'name': '둘째'},
      ]);
    }

    final api = _SlowUploads(server);
    final store = await _open(tester, const Size(1280, 800), server, api: api);
    await store.openChannel('c1');
    await _settle(tester);
    ComposerState composer() => tester.state(find.byType(Composer));
    composer().addFiles([(name: 'a.txt', bytes: Uint8List(3))]);
    await _settle(tester);
    expect(find.text('a.txt'), findsOneWidget);
    await store.openChannel('c2');
    await _settle(tester);
    expect(find.text('a.txt'), findsNothing);
    api.done.complete(
      Attachment.fromJson({
        'id': 'f9',
        'filename': 'a.txt',
        'content_type': 'text/plain',
        'size': 3,
      }),
    );
    await _settle(tester);
    await store.openChannel('c1');
    await _settle(tester);
    expect(find.text('a.txt'), findsOneWidget);
    expect(store.uploads['c1|null']!.files.single.file!.id, 'f9');
    await _close(tester, store);
    expect(store.uploads, isEmpty);
  });

  testWidgets('editing a message puts the cursor in it', (tester) async {
    final store = await _open(
      tester,
      const Size(390, 800),
      (req) async => req.url.queryParameters.containsKey('before')
          ? _json([])
          : await fakeServer(req),
    );
    store.openChannel('c1');
    await _settle(tester);
    // As after sending a message, when the cursor is still below.
    await tester.tap(find.byType(TextField).last);
    await _settle(tester);
    await tester.longPress(find.text('메시지 48', findRichText: true));
    await _settle(tester);
    await tester.tap(find.text('편집'));
    await _settle(tester);
    final edited = find.descendant(
      of: find.byType(MessageTile),
      matching: find.byType(TextField),
    );
    expect(tester.widget<TextField>(edited).focusNode!.hasFocus, isTrue);
    await _close(tester, store);
  });

  testWidgets('a long draft and mentions fit a phone on its side', (tester) async {
    for (final keyboard in [0.0, 200.0]) {
      final store = await _open(tester, const Size(740, 360), fakeServer);
      store.openChannel('c1');
      await _settle(tester);
      tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
      await _settle(tester);
      final field = find.descendant(
        of: find.byType(Composer),
        matching: find.byType(TextField),
      );
      for (final text in ['줄\n' * 12, '@']) {
        await tester.enterText(field, text);
        await _settle(tester);
        expect(tester.takeException(), isNull, reason: '$text, keyboard $keyboard');
      }
      expect(find.byType(ListTile).hitTestable(), findsWidgets);
      await _close(tester, store);
    }
  });

  testWidgets('a dialog closed before its answer arrives closes only once', (
    tester,
  ) async {
    final answer = Completer<http.Response>();
    final store = await _open(tester, const Size(1280, 800), (req) {
      return req.method == 'POST' && req.url.path.endsWith('/channels')
          ? answer.future
          : fakeServer(req);
    });
    showChannelEditor(tester.element(find.byType(HomeScreen)));
    await _settle(tester);
    await tester.enterText(find.widgetWithText(TextField, '이름'), '새 채널');
    await tester.tap(find.widgetWithText(FilledButton, '만들기'));
    await tester.pump();
    await tester.tap(find.text('취소'));
    await tester.pump(const Duration(milliseconds: 20)); // still fading out
    answer.complete(_json({'id': 'c1'}));
    await _settle(tester);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(HomeScreen), findsOneWidget);
    await _close(tester, store);
  });

  testWidgets('older saved messages can be loaded', (tester) async {
    final asked = <String?>[];
    Json saved(int i) => {
      ...message(i),
      'created_at': DateTime.utc(
        2026,
        1,
        2,
      ).subtract(Duration(minutes: i)).toIso8601String(),
    };
    final store = await _open(tester, const Size(360, 640), (req) async {
      if (!req.url.path.endsWith('/saved')) return fakeServer(req);
      asked.add(req.url.queryParameters['before']);
      // The first of the second page was the last of the page before.
      return _json([
        if (asked.length == 1)
          for (var i = 0; i < 100; i++) saved(i),
        if (asked.length == 2)
          for (var i = 99; i < 130; i++) saved(i),
      ]);
    });
    store.openFeed(FeedKind.saved);
    await _settle(tester);
    await tester.scrollUntilVisible(
      find.text('이전 메시지 보기'),
      2000,
      scrollable: find.byType(Scrollable).last,
      maxScrolls: 100,
    );
    await tester.tap(find.text('이전 메시지 보기'));
    await _settle(tester);
    expect(asked, [null, '2026-01-01T22:21:00.001Z']);
    expect(
      [for (final m in store.feed!.items!) m.id],
      [for (var i = 0; i < 130; i++) 'm$i'],
    );
    expect(find.text('이전 메시지 보기'), findsNothing);
    await _close(tester, store);
  });

  test('a page that is not from our server is an ordinary error', () async {
    final api = Api(client: MockClient((_) async => http.Response('<html>', 200)));
    await expectLater(api.get('/config'), throwsA(isA<ApiException>()));
  });

  test('files that are too large are not read', () async {
    final big = await pick('a', Future.value(maxUpload + 1), () => fail('read'));
    expect(big.bytes, isNull);
  });
}
