import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:maru/api.dart';

void main() {
  test('a connection that falls silent is replaced', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    var connections = 0;
    final second = Completer<void>();
    server.transform(WebSocketTransformer()).listen((socket) {
      socket.listen((_) => socket.add('{"type":"ready"}'));
      if (++connections == 2) second.complete();
    });
    apiBase = 'http://127.0.0.1:${server.port}';
    final status = <bool>[];
    final live = Realtime(
      token: 't',
      onEvent: (_) {},
      onStatus: status.add,
      silence: const Duration(milliseconds: 300),
    );
    await second.future.timeout(const Duration(seconds: 8));
    expect(status, [true, false]);
    live.close();
    await server.close(force: true);
  });
}
