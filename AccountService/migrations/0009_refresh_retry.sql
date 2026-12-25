-- A refresh whose answer got lost must not cost the session (DESIGN §2.5): the hash of the
-- refresh token the current pair replaced, kept only until the current pair is first used.
ALTER TABLE sessions ADD COLUMN prev_refresh_hash TEXT;
