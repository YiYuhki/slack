import 'dart:io';

import 'package:pasteboard/pasteboard.dart';

import 'api.dart';

/// Reads the clipboard on demand; the composer calls it when Ctrl/Cmd+V is pressed.
Future<List<PickedFile>> readPastedFiles() async {
  try {
    final paths = await Pasteboard.files();
    if (paths.isNotEmpty) {
      return [
        for (final p in paths)
          if (await FileSystemEntity.isFile(p))
            await pick(
              p.split(Platform.pathSeparator).last,
              File(p).length(),
              File(p).readAsBytes,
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
void Function() listenForPastedFiles(void Function(List<PickedFile>) onFiles) => () {};
