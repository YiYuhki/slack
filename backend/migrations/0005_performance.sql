-- For exports, and for finding what goes along when a channel or message is deleted.
CREATE INDEX messages_channel_id_idx ON messages (channel_id, id);
CREATE INDEX scheduled_messages_channel_idx ON scheduled_messages (channel_id);
CREATE INDEX scheduled_messages_parent_idx ON scheduled_messages (parent_id);
CREATE INDEX reminders_message_idx ON reminders (message_id);

-- Lets unread mentions be counted without looking at the messages. Nobody mentions themselves.
ALTER TABLE mentions ADD channel_id uuid, ADD created_at timestamptz;
DELETE FROM mentions n USING messages m WHERE m.id = n.message_id AND m.user_id = n.user_id;
UPDATE mentions n SET channel_id = m.channel_id, created_at = m.created_at
FROM messages m WHERE m.id = n.message_id;
ALTER TABLE mentions ALTER channel_id SET NOT NULL, ALTER created_at SET NOT NULL;
CREATE INDEX mentions_unread_idx ON mentions (user_id, channel_id, created_at);
