-- 002_dashboard.sql: data for the coaching dashboard endpoints (BUBBLE-API.md v0.2)
-- Adds: coach identity per Bubble environment + per-coach key, connection state,
-- conversation state (read, starred, open/closed, needs you, AI handling), lead profiles,
-- and the first endpoint functions (register, connection, conversations list).
-- Idempotent: safe to run again. Run after schema.sql.

-- 1. Coaches: a coach exists before she connects Instagram, and belongs to one Bubble environment
ALTER TABLE coaches ALTER COLUMN ig_account_id DROP NOT NULL;
ALTER TABLE coaches
  ADD COLUMN IF NOT EXISTS environment       text NOT NULL DEFAULT 'test'
                                             CHECK (environment IN ('test', 'live')),
  ADD COLUMN IF NOT EXISTS bubble_coach_id   text,          -- Bubble unique id of the User (Role "Trainer")
  ADD COLUMN IF NOT EXISTS coach_key         text,          -- per-coach key sent as X-Coach-Key
  ADD COLUMN IF NOT EXISTS connection_status text NOT NULL DEFAULT 'not_connected'
                                             CHECK (connection_status IN ('not_connected', 'connected', 'reconnect_required')),
  ADD COLUMN IF NOT EXISTS ig_username       text,
  ADD COLUMN IF NOT EXISTS connected_at      timestamptz,
  ADD COLUMN IF NOT EXISTS disconnected_at   timestamptz;
CREATE UNIQUE INDEX IF NOT EXISTS ux_coaches_bubble ON coaches (environment, bubble_coach_id);
CREATE UNIQUE INDEX IF NOT EXISTS ux_coaches_key    ON coaches (coach_key);

-- 2. Conversations: what the coach sees and controls in the dashboard
ALTER TABLE conversations
  ADD COLUMN IF NOT EXISTS starred              boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS status               text    NOT NULL DEFAULT 'open'
                                                CHECK (status IN ('open', 'closed')),
  ADD COLUMN IF NOT EXISTS needs_you            boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS needs_you_reason     text
                                                CHECK (needs_you_reason IN ('price', 'health', 'complaint', 'bot_question',
                                                       'under_18', 'wants_to_stop', 'unknown_answer', 'error')),
  ADD COLUMN IF NOT EXISTS needs_you_at         timestamptz,
  ADD COLUMN IF NOT EXISTS ai_handling          boolean NOT NULL DEFAULT true,
  ADD COLUMN IF NOT EXISTS appointment_goal     text    NOT NULL DEFAULT 'book_call',
  ADD COLUMN IF NOT EXISTS last_read_message_id bigint  NOT NULL DEFAULT 0,   -- unread = incoming messages after this id
  ADD COLUMN IF NOT EXISTS marked_unread        boolean NOT NULL DEFAULT false;

-- 3. Lead profiles (from Meta's User Profile API; shown to the coach only, never given to the AI)
CREATE TABLE IF NOT EXISTS leads (
  coach_id           bigint      NOT NULL REFERENCES coaches(id),
  lead_id            text        NOT NULL,
  name               text,
  username           text,
  profile_pic_url    text,                 -- temporary link from Instagram
  follower_count     integer,
  follows_coach      boolean,
  coach_follows      boolean,
  profile_fetched_at timestamptz,
  PRIMARY KEY (coach_id, lead_id)
);

-- 4. A new message from the lead reopens a closed conversation
CREATE OR REPLACE FUNCTION trg_message_reopen() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.direction = 'in' THEN
    UPDATE conversations SET status = 'open'
     WHERE coach_id = NEW.coach_id AND lead_id = NEW.lead_id AND status = 'closed';
  END IF;
  RETURN NULL;
END $$;
DROP TRIGGER IF EXISTS message_reopen ON messages;
CREATE TRIGGER message_reopen AFTER INSERT ON messages
  FOR EACH ROW EXECUTE FUNCTION trg_message_reopen();

-- Helpers ---------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION api_ts(p timestamptz) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT to_char(p AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
$$;

CREATE OR REPLACE FUNCTION api_error(p_http integer, p_code text, p_message text) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
  SELECT jsonb_build_object('http', p_http, 'body',
         jsonb_build_object('ok', false, 'error', jsonb_build_object('code', p_code, 'message', p_message)))
$$;

-- Coach id for (environment, Bubble id, key), or NULL when they do not belong together
CREATE OR REPLACE FUNCTION api_auth(p_env text, p_coach text, p_key text) RETURNS bigint LANGUAGE sql STABLE AS $$
  SELECT id FROM coaches
   WHERE environment = p_env AND bubble_coach_id = p_coach
     AND coach_key IS NOT NULL AND coach_key = p_key
$$;

-- Endpoints: every function returns {http: status code, body: response} ---------------------

-- POST /coach/register  (same coach + environment always gets the same key)
CREATE OR REPLACE FUNCTION api_coach_register(p_env text, p_coach text, p_name text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  v_coach text := nullif(btrim(coalesce(p_coach, '')), '');
  v_key   text;
BEGIN
  IF p_env IS NULL OR p_env NOT IN ('test', 'live') THEN
    RETURN api_error(400, 'invalid_request', 'environment must be test or live.');
  END IF;
  IF v_coach IS NULL OR length(v_coach) > 100 THEN
    RETURN api_error(400, 'invalid_request', 'coach_id is missing or too long.');
  END IF;

  INSERT INTO coaches (environment, bubble_coach_id, name, coach_key)
  VALUES (p_env, v_coach, nullif(btrim(coalesce(p_name, '')), ''),
          'ck_' || replace(gen_random_uuid()::text, '-', ''))
  ON CONFLICT (environment, bubble_coach_id)
  DO UPDATE SET name = coalesce(EXCLUDED.name, coaches.name)
  RETURNING coach_key INTO v_key;

  RETURN jsonb_build_object('http', 200, 'body',
         jsonb_build_object('ok', true, 'coach_id', v_coach, 'environment', p_env, 'coach_key', v_key));
END $$;

-- GET /connection
CREATE OR REPLACE FUNCTION api_connection(p_env text, p_coach text, p_key text) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
  c coaches%ROWTYPE;
  v_on boolean;
BEGIN
  SELECT * INTO c FROM coaches WHERE id = api_auth(p_env, p_coach, p_key);
  IF NOT FOUND THEN
    RETURN api_error(403, 'forbidden', 'Coach id, environment and coach key do not match.');
  END IF;
  v_on := c.connection_status <> 'not_connected';
  RETURN jsonb_build_object('http', 200, 'body', jsonb_build_object(
    'ok', true,
    'status', c.connection_status,
    'username',      CASE WHEN v_on THEN c.ig_username END,
    'ig_account_id', CASE WHEN v_on THEN c.ig_account_id END,
    'connected_at',  CASE WHEN v_on THEN api_ts(c.connected_at) END,
    'setter_enabled', NOT c.paused));
END $$;

-- GET /conversations  (all parameters arrive as text from the query string)
CREATE OR REPLACE FUNCTION api_conversations(p_env text, p_coach text, p_key text,
                                             p_filter text, p_search text, p_limit text, p_cursor text)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
  v_coach  bigint := api_auth(p_env, p_coach, p_key);
  v_filter text   := coalesce(nullif(btrim(coalesce(p_filter, '')), ''), 'all');
  v_search text   := nullif(btrim(coalesce(p_search, '')), '');
  v_limit  integer := 30;
  v_cursor bigint;
  v_like   text;
  v_body   jsonb;
BEGIN
  IF v_coach IS NULL THEN
    RETURN api_error(403, 'forbidden', 'Coach id, environment and coach key do not match.');
  END IF;
  IF v_filter NOT IN ('all', 'unread', 'ai_handling', 'needs_you', 'open', 'closed') THEN
    RETURN api_error(400, 'invalid_request', 'filter must be all, unread, ai_handling, needs_you, open or closed.');
  END IF;
  IF nullif(btrim(coalesce(p_limit, '')), '') IS NOT NULL THEN
    IF btrim(p_limit) !~ '^[0-9]{1,3}$' OR btrim(p_limit)::integer NOT BETWEEN 1 AND 100 THEN
      RETURN api_error(400, 'invalid_request', 'limit must be a number from 1 to 100.');
    END IF;
    v_limit := btrim(p_limit)::integer;
  END IF;
  IF nullif(btrim(coalesce(p_cursor, '')), '') IS NOT NULL THEN
    IF btrim(p_cursor) !~ '^[0-9]{1,18}$' THEN
      RETURN api_error(400, 'invalid_request', 'cursor is not valid.');
    END IF;
    v_cursor := btrim(p_cursor)::bigint;
  END IF;
  IF v_search IS NOT NULL THEN
    v_like := '%' || replace(replace(replace(left(v_search, 100), '\', '\\'), '%', '\%'), '_', '\_') || '%';
  END IF;

  WITH conv AS (
    SELECT cv.lead_id, cv.starred, cv.status, cv.needs_you, cv.needs_you_reason, cv.ai_handling,
           l.name, l.username, l.profile_pic_url,
           coalesce(lm.id, 0) AS last_id, lm.text AS last_text, lm.sent_at AS last_at, lm.origin AS last_origin,
           GREATEST(
             (SELECT count(*) FROM messages m
               WHERE m.coach_id = cv.coach_id AND m.lead_id = cv.lead_id
                 AND m.direction = 'in' AND m.id > cv.last_read_message_id),
             CASE WHEN cv.marked_unread THEN 1 ELSE 0 END)::integer AS unread
      FROM conversations cv
      LEFT JOIN leads l ON l.coach_id = cv.coach_id AND l.lead_id = cv.lead_id
      LEFT JOIN LATERAL (
             SELECT m.id, m.text, m.sent_at, m.origin FROM messages m
              WHERE m.coach_id = cv.coach_id AND m.lead_id = cv.lead_id
              ORDER BY m.id DESC LIMIT 1) lm ON true
     WHERE cv.coach_id = v_coach
  ),
  page AS (
    SELECT conv.*, row_number() OVER (ORDER BY last_id DESC, lead_id) AS rn
      FROM conv
     WHERE (v_filter = 'all'
            OR (v_filter = 'unread'      AND unread > 0)
            OR (v_filter = 'ai_handling' AND ai_handling)
            OR (v_filter = 'needs_you'   AND needs_you)
            OR (v_filter = 'open'        AND status = 'open')
            OR (v_filter = 'closed'      AND status = 'closed'))
       AND (v_like IS NULL OR name ILIKE v_like OR username ILIKE v_like)
       AND (v_cursor IS NULL OR last_id < v_cursor)
     ORDER BY last_id DESC, lead_id
     LIMIT v_limit + 1
  )
  SELECT jsonb_build_object(
    'ok', true,
    'counts', jsonb_build_object(
      'unread',    (SELECT count(*) FROM conv WHERE unread > 0),
      'needs_you', (SELECT count(*) FROM conv WHERE needs_you)),
    'next_cursor', (SELECT CASE WHEN count(*) > v_limit
                                THEN (SELECT last_id::text FROM page WHERE rn = v_limit) END FROM page),
    'conversations', coalesce((
      SELECT jsonb_agg(jsonb_build_object(
               'lead_id', lead_id,
               'name', name,
               'username', username,
               'profile_pic_url', profile_pic_url,
               'last_message_text', nullif(left(last_text, 120), ''),
               'last_message_at', api_ts(last_at),
               'last_message_sender', CASE last_origin WHEN 'lead' THEN 'lead' WHEN 'coach' THEN 'coach' WHEN 'setter' THEN 'ai' END,
               'unread_count', unread,
               'starred', starred,
               'status', status,
               'needs_you', needs_you,
               'needs_you_reason', needs_you_reason,
               'ai_handling', ai_handling) ORDER BY rn)
        FROM page WHERE rn <= v_limit), '[]'::jsonb))
  INTO v_body;

  RETURN jsonb_build_object('http', 200, 'body', v_body);
END $$;
