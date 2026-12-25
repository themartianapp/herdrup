-- A refresh whose answer got lost must not cost the session (DESIGN §2.5). prev_refresh_hash is
-- the refresh token the current pair replaced, kept only until that pair is first used.
-- prev_refresh_for is the refresh_hash it was kept for: a build that rotates without knowing
-- these columns leaves them behind, and then they no longer match.
ALTER TABLE sessions ADD COLUMN prev_refresh_hash TEXT;
ALTER TABLE sessions ADD COLUMN prev_refresh_for TEXT;
