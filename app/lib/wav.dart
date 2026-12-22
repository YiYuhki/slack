import 'dart:typed_data';

/// Voice messages are recorded as 16-bit mono samples: every platform can record and play them.
const sampleRate = 16000;
const bytesPerSecond = sampleRate * 2;

/// Puts the header of a WAV file in front of the samples.
Uint8List wavFile(Uint8List samples) {
  final header = ByteData(44);
  void text(int at, String s) {
    for (var i = 0; i < s.length; i++) {
      header.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  void number(int at, int value) => header.setUint32(at, value, Endian.little);
  text(0, 'RIFF');
  number(4, 36 + samples.length);
  text(8, 'WAVEfmt ');
  number(16, 16); // size of the format that follows
  header
    ..setUint16(20, 1, Endian.little) // uncompressed
    ..setUint16(22, 1, Endian.little); // channels
  number(24, sampleRate);
  number(28, bytesPerSecond);
  header
    ..setUint16(32, 2, Endian.little) // bytes per sample
    ..setUint16(34, 16, Endian.little);
  text(36, 'data');
  number(40, samples.length);
  return (BytesBuilder(copy: false)
        ..add(header.buffer.asUint8List())
        ..add(samples))
      .takeBytes();
}
