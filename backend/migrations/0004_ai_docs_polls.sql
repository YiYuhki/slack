ALTER TABLE workspaces ADD ai_enabled boolean NOT NULL DEFAULT false;

CREATE TABLE ai_usage (
    user_id uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    day     date NOT NULL DEFAULT current_date,
    used    int  NOT NULL DEFAULT 1,
    PRIMARY KEY (user_id, day)
);

-- The question is the body of the message.
CREATE TABLE polls (
    message_id uuid PRIMARY KEY REFERENCES messages ON DELETE CASCADE,
    options    text[] NOT NULL,
    multiple   boolean NOT NULL,
    closed     boolean NOT NULL DEFAULT false
);
CREATE TABLE poll_votes (
    message_id uuid NOT NULL REFERENCES polls ON DELETE CASCADE,
    user_id    uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    choice     int  NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (message_id, user_id, choice)
);

CREATE TABLE docs (
    id         uuid PRIMARY KEY DEFAULT uuidv7(),
    channel_id uuid NOT NULL REFERENCES channels ON DELETE CASCADE,
    title      text NOT NULL,
    body       text NOT NULL DEFAULT '',
    created_by uuid NOT NULL REFERENCES users,
    updated_by uuid NOT NULL REFERENCES users,
    updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX docs_channel_idx ON docs (channel_id, updated_at DESC);
CREATE TABLE doc_revisions (
    id         uuid PRIMARY KEY DEFAULT uuidv7(),
    doc_id     uuid NOT NULL REFERENCES docs ON DELETE CASCADE,
    user_id    uuid NOT NULL REFERENCES users,
    body       text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX doc_revisions_doc_idx ON doc_revisions (doc_id, created_at DESC);

-- Lets a browser, which cannot send our token, fetch an export once.
CREATE TABLE export_tickets (
    token_hash   text PRIMARY KEY,
    workspace_id uuid NOT NULL REFERENCES workspaces ON DELETE CASCADE,
    user_id      uuid NOT NULL REFERENCES users ON DELETE CASCADE,
    created_at   timestamptz NOT NULL DEFAULT now()
);
