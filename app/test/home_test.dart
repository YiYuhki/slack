import 'package:flutter/gestures.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:maru/api.dart';
import 'package:maru/main.dart';
import 'package:maru/models.dart';
import 'package:maru/store.dart';
import 'package:maru/widgets/voice.dart';
import 'package:material_ui/material_ui.dart' show Icons;
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_server.dart';

void main() {
  testWidgets('an open channel shows its messages and then rests', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({'token': 't'});
    final store = Store(api: Api(client: MockClient(fakeServer)))..boot();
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
      ...message(1),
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
