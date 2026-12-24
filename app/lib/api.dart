import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:dio/dio.dart' as dio;
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'models.dart';

const _configured = String.fromEnvironment('API_URL');

/// Installed apps can change this on the sign-in screen; see [parseServer].
/// `--dart-define=API_URL=...` sets the default; a release web build talks to the origin that served it.
String apiBase = _configured.isNotEmpty
    ? _configured
    : kIsWeb && kReleaseMode
    ? Uri.base.origin
    : 'http://localhost:8080';

/// "chat.example.com/" -> "https://chat.example.com"; null when it is not a usable address.
String? parseServer(String input) {
  final text = input.trim();
  final uri = Uri.tryParse(text.contains('://') ? text : 'https://$text');
  if (uri == null ||
      uri.host.isEmpty ||
      !uri.isScheme('http') && !uri.isScheme('https')) {
    return null;
  }
  return uri.origin;
}

/// Largest file the server accepts.
const maxUpload = 25 * 1024 * 1024;

/// A file the user chose; without [bytes] when it is over [maxUpload].
typedef PickedFile = ({String name, Uint8List? bytes});

/// Looks at the size first: a film would not fit in memory.
Future<PickedFile> pick(
  String name,
  Future<int?> length,
  Future<Uint8List> Function() read,
) async => (name: name, bytes: (await length ?? 0) > maxUpload ? null : await read());

class ApiException implements Exception {
  ApiException(this.status, this.message);
  final int status;
  final String message;
  @override
  String toString() => message;
}

class Api {
  Api({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;
  final _dio = dio.Dio();
  String? token;

  Map<String, String> get _auth => {if (token != null) 'authorization': 'Bearer $token'};

  Future<http.Response> _guard(
    Future<http.Response> Function() run, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final http.Response res;
    try {
      res = await run().timeout(timeout);
    } on Exception {
      throw ApiException(0, '서버에 연결할 수 없습니다');
    }
    if (res.statusCode < 400) return res;
    var message = '요청을 처리하지 못했습니다 (${res.statusCode})';
    try {
      message = jsonDecode(utf8.decode(res.bodyBytes))['error'];
    } catch (_) {
      // Not one of our JSON errors (e.g. a proxy page): keep the generic text.
    }
    throw ApiException(res.statusCode, message);
  }

  Future<dynamic> call(
    String method,
    String path, [
    Object? body,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    final res = await _guard(() async {
      final req = http.Request(method, Uri.parse('$apiBase/api$path'))
        ..headers.addAll(_auth);
      if (body != null) {
        req.headers['content-type'] = 'application/json';
        req.body = jsonEncode(body);
      }
      return http.Response.fromStream(await _client.send(req));
    }, timeout: timeout);
    if (res.bodyBytes.isEmpty) return null;
    try {
      return jsonDecode(utf8.decode(res.bodyBytes));
    } on FormatException {
      throw ApiException(0, '마루 서버의 응답이 아닙니다. 서버 주소를 확인하세요');
    }
  }

  Future<dynamic> get(String path) => call('GET', path);
  Future<dynamic> post(String path, [Object? body]) => call('POST', path, body);

  /// For answers that take a model some thought.
  Future<dynamic> ai(String path, Object body) =>
      call('POST', path, body, const Duration(minutes: 5));
  Future<dynamic> put(String path, Object body) => call('PUT', path, body);
  Future<dynamic> patch(String path, Object body) => call('PATCH', path, body);
  Future<dynamic> delete(String path) => call('DELETE', path);

  /// Uses dio because package:http cannot report upload progress in browsers.
  Future<Attachment> upload(
    String name,
    Uint8List bytes, {
    void Function(double fraction)? onProgress,
  }) async {
    final file = dio.MultipartFile.fromBytes(
      bytes,
      filename: name,
      contentType: MediaType.parse(mimeType(name)),
    );
    try {
      final res = await _dio.post<Json>(
        '$apiBase/api/files',
        data: dio.FormData.fromMap({'file': file}),
        options: dio.Options(headers: _auth),
        onSendProgress: (sent, total) {
          if (total > 0) onProgress?.call(sent / total);
        },
      );
      return Attachment.fromJson(res.data!);
    } on dio.DioException catch (e) {
      final body = e.response?.data;
      throw ApiException(
        e.response?.statusCode ?? 0,
        body is Map ? body['error'] : '파일을 올리지 못했습니다',
      );
    }
  }

  Future<Uint8List> download(String id) async {
    final uri = Uri.parse('$apiBase/api/files/$id');
    final res = await _guard(
      () => _client.get(uri, headers: _auth),
      timeout: const Duration(minutes: 10), // 25 MB over a slow connection
    );
    return res.bodyBytes;
  }
}

String mimeType(String name) => switch (name.split('.').last.toLowerCase()) {
  'png' => 'image/png',
  'jpg' || 'jpeg' => 'image/jpeg',
  'gif' => 'image/gif',
  'webp' => 'image/webp',
  'pdf' => 'application/pdf',
  'wav' => 'audio/wav',
  'mp3' => 'audio/mpeg',
  'm4a' => 'audio/mp4',
  'ogg' => 'audio/ogg',
  'txt' || 'md' || 'log' => 'text/plain',
  _ => 'application/octet-stream',
};

/// Downloaded files, up to [maxBytes]; the least recently used go first.
class FileCache {
  FileCache(this._fetch, {this.maxBytes = 100 * 1024 * 1024});
  final Future<Uint8List> Function(String id) _fetch;
  final int maxBytes;
  final _files = <String, Future<Uint8List>>{};
  final _sizes = <String, int>{};

  Future<Uint8List> get(String id) {
    final file = _files.remove(id) ?? _load(id);
    return _files[id] = file; // moves it to the end
  }

  Future<Uint8List> _load(String id) {
    final file = _fetch(id);
    file.then<void>(
      (bytes) {
        if (!identical(_files[id], file)) return; // cleared meanwhile
        _sizes[id] = bytes.length;
        var total = _sizes.values.fold(0, (a, b) => a + b);
        for (final old in [..._files.keys]) {
          if (total <= maxBytes) break;
          if (old == id || !_sizes.containsKey(old)) continue;
          total -= _sizes.remove(old)!;
          _files.remove(old);
        }
      },
      onError: (_) {
        _files.remove(id); // allow a retry
      },
    );
    return file;
  }

  void clear() {
    _files.clear();
    _sizes.clear();
  }
}

/// A websocket that reconnects with backoff until [close] is called.
class Realtime {
  Realtime({
    required this.token,
    required this.onEvent,
    required this.onStatus,
    this.silence = const Duration(seconds: 70),
  }) {
    _connect();
  }

  final String token;
  final void Function(Json event) onEvent;
  final void Function(bool connected) onStatus;

  /// The server says something every 25 seconds. After this long without a word the connection
  /// is dead, which nothing else reports when a network just disappears.
  final Duration silence;

  WebSocketChannel? _socket;
  Timer? _retry, _watchdog;
  int _attempts = 0;
  bool _signedIn = false, _closed = false;

  void _connect() {
    final uri = Uri.parse('${apiBase.replaceFirst('http', 'ws')}/ws');
    final socket = _socket = WebSocketChannel.connect(uri);
    var over = false;
    void end([Object? error]) {
      if (over || _closed) return;
      over = true;
      _signedIn = false;
      if (error != null) debugPrint('realtime: $error');
      _watchdog?.cancel();
      socket.sink.close().ignore();
      onStatus(false);
      // Spread out, so that a restarted server is not met by everyone at once.
      final wait = (1000 << (_attempts++).clamp(0, 5)) * (.5 + Random().nextDouble());
      _retry = Timer(Duration(milliseconds: wait.round()), _connect);
    }

    void heard() {
      _watchdog?.cancel();
      _watchdog = Timer(silence, end);
    }

    heard();
    socket.ready.then((_) {
      if (over || _closed) return;
      socket.sink.add(jsonEncode({'type': 'auth', 'token': token}));
      _signedIn = true;
    }, onError: end);
    socket.stream.listen(
      (data) {
        if (over || _closed) return;
        heard();
        try {
          final event = jsonDecode(data as String) as Json;
          switch (event['type']) {
            case 'ping':
              break;
            case 'ready':
              _attempts = 0;
              onStatus(true);
            default:
              onEvent(event);
          }
        } catch (e) {
          end(e);
        }
      },
      onError: end,
      onDone: end,
    );
  }

  /// Lost while there is no connection. The server hangs up on anything sent before the token.
  void send(Json event) {
    if (_signedIn && !_closed) _socket?.sink.add(jsonEncode(event));
  }

  void close() {
    _closed = true;
    _retry?.cancel();
    _watchdog?.cancel();
    _socket?.sink.close();
  }
}
