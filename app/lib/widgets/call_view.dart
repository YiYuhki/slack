import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:livekit_client/livekit_client.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../store.dart';
import 'common.dart';

/// Controls of the current call; stays visible wherever the user goes in the app.
class CallBar extends StatelessWidget {
  const CallBar({super.key});

  @override
  Widget build(BuildContext context) {
    final s = context.watch<Store>();
    final call = s.call;
    final channel = call.channel;
    if (channel == null) return const SizedBox();
    final scheme = Theme.of(context).colorScheme;
    final me = call.room?.localParticipant;
    final sharing = me?.isScreenShareEnabled() ?? false;
    Widget button(IconData icon, String label, bool on, VoidCallback run) => IconButton(
      tooltip: label,
      isSelected: on,
      onPressed: me == null ? null : run,
      icon: Icon(icon, color: on ? scheme.primary : null),
    );
    final mic = me?.isMicrophoneEnabled() ?? false;
    final camera = me?.isCameraEnabled() ?? false;
    return Material(
      color: scheme.primaryContainer,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        child: Row(
          children: [
            const Icon(Icons.call, size: 18),
            const SizedBox(width: 8),
            Expanded(
              child: InkWell(
                onTap: call.toggleExpanded,
                child: Text(
                  call.connecting
                      ? '${s.titleOf(channel)} 통화에 연결하는 중…'
                      : '${s.titleOf(channel)} · ${call.participants.length}명',
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
            ),
            button(
              mic ? Icons.mic : Icons.mic_off,
              mic ? '음소거' : '음소거 해제',
              mic,
              call.toggleMicrophone,
            ),
            button(
              camera ? Icons.videocam : Icons.videocam_off,
              camera ? '카메라 끄기' : '카메라 켜기',
              camera,
              call.toggleCamera,
            ),
            if (call.canShareScreen)
              button(
                sharing ? Icons.stop_screen_share : Icons.screen_share,
                sharing ? '화면 공유 중지' : '화면 공유',
                sharing,
                () async {
                  if (sharing) return call.stopSharing();
                  if (kIsWeb) return call.shareScreen();
                  // ignore: experimental_member_use
                  final source = await ScreenSelectDialog.show(
                    context,
                    titleText: '공유할 화면 선택',
                    screenTabText: '전체 화면',
                    windowTabText: '창',
                    cancelText: '취소',
                    shareText: '공유',
                  );
                  if (source != null) await call.shareScreen(sourceId: source);
                },
              ),
            IconButton(
              tooltip: call.expanded ? '통화 화면 접기' : '통화 화면 보기',
              onPressed: call.toggleExpanded,
              icon: Icon(call.expanded ? Icons.close_fullscreen : Icons.open_in_full),
            ),
            IconButton.filled(
              tooltip: '통화 나가기',
              style: IconButton.styleFrom(
                backgroundColor: scheme.error,
                foregroundColor: scheme.onError,
              ),
              onPressed: call.leave,
              icon: const Icon(Icons.call_end, size: 18),
            ),
          ],
        ),
      ),
    );
  }
}

/// Everyone in the call; shared screens come first and larger.
class CallView extends StatelessWidget {
  const CallView({super.key});

  @override
  Widget build(BuildContext context) {
    final call = context.watch<Store>().call;
    if (call.connecting) return const Center(child: CircularProgressIndicator());
    VideoTrack? track(Participant p, TrackSource source) {
      final pub = p.getTrackPublicationBySource(source);
      final t = pub?.track;
      return pub != null && !pub.muted && t is VideoTrack ? t : null;
    }

    final people = [...call.participants];
    final screens = [
      for (final p in people)
        if (track(p, TrackSource.screenShareVideo) case final t?) (p, t),
    ];
    const gap = 12.0;
    final faces = LayoutBuilder(
      builder: (context, box) {
        // The number of columns that lets 4:3 tiles be largest without scrolling.
        var width = 160.0;
        for (var columns = 1; columns <= people.length; columns++) {
          final rows = (people.length / columns).ceil();
          final byWidth = (box.maxWidth - gap * (columns + 1)) / columns;
          final byHeight = (box.maxHeight - gap * (rows + 1)) / rows * 4 / 3;
          width = max(width, min(byWidth, byHeight));
        }
        return Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(gap),
            child: Wrap(
              alignment: WrapAlignment.center,
              spacing: gap,
              runSpacing: gap,
              children: [
                for (final p in people)
                  SizedBox(
                    width: width.floorToDouble(),
                    height: (width * 3 / 4).floorToDouble(),
                    child: _Tile(p, track(p, TrackSource.camera), VideoViewFit.cover),
                  ),
              ],
            ),
          ),
        );
      },
    );
    if (screens.isEmpty) return faces;
    return Column(
      children: [
        for (final (p, t) in screens)
          Expanded(
            flex: 3,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
              child: _Tile(p, t, VideoViewFit.contain, screen: true),
            ),
          ),
        Expanded(child: faces),
      ],
    );
  }
}

class _Tile extends StatelessWidget {
  const _Tile(this.participant, this.video, this.fit, {this.screen = false});
  final Participant participant;
  final VideoTrack? video;
  final VideoViewFit fit;
  final bool screen;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final id = participant.identity;
    final name = context.read<Store>().nameOf(id);
    final speaking = participant.isSpeaking && !screen;
    return Container(
      clipBehavior: Clip.antiAlias,
      foregroundDecoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          width: speaking ? 3 : 1,
          color: speaking ? scheme.primary : scheme.outlineVariant,
        ),
      ),
      decoration: BoxDecoration(
        color: screen ? Colors.black : scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (video case final t?)
            VideoTrackRenderer(t, key: ValueKey(t.sid), fit: fit)
          else
            Center(child: Avatar(id, size: 72)),
          Positioned(
            left: 8,
            bottom: 8,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: scheme.surface.withValues(alpha: .85),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 4,
                children: [
                  if (!screen && !participant.isMicrophoneEnabled())
                    Icon(Icons.mic_off, size: 14, color: scheme.error),
                  Text(screen ? '$name님의 화면' : name),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
