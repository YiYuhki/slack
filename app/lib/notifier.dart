import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import 'api.dart';
import 'store.dart';

// Values of the Firebase app, passed with --dart-define. Without them push is off.
const _firebase = FirebaseOptions(
  apiKey: String.fromEnvironment('FIREBASE_API_KEY'),
  appId: String.fromEnvironment('FIREBASE_APP_ID'),
  messagingSenderId: String.fromEnvironment('FIREBASE_SENDER_ID'),
  projectId: String.fromEnvironment('FIREBASE_PROJECT_ID'),
);

final isMobile =
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS);

/// System notifications: shown by the app itself while it runs, and pushed by the server to
/// phones when it does not.
class Notifier {
  Notifier({required this.onOpen});

  final Future<void> Function(String workspace, String channel) onOpen;
  final _local = FlutterLocalNotificationsPlugin();
  Future<bool>? _ready;
  bool _pushReady = false;
  String? _device;
  int _next = 0;

  Future<bool> _initialize() async {
    const darwin = DarwinInitializationSettings(
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
    );
    try {
      await _local.initialize(
        settings: const InitializationSettings(
          android: AndroidInitializationSettings('@mipmap/ic_launcher'),
          iOS: darwin,
          macOS: darwin,
          linux: LinuxInitializationSettings(defaultActionName: '열기'),
          windows: WindowsInitializationSettings(
            appName: '마루',
            appUserModelId: 'app.maru.maru',
            guid: '6d8f1a52-3c0e-4b7d-9a41-5e2f7c9b0d13',
          ),
          web: WebInitializationSettings(),
        ),
        onDidReceiveNotificationResponse: (r) => _open(r.payload),
      );
      return true;
    } catch (e) {
      debugPrint('notifications unavailable: $e');
      return false;
    }
  }

  void _open(String? payload) {
    if (payload?.split('|') case [final workspace, final channel]
        when channel.isNotEmpty) {
      onOpen(workspace, channel);
    }
  }

  /// Browsers only allow this in response to a click.
  Future<void> requestPermission() async {
    if (!await (_ready ??= _initialize())) return;
    try {
      if (_pushReady) await FirebaseMessaging.instance.requestPermission();
      await _local
          .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
          ?.requestNotificationsPermission();
      await _local
          .resolvePlatformSpecificImplementation<IOSFlutterLocalNotificationsPlugin>()
          ?.requestPermissions(alert: true, badge: true, sound: true);
      await _local
          .resolvePlatformSpecificImplementation<MacOSFlutterLocalNotificationsPlugin>()
          ?.requestPermissions(alert: true, badge: true, sound: true);
      await _local
          .resolvePlatformSpecificImplementation<WebFlutterLocalNotificationsPlugin>()
          ?.requestNotificationsPermission();
    } catch (e) {
      debugPrint('permission not requested: $e'); // e.g. the question is still open
    }
  }

  Future<void> show(
    String title,
    String body,
    String? workspace,
    String? channel, {
    required bool pushed,
  }) async {
    if (pushed && _pushReady) return; // the server's push shows it
    if (!await (_ready ??= _initialize())) return;
    try {
      await _local.show(
        id: _next++,
        title: title,
        body: body,
        payload: '$workspace|${channel ?? ''}',
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails(
            'messages',
            '메시지',
            importance: Importance.high,
            priority: Priority.high,
          ),
        ),
      );
    } catch (e) {
      debugPrint('notification not shown: $e'); // e.g. permission denied
    }
  }

  Future<void> registerForPush(Store store) async {
    if (!isMobile || !store.config.push || _firebase.apiKey.isEmpty) return;
    try {
      if (!_pushReady) {
        await Firebase.initializeApp(options: _firebase);
        _pushReady = true;
        void open(RemoteMessage m) =>
            _open('${m.data['workspace_id']}|${m.data['channel_id']}');
        FirebaseMessaging.onMessageOpenedApp.listen(open);
        // The replacement of the token API sends to installation ids, which the server's
        // FCM requests do not use.
        // ignore: deprecated_member_use
        FirebaseMessaging.instance.onTokenRefresh.listen((t) => _register(store, t));
        final launch = await FirebaseMessaging.instance.getInitialMessage();
        if (launch != null) open(launch);
      }
      await FirebaseMessaging.instance.requestPermission();
      // ignore: deprecated_member_use
      final token = await FirebaseMessaging.instance.getToken();
      if (token != null) await _register(store, token);
    } catch (e) {
      debugPrint('push unavailable: $e');
    }
  }

  Future<void> _register(Store store, String token) async {
    if (store.me == null) return;
    await store.api.post('/me/devices', {'token': token});
    _device = token;
  }

  /// Stops pushes to this device when its user signs out.
  Future<void> unregister(Api api) async {
    final device = _device;
    _device = null;
    if (device == null) return;
    try {
      await api.delete('/me/devices/${Uri.encodeComponent(device)}');
    } on ApiException {
      // Signed out remotely or offline; the server drops the device in the former case.
    }
  }
}
