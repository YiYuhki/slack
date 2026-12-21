import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'api.dart';
import 'format.dart';
import 'models.dart';

enum FeedKind { threads, mentions, saved, pins, search }

/// A cross-channel list of messages shown in the main pane instead of a conversation.
class Feed {
  Feed(this.kind, this.title, this.path, {this.query = ''});
  final FeedKind kind;
  final String title, path, query;
  List<Message>? items;
}

class History {
  List<Message> items = [];
  bool loaded = false, complete = false, loading = false;
}

/// All client state. The server is the source of truth: websocket events patch it, and a
/// reconnect refetches whatever is on screen.
class Store extends ChangeNotifier with WidgetsBindingObserver {
  Store({Api? api}) : api = api ?? Api();

  final Api api;
  Realtime? _live;

  bool booting = true, connected = false;
  Me? me;
  List<Workspace> workspaces = [];
  Workspace? workspace;
  Map<String, Member> members = {};
  List<Channel> channels = [];
  Set<String> savedIds = {};

  String? channelId;
  Feed? feed;
  String? threadId;
  List<Message>? thread;

  /// Where the "new messages" line goes in the open channel; fixed while it stays open.
  DateTime? unreadFrom;

  final Map<String, History> _histories = {};
  final Map<String, String> drafts = {};
  final Map<String, Future<Uint8List>> _files = {};

  /// "channel|thread" -> user -> expiry timer.
  final Map<String, Map<String, Timer>> _typing = {};
  int _messagesSeen = 0;
  DateTime _lastTypingSent = DateTime(0);

  /// Errors and notifications for the UI to surface as toasts.
  final notices = StreamController<String>.broadcast();

  // ---- session -------------------------------------------------------------

  Future<void> boot() async {
    WidgetsBinding.instance.addObserver(this);
    final prefs = await SharedPreferences.getInstance();
    if (!kIsWeb) apiBase = prefs.getString('server') ?? apiBase;
    api.token = prefs.getString('token');
    if (api.token != null) {
      try {
        me = Me.fromJson(await api.get('/me'));
        await _enter();
      } on ApiException catch (e) {
        if (e.status == 401) await logout();
        notices.add(e.message);
      }
    }
    booting = false;
    notifyListeners();
  }

  /// Points an installed app at a server. The web app always uses the one that served it.
  Future<void> setServer(String input) async {
    final server = parseServer(input);
    if (server == null) throw ApiException(0, '서버 주소가 올바르지 않습니다');
    apiBase = server;
    await (await SharedPreferences.getInstance()).setString('server', server);
  }

  Future<void> login(String email, String password) =>
      _signIn('/auth/login', {'email': email, 'password': password});

  Future<void> register(String name, String email, String password) => _signIn(
    '/auth/register',
    {'display_name': name, 'email': email, 'password': password},
  );

  Future<void> _signIn(String path, Json body) async {
    final res = await api.post(path, body);
    api.token = res['token'];
    me = Me.fromJson(res['user']);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('token', api.token!);
    await _enter();
  }

  Future<void> logout() async {
    _live?.close();
    _live = null;
    api.token = null;
    me = null;
    workspaces = [];
    drafts.clear();
    _files.clear();
    _resetWorkspace();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('token');
    notifyListeners();
  }

  Future<void> _enter() async {
    workspaces = listOf(await api.get('/workspaces'), Workspace.fromJson);
    _live?.close();
    _live = Realtime(
      token: api.token!,
      onEvent: _onEvent,
      onStatus: (up) {
        connected = up;
        notifyListeners();
        if (up) refresh();
      },
    );
    if (workspaces.isNotEmpty) {
      final prefs = await SharedPreferences.getInstance();
      final last = prefs.getString('workspace');
      await openWorkspace(
        workspaces.firstWhere((w) => w.id == last, orElse: () => workspaces.first),
      );
    }
    notifyListeners();
  }

  void _resetWorkspace() {
    workspace = null;
    members = {};
    channels = [];
    savedIds = {};
    channelId = null;
    feed = null;
    thread = null;
    threadId = null;
    _histories.clear();
  }

  // ---- workspaces ----------------------------------------------------------

  Future<void> openWorkspace(Workspace w) async {
    _resetWorkspace();
    workspace = w;
    notifyListeners();
    (await SharedPreferences.getInstance()).setString('workspace', w.id);
    await Future.wait([reloadChannels(), reloadMembers(), _reloadSaved()]);
  }

  Future<void> createWorkspace(String name) =>
      _addWorkspace(api.post('/workspaces', {'name': name}));

  Future<void> joinWorkspace(String code) =>
      _addWorkspace(api.post('/workspaces/join', {'invite_code': code}));

  Future<void> _addWorkspace(Future<dynamic> request) async {
    final w = Workspace.fromJson(await request);
    workspaces = [...workspaces.where((x) => x.id != w.id), w];
    await openWorkspace(w);
  }

  Future<void> reloadMembers() async {
    final w = workspace;
    if (w == null) return;
    final list = listOf(await api.get('/workspaces/${w.id}/members'), Member.fromJson);
    if (workspace != w) return;
    members = {for (final m in list) m.id: m};
    notifyListeners();
  }

  Future<void> reloadChannels() async {
    final w = workspace;
    if (w == null) return;
    // A message arriving mid-request may be missing from the response's unread counts.
    List<Channel> list;
    int seen;
    do {
      seen = _messagesSeen;
      list = listOf(await api.get('/workspaces/${w.id}/channels'), Channel.fromJson);
      if (workspace != w) return;
    } while (seen != _messagesSeen);
    channels = list;
    if (channelId != null && channel == null) {
      channelId = null; // left, or removed from, the open channel
      closeThread();
    }
    if (_watching(channelId)) {
      channel
        ?..unread = 0
        ..mentions = 0;
    }
    notifyListeners();
  }

  Future<void> _reloadSaved() async {
    final w = workspace;
    if (w == null) return;
    final list = listOf(await api.get('/workspaces/${w.id}/saved'), Message.fromJson);
    if (workspace == w) savedIds = {for (final m in list) m.id};
  }

  /// Refetches everything on screen; called on (re)connect since events may have been missed.
  Future<void> refresh() => attempt(() async {
    if (workspace == null) return;
    _histories.removeWhere((id, _) => id != channelId);
    await Future.wait([reloadMembers(), reloadChannels()]);
    if (channelId case final id?) await _loadLatest(id);
    if (threadId != null) await _loadThread();
  });

  // ---- lookups -------------------------------------------------------------

  Channel? channelById(String id) => channels.where((c) => c.id == id).firstOrNull;
  Channel? get channel => channelId == null ? null : channelById(channelId!);
  History history(String id) => _histories.putIfAbsent(id, History.new);
  bool isMe(String userId) => userId == me?.id;
  bool get isOwner => members[me?.id]?.isOwner ?? false;

  String nameOf(String userId) => members[userId]?.name ?? '알 수 없음';

  List<String> dmOthers(Channel c) => [...c.dmUserIds.where((id) => !isMe(id))];

  String titleOf(Channel c) {
    if (!c.isDm) return c.name!;
    final others = dmOthers(c);
    return others.isEmpty ? '나와의 대화' : others.map(nameOf).join(', ');
  }

  String plain(Message m) => decodeMentions(m.body, nameOf);

  List<String> typingNames(String channel, String? thread) => [
    ...?_typing['$channel|$thread']?.keys.map(nameOf),
  ];

  Future<Uint8List> file(String id) => _files.putIfAbsent(id, () {
    final f = api.download(id);
    f.ignore();
    f.then<void>((_) {}, onError: (_) => _files.remove(id)); // allow a retry
    return f;
  });

  // ---- navigation ----------------------------------------------------------

  Future<void> openChannel(String id) async {
    final c = channelById(id);
    if (c == null) return;
    if (channelId != id) closeThread();
    unreadFrom = c.unread > 0 ? c.lastReadAt : null;
    channelId = id;
    feed = null;
    notifyListeners();
    await attempt(() async {
      if (!history(id).loaded) await _loadLatest(id);
      await _markRead(id);
    });
  }

  void goHome() {
    channelId = null;
    feed = null;
    closeThread();
  }

  Future<void> openFeed(FeedKind kind, {String query = ''}) async {
    final w = '/workspaces/${workspace!.id}';
    final f = switch (kind) {
      FeedKind.threads => Feed(kind, '스레드', '$w/threads'),
      FeedKind.mentions => Feed(kind, '나를 멘션', '$w/mentions'),
      FeedKind.saved => Feed(kind, '저장한 메시지', '$w/saved'),
      FeedKind.pins => Feed(kind, '고정된 메시지', '/channels/$channelId/pins'),
      FeedKind.search => Feed(
        kind,
        '"$query" 검색 결과',
        '$w/search?q=${Uri.encodeQueryComponent(query)}',
        query: query,
      ),
    };
    closeThread();
    channelId = null;
    feed = f;
    notifyListeners();
    await attempt(() async {
      f.items = listOf(await api.get(f.path), Message.fromJson);
    });
    f.items ??= [];
    notifyListeners();
  }

  /// Opens the thread panel at the message, which works however old it is.
  Future<void> openFromFeed(Message m) async {
    await openChannel(m.channelId);
    await openThread(m.parentId ?? m.id);
  }

  Future<void> openThread(String id) async {
    threadId = id;
    thread = null;
    notifyListeners();
    await attempt(_loadThread);
  }

  Future<void> _loadThread() async {
    final id = threadId;
    final list = listOf(await api.get('/messages/$id/thread'), Message.fromJson);
    if (threadId != id) return;
    thread = list;
    notifyListeners();
  }

  void closeThread() {
    threadId = null;
    thread = null;
    notifyListeners();
  }

  // ---- messages ------------------------------------------------------------

  Future<void> _loadLatest(String id) async {
    final h = history(id);
    final page = listOf(await api.get('/channels/$id/messages'), Message.fromJson);
    // Keep anything that arrived over the websocket while the request was in flight.
    final ids = {for (final m in page) m.id};
    final newest = page.lastOrNull?.createdAt;
    final late = h.items.where(
      (m) => !ids.contains(m.id) && (newest == null || m.createdAt.isAfter(newest)),
    );
    h
      ..items = [...page, ...late]
      ..complete = page.length < 50
      ..loaded = true;
    notifyListeners();
  }

  Future<void> loadOlder(String id) async {
    final h = history(id);
    if (h.loading || h.complete || !h.loaded || h.items.isEmpty) return;
    h.loading = true;
    await attempt(() async {
      final first = h.items.first.id;
      final page = listOf(
        await api.get('/channels/$id/messages?before=$first'),
        Message.fromJson,
      );
      // A reconnect may have replaced the list meanwhile; then this page no longer fits.
      if (h.items.firstOrNull?.id != first) return;
      h.items = [...page, ...h.items];
      h.complete = page.length < 50;
    });
    h.loading = false;
    notifyListeners();
  }

  Future<void> send(
    String channel,
    String body, {
    String? parentId,
    bool broadcast = false,
    List<Attachment> files = const [],
  }) async {
    final res = await api.post('/channels/$channel/messages', {
      'body': body,
      'parent_id': parentId,
      'broadcast': broadcast,
      'file_ids': [for (final f in files) f.id],
    });
    _apply(Message.fromJson(res), created: true);
    notifyListeners();
  }

  Future<void> editMessage(Message m, String body) =>
      _change(api.patch('/messages/${m.id}', {'body': body}));
  Future<void> react(Message m, String emoji) =>
      _change(api.post('/messages/${m.id}/reactions', {'emoji': emoji}));
  Future<void> togglePin(Message m) =>
      _change(api.put('/messages/${m.id}/pin', {'value': !m.pinned}));
  Future<void> deleteMessage(Message m) => api.delete('/messages/${m.id}');

  Future<void> _change(Future<dynamic> request) async {
    _apply(Message.fromJson(await request));
    notifyListeners();
  }

  Future<void> toggleSaved(Message m) async {
    final save = !savedIds.contains(m.id);
    await api.put('/messages/${m.id}/save', {'value': save});
    save ? savedIds.add(m.id) : savedIds.remove(m.id);
    notifyListeners();
  }

  /// Merges a message into every list it belongs to. Idempotent, because the sender gets
  /// both the HTTP response and the websocket event.
  void _apply(Message m, {bool created = false}) {
    bool replace(List<Message>? list) {
      final i = list?.indexWhere((x) => x.id == m.id) ?? -1;
      if (i >= 0) list![i] = m;
      return i >= 0;
    }

    final h = _histories[m.channelId];
    if (h != null && !replace(h.items) && created && m.inChannel) {
      h.items = [...h.items, m];
    }
    if (thread != null && !replace(thread) && created && m.parentId == threadId) {
      thread = [...thread!, m];
    }
    replace(feed?.items);
  }

  // ---- channels ------------------------------------------------------------

  bool get _foreground {
    final s = WidgetsBinding.instance.lifecycleState;
    return s == null || s == AppLifecycleState.resumed;
  }

  bool _watching(String? id) => id != null && id == channelId && _foreground;

  Future<void> _markRead(String id) async {
    final c = channelById(id);
    c
      ?..unread = 0
      ..mentions = 0;
    notifyListeners();
    await api.post('/channels/$id/read');
  }

  Future<void> _openResult(Future<dynamic> request) async {
    final id = (await request)['id'] as String;
    await reloadChannels();
    await openChannel(id);
  }

  Future<void> createChannel(String name, String topic, bool private) => _openResult(
    api.post('/workspaces/${workspace!.id}/channels', {
      'name': name,
      'topic': topic,
      'private': private,
    }),
  );

  Future<void> joinChannel(String id) => _openResult(api.post('/channels/$id/join'));

  Future<void> openDm(List<String> userIds) =>
      _openResult(api.post('/workspaces/${workspace!.id}/dms', {'user_ids': userIds}));

  Future<void> updateChannel(Channel c, String name, String topic) async {
    await api.patch('/channels/${c.id}', {'name': name, 'topic': topic});
    await reloadChannels();
  }

  Future<void> leaveChannel(Channel c) async {
    await api.post('/channels/${c.id}/leave');
    await reloadChannels();
  }

  Future<void> toggleStar(Channel c) async {
    await api.put('/channels/${c.id}/star', {'value': !c.starred});
    await reloadChannels();
  }

  Future<List<PublicChannel>> browseChannels() async => listOf(
    await api.get('/workspaces/${workspace!.id}/channels/browse'),
    PublicChannel.fromJson,
  );

  Future<List<String>> channelMembers(String id) async =>
      List<String>.from(await api.get('/channels/$id/members'));

  Future<void> addMembers(String id, List<String> users) =>
      api.post('/channels/$id/members', {'user_ids': users});

  Future<void> updateMe(String name, String emoji, String text) async {
    me = Me.fromJson(
      await api.patch('/me', {
        'display_name': name,
        'status_emoji': emoji,
        'status_text': text,
      }),
    );
    await reloadMembers();
  }

  void sendTyping(String channel, String? thread) {
    final now = DateTime.now();
    if (now.difference(_lastTypingSent).inSeconds < 3) return;
    _lastTypingSent = now;
    _live?.send({'type': 'typing', 'channel_id': channel, 'parent_id': thread});
  }

  // ---- realtime ------------------------------------------------------------

  void _onEvent(Json e) {
    switch (e['type']) {
      case 'message_created':
        _onCreated(Message.fromJson(e['message']), List<String>.from(e['mentioned']));
      case 'message_updated':
        _apply(Message.fromJson(e['message']));
      case 'read':
        channelById(e['channel_id'])
          ?..unread = 0
          ..mentions = 0
          ..lastReadAt = DateTime.now();
      case 'typing':
        _setTyping('${e['channel_id']}|${e['parent_id']}', e['user_id']);
      case 'presence':
        members[e['user_id']]?.online = e['online'];
      case 'channels_changed':
        attempt(reloadChannels);
      case 'members_changed':
        attempt(reloadMembers);
    }
    notifyListeners();
  }

  void _onCreated(Message m, List<String> mentioned) {
    _messagesSeen++;
    _apply(m, created: true);
    _typing['${m.channelId}|${m.parentId}']?.remove(m.userId)?.cancel();
    if (isMe(m.userId)) return;
    final c = channelById(m.channelId);
    if (c == null) {
      // A conversation we have not listed yet, or one in another workspace.
      attempt(reloadChannels);
      return;
    }
    if (_watching(c.id)) {
      attempt(() => _markRead(c.id));
      return;
    }
    if (m.inChannel) c.unread++;
    final mentionsMe = mentioned.contains(me?.id);
    if (mentionsMe) c.mentions++;
    if (mentionsMe || c.isDm) {
      final where = c.isDm ? '' : ' (#${c.name})';
      final text = m.body.isEmpty ? '파일을 보냈습니다' : plain(m);
      notices.add('${nameOf(m.userId)}$where: $text');
    }
  }

  void _setTyping(String key, String user) {
    final users = _typing.putIfAbsent(key, () => {});
    users[user]?.cancel();
    users[user] = Timer(const Duration(seconds: 5), () {
      users.remove(user);
      notifyListeners();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final c = channel;
    if (state == AppLifecycleState.resumed && c != null && c.unread > 0) {
      attempt(() => _markRead(c.id));
    }
  }

  /// Runs an action whose failure should be shown to the user but not crash the caller.
  Future<bool> attempt(Future<void> Function() action) async {
    try {
      await action();
      return true;
    } on ApiException catch (e) {
      if (e.status == 401 && me != null) await logout();
      notices.add(e.message);
      return false;
    }
  }
}
