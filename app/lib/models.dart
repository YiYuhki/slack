typedef Json = Map<String, dynamic>;

List<T> listOf<T>(dynamic json, T Function(Json) f) => [
  for (final item in json as List) f(item as Json),
];

DateTime? _date(dynamic v) => v == null ? null : DateTime.parse(v).toLocal();

class Me {
  Me.fromJson(Json j)
    : id = j['id'],
      email = j['email'],
      displayName = j['display_name'],
      statusEmoji = j['status_emoji'],
      statusText = j['status_text'],
      quietStart = j['quiet_start'],
      quietEnd = j['quiet_end'],
      snoozeUntil = _date(j['snooze_until']),
      hasPassword = j['has_password'];

  final String id, email, displayName, statusEmoji, statusText;

  /// Daily quiet hours, in local minutes since midnight.
  final int? quietStart, quietEnd;
  final DateTime? snoozeUntil;

  /// False for accounts that only sign in with Google.
  final bool hasPassword;
}

class Workspace {
  Workspace.fromJson(Json j)
    : id = j['id'],
      name = j['name'],
      inviteCode = j['invite_code'],
      aiEnabled = j['ai_enabled'];

  final String id, name, inviteCode;
  final bool aiEnabled;
}

class Member {
  Member.fromJson(Json j)
    : _json = j,
      id = j['id'],
      name = j['display_name'],
      email = j['email'],
      color = j['avatar_color'],
      avatarFile = j['avatar_file'],
      statusEmoji = j['status_emoji'],
      statusText = j['status_text'],
      role = j['role'],
      online = j['online'];

  final Json _json;
  final String id, name, email, statusEmoji, statusText;
  final int color;
  final String? avatarFile;

  /// `owner`, `admin`, `member`, or `former` for someone who left the workspace.
  final String role;
  bool online;

  bool get isAdmin => role == 'owner' || role == 'admin';
  bool get isFormer => role == 'former';

  /// A new object, so that widgets comparing members notice.
  Member withProfile(Json profile) =>
      Member.fromJson({..._json, ...profile, 'online': online});
}

class Channel {
  Channel.fromJson(Json j)
    : id = j['id'],
      kind = j['kind'],
      name = j['name'],
      topic = j['topic'],
      isDefault = j['is_default'],
      starred = j['starred'],
      notify = j['notify'],
      callUserIds = List<String>.from(j['call_user_ids']),
      lastReadAt = _date(j['last_read_at'])!,
      unread = j['unread_count'],
      mentions = j['mention_count'],
      dmUserIds = List<String>.from(j['dm_user_ids']);

  final String id, kind;
  String topic;
  String? name;
  final bool isDefault, starred;
  final List<String> dmUserIds;

  /// `all`, `mentions` or `none`.
  final String notify;
  List<String> callUserIds;
  DateTime lastReadAt;
  int unread, mentions;

  bool get isDm => kind == 'dm';
  bool get isPrivate => kind == 'private';

  /// How many unread items deserve a numbered badge.
  int get badge => muted
      ? 0
      : isDm
      ? unread
      : mentions;
  bool get muted => notify == 'none';
}

class PublicChannel {
  PublicChannel.fromJson(Json j)
    : id = j['id'],
      name = j['name'],
      topic = j['topic'],
      memberCount = j['member_count'],
      joined = j['joined'];

  final String id, name, topic;
  final int memberCount;
  final bool joined;
}

class Reaction {
  Reaction(this.emoji, this.userIds);
  Reaction.fromJson(Json j)
    : emoji = j['emoji'],
      userIds = List<String>.from(j['user_ids']);

  final String emoji;
  final List<String> userIds;
}

class Attachment {
  Attachment.fromJson(Json j)
    : id = j['id'],
      name = j['filename'],
      type = j['content_type'],
      size = j['size'];

  final String id, name, type;
  final int size;

  bool get isImage =>
      const {'image/png', 'image/jpeg', 'image/gif', 'image/webp'}.contains(type);
  bool get isAudio => type.startsWith('audio/');

  String get sizeLabel => size < 1024 * 1024
      ? '${(size / 1024).ceil()} KB'
      : '${(size / 1024 / 1024).toStringAsFixed(1)} MB';
}

class Preview {
  Preview.fromJson(Json j)
    : url = j['url'],
      site = j['site'],
      title = j['title'],
      description = j['description'];

  final String url, site, title, description;
}

class Scheduled {
  Scheduled.fromJson(Json j)
    : id = j['id'],
      channelId = j['channel_id'],
      body = j['body'],
      sendAt = _date(j['send_at'])!;

  final String id, channelId, body;
  final DateTime sendAt;
}

class Reminder {
  Reminder.fromJson(Json j)
    : id = j['id'],
      channelId = j['channel_id'],
      messageId = j['message_id'],
      parentId = j['parent_id'],
      body = j['body'],
      remindAt = _date(j['remind_at'])!,
      delivered = j['delivered'];

  final String id, body;
  final String? channelId, messageId, parentId;
  final DateTime remindAt;
  final bool delivered;
}

class Webhook {
  Webhook.fromJson(Json j)
    : id = j['id'],
      name = j['name'],
      secret = j['secret'],
      url = j['url'];

  final String id, name, secret;

  /// Set for outgoing hooks.
  final String? url;
}

/// Optional services the server offers.
class ServerConfig {
  const ServerConfig({
    this.email = false,
    this.google = false,
    this.calls = false,
    this.push = false,
    this.ai = false,
  });
  ServerConfig.fromJson(Json j)
    : email = j['email'],
      google = j['google'],
      calls = j['calls'],
      push = j['push'],
      ai = j['ai'];

  final bool email, google, calls, push, ai;
}

class PollOption {
  PollOption.fromJson(Json j)
    : text = j['text'],
      userIds = List<String>.from(j['user_ids']);

  final String text;
  final List<String> userIds;
}

class Poll {
  Poll.fromJson(Json j)
    : options = listOf(j['options'], PollOption.fromJson),
      multiple = j['multiple'],
      closed = j['closed'];

  final List<PollOption> options;
  final bool multiple, closed;
}

class Doc {
  Doc.fromJson(Json j)
    : id = j['id'],
      title = j['title'],
      body = j['body'],
      createdBy = j['created_by'],
      updatedBy = j['updated_by'],
      updatedAt = _date(j['updated_at'])!;

  /// [body] is empty in lists.
  final String id, title, body, createdBy, updatedBy;
  final DateTime updatedAt;
}

class DocRevision {
  DocRevision.fromJson(Json j)
    : id = j['id'],
      userId = j['user_id'],
      preview = j['preview'],
      updatedAt = _date(j['updated_at'])!;

  final String id, userId, preview;
  final DateTime updatedAt;
}

class ChatSummary {
  ChatSummary.fromJson(Json j)
    : text = j['text'],
      count = j['count'],
      partial = j['partial'];

  final String text;

  /// Messages read; older ones were left out if [partial].
  final int count;
  final bool partial;
}

class TaskList {
  TaskList.fromJson(Json j)
    : tasks = listOf(j['tasks'], FoundTask.fromJson),
      count = j['count'],
      partial = j['partial'];

  final List<FoundTask> tasks;
  final int count;
  final bool partial;
}

class FoundTask {
  FoundTask.fromJson(Json j)
    : title = j['title'],
      assignee = j['assignee'],
      due = _date(j['due']),
      channelId = j['channel_id'],
      messageId = j['message_id'],
      parentId = j['parent_id'];

  final String title, channelId, messageId;
  final String? assignee, parentId;
  final DateTime? due;
}

class Message {
  Message.fromJson(Json j)
    : id = j['id'],
      channelId = j['channel_id'],
      userId = j['user_id'],
      parentId = j['parent_id'],
      body = j['body'],
      botName = j['bot_name'],
      previews = listOf(j['previews'], Preview.fromJson),
      broadcast = j['broadcast'],
      pinned = j['pinned'],
      deleted = j['deleted'],
      replyCount = j['reply_count'],
      lastReplyAt = _date(j['last_reply_at']),
      createdAt = _date(j['created_at'])!,
      edited = j['edited_at'] != null,
      reactions = listOf(j['reactions'], Reaction.fromJson),
      files = listOf(j['files'], Attachment.fromJson),
      poll = j['poll'] == null ? null : Poll.fromJson(j['poll']);

  final String id, channelId, userId, body;

  /// Name of the integration that posted it; [userId] is then whoever set that up.
  final String? parentId, botName;
  final List<Preview> previews;
  final bool broadcast, pinned, deleted, edited;
  final int replyCount;
  final DateTime? lastReplyAt;
  final DateTime createdAt;
  final List<Reaction> reactions;
  final List<Attachment> files;

  /// [body] is its question.
  final Poll? poll;

  bool get inChannel => parentId == null || broadcast;

  /// Repeating these changes nothing, because the person who acted hears of it twice.
  void react(String user, String emoji, bool on) {
    final r = reactions.where((r) => r.emoji == emoji).firstOrNull;
    if (on && r == null) {
      reactions.add(Reaction(emoji, [user]));
    } else if (on && !r!.userIds.contains(user)) {
      r.userIds.add(user);
    } else if (!on && r != null) {
      r.userIds.remove(user);
      if (r.userIds.isEmpty) reactions.remove(r);
    }
  }

  void vote(String user, List<int> choices) {
    for (final (i, o) in (poll?.options ?? const <PollOption>[]).indexed) {
      if (!choices.contains(i)) {
        o.userIds.remove(user);
      } else if (!o.userIds.contains(user)) {
        o.userIds.add(user);
      }
    }
  }
}
