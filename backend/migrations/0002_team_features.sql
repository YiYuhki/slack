ALTER TABLE workspace_members DROP CONSTRAINT workspace_members_role_check;
ALTER TABLE workspace_members ADD CONSTRAINT workspace_members_role_check
    CHECK (role IN ('owner', 'admin', 'member'));

ALTER TABLE users
    ADD email_verified boolean NOT NULL DEFAULT false,
    ADD token_version  int NOT NULL DEFAULT 0, -- bumping it signs out every device
    ADD avatar_file    uuid REFERENCES files ON DELETE SET NULL,
    ADD quiet_start    int CHECK (quiet_start BETWEEN 0 AND 1439), -- minutes, local time
    ADD quiet_end      int CHECK (quiet_end BETWEEN 0 AND 1439),
    ADD utc_offset     int NOT NULL DEFAULT 0,
    ADD snooze_until   timestamptz;

ALTER TABLE channel_members
    ADD notify text NOT NULL DEFAULT 'mentions' CHECK (notify IN ('all', 'mentions', 'none'));

ALTER TABLE messages
    ADD bot_name text,
    ADD previews jsonb NOT NULL DEFAULT '[]';

CREATE TABLE auth_codes (
    email      text NOT NULL,
    purpose    text NOT NULL,
    code_hash  text NOT NULL,
    attempts   int NOT NULL DEFAULT 0,
    expires_at timestamptz NOT NULL,
    PRIMARY KEY (email, purpose)
);

CREATE TABLE google_flows (
    id         uuid PRIMARY KEY,
    state      text NOT NULL UNIQUE,
    user_id    uuid REFERENCES users ON DELETE CASCADE,
    code_hash  text,
    attempts   int NOT NULL DEFAULT 0,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE UNLOGGED TABLE throttle (
    key text NOT NULL,
    at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX throttle_idx ON throttle (key, at);

CREATE TABLE custom_emoji (
    workspace_id uuid NOT NULL REFERENCES workspaces ON DELETE CASCADE,
    name         text NOT NULL,
    file_id      uuid NOT NULL REFERENCES files ON DELETE CASCADE,
    created_by   uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    PRIMARY KEY (workspace_id, name)
);

CREATE TABLE scheduled_messages (
    id         uuid PRIMARY KEY DEFAULT uuidv7(),
    user_id    uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    channel_id uuid NOT NULL REFERENCES channels ON DELETE CASCADE,
    parent_id  uuid REFERENCES messages ON DELETE CASCADE,
    body       text NOT NULL,
    send_at    timestamptz NOT NULL
);
CREATE INDEX scheduled_messages_due_idx ON scheduled_messages (send_at);

CREATE TABLE reminders (
    id           uuid PRIMARY KEY DEFAULT uuidv7(),
    user_id      uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    workspace_id uuid NOT NULL REFERENCES workspaces ON DELETE CASCADE,
    message_id   uuid REFERENCES messages ON DELETE SET NULL,
    body         text NOT NULL,
    remind_at    timestamptz NOT NULL,
    delivered    boolean NOT NULL DEFAULT false
);
CREATE INDEX reminders_due_idx ON reminders (remind_at) WHERE NOT delivered;

CREATE TABLE webhooks (
    id         uuid PRIMARY KEY DEFAULT uuidv7(),
    channel_id uuid NOT NULL REFERENCES channels ON DELETE CASCADE,
    created_by uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    name       text NOT NULL,
    -- Incoming hooks are addressed by it; outgoing hooks sign requests with it.
    secret     text NOT NULL UNIQUE,
    url        text -- set for outgoing hooks only
);
CREATE INDEX webhooks_channel_idx ON webhooks (channel_id);

CREATE TABLE device_tokens (
    token   text PRIMARY KEY,
    user_id uuid NOT NULL REFERENCES users ON DELETE CASCADE
);
CREATE INDEX device_tokens_user_idx ON device_tokens (user_id);

-- Realtime state shared by all backend instances. Disposable, hence unlogged.
CREATE UNLOGGED TABLE live_events (
    id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    users      uuid[] NOT NULL,
    payload    text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNLOGGED TABLE live_instances (
    id      uuid PRIMARY KEY,
    seen_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNLOGGED TABLE live_users (
    instance_id uuid NOT NULL REFERENCES live_instances ON DELETE CASCADE,
    user_id     uuid NOT NULL,
    PRIMARY KEY (user_id, instance_id)
);
CREATE UNLOGGED TABLE call_participants (
    channel_id uuid NOT NULL,
    user_id    uuid NOT NULL,
    seen_at    timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (channel_id, user_id)
);
