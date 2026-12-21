-- Requires PostgreSQL 18 (uuidv7).
CREATE EXTENSION IF NOT EXISTS pg_trgm;

CREATE TABLE users (
    id            uuid PRIMARY KEY DEFAULT uuidv7(),
    email         text NOT NULL,
    password_hash text NOT NULL,
    display_name  text NOT NULL,
    avatar_color  int  NOT NULL DEFAULT 0,
    status_emoji  text NOT NULL DEFAULT '',
    status_text   text NOT NULL DEFAULT '',
    created_at    timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX users_email_key ON users (lower(email));

CREATE TABLE workspaces (
    id          uuid PRIMARY KEY DEFAULT uuidv7(),
    name        text NOT NULL,
    invite_code text NOT NULL UNIQUE,
    created_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE workspace_members (
    workspace_id uuid NOT NULL REFERENCES workspaces ON DELETE CASCADE,
    user_id      uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    role         text NOT NULL DEFAULT 'member' CHECK (role IN ('owner', 'member')),
    joined_at    timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (workspace_id, user_id)
);
CREATE INDEX workspace_members_user_idx ON workspace_members (user_id);

CREATE TABLE channels (
    id           uuid PRIMARY KEY DEFAULT uuidv7(),
    workspace_id uuid NOT NULL REFERENCES workspaces ON DELETE CASCADE,
    kind         text NOT NULL CHECK (kind IN ('public', 'private', 'dm')),
    name         text,
    topic        text NOT NULL DEFAULT '',
    is_default   boolean NOT NULL DEFAULT false,
    dm_key       text, -- sorted member ids, so one conversation exists per set of people
    created_at   timestamptz NOT NULL DEFAULT now(),
    UNIQUE (workspace_id, name),
    UNIQUE (workspace_id, dm_key),
    CHECK ((kind = 'dm') = (name IS NULL) AND (kind = 'dm') = (dm_key IS NOT NULL))
);

CREATE TABLE channel_members (
    channel_id   uuid NOT NULL REFERENCES channels ON DELETE CASCADE,
    user_id      uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    starred      boolean NOT NULL DEFAULT false,
    last_read_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (channel_id, user_id)
);
CREATE INDEX channel_members_user_idx ON channel_members (user_id);

CREATE TABLE messages (
    id            uuid PRIMARY KEY DEFAULT uuidv7(),
    channel_id    uuid NOT NULL REFERENCES channels ON DELETE CASCADE,
    user_id       uuid NOT NULL REFERENCES users,
    parent_id     uuid REFERENCES messages ON DELETE CASCADE,
    body          text NOT NULL,
    broadcast     boolean NOT NULL DEFAULT false, -- thread reply also shown in the channel
    pinned        boolean NOT NULL DEFAULT false,
    deleted       boolean NOT NULL DEFAULT false,
    reply_count   int NOT NULL DEFAULT 0,
    last_reply_at timestamptz,
    created_at    timestamptz NOT NULL DEFAULT now(),
    edited_at     timestamptz
);
CREATE INDEX messages_channel_idx ON messages (channel_id, created_at DESC, id DESC)
    WHERE parent_id IS NULL OR broadcast;
CREATE INDEX messages_parent_idx ON messages (parent_id, created_at);
CREATE INDEX messages_body_trgm_idx ON messages USING gin (body gin_trgm_ops);

CREATE TABLE mentions (
    message_id uuid NOT NULL REFERENCES messages ON DELETE CASCADE,
    user_id    uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    PRIMARY KEY (message_id, user_id)
);
CREATE INDEX mentions_user_idx ON mentions (user_id, message_id DESC);

CREATE TABLE reactions (
    message_id uuid NOT NULL REFERENCES messages ON DELETE CASCADE,
    user_id    uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    emoji      text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (message_id, user_id, emoji)
);

CREATE TABLE saved_items (
    user_id    uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    message_id uuid NOT NULL REFERENCES messages ON DELETE CASCADE,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, message_id)
);

CREATE TABLE files (
    id           uuid PRIMARY KEY DEFAULT uuidv7(),
    uploader_id  uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    message_id   uuid REFERENCES messages ON DELETE CASCADE,
    filename     text NOT NULL,
    content_type text NOT NULL,
    size         bigint NOT NULL,
    created_at   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX files_message_idx ON files (message_id);
