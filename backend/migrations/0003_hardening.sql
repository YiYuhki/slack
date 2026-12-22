-- Lets a sign-out end one session; rows go once the token would have expired anyway.
CREATE TABLE revoked_tokens (
    id         uuid PRIMARY KEY,
    expires_at timestamptz NOT NULL
);

-- People who left, so that their messages keep an author.
CREATE TABLE former_members (
    workspace_id uuid NOT NULL REFERENCES workspaces ON DELETE CASCADE,
    user_id      uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    PRIMARY KEY (workspace_id, user_id)
);
INSERT INTO former_members
SELECT DISTINCT c.workspace_id, m.user_id FROM messages m JOIN channels c ON c.id = m.channel_id
WHERE NOT EXISTS (SELECT 1 FROM workspace_members w
                  WHERE w.workspace_id = c.workspace_id AND w.user_id = m.user_id);

CREATE INDEX messages_created_idx ON messages (created_at DESC);
CREATE INDEX messages_user_idx ON messages (user_id, created_at DESC);
CREATE INDEX messages_pinned_idx ON messages (channel_id, created_at DESC) WHERE pinned;
CREATE INDEX files_name_trgm_idx ON files USING gin (filename gin_trgm_ops);
CREATE INDEX files_unattached_idx ON files (created_at) WHERE message_id IS NULL;
CREATE INDEX users_avatar_idx ON users (avatar_file);
CREATE INDEX custom_emoji_file_idx ON custom_emoji (file_id);
CREATE INDEX saved_items_message_idx ON saved_items (message_id);
CREATE INDEX scheduled_messages_user_idx ON scheduled_messages (user_id);
CREATE INDEX reminders_user_idx ON reminders (user_id, remind_at);
