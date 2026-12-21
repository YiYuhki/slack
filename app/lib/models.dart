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
      statusText = j['status_text'];

  final String id, email, displayName, statusEmoji, statusText;
}

class Workspace {
  Workspace.fromJson(Json j)
    : id = j['id'],
      name = j['name'],
      inviteCode = j['invite_code'];

  final String id, name, inviteCode;
}

class Member {
  Member.fromJson(Json j)
    : id = j['id'],
      name = j['display_name'],
      email = j['email'],
      color = j['avatar_color'],
      statusEmoji = j['status_emoji'],
      statusText = j['status_text'],
      isOwner = j['role'] == 'owner',
      online = j['online'];

  final String id, name, email, statusEmoji, statusText;
  final int color;
  final bool isOwner;
  bool online;
}

class Channel {
  Channel.fromJson(Json j)
    : id = j['id'],
      kind = j['kind'],
      name = j['name'],
      topic = j['topic'],
      isDefault = j['is_default'],
      starred = j['starred'],
      lastReadAt = _date(j['last_read_at'])!,
      unread = j['unread_count'],
      mentions = j['mention_count'],
      dmUserIds = List<String>.from(j['dm_user_ids']);

  final String id, kind, topic;
  final String? name;
  final bool isDefault, starred;
  final List<String> dmUserIds;
  DateTime lastReadAt;
  int unread, mentions;

  bool get isDm => kind == 'dm';
  bool get isPrivate => kind == 'private';

  /// How many unread items deserve a numbered badge.
  int get badge => isDm ? unread : mentions;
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

  String get sizeLabel => size < 1024 * 1024
      ? '${(size / 1024).ceil()} KB'
      : '${(size / 1024 / 1024).toStringAsFixed(1)} MB';
}

class Message {
  Message.fromJson(Json j)
    : id = j['id'],
      channelId = j['channel_id'],
      userId = j['user_id'],
      parentId = j['parent_id'],
      body = j['body'],
      broadcast = j['broadcast'],
      pinned = j['pinned'],
      deleted = j['deleted'],
      replyCount = j['reply_count'],
      lastReplyAt = _date(j['last_reply_at']),
      createdAt = _date(j['created_at'])!,
      edited = j['edited_at'] != null,
      reactions = listOf(j['reactions'], Reaction.fromJson),
      files = listOf(j['files'], Attachment.fromJson);

  final String id, channelId, userId, body;
  final String? parentId;
  final bool broadcast, pinned, deleted, edited;
  final int replyCount;
  final DateTime? lastReplyAt;
  final DateTime createdAt;
  final List<Reaction> reactions;
  final List<Attachment> files;

  bool get inChannel => parentId == null || broadcast;
}
