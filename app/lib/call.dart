import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:livekit_client/livekit_client.dart';

import 'models.dart';
import 'notifier.dart';
import 'store.dart';

/// The one call this device can be in.
class CallController extends ChangeNotifier {
  CallController(this._store);

  final Store _store;
  Room? room;
  Channel? channel;
  bool connecting = false;

  /// Whether the participants cover the conversation.
  bool expanded = false;
  Timer? _keepAlive;

  bool get active => channel != null;

  /// Phones need extra native setup to broadcast their screen; they can watch.
  bool get canShareScreen => !isMobile;

  Iterable<Participant> get participants => [
    ?room?.localParticipant,
    ...?room?.remoteParticipants.values,
  ];

  void toggleExpanded() {
    expanded = !expanded;
    notifyListeners();
  }

  Future<void> join(Channel c) async {
    if (channel?.id == c.id) return;
    await leave();
    channel = c;
    connecting = expanded = true;
    notifyListeners();
    final room = this.room = Room(
      roomOptions: const RoomOptions(adaptiveStream: true, dynacast: true),
    );
    room.addListener(notifyListeners);
    try {
      final grant = await _store.api.post('/channels/${c.id}/call');
      if (this.room != room) return; // left while waiting
      await room.connect(grant['url'], grant['token']);
      if (this.room != room) return;
      room.events.on<RoomDisconnectedEvent>((e) {
        // Joining from another device takes the call over; the user is still in it.
        final moved = e.reason == DisconnectReason.duplicateIdentity;
        if (this.room == room) leave(tell: !moved);
      });
      _keepAlive = Timer.periodic(
        const Duration(seconds: 20),
        (_) => _store.api.put('/channels/${c.id}/call', {}).ignore(),
      );
      connecting = false;
      notifyListeners();
      await toggleMicrophone();
    } catch (e) {
      debugPrint('call: $e');
      if (this.room == room) {
        _store.notices.add('통화에 연결하지 못했습니다');
        await leave();
      }
    }
  }

  Future<void> leave({bool tell = true}) async {
    final c = channel, r = room;
    if (c == null) return;
    channel = null;
    room = null;
    connecting = expanded = false;
    _keepAlive?.cancel();
    notifyListeners();
    if (tell) _store.api.delete('/channels/${c.id}/call').ignore();
    r?.removeListener(notifyListeners);
    await r?.disconnect();
    await r?.dispose();
  }

  Future<void> _device(String what, Future<void> Function(LocalParticipant) f) async {
    final me = room?.localParticipant;
    if (me == null) return;
    try {
      await f(me);
    } catch (e) {
      debugPrint('$what: $e');
      _store.notices.add('$what 사용할 수 없습니다. 권한을 확인해 주세요');
    }
    notifyListeners();
  }

  Future<void> toggleMicrophone() =>
      _device('마이크를', (p) => p.setMicrophoneEnabled(!p.isMicrophoneEnabled()));

  Future<void> toggleCamera() =>
      _device('카메라를', (p) => p.setCameraEnabled(!p.isCameraEnabled()));

  /// [sourceId] is the window or screen picked on desktop; browsers ask by themselves.
  Future<void> shareScreen({String? sourceId}) => _device(
    '화면 공유를',
    (p) => p.setScreenShareEnabled(
      true,
      screenShareCaptureOptions: ScreenShareCaptureOptions(sourceId: sourceId),
    ),
  );

  Future<void> stopSharing() => _device('화면 공유를', (p) => p.setScreenShareEnabled(false));
}
