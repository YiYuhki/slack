import 'dart:io';
import 'dart:typed_data';

import 'package:pasteboard/pasteboard.dart';

typedef PastedFile = ({String name, Uint8List bytes});

/// Reads the clipboard on demand; the composer calls it when Ctrl/Cmd+V is pressed.
Future<List<PastedFile>> readPastedFiles() async {
  try {
    final paths = await Pasteboard.files();
    if (paths.isNotEmpty) {
      return [
        for (final p in paths)
          if (await FileSystemEntity.isFile(p))
            (
              name: p.split(Platform.pathSeparator).last,
              bytes: await File(p).readAsBytes(),
            ),
      ];
    }
    final image = await Pasteboard.image;
    return [if (image != null && image.isNotEmpty) (name: 'image.png', bytes: image)];
  } catch (_) {
    return []; // not supported here: leave the paste to the text field
  }
}

/// Only browsers deliver pastes as events.
void Function() listenForPastedFiles(void Function(List<PastedFile>) onFiles) => () {};
