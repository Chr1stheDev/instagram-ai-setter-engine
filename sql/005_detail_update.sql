-- 005_detail_update.sql: conversation detail and conversation update endpoints (BUBBLE-API.md sections 5 and 7).
-- Idempotent. Run after 004.

-- Replies typed in the coaching dashboard are marked here by the reply endpoint (source "dashboard")
ALTER TABLE messages ADD COLUMN IF NOT EXISTS via_dashboard boolean NOT NULL DEFAULT false;

-- The "conversation" object shared by detail and update
CREATE OR REPLACE FUNCTION api_conversation_obj(p_coach bigint, p_lead text) RETURNS jsonb LANGUAGE sql STABLE AS $$
  SELECT jsonb_build_object(
    'unread_count', GREATEST(
        (SELECT count(*) FROM messages m
          WHERE m.coach_id = cv.coach_id AND m.lead_id = cv.lead_id
            AND m.direction = 'in' AND m.id > cv.last_read_message_id),
        CASE WHEN cv.marked_unread THEN 1 ELSE 0 END)::integer,
    'starred', cv.starred,
    'status', cv.status,
    'needs_you', cv.needs_you,
    'needs_you_reason', cv.needs_you_reason,
    'needs_you_at', api_ts(cv.needs_you_at),
    'ai_handling', cv.ai_handling,
    'appointment_goal', cv.appointment_goal)
  FROM conversations cv WHERE cv.coach_id = p_coach AND cv.lead_id = p_lead
$$;

-- GET /conversation
CREATE OR REPLACE FUNCTION api_conversation(p_env text, p_coach text, p_key text,
                                            p_lead text, p_limit text, p_before text)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
  v_coach  bigint := api_auth(p_env, p_coach, p_key);
  v_lead   text   := nullif(btrim(coalesce(p_lead, '')), '');
  v_limit  integer := 50;
  v_before bigint;
  v_conv   jsonb;
  v_lastin timestamptz;
  v_body   jsonb;
BEGIN
  IF v_coach IS NULL THEN
    RETURN api_error(403, 'forbidden', 'Coach id, environment and coach key do not match.');
  END IF;
  IF v_lead IS NULL THEN
    RETURN api_error(400, 'invalid_request', 'lead_id is required.');
  END IF;
  IF nullif(btrim(coalesce(p_limit, '')), '') IS NOT NULL THEN
    IF btrim(p_limit) !~ '^[0-9]{1,3}$' OR btrim(p_limit)::integer NOT BETWEEN 1 AND 100 THEN
      RETURN api_error(400, 'invalid_request', 'limit must be a number from 1 to 100.');
    END IF;
    v_limit := btrim(p_limit)::integer;
  END IF;
  IF nullif(btrim(coalesce(p_before, '')), '') IS NOT NULL THEN
    IF btrim(p_before) !~ '^[0-9]{1,18}$' THEN
      RETURN api_error(400, 'invalid_request', 'before is not valid.');
    END IF;
    v_before := btrim(p_before)::bigint;
  END IF;

  v_conv := api_conversation_obj(v_coach, v_lead);
  IF v_conv IS NULL THEN
    RETURN api_error(404, 'not_found', 'This conversation does not exist.');
  END IF;

  SELECT max(sent_at) INTO v_lastin FROM messages
   WHERE coach_id = v_coach AND lead_id = v_lead AND direction = 'in';

  WITH page AS (
    SELECT m.*, row_number() OVER (ORDER BY m.id DESC) AS rn
      FROM messages m
     WHERE m.coach_id = v_coach AND m.lead_id = v_lead
       AND (v_before IS NULL OR m.id < v_before)
     ORDER BY m.id DESC
     LIMIT v_limit + 1
  )
  SELECT jsonb_build_object(
    'ok', true,
    'lead', (SELECT jsonb_build_object(
               'lead_id', v_lead, 'name', l.name, 'username', l.username, 'profile_pic_url', l.profile_pic_url,
               'follower_count', l.follower_count, 'follows_coach', l.follows_coach, 'coach_follows', l.coach_follows)
             FROM (SELECT 1) one LEFT JOIN leads l ON l.coach_id = v_coach AND l.lead_id = v_lead),
    'conversation', v_conv,
    'reply_window', jsonb_build_object(
        'open', coalesce(v_lastin + interval '24 hours' > clock_timestamp(), false),
        'closes_at', api_ts(v_lastin + interval '24 hours')),
    'older_cursor', (SELECT CASE WHEN count(*) > v_limit
                                 THEN (SELECT id::text FROM page WHERE rn = v_limit) END FROM page),
    'messages', coalesce((
      SELECT jsonb_agg(jsonb_build_object(
               'id', 'm_' || id,
               'sender', CASE origin WHEN 'lead' THEN 'lead' WHEN 'coach' THEN 'coach' ELSE 'ai' END,
               'source', CASE WHEN origin = 'setter' THEN 'setter'
                              WHEN origin = 'coach' AND via_dashboard THEN 'dashboard'
                              ELSE 'instagram' END,
               'type', CASE
                         WHEN jsonb_typeof(attachments) <> 'array' OR jsonb_array_length(attachments) = 0 THEN 'text'
                         WHEN attachments->0->>'type' IN ('image', 'video', 'audio', 'share', 'story_mention') THEN attachments->0->>'type'
                         WHEN attachments->0->>'type' IN ('ig_reel', 'reel', 'ig_post') THEN 'share'
                         ELSE 'other' END,
               'text', CASE WHEN jsonb_typeof(attachments) = 'array' AND jsonb_array_length(attachments) > 0
                                 AND text ~ '^\[[^\]]*\]$' THEN NULL ELSE text END,
               'attachment_url', CASE WHEN jsonb_typeof(attachments) = 'array'
                                      THEN attachments->0->'payload'->>'url' END,
               'sent_at', api_ts(sent_at),
               'status', CASE WHEN direction = 'in' THEN 'received' ELSE 'sent' END) ORDER BY rn)
        FROM page WHERE rn <= v_limit), '[]'::jsonb))
  INTO v_body;

  RETURN jsonb_build_object('http', 200, 'body', v_body);
END $$;

-- POST /conversation/update  (p_args: lead_id plus any of read, starred, status, ai_handling, needs_you)
CREATE OR REPLACE FUNCTION api_conversation_update(p_env text, p_coach text, p_key text, p_args jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  v_coach bigint := api_auth(p_env, p_coach, p_key);
  a       jsonb  := CASE WHEN jsonb_typeof(p_args) = 'object' THEN p_args ELSE '{}'::jsonb END;
  v_lead  text   := nullif(btrim(coalesce(a->>'lead_id', '')), '');
  k       text;
BEGIN
  IF v_coach IS NULL THEN
    RETURN api_error(403, 'forbidden', 'Coach id, environment and coach key do not match.');
  END IF;
  IF v_lead IS NULL THEN
    RETURN api_error(400, 'invalid_request', 'lead_id is required.');
  END IF;
  IF NOT (a ?| ARRAY['read', 'starred', 'status', 'ai_handling', 'needs_you']) THEN
    RETURN api_error(400, 'invalid_request', 'Send at least one of: read, starred, status, ai_handling, needs_you.');
  END IF;
  FOREACH k IN ARRAY ARRAY['read', 'starred', 'ai_handling', 'needs_you'] LOOP
    IF a ? k AND jsonb_typeof(a->k) <> 'boolean' THEN
      RETURN api_error(400, 'invalid_request', k || ' must be true or false.');
    END IF;
  END LOOP;
  IF a ? 'status' AND coalesce(a->>'status', '') NOT IN ('open', 'closed') THEN
    RETURN api_error(400, 'invalid_request', 'status must be open or closed.');
  END IF;
  IF a ? 'needs_you' AND (a->'needs_you')::boolean THEN
    RETURN api_error(400, 'invalid_request', 'needs_you can only be set to false.');
  END IF;

  PERFORM pg_advisory_xact_lock(ig_lock_key(v_coach, v_lead));

  UPDATE conversations cv SET
    starred     = CASE WHEN a ? 'starred'     THEN (a->'starred')::boolean     ELSE cv.starred END,
    status      = CASE WHEN a ? 'status'      THEN a->>'status'                ELSE cv.status END,
    ai_handling = CASE WHEN a ? 'ai_handling' THEN (a->'ai_handling')::boolean ELSE cv.ai_handling END,
    needs_you        = CASE WHEN a ? 'needs_you' THEN false ELSE cv.needs_you END,
    needs_you_reason = CASE WHEN a ? 'needs_you' THEN NULL  ELSE cv.needs_you_reason END,
    needs_you_at     = CASE WHEN a ? 'needs_you' THEN NULL  ELSE cv.needs_you_at END,
    last_read_message_id = CASE WHEN a ? 'read' AND (a->'read')::boolean
                                THEN coalesce((SELECT max(id) FROM messages m
                                                WHERE m.coach_id = cv.coach_id AND m.lead_id = cv.lead_id), 0)
                                ELSE cv.last_read_message_id END,
    marked_unread = CASE WHEN a ? 'read' THEN NOT (a->'read')::boolean ELSE cv.marked_unread END
  WHERE cv.coach_id = v_coach AND cv.lead_id = v_lead;

  IF NOT FOUND THEN
    RETURN api_error(404, 'not_found', 'This conversation does not exist.');
  END IF;

  RETURN jsonb_build_object('http', 200, 'body',
         jsonb_build_object('ok', true, 'conversation', api_conversation_obj(v_coach, v_lead)));
END $$;

-- Dispatcher with the two new routes
CREATE OR REPLACE FUNCTION api_call(p_route text, p_env text, p_coach text, p_key text, p_args jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  a jsonb := CASE WHEN jsonb_typeof(p_args) = 'object' THEN p_args ELSE '{}'::jsonb END;
BEGIN
  CASE p_route
    WHEN 'coach/register' THEN
      RETURN api_coach_register(a->>'environment', a->>'coach_id', a->>'name');
    WHEN 'connection' THEN
      RETURN api_connection(p_env, p_coach, p_key);
    WHEN 'conversations' THEN
      RETURN api_conversations(p_env, p_coach, p_key, a->>'filter', a->>'search', a->>'limit', a->>'cursor');
    WHEN 'conversation' THEN
      RETURN api_conversation(p_env, p_coach, p_key, a->>'lead_id', a->>'limit', a->>'before');
    WHEN 'conversation/update' THEN
      RETURN api_conversation_update(p_env, p_coach, p_key, a);
    ELSE
      RETURN api_error(404, 'not_found', 'Unknown endpoint.');
  END CASE;
END $$;
