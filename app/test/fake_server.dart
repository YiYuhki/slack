import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:maru/models.dart';

const sampleDate = '2026-01-02T03:04:05Z';

Json message(int i) => {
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

Json user(String id, String name, String role) => {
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
Future<http.Response> fakeServer(http.Request req) async {
  final Object body = switch (req.url.path.replaceFirst('/api', '')) {
    '/me' => {
      ...user('u1', '하나', 'owner'),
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
      user('u3', '떠난이', 'former'),
      user('u1', '하나', 'owner'),
      user('u2', '두리', 'member'),
    ],
    '/workspaces/w1/channels' => [
      {
        'id': 'c1',
        'kind': 'public',
        'name': '전체',
        'topic': '',
        'is_default': true,
        'starred': false,
        'last_read_at': sampleDate,
        'notify': 'mentions',
        'call_user_ids': [],
        'unread_count': 0,
        'mention_count': 0,
        'dm_user_ids': [],
      },
    ],
    // Full pages, so there is always more to load.
    '/channels/c1/messages' => [for (var i = 0; i < 50; i++) message(i)],
    _ => [],
  };
  return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
}
