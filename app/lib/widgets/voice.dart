import 'dart:async';
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:record/record.dart';

import '../format.dart';
import '../models.dart';
import '../store.dart';
import '../wav.dart';

const _limit = Duration(minutes: 5);

/// Records until stopped and hands over the file, or null when cancelled or impossible.
class VoiceRecorder extends StatefulWidget {
  const VoiceRecorder({super.key, required this.onDone});
  final void Function(({String name, Uint8List bytes})? file) onDone;

  @override
  State<VoiceRecorder> createState() => _VoiceRecorderState();
}

class _VoiceRecorderState extends State<VoiceRecorder> {
  final _recorder = AudioRecorder();
  final _samples = BytesBuilder();
  final _ended = Completer<void>();
  late final Future<void> _starting;
  bool _recording = false, _finished = false;

  @override
  void initState() {
    super.initState();
    _starting = _start();
  }

  @override
  void dispose() {
    // Not while it is starting: the microphone would stay on.
    _starting.whenComplete(_recorder.dispose);
    super.dispose();
  }

  Duration get _length =>
      Duration(milliseconds: _samples.length * 1000 ~/ bytesPerSecond);

  Future<void> _start() async {
    final s = context.read<Store>();
    try {
      final allowed = await _recorder.hasPermission();
      if (!mounted) return; // cancelled meanwhile
      if (!allowed) {
        s.notices.add('마이크 사용을 허용해야 녹음할 수 있습니다');
        return _finish(null);
      }
      final stream = await _recorder.startStream(
        const RecordConfig(
          encoder: AudioEncoder.pcm16bits,
          sampleRate: sampleRate,
          numChannels: 1,
        ),
      );
      stream.listen(
        (chunk) {
          _samples.add(chunk);
          if (_length >= _limit && !_finished) _stop();
          if (mounted) setState(() => _recording = true);
        },
        onDone: _ended.complete,
        onError: (Object e) => debugPrint('record: $e'),
      );
    } catch (e) {
      // Also errors from the browser, which are not exceptions.
      debugPrint('record: $e');
      if (mounted) s.notices.add('이 기기에서 녹음을 시작하지 못했습니다');
      _finish(null);
    }
  }

  void _finish(({String name, Uint8List bytes})? file) {
    if (_finished && file == null) return;
    _finished = true;
    if (mounted) widget.onDone(file);
  }

  Future<void> _stop() async {
    if (_finished) return;
    _finished = true;
    try {
      await _recorder.stop();
      // The last samples arrive just before the stream closes.
      await _ended.future.timeout(const Duration(seconds: 2), onTimeout: () {});
    } catch (e) {
      debugPrint('record: $e');
    }
    // Half a sample at the end would be noise.
    final bytes = _samples.toBytes();
    final samples = Uint8List.sublistView(bytes, 0, bytes.length & ~1);
    final seconds = (samples.length / bytesPerSecond).ceil();
    if (!mounted) return;
    if (samples.isEmpty) context.read<Store>().notices.add('녹음된 소리가 없습니다');
    widget.onDone(
      samples.isEmpty ? null : (name: '음성 메시지 $seconds초.wav', bytes: wavFile(samples)),
    );
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(14, 8, 6, 0),
    child: Row(
      spacing: 8,
      children: [
        Icon(Icons.mic, color: Theme.of(context).colorScheme.error),
        Expanded(
          child: Text(_recording ? '녹음 중 ${clockLabel(_length)}' : '마이크를 준비하는 중…'),
        ),
        TextButton(onPressed: () => _finish(null), child: const Text('취소')),
        FilledButton(onPressed: _recording ? _stop : null, child: const Text('완료')),
      ],
    ),
  );
}

/// Plays an audio attachment. Nothing is loaded before the first press.
class VoiceView extends StatefulWidget {
  const VoiceView(this.file, {super.key, required this.onSave});
  final Attachment file;
  final VoidCallback onSave;

  @override
  State<VoiceView> createState() => _VoiceViewState();
}

class _VoiceViewState extends State<VoiceView> {
  /// The one that is playing; starting another pauses it.
  static _VoiceViewState? _current;

  AudioPlayer? _player;
  final _subscriptions = <StreamSubscription<void>>[];
  Duration _position = Duration.zero, _length = Duration.zero;
  bool _playing = false, _loading = false;

  @override
  void dispose() {
    if (_current == this) _current = null;
    for (final s in _subscriptions) {
      s.cancel();
    }
    _reset();
    super.dispose();
  }

  void _follow<T>(Stream<T> stream, void Function(T) apply) => _subscriptions.add(
    stream.listen((v) {
      if (mounted) setState(() => apply(v));
    }, onError: (Object e) => debugPrint('audio: $e')),
  );

  Future<void> _load(Store s) async {
    final bytes = await s.file(widget.file.id);
    if (!mounted) return;
    final player = _player = AudioPlayer();
    // The default reports progress on every frame.
    player.positionUpdater = TimerPositionUpdater(
      interval: const Duration(milliseconds: 200),
      getPosition: player.getCurrentPosition,
    );
    _follow(player.onDurationChanged, (d) => _length = d);
    _follow(player.onPositionChanged, (p) => _position = p);
    _follow(player.onPlayerStateChanged, (state) {
      _playing = state == PlayerState.playing;
      if (state == PlayerState.completed) _position = Duration.zero;
    });
    await player.setReleaseMode(ReleaseMode.stop);
    await player.setSource(BytesSource(bytes, mimeType: widget.file.type));
  }

  Future<void> _toggle() async {
    if (_loading) return;
    final s = context.read<Store>();
    if (_playing) {
      await _player?.pause();
      return;
    }
    if (_current != this) await _current?._player?.pause();
    _current = this;
    setState(() => _loading = true);
    await s.attempt(() async {
      try {
        if (_player == null) await _load(s);
        // Another one may have been started while this one was loading.
        if (mounted && _current == this) await _player!.resume();
      } on AudioPlayerException catch (e) {
        debugPrint('audio: $e');
        s.notices.add('이 기기에서 재생할 수 없는 형식입니다. 저장해서 열어 보세요');
        _reset();
      } on TimeoutException {
        s.notices.add('소리를 재생하지 못했습니다');
        _reset();
      }
    });
    if (mounted) setState(() => _loading = false);
  }

  void _reset() {
    _player?.dispose();
    _player = null;
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final length = _length.inMilliseconds.toDouble();
    return Container(
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.fromLTRB(4, 2, 4, 2),
      constraints: const BoxConstraints(maxWidth: 380),
      decoration: BoxDecoration(
        border: Border.all(color: t.colorScheme.outlineVariant),
        borderRadius: BorderRadius.circular(24),
      ),
      child: Row(
        children: [
          IconButton(
            tooltip: _playing ? '일시 정지' : '재생',
            onPressed: _toggle,
            icon: Icon(
              _loading
                  ? Icons.hourglass_empty
                  : _playing
                  ? Icons.pause_circle_filled
                  : Icons.play_circle_fill,
              color: t.colorScheme.primary,
            ),
          ),
          Expanded(
            child: length == 0
                ? Text(widget.file.name, overflow: TextOverflow.ellipsis)
                : Slider(
                    max: length,
                    value: _position.inMilliseconds.toDouble().clamp(0, length),
                    onChanged: (v) => _player?.seek(Duration(milliseconds: v.round())),
                  ),
          ),
          if (length > 0)
            Text(
              '${clockLabel(_position)} / ${clockLabel(_length)}',
              style: t.textTheme.bodySmall,
            ),
          IconButton(
            tooltip: '저장',
            iconSize: 18,
            onPressed: widget.onSave,
            icon: const Icon(Icons.download),
          ),
        ],
      ),
    );
  }
}
