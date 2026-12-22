-- Most Korean words are two syllables, and the trigram index needs three characters: a search
-- for a two-letter word read every message. This index answers those.
CREATE FUNCTION bigrams(t text) RETURNS text[]
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
RETURN ARRAY(SELECT DISTINCT substr(lower(t), i, 2) FROM generate_series(1, char_length(t) - 1) i);

CREATE INDEX messages_body_bigram_idx ON messages USING gin (bigrams(body));

-- Without fresh statistics the planner guesses badly about the new index.
ANALYZE messages;
