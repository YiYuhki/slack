import 'dart:async';
import 'dart:convert';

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

  Future<http.Response> _guard(Future<http.Response> Function() run) async {
    final http.Response res;
    try {
      res = await run().timeout(const Duration(seconds: 60));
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

  Future<dynamic> call(String method, String path, [Object? body]) async {
    final res = await _guard(() async {
      final req = http.Request(method, Uri.parse('$apiBase/api$path'))
        ..headers.addAll(_auth);
      if (body != null) {
        req.headers['content-type'] = 'application/json';
        req.body = jsonEncode(body);
      }
      return http.Response.fromStream(await _client.send(req));
    });
    return res.bodyBytes.isEmpty ? null : jsonDecode(utf8.decode(res.bodyBytes));
  }

  Future<dynamic> get(String path) => call('GET', path);
  Future<dynamic> post(String path, [Object? body]) => call('POST', path, body);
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
    return (await _guard(() => _client.get(uri, headers: _auth))).bodyBytes;
  }
}

String mimeType(String name) => switch (name.split('.').last.toLowerCase()) {
  'png' => 'image/png',
  'jpg' || 'jpeg' => 'image/jpeg',
  'gif' => 'image/gif',
  'webp' => 'image/webp',
  'pdf' => 'application/pdf',
  'txt' || 'md' || 'log' => 'text/plain',
  _ => 'application/octet-stream',
};

/// A websocket that reconnects with backoff until [close] is called.
class Realtime {
  Realtime({required this.token, required this.onEvent, required this.onStatus}) {
    _connect();
  }

  final String token;
  final void Function(Json event) onEvent;
  final void Function(bool connected) onStatus;

  WebSocketChannel? _socket;
  Timer? _retry;
  int _attempts = 0;
  bool _closed = false;

  Future<void> _connect() async {
    final uri = Uri.parse('${apiBase.replaceFirst('http', 'ws')}/ws');
    final socket = _socket = WebSocketChannel.connect(uri);
    try {
      await socket.ready;
      socket.sink.add(jsonEncode({'type': 'auth', 'token': token}));
      await for (final data in socket.stream) {
        if (_closed) break;
        final event = jsonDecode(data as String) as Json;
        if (event['type'] == 'ready') {
          _attempts = 0;
          onStatus(true);
        } else {
          onEvent(event);
        }
      }
    } catch (e) {
      debugPrint('realtime: $e');
    }
    if (_closed) return;
    onStatus(false);
    final seconds = 1 << (_attempts++).clamp(0, 5);
    _retry = Timer(Duration(seconds: seconds), _connect);
  }

  void send(Json event) => _socket?.sink.add(jsonEncode(event));

  void close() {
    _closed = true;
    _retry?.cancel();
    _socket?.sink.close();
  }
}
