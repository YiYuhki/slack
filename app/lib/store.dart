import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'api.dart';
import 'call.dart';
import 'format.dart';
import 'models.dart';
import 'notifier.dart';

enum FeedKind { threads, mentions, saved, pins, search, answer }

/// A cross-channel list of messages shown in the main pane instead of a conversation.
class Feed {
  Feed(this.kind, this.title, this.path, {this.search});
  final FeedKind kind;
  final String title, path;
  final SearchQuery? search;

  /// What the AI said; [items] are the messages it is based on.
  String? answer;
  List<Message>? items;

  /// Whether [items] has everything, or only the latest.
  bool complete = true, loading = false;
}

/// A file added to a message that is not sent yet.
class Upload {
  Upload(this.name, this.bytes);
  final String name;
  final Uint8List bytes;
  double progress = 0;

  /// Set once the server has it.
  Attachment? file;
}

/// The files of one draft. They keep uploading while another conversation is open.
class Uploads extends ChangeNotifier {
  final files = <Upload>[];

  void change(VoidCallback f) {
    f();
    notifyListeners();
  }
}

class SearchQuery {
  const SearchQuery({
    this.text = '',
    this.from,
    this.channel,
    this.after,
    this.before,
    this.hasFile = false,
  });
  final String text;
  final String? from, channel;
  final DateTime? after, before;
  final bool hasFile;

  /// The same search, but only what is older.
  SearchQuery until(DateTime time) => SearchQuery(
    text: text,
    from: from,
    channel: channel,
    after: after,
    before: time,
    hasFile: hasFile,
  );

  String get params => Uri(
    queryParameters: {
      if (text.isNotEmpty) 'q': text,
      'from': ?from,
      'channel': ?channel,
      if (after != null) 'after': after!.toUtc().toIso8601String(),
      if (before != null) 'before': before!.toUtc().toIso8601String(),
      if (hasFile) 'has_file': 'true',
    },
  ).query;
}

/// A loaded, gapless stretch of a channel's messages.
class History {
  List<Message> items = [];
  bool loaded = false, loading = false;

  /// Whether [items] reaches the first and the newest message of the channel.
  bool atStart = false, atEnd = true;

  /// Message the view is centred on after jumping to it; null when it sticks to the end.
  String? anchor;
}

/// All client state. The server is the source of truth: websocket events patch it, and a
/// reconnect refetches whatever is on screen.
class Store extends ChangeNotifier with WidgetsBindingObserver {
  Store({Api? api}) : api = api ?? Api() {
    call = CallController(this)..addListener(notifyListeners);
    notifier = Notifier(onOpen: openFromNotification);
  }

  final Api api;
  late final CallController call;
  late final Notifier notifier;
  Realtime? _live;

  ServerConfig config = const ServerConfig();
  bool booting = true, connected = false;

  /// There is a session, but the server could not be reached to resume it.
  bool offline = false;
  Me? me;
  List<Workspace> workspaces = [];
  Workspace? workspace;

  /// Includes people who left, for the names on their messages; [people] does not.
  Map<String, Member> members = {};
  List<Channel> channels = [];
  Set<String> savedIds = {};

  /// Custom emoji of the workspace: name -> file id.
  Map<String, String> emoji = {};

  String? channelId;
  Feed? feed;
  String? threadId;

  /// Message to point out after jumping to it.
  String? highlighted;
  List<Message>? thread;

  /// Whether [thread] has all replies, or only the latest.
  bool threadComplete = true;

  /// Where the "new messages" line goes in the open channel; fixed while it stays open.
  DateTime? unreadFrom;

  final Map<String, History> _histories = {};
  final Map<String, String> drafts = {};
  final Map<String, Uploads> uploads = {};

  /// Message id -> the text translated and its translation.
  final Map<String, ({String of, String text})> _translations = {};
  late final _files = FileCache(api.download);

  /// "channel|thread" -> user -> expiry timer.
  final Map<String, Map<String, Timer>> _typing = {};
  int _messagesSeen = 0;
  DateTime _lastTypingSent = DateTime(0);

  /// Errors and notifications for the UI to surface as toasts.
  final notices = StreamController<String>.broadcast();

  /// Ids of documents that changed.
  final docChanges = StreamController<String>.broadcast();

  // ---- session -------------------------------------------------------------

  Future<void> boot() async {
    WidgetsBinding.instance.addObserver(this);
    final prefs = await SharedPreferences.getInstance();
    if (!kIsWeb) apiBase = prefs.getString('server') ?? apiBase;
    api.token = prefs.getString('token');
    await resume();
  }

  /// Continues the session of last time, if there is one.
  Future<void> resume() async {
    booting = true;
    offline = false;
    notifyListeners();
    await loadConfig();
    if (api.token != null) {
      try {
        me = Me.fromJson(await api.get('/me'));
        await _enter();
      } on ApiException catch (e) {
        if (e.status == 401) {
          await logout();
        } else if (workspace == null) {
          me = null;
          offline = true;
        }
        notices.add(e.message);
      }
    }
    booting = false;
    notifyListeners();
  }

  Future<void> loadConfig() async {
    try {
      config = ServerConfig.fromJson(await api.get('/config'));
    } on ApiException {
      config = const ServerConfig(); // unreachable; signing in will report it
    }
    notifyListeners();
  }

  /// Points an installed app at a server. The web app always uses the one that served it.
  Future<void> setServer(String input) async {
    final server = parseServer(input);
    if (server == null) throw ApiException(0, '서버 주소가 올바르지 않습니다');
    if (server == apiBase) return;
    apiBase = server;
    await (await SharedPreferences.getInstance()).setString('server', server);
    await loadConfig();
  }

  /// Returns false when the account's email still has to be verified with [verify].
  Future<bool> login(String email, String password) =>
      _signIn('/auth/login', {'email': email, 'password': password});

  Future<bool> register(String name, String email, String password) => _signIn(
    '/auth/register',
    {'display_name': name, 'email': email, 'password': password},
  );

  Future<bool> verify(String email, String code) =>
      _signIn('/auth/verify', {'email': email, 'code': code});

  Future<void> forgotPassword(String email) => api.post('/auth/forgot', {'email': email});

  Future<bool> resetPassword(String email, String code, String password) =>
      _signIn('/auth/reset', {'email': email, 'code': code, 'password': password});

  Future<({String flowId, Uri url})> startGoogle() async {
    final res = await api.post('/auth/google');
    return (flowId: res['flow_id'] as String, url: Uri.parse(res['url']));
  }

  Future<bool> finishGoogle(String flowId, String code) =>
      _signIn('/auth/google/finish', {'flow_id': flowId, 'code': code});

  Future<bool> _signIn(String path, Json body) async {
    final res = await api.post(path, body);
    if (res['needs_verification'] == true) return false;
    await _setSession(res);
    await _enter();
    return true;
  }

  Future<void> _setSession(dynamic res) async {
    api.token = res['token'];
    me = Me.fromJson(res['user']);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('token', api.token!);
  }

  /// Signs out every other device; this one continues with a fresh token.
  Future<void> changePassword(String current, String next) async {
    _live?.close();
    try {
      await _setSession(await api.put('/me/password', {'current': current, 'new': next}));
    } finally {
      _connect();
    }
    notifier.registerForPush(this);
  }

  /// [confirmation] is the password, or the email address of an account without one.
  Future<void> deleteAccount(String confirmation) async {
    _live?.close();
    try {
      await api.post('/me/delete', {'confirmation': confirmation});
    } catch (_) {
      _connect();
      rethrow;
    }
    await logout();
    notices.add('계정을 삭제했습니다');
  }

  Future<void> logout() async {
    _flushRead();
    await call.leave();
    await notifier.unregister(api);
    if (api.token != null) api.post('/auth/logout').ignore(); // works offline too
    _live?.close();
    _live = null;
    api.token = null;
    me = null;
    offline = false;
    workspaces = [];
    drafts.clear();
    uploads.clear();
    _files.clear();
    _resetWorkspace();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('token');
    notifyListeners();
  }

  void _connect() {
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
  }

  Future<void> _enter() async {
    workspaces = listOf(await api.get('/workspaces'), Workspace.fromJson);
    _connect();
    if (workspaces.isNotEmpty) {
      final prefs = await SharedPreferences.getInstance();
      final last = prefs.getString('workspace');
      await openWorkspace(
        workspaces.firstWhere((w) => w.id == last, orElse: () => workspaces.first),
      );
    }
    notifyListeners();
    // Browsers ask only after a click: right after signing in, or in the settings.
    unawaited(_setUpNotifications(ask: !kIsWeb || !booting));
  }

  /// Not part of starting up, which must not wait until the system's question is answered.
  Future<void> _setUpNotifications({required bool ask}) async {
    if (ask) await notifier.requestPermission();
    await notifier.registerForPush(this);
  }

  void _resetWorkspace() {
    workspace = null;
    members = {};
    channels = [];
    savedIds = {};
    emoji = {};
    channelId = null;
    feed = null;
    thread = null;
    threadId = null;
    _histories.clear();
    _translations.clear();
  }

  // ---- workspaces ----------------------------------------------------------

  Future<void> openWorkspace(Workspace w) async {
    _resetWorkspace();
    workspace = w;
    notifyListeners();
    (await SharedPreferences.getInstance()).setString('workspace', w.id);
    await Future.wait([reloadChannels(), reloadMembers(), _reloadSaved(), reloadEmoji()]);
  }

  /// Picks up renames and new invite codes, and leaves a workspace we were removed from.
  Future<void> reloadWorkspaces() async {
    workspaces = listOf(await api.get('/workspaces'), Workspace.fromJson);
    final id = workspace?.id;
    final current = workspaces.where((w) => w.id == id).firstOrNull;
    if (current != null) {
      workspace = current;
    } else if (id != null) {
      notices.add('더 이상 ${workspace!.name}의 멤버가 아닙니다');
      _resetWorkspace();
      if (workspaces.isNotEmpty) await openWorkspace(workspaces.first);
    }
    notifyListeners();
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

  String get _ws => '/workspaces/${workspace!.id}';

  Future<void> renameWorkspace(String name) => api.patch(_ws, {'name': name});
  Future<void> rotateInvite() => api.post('$_ws/invite');
  Future<void> setRole(String userId, String role) =>
      api.patch('$_ws/members/$userId', {'role': role});
  Future<void> removeMember(String userId) => api.delete('$_ws/members/$userId');

  Future<void> setAi(bool on) async {
    await api.put('$_ws/ai', {'value': on});
    await reloadWorkspaces();
  }

  /// An address that downloads everything, once.
  Future<Uri> export() async =>
      Uri.parse('$apiBase${(await api.post('$_ws/export'))['path']}');

  Future<void> reloadMembers() async {
    final w = workspace;
    if (w == null) return;
    final list = listOf(await api.get('/workspaces/${w.id}/members'), Member.fromJson);
    if (workspace?.id != w.id) return;
    members = {for (final m in list) m.id: m};
    notifyListeners();
  }

  Future<void> reloadChannels() async {
    final w = workspace;
    if (w == null) return;
    // A message arriving mid-request may be missing from the response's unread counts. On a
    // busy server one always does; then nearly right has to do.
    List<Channel> list;
    int seen, tries = 0;
    do {
      seen = _messagesSeen;
      list = listOf(await api.get('/workspaces/${w.id}/channels'), Channel.fromJson);
      if (workspace?.id != w.id) return;
    } while (seen != _messagesSeen && ++tries < 3);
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
    final ids = List<String>.from(await api.get('/workspaces/${w.id}/saved/ids'));
    if (workspace?.id == w.id) savedIds = ids.toSet();
  }

  Future<void> reloadEmoji() async {
    final w = workspace;
    if (w == null) return;
    final list = await api.get('/workspaces/${w.id}/emoji') as List;
    if (workspace?.id != w.id) return;
    emoji = {for (final e in list) e['name'] as String: e['file_id'] as String};
    notifyListeners();
  }

  /// Refetches everything on screen; called on (re)connect since events may have been missed.
  Future<void> refresh() => attempt(() async {
    if (workspace == null) return;
    await reloadWorkspaces(); // we may have been removed
    if (workspace == null) return;
    _histories.removeWhere((id, _) => id != channelId);
    await Future.wait([reloadMembers(), reloadChannels(), reloadEmoji(), _reloadSaved()]);
    if (channelId case final id?) {
      final anchor = history(id).anchor;
      await (anchor == null ? _loadLatest(id) : _loadAround(id, anchor));
    }
    if (threadId != null) await _loadThread();
  });

  // ---- lookups -------------------------------------------------------------

  Channel? channelById(String id) => channels.where((c) => c.id == id).firstOrNull;
  Channel? get channel => channelId == null ? null : channelById(channelId!);
  History history(String id) => _histories.putIfAbsent(id, History.new);
  bool isMe(String userId) => userId == me?.id;
  bool isMine(Message m) => isMe(m.userId) && m.botName == null;
  Iterable<Member> get people => members.values.where((m) => !m.isFormer);
  Member? get myMembership => members[me?.id];
  bool get isAdmin => myMembership?.isAdmin ?? false;
  bool get aiOn => config.ai && (workspace?.aiEnabled ?? false);
  bool get isOwner => myMembership?.role == 'owner';

  String nameOf(String userId) => members[userId]?.name ?? '알 수 없음';

  /// For a tooltip, which has no room for hundreds.
  String namesOf(List<String> ids) => [
    ids.take(20).map(nameOf).join(', '),
    if (ids.length > 20) '외 ${ids.length - 20}명',
  ].join(' ');

  String authorOf(Message m) => m.botName ?? nameOf(m.userId);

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

  Future<Uint8List> file(String id) => _files.get(id);

  // ---- navigation ----------------------------------------------------------

  Future<void> openChannel(String id) async {
    final c = channelById(id);
    if (c == null) return;
    if (channelId != id) {
      _flushRead();
      closeThread();
    }
    unreadFrom = c.unread > 0 ? c.lastReadAt : null;
    channelId = id;
    feed = null;
    highlighted = null;
    call.expanded = false;
    notifyListeners();
    await attempt(() async {
      if (!history(id).loaded || history(id).anchor != null) await _loadLatest(id);
      await _markRead(id);
    });
  }

  /// Opens the channel with the message in the middle; replies open in their thread.
  Future<void> openMessage(String channel, String message, {String? parentId}) async {
    if (channelById(channel) == null) return;
    if (channelId != channel) {
      _flushRead();
      closeThread();
    }
    unreadFrom = null;
    channelId = channel;
    feed = null;
    final target = parentId ?? message;
    highlighted = message;
    call.expanded = false;
    history(channel).loaded = false;
    notifyListeners();
    await attempt(() async {
      await _loadAround(channel, target);
      if (history(channel).atEnd) await _markRead(channel);
    });
    if (parentId == null) return;
    await openThread(parentId);
    bool found() => thread?.any((m) => m.id == message) ?? false;
    while (threadId == parentId && !threadComplete && !found()) {
      if (!await loadOlderReplies()) break;
    }
  }

  Future<void> openFromFeed(Message m) =>
      openMessage(m.channelId, m.id, parentId: m.parentId);

  Future<void> openFromNotification(String workspaceId, String channel) async {
    if (workspace?.id != workspaceId) {
      final w = workspaces.where((w) => w.id == workspaceId).firstOrNull;
      if (w == null || !await attempt(() => openWorkspace(w))) return;
    }
    await openChannel(channel);
  }

  void goHome() {
    _flushRead();
    channelId = null;
    feed = null;
    closeThread();
  }

  Future<void> openFeed(FeedKind kind, {SearchQuery? search}) async {
    final f = switch (kind) {
      FeedKind.threads => Feed(kind, '스레드', '$_ws/threads'),
      FeedKind.mentions => Feed(kind, '나를 멘션', '$_ws/mentions'),
      FeedKind.saved => Feed(kind, '저장한 메시지', '$_ws/saved'),
      FeedKind.pins => Feed(kind, '고정된 메시지', '/channels/$channelId/pins'),
      FeedKind.search => Feed(
        kind,
        '검색 결과',
        '$_ws/search?${search!.params}',
        search: search,
      ),
      FeedKind.answer => throw ArgumentError(kind), // see openAnswer
    };
    await _show(f, () async {
      f.items = listOf(await api.get(f.path), Message.fromJson);
      f.complete = f.items!.length < _feedPage;
    });
  }

  static const _feedPage = 100;

  Future<void> loadOlderInFeed(Feed f) async {
    final last = f.items?.lastOrNull;
    if (last == null || f.complete || f.loading) return;
    f.loading = true;
    notifyListeners();
    await attempt(() async {
      final time = f.kind == FeedKind.threads ? last.lastReplyAt! : last.createdAt;
      // Browsers know no microseconds. Asking from a little later repeats some instead of
      // missing any.
      final before = time.add(const Duration(milliseconds: 1));
      final path = switch (f.search) {
        final q? => '$_ws/search?${q.until(before).params}',
        null => '${f.path}?before=${before.toUtc().toIso8601String()}',
      };
      final page = listOf(await api.get(path), Message.fromJson);
      final known = {for (final m in f.items!) m.id};
      final older = [...page.where((m) => !known.contains(m.id))];
      f
        ..items = [...f.items!, ...older]
        ..complete = page.length < _feedPage || older.isEmpty;
    });
    f.loading = false;
    notifyListeners();
  }

  Future<void> openAnswer(String question) async {
    final f = Feed(FeedKind.answer, question, '$_ws/ask');
    await _show(f, () async {
      final res = await api.ai(f.path, {'question': question, ..._locale});
      f
        ..answer = res['answer']
        ..items = listOf(res['sources'], Message.fromJson);
    });
  }

  Future<void> _show(Feed f, Future<void> Function() load) async {
    _flushRead();
    closeThread();
    channelId = null;
    call.expanded = false;
    feed = f;
    notifyListeners();
    await attempt(load);
    f.items ??= [];
    notifyListeners();
  }

  Future<void> openThread(String id) async {
    threadId = id;
    thread = null;
    notifyListeners();
    await attempt(_loadThread);
  }

  static const _replies = 200;

  Future<void> _loadThread() async {
    final id = threadId;
    List<Message> list;
    int seen, tries = 0;
    do {
      seen = _messagesSeen; // see reloadChannels
      list = listOf(await api.get('/messages/$id/thread'), Message.fromJson);
      if (threadId != id) return;
    } while (seen != _messagesSeen && ++tries < 3);
    thread = list;
    threadComplete = list.length <= _replies;
    notifyListeners();
  }

  Future<bool> loadOlderReplies() => attempt(() async {
    final id = threadId, first = thread?.elementAtOrNull(1)?.id;
    if (first == null) return;
    final page = listOf(
      await api.get('/messages/$id/thread?before=$first'),
      Message.fromJson,
    );
    if (threadId != id || thread?.elementAtOrNull(1)?.id != first) return;
    thread = [...page, ...thread!.skip(1)];
    threadComplete = page.length <= _replies;
    notifyListeners();
  });

  void closeThread() {
    threadId = null;
    thread = null;
    notifyListeners();
  }

  // ---- history -------------------------------------------------------------

  static const _page = 50;

  Future<List<Message>> _fetch(String channel, [String query = '']) async =>
      listOf(await api.get('/channels/$channel/messages$query'), Message.fromJson);

  Future<void> _loadLatest(String id) async {
    final h = history(id);
    final page = await _fetch(id);
    // Keep anything that arrived over the websocket while the request was in flight.
    final ids = {for (final m in page) m.id};
    final newest = page.lastOrNull?.createdAt;
    final late = h.atEnd
        ? h.items.where(
            (m) => !ids.contains(m.id) && (newest == null || m.createdAt.isAfter(newest)),
          )
        : const <Message>[];
    h
      ..items = [...page, ...late]
      ..atStart = page.length < _page
      ..atEnd = true
      ..anchor = null
      ..loaded = true;
    notifyListeners();
  }

  Future<void> showLatest(String id) => attempt(() async {
    highlighted = null;
    await _loadLatest(id);
    await _markRead(id);
  });

  Future<void> _loadAround(String id, String message) async {
    final h = history(id);
    final page = await _fetch(id, '?around=$message');
    final at = page.indexWhere((m) => m.id == message);
    if (at < 0) return _loadLatest(id); // gone, or not shown in the channel
    final newer = page.length - 1 - at;
    h
      ..items = page
      ..atStart = at < _page ~/ 2
      ..atEnd = newer < _page ~/ 2
      // Close to the end it is in view anyway.
      ..anchor = newer < 6 ? null : message
      ..loaded = true;
    notifyListeners();
  }

  Future<void> loadOlder(String id) => _extend(id, older: true);
  Future<void> loadNewer(String id) => _extend(id, older: false);

  Future<void> _extend(String id, {required bool older}) async {
    final h = history(id);
    if (h.loading || !h.loaded || h.items.isEmpty) return;
    if (older ? h.atStart : h.atEnd) return;
    h.loading = true;
    await attempt(() async {
      String? edge() => (older ? h.items.firstOrNull : h.items.lastOrNull)?.id;
      final from = edge();
      final page = await _fetch(id, '?${older ? 'before' : 'after'}=$from');
      // A reconnect or jump may have replaced the list; then this page no longer fits.
      if (edge() != from) return;
      if (older) {
        h.items = [...page, ...h.items];
        h.atStart = page.length < _page;
      } else {
        h.items = [...h.items, ...page];
        h.atEnd = page.length < _page;
        if (_watching(id) && (channelById(id)?.unread ?? 0) > 0) await _markRead(id);
      }
    });
    h.loading = false;
    notifyListeners();
  }

  // ---- messages ------------------------------------------------------------

  Future<void> send(
    String channel,
    String body, {
    String? parentId,
    bool broadcast = false,
    List<Attachment> files = const [],
    Json? poll,
  }) async {
    final res = await api.post('/channels/$channel/messages', {
      'body': body,
      'parent_id': parentId,
      'broadcast': broadcast,
      'file_ids': [for (final f in files) f.id],
      'poll': poll,
    });
    _apply(Message.fromJson(res), created: true);
    notifyListeners();
    if (parentId == null && history(channel).anchor != null) await _loadLatest(channel);
  }

  Future<void> editMessage(Message m, String body) =>
      _change(api.patch('/messages/${m.id}', {'body': body}));
  Future<void> react(Message m, String emoji) =>
      _change(api.post('/messages/${m.id}/reactions', {'emoji': emoji}));
  Future<void> togglePin(Message m) =>
      _change(api.put('/messages/${m.id}/pin', {'value': !m.pinned}));
  Future<void> vote(Message m, int choice) =>
      _change(api.post('/messages/${m.id}/vote', {'choice': choice}));
  Future<void> closePoll(Message m, bool closed) =>
      _change(api.put('/messages/${m.id}/poll', {'value': closed}));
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
    if (h != null && !replace(h.items) && created && m.inChannel && h.atEnd) {
      h.items = [...h.items, m];
    }
    if (thread != null && !replace(thread) && created && m.parentId == threadId) {
      thread = [...thread!, m];
    }
    replace(feed?.items);
  }

  /// Every copy of a message that is on some screen.
  Iterable<Message> _shown(String id) => [
    for (final h in _histories.values) h.items,
    thread,
    feed?.items,
  ].nonNulls.expand((l) => l).where((m) => m.id == id);

  // ---- AI ------------------------------------------------------------------

  Json get _locale => {
    'utc_offset': DateTime.now().timeZoneOffset.inMinutes,
    'language': WidgetsBinding.instance.platformDispatcher.locale.languageCode,
  };

  Json _range(DateTime? after, String? thread) => {
    'after': after?.toUtc().toIso8601String(),
    'thread': thread,
    ..._locale,
  };

  Future<ChatSummary> summarize(
    String channel, {
    DateTime? after,
    String? thread,
  }) async => ChatSummary.fromJson(
    await api.ai('/channels/$channel/summary', _range(after, thread)),
  );

  Future<TaskList> findTasks(String channel, {DateTime? after, String? thread}) async =>
      TaskList.fromJson(await api.ai('/channels/$channel/tasks', _range(after, thread)));

  /// Null when there is none, or the message has been edited since.
  String? translationOf(Message m) => switch (_translations[m.id]) {
    (:final of, :final text) when of == m.body => text,
    _ => null,
  };

  Future<void> toggleTranslation(Message m) async {
    if (translationOf(m) != null) {
      _translations.remove(m.id);
    } else {
      notices.add('번역하는 중입니다…');
      final res = await api.ai('/messages/${m.id}/translate', _locale);
      _translations[m.id] = (of: m.body, text: res['text']);
    }
    notifyListeners();
  }

  // ---- documents -----------------------------------------------------------

  Future<List<Doc>> docs(String channel) async =>
      listOf(await api.get('/channels/$channel/docs'), Doc.fromJson);
  Future<Doc> doc(String id) async => Doc.fromJson(await api.get('/docs/$id'));
  Future<Doc> createDoc(String channel, String title) async =>
      Doc.fromJson(await api.post('/channels/$channel/docs', {'title': title}));

  /// [base] is the text that was changed into [body].
  Future<Doc> saveDoc(
    String id, {
    String? title,
    required String base,
    required String body,
  }) async => Doc.fromJson(
    await api.put('/docs/$id', {'title': title, 'base': base, 'body': body}),
  );
  Future<void> deleteDoc(String id) => api.delete('/docs/$id');
  Future<List<DocRevision>> docHistory(String id) async =>
      listOf(await api.get('/docs/$id/revisions'), DocRevision.fromJson);
  Future<String> docRevision(String id, String revision) async =>
      (await api.get('/docs/$id/revisions/$revision'))['body'];

  // ---- later ---------------------------------------------------------------

  Future<void> schedule(String channel, String body, DateTime at, {String? parentId}) =>
      api.post('/channels/$channel/scheduled', {
        'body': body,
        'parent_id': parentId,
        'send_at': at.toUtc().toIso8601String(),
      });

  Future<List<Scheduled>> scheduled() async =>
      listOf(await api.get('$_ws/scheduled'), Scheduled.fromJson);
  Future<void> cancelScheduled(String id) => api.delete('/scheduled/$id');

  Future<void> remind(String body, DateTime at, {String? messageId}) => api.post(
    '$_ws/reminders',
    {'message_id': messageId, 'body': body, 'remind_at': at.toUtc().toIso8601String()},
  );

  Future<List<Reminder>> reminders() async =>
      listOf(await api.get('$_ws/reminders'), Reminder.fromJson);
  Future<void> deleteReminder(String id) => api.delete('/reminders/$id');

  // ---- integrations --------------------------------------------------------

  Future<List<Webhook>> webhooks(String channel) async =>
      listOf(await api.get('/channels/$channel/webhooks'), Webhook.fromJson);
  Future<void> addWebhook(String channel, String name, String url) =>
      api.post('/channels/$channel/webhooks', {'name': name, 'url': url});
  Future<void> deleteWebhook(String id) => api.delete('/webhooks/$id');

  Future<void> addEmoji(String name, String fileName, Uint8List bytes) async {
    final file = await api.upload(fileName, bytes);
    await api.post('$_ws/emoji', {'name': name, 'file_id': file.id});
    await reloadEmoji();
  }

  Future<void> deleteEmoji(String name) async {
    await api.delete('$_ws/emoji/${Uri.encodeComponent(name)}');
    await reloadEmoji();
  }

  // ---- channels ------------------------------------------------------------

  bool get _foreground {
    final s = WidgetsBinding.instance.lifecycleState;
    return s == null || s == AppLifecycleState.resumed;
  }

  bool _watching(String? id) =>
      id != null && id == channelId && _foreground && history(id).atEnd;

  Future<void> _markRead(String id) async {
    final c = channelById(id);
    c
      ?..unread = 0
      ..mentions = 0;
    notifyListeners();
    await api.post('/channels/$id/read');
  }

  Timer? _readTimer;

  /// Channel with a message that is on screen but not yet reported as read.
  String? _unreported;

  /// Reports a message that arrived while watching; at most every other second, or a lively
  /// channel would cost a request per message and person.
  void _readSoon(String id) {
    if (_readTimer?.isActive ?? false) {
      _unreported = id;
      return;
    }
    attempt(() => _markRead(id));
    _readTimer = Timer(const Duration(seconds: 2), _flushRead);
  }

  void _flushRead() {
    final id = _unreported;
    _unreported = null;
    if (id != null) attempt(() => _markRead(id));
  }

  Future<void> _openResult(Future<dynamic> request) async {
    final id = (await request)['id'] as String;
    await reloadChannels();
    await openChannel(id);
  }

  Future<void> createChannel(String name, String topic, bool private) => _openResult(
    api.post('$_ws/channels', {'name': name, 'topic': topic, 'private': private}),
  );

  Future<void> joinChannel(String id) => _openResult(api.post('/channels/$id/join'));

  Future<void> openDm(List<String> userIds) =>
      _openResult(api.post('$_ws/dms', {'user_ids': userIds}));

  Future<void> updateChannel(Channel c, String name, String topic) async {
    final now = Channel.fromJson(
      await api.patch('/channels/${c.id}', {'name': name, 'topic': topic}),
    );
    channelById(c.id)
      ?..name = now.name
      ..topic = now.topic;
    notifyListeners();
  }

  Future<void> leaveChannel(Channel c) async {
    await api.post('/channels/${c.id}/leave');
    await reloadChannels();
  }

  Future<void> toggleStar(Channel c) async {
    await api.put('/channels/${c.id}/star', {'value': !c.starred});
    await reloadChannels();
  }

  Future<void> setNotify(Channel c, String level) async {
    await api.put('/channels/${c.id}/notify', {'level': level});
    await reloadChannels();
  }

  Future<List<PublicChannel>> browseChannels() async =>
      listOf(await api.get('$_ws/channels/browse'), PublicChannel.fromJson);

  Future<List<String>> channelMembers(String id) async =>
      List<String>.from(await api.get('/channels/$id/members'));

  Future<void> addMembers(String id, List<String> users) =>
      api.post('/channels/$id/members', {'user_ids': users});

  // ---- profile -------------------------------------------------------------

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

  /// Null removes the picture.
  Future<void> setAvatar(({String name, Uint8List bytes})? image) async {
    final id = image == null ? null : (await api.upload(image.name, image.bytes)).id;
    me = Me.fromJson(await api.put('/me/avatar', {'file_id': id}));
    await reloadMembers();
  }

  Future<void> setQuiet({int? start, int? end, DateTime? snoozeUntil}) async {
    me = Me.fromJson(
      await api.put('/me/quiet', {
        'start': start,
        'end': end,
        'utc_offset': DateTime.now().timeZoneOffset.inMinutes,
        'snooze_until': snoozeUntil?.toUtc().toIso8601String(),
      }),
    );
    notifyListeners();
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
        _onCreated(
          Message.fromJson(e['message']),
          e['workspace_id'],
          names: e['names'] ?? const {},
          mentionsMe: (e['mentioned'] as List).contains(me?.id),
          notify: (e['notify'] as List).contains(me?.id),
        );
      case 'message_updated':
        _apply(Message.fromJson(e['message']));
      case 'reacted':
        for (final m in _shown(e['message_id'])) {
          m.react(e['user_id'], e['emoji'], e['on']);
        }
      case 'voted':
        for (final m in _shown(e['message_id'])) {
          m.vote(e['user_id'], List<int>.from(e['choices']));
        }
      case 'read':
        channelById(e['channel_id'])
          ?..unread = 0
          ..mentions = 0
          ..lastReadAt = DateTime.now();
      case 'typing':
        _setTyping('${e['channel_id']}|${e['parent_id']}', e['user_id']);
      case 'presence':
        for (final id in e['online']) {
          members[id]?.online = true;
        }
        for (final id in e['offline']) {
          members[id]?.online = false;
        }
      case 'call_changed':
        _onCall(e['channel_id'], List<String>.from(e['user_ids']), e['started_by']);
      case 'reminder':
        final r = Reminder.fromJson(e['reminder']);
        _alert(
          '⏰ 리마인더',
          r.body,
          r.channelId,
          workspaceId: e['reminder']['workspace_id'],
          always: true,
        );
      case 'channel_renamed':
        _messagesSeen++; // a list on its way may have the old name
        channelById(e['channel_id'])
          ?..name = e['name']
          ..topic = e['topic'];
      case 'channels_changed':
        attempt(reloadChannels);
      case 'profile_changed':
        final id = e['user']['id'] as String;
        if (members[id] case final m?) members[id] = m.withProfile(e['user']);
      case 'member_changed':
        if (e['workspace_id'] != workspace?.id) return;
        final m = Member.fromJson(e['member']);
        members[m.id] = m;
      case 'doc_changed':
        docChanges.add(e['doc_id']);
        return;
      case 'emoji_changed':
        attempt(reloadEmoji);
      case 'workspaces_changed':
        attempt(reloadWorkspaces);
      case 'session_revoked':
        // Unless we caused it, in which case the token has been replaced already.
        attempt(() => api.get('/me'));
    }
    notifyListeners();
  }

  void _onCreated(
    Message m,
    String workspaceId, {
    required Json names,
    required bool mentionsMe,
    required bool notify,
  }) {
    if (workspaceId != workspace?.id) {
      final name = workspaces.where((w) => w.id == workspaceId).firstOrNull?.name;
      if (notify && !isMine(m)) {
        final text = m.body.isEmpty
            ? '파일을 보냈습니다'
            : decodeMentions(m.body, (id) => names[id] ?? '알 수 없음');
        _alert(name ?? '새 메시지', text, m.channelId, workspaceId: workspaceId);
      }
      return;
    }
    _messagesSeen++;
    _apply(m, created: true);
    _typing['${m.channelId}|${m.parentId}']?.remove(m.userId)?.cancel();
    if (isMine(m)) return;
    final c = channelById(m.channelId);
    if (c == null) {
      // A conversation we have not listed yet.
      attempt(reloadChannels);
      if (notify) _alert(authorOf(m), plain(m), m.channelId);
      return;
    }
    if (_watching(c.id)) {
      _readSoon(c.id);
      // A reply in a thread that is not open is out of sight.
      if (m.inChannel || m.parentId == threadId) return;
    } else {
      if (m.inChannel) c.unread++;
      if (mentionsMe) c.mentions++;
    }
    if (notify) {
      final where = c.isDm ? '' : ' (#${c.name})';
      final text = m.body.isEmpty ? '파일을 보냈습니다' : plain(m);
      _alert('${authorOf(m)}$where', text, c.id);
    }
  }

  void _onCall(String channel, List<String> users, String? startedBy) {
    final c = channelById(channel);
    if (c == null) return;
    c.callUserIds = users;
    if (startedBy != null && !isMe(startedBy) && !c.muted) {
      final where = c.isDm ? '' : '#${c.name}에서 ';
      _alert(nameOf(startedBy), '$where통화를 시작했습니다', channel);
    }
  }

  /// A toast while the app is in use, otherwise a system notification.
  void _alert(
    String title,
    String text,
    String? channel, {
    String? workspaceId,
    bool always = false,
  }) {
    if (_foreground) {
      notices.add('$title: $text');
      if (!always) return;
    }
    final workspace = workspaceId ?? this.workspace?.id;
    notifier.show(title, text, workspace, channel, pushed: config.push);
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
    if (state != AppLifecycleState.resumed) _flushRead();
    if (state == AppLifecycleState.resumed && offline) resume();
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
