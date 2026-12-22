import 'dart:js_interop';

import 'package:web/web.dart' as web;

import 'api.dart';

/// Browsers only expose the clipboard through the paste event.
Future<List<PickedFile>> readPastedFiles() async => [];

/// Returns a function that stops listening.
void Function() listenForPastedFiles(void Function(List<PickedFile>) onFiles) {
  Future<void> read(List<web.File> files) async => onFiles([
    for (final f in files)
      await pick(
        f.name,
        Future.value(f.size),
        () async => (await f.arrayBuffer().toDart).toDart.asUint8List(),
      ),
  ]);
  final listener = (web.ClipboardEvent e) {
    final list = e.clipboardData?.files;
    if (list == null || list.length == 0) return;
    e.preventDefault();
    read([for (var i = 0; i < list.length; i++) list.item(i)!]);
  }.toJS;
  web.document.addEventListener('paste', listener, true.toJS);
  return () => web.document.removeEventListener('paste', listener, true.toJS);
}
