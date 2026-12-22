import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:maru/api.dart';
import 'package:maru/main.dart';
import 'package:maru/models.dart';
import 'package:maru/store.dart';
import 'package:maru/widgets/voice.dart';
import 'package:material_ui/material_ui.dart' show Icons;
import 'package:shared_preferences/shared_preferences.dart';

const _date = '2026-01-02T03:04:05Z';

Json _message(int i) => {
  'id': 'm$i',
  'channel_id': 'c1',
  'user_id': 'u${i % 3 + 1}',
  'parent_id': null,
  'body': i == 49 ? 'https://a.kr *굵게* <@u2>' : '메시지 $i',
  'bot_name': null,
  'previews': [],
  'broadcast': false,
  'pinned': false,
  'deleted': false,
  'reply_count': 0,
  'last_reply_at': null,
  'created_at': DateTime.utc(2026, 1, 2, 3, i).toIso8601String(),
  'edited_at': null,
  'reactions': [],
  'files': [
    if (i == 49)
      {'id': 'f1', 'filename': 'a.wav', 'content_type': 'audio/wav', 'size': 5},
  ],
  'poll': null,
};

Json _user(String id, String name, String role) => {
  'id': id,
  'display_name': name,
  'email': '$id@example.com',
  'avatar_color': 1,
  'avatar_file': null,
  'status_emoji': '',
  'status_text': '',
  'role': role,
  'online': true,
};

/// Just enough of the server for one busy channel.
Future<http.Response> _server(http.Request req) async {
  final Object body = switch (req.url.path.replaceFirst('/api', '')) {
    '/me' => {
      ..._user('u1', '하나', 'owner'),
      'quiet_start': null,
      'quiet_end': null,
      'snooze_until': null,
      'has_password': true,
    },
    '/config' => {
      'email': false,
      'google': false,
      'calls': true,
      'push': false,
      'ai': true,
    },
    '/workspaces' => [
      {'id': 'w1', 'name': '팀', 'invite_code': 'x', 'ai_enabled': true},
    ],
    '/workspaces/w1/members' => [
      _user('u3', '떠난이', 'former'),
      _user('u1', '하나', 'owner'),
      _user('u2', '두리', 'member'),
    ],
    '/workspaces/w1/channels' => [
      {
        'id': 'c1',
        'kind': 'public',
        'name': '전체',
        'topic': '',
        'is_default': true,
        'starred': false,
        'last_read_at': _date,
        'notify': 'mentions',
        'call_user_ids': [],
        'unread_count': 0,
        'mention_count': 0,
        'dm_user_ids': [],
      },
    ],
    // Full pages, so there is always more to load.
    '/channels/c1/messages' => [for (var i = 0; i < 50; i++) _message(i)],
    _ => [],
  };
  return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
}

void main() {
  testWidgets('an open channel shows its messages and then rests', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({'token': 't'});
    final store = Store(api: Api(client: MockClient(_server)))..boot();
    await tester.pumpWidget(MaruApp(store: store));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(find.text('메시지 47'), findsOneWidget);
    expect(find.text('떠난이'), findsWidgets);
    // An animation nobody sees would keep the processor busy for as long as the app is open.
    expect(SchedulerBinding.instance.transientCallbackCount, 0);
    // Hovering must not recreate the message: a recording would stop playing.
    final voice = tester.state(find.byType(VoiceView));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(find.byType(VoiceView)));
    await tester.pump();
    expect(find.byIcon(Icons.translate), findsOneWidget);
    expect(tester.state(find.byType(VoiceView)), same(voice));
    await tester.pumpWidget(const SizedBox());
    await store.logout();
  });

  test('what one person does to a message can be repeated and undone', () {
    final m = Message.fromJson({
      ..._message(1),
      'reactions': [
        {
          'emoji': '👍',
          'user_ids': ['u1'],
        },
      ],
      'poll': {
        'options': [
          {
            'text': 'a',
            'user_ids': ['u2'],
          },
          {'text': 'b', 'user_ids': []},
        ],
        'multiple': false,
        'closed': false,
      },
    });
    for (var i = 0; i < 2; i++) {
      m
        ..react('u2', '👍', true)
        ..react('u1', '👍', false)
        ..react('u1', '🎉', true)
        ..vote('u2', [1]);
      expect(
        {for (final r in m.reactions) r.emoji: r.userIds},
        {
          '👍': ['u2'],
          '🎉': ['u1'],
        },
      );
      expect(
        [for (final o in m.poll!.options) o.userIds],
        [
          [],
          ['u2'],
        ],
      );
    }
    m
      ..react('u2', '👍', false)
      ..vote('u2', []);
    expect(m.reactions, hasLength(1));
    expect(m.poll!.options.last.userIds, isEmpty);
  });
}
