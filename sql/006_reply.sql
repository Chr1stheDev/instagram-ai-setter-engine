-- 006_reply.sql: reply endpoint (BUBBLE-API.md section 6). Idempotent. Run after 005.
-- Flow: api_reply_prepare (checks, splits the text, records the request) -> n8n sends each part to
-- Instagram -> api_reply_finish (stores the sent messages, marks read, pauses the AI, records the result).

-- One row per reply click from the dashboard. (coach, request_id) is unique: a double click is never sent twice.
CREATE TABLE IF NOT EXISTS reply_requests (
  id           bigserial   PRIMARY KEY,
  coach_id     bigint      NOT NULL REFERENCES coaches(id),
  lead_id      text        NOT NULL,
  request_id   text        NOT NULL,
  text         text        NOT NULL,
  parts        jsonb       NOT NULL,                 -- the text split into Instagram-sized messages
  status       text        NOT NULL DEFAULT 'sending' CHECK (status IN ('sending', 'sent', 'failed')),
  result       jsonb,                                -- the final answer {http, body}, returned again on a repeat
  created_at   timestamptz NOT NULL DEFAULT clock_timestamp(),
  finished_at  timestamptz,
  UNIQUE (coach_id, request_id)
);

-- Split a text into pieces of at most p_max bytes (UTF-8), cutting at whitespace when possible.
CREATE OR REPLACE FUNCTION api_split_text(p_text text, p_max integer) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  rest  text  := btrim(p_text);
  cut   integer;
  ws    integer;
  piece text;
  acc   jsonb := '[]'::jsonb;
BEGIN
  WHILE octet_length(rest) > p_max LOOP
    cut := length(rest);
    WHILE octet_length(left(rest, cut)) > p_max LOOP
      cut := cut - greatest(1, (octet_length(left(rest, cut)) - p_max) / 4);
    END LOOP;
    piece := left(rest, cut);
    ws := length(regexp_replace(piece, '\s\S*$', ''));   -- characters before the last whitespace
    IF ws >= cut / 2 THEN
      piece := left(rest, ws);
    END IF;
    acc  := acc || to_jsonb(rtrim(piece));
    rest := ltrim(substr(rest, length(piece) + 1));
  END LOOP;
  IF rest <> '' THEN
    acc := acc || to_jsonb(rest);
  END IF;
  RETURN acc;
END $$;

-- Step 1 of POST /conversation/reply. Returns {http, body} to answer at once, or
-- {http: 200, body: null, send: {reply_id, access_token, ig_account_id, recipient_id, parts}} for n8n to send.
CREATE OR REPLACE FUNCTION api_reply_prepare(p_env text, p_coach text, p_key text, p_args jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  c        coaches%ROWTYPE;
  a        jsonb := CASE WHEN jsonb_typeof(p_args) = 'object' THEN p_args ELSE '{}'::jsonb END;
  v_lead   text  := nullif(btrim(coalesce(a->>'lead_id', '')), '');
  v_req    text  := nullif(btrim(coalesce(a->>'request_id', '')), '');
  v_text   text  := CASE WHEN jsonb_typeof(a->'text') = 'string' THEN btrim(a->>'text') END;
  v_lastin timestamptz;
  r        reply_requests%ROWTYPE;
BEGIN
  SELECT * INTO c FROM coaches WHERE id = api_auth(p_env, p_coach, p_key);
  IF NOT FOUND THEN
    RETURN api_error(403, 'forbidden', 'Coach id, environment and coach key do not match.');
  END IF;
  IF v_lead IS NULL THEN
    RETURN api_error(400, 'invalid_request', 'lead_id is required.');
  END IF;
  IF v_req IS NULL OR length(v_req) > 100 THEN
    RETURN api_error(400, 'invalid_request', 'request_id is required (1 to 100 characters).');
  END IF;
  IF v_text IS NULL OR v_text = '' THEN
    RETURN api_error(400, 'invalid_request', 'text is required.');
  END IF;
  IF length(v_text) > 2000 THEN
    RETURN api_error(400, 'invalid_request', 'text must be 1 to 2000 characters.');
  END IF;

  PERFORM pg_advisory_xact_lock(ig_lock_key(c.id, v_lead));

  -- Same click again: answer exactly what the first one got
  SELECT * INTO r FROM reply_requests WHERE coach_id = c.id AND request_id = v_req;
  IF FOUND THEN
    IF r.status = 'sending' AND r.created_at > clock_timestamp() - interval '2 minutes' THEN
      RETURN api_error(409, 'in_progress', 'This reply is already being sent.');
    END IF;
    IF r.result IS NOT NULL THEN
      RETURN r.result;
    END IF;
    -- A send that never finished (n8n restarted mid-way): treat it as failed and let this click try again
    DELETE FROM reply_requests WHERE id = r.id;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM conversations WHERE coach_id = c.id AND lead_id = v_lead) THEN
    RETURN api_error(404, 'not_found', 'This conversation does not exist.');
  END IF;
  IF c.connection_status = 'not_connected' OR c.access_token IS NULL THEN
    RETURN api_error(409, 'not_connected', 'This coach has no Instagram connection.');
  END IF;
  IF c.connection_status = 'reconnect_required' OR c.token_status = 'expired' THEN
    RETURN api_error(409, 'reconnect_required', 'Instagram access expired or was removed. Connect Instagram again.');
  END IF;

  SELECT max(sent_at) INTO v_lastin FROM messages
   WHERE coach_id = c.id AND lead_id = v_lead AND direction = 'in';
  IF v_lastin IS NULL OR v_lastin + interval '24 hours' <= clock_timestamp() THEN
    RETURN api_error(409, 'window_closed', 'The reply window for this lead is closed.');
  END IF;

  INSERT INTO reply_requests (coach_id, lead_id, request_id, text, parts)
  VALUES (c.id, v_lead, v_req, v_text, api_split_text(v_text, 1000))
  RETURNING * INTO r;

  RETURN jsonb_build_object('http', 200, 'body', NULL, 'send', jsonb_build_object(
    'reply_id',      r.id,
    'access_token',  c.access_token,
    'ig_account_id', c.ig_account_id,
    'recipient_id',  v_lead,
    'parts',         r.parts));
END $$;

-- Step 2: p_results is one object per part, in order: {ok, http, mid, error, code, subcode}.
CREATE OR REPLACE FUNCTION api_reply_finish(p_reply_id bigint, p_results jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  r        reply_requests%ROWTYPE;
  c        coaches%ROWTYPE;
  res      jsonb;
  i        integer := 0;
  v_part   text;
  v_mid    text;
  v_id     bigint;
  v_sent   jsonb := '[]'::jsonb;
  v_fail   jsonb;
  v_body   jsonb;
  v_http   integer;
  v_now    timestamptz := clock_timestamp();
BEGIN
  SELECT * INTO r FROM reply_requests WHERE id = p_reply_id;
  IF NOT FOUND THEN
    RETURN api_error(500, 'internal_error', 'Unknown reply request.');
  END IF;
  SELECT * INTO c FROM coaches WHERE id = r.coach_id;

  PERFORM pg_advisory_xact_lock(ig_lock_key(r.coach_id, r.lead_id));

  FOR res IN SELECT * FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p_results) = 'array' THEN p_results ELSE '[]'::jsonb END) LOOP
    v_part := r.parts->>i;
    IF coalesce((res->>'ok')::boolean, false) AND v_part IS NOT NULL THEN
      v_mid := nullif(btrim(coalesce(res->>'mid', '')), '');
      INSERT INTO messages (coach_id, lead_id, direction, origin, sender_id, recipient_id, mid, dedup_key,
                            text, attachments, sent_at, status, via_dashboard)
      VALUES (r.coach_id, r.lead_id, 'out', 'coach', c.ig_account_id, r.lead_id, v_mid,
              coalesce(v_mid, 'd:' || r.id || ':' || i), v_part, NULL, v_now, 'logged', true)
      ON CONFLICT (coach_id, dedup_key) DO UPDATE SET via_dashboard = true, origin = 'coach'
      RETURNING id INTO v_id;
      v_sent := v_sent || jsonb_build_object(
        'id', 'm_' || v_id, 'sender', 'coach', 'source', 'dashboard', 'type', 'text',
        'text', v_part, 'attachment_url', NULL, 'sent_at', api_ts(v_now), 'status', 'sent');
    ELSIF v_fail IS NULL THEN
      v_fail := res;
    END IF;
    i := i + 1;
  END LOOP;
  IF v_fail IS NULL AND jsonb_array_length(v_sent) < jsonb_array_length(r.parts) THEN
    v_fail := jsonb_build_object('error', 'No answer from Instagram.');
  END IF;

  IF jsonb_array_length(v_sent) > 0 THEN
    UPDATE conversations cv
       SET last_outbound_at = v_now,
           human_active_until = v_now + make_interval(mins => c.human_pause_minutes),
           last_read_message_id = coalesce((SELECT max(id) FROM messages m
                                             WHERE m.coach_id = cv.coach_id AND m.lead_id = cv.lead_id), 0),
           marked_unread = false
     WHERE cv.coach_id = r.coach_id AND cv.lead_id = r.lead_id;
    UPDATE messages SET status = 'skipped_human'
     WHERE coach_id = r.coach_id AND lead_id = r.lead_id AND status = 'pending';
  END IF;

  IF v_fail IS NULL THEN
    v_http := 200;
    v_body := jsonb_build_object('ok', true, 'messages', v_sent);
  ELSIF (v_fail->>'code') = '190' THEN
    UPDATE coaches SET connection_status = 'reconnect_required', token_status = 'expired',
           token_error = left('Instagram: ' || coalesce(v_fail->>'error', 'token refused'), 500)
     WHERE id = r.coach_id;
    v_http := 409;
    v_body := jsonb_build_object('ok', false, 'messages', v_sent, 'error', jsonb_build_object(
      'code', 'reconnect_required', 'message', 'Instagram access expired or was removed. Connect Instagram again.'));
  ELSIF (v_fail->>'subcode') IN ('2534022', '2534014') OR coalesce(v_fail->>'error', '') ILIKE '%outside%window%' THEN
    v_http := 409;
    v_body := jsonb_build_object('ok', false, 'messages', v_sent, 'error', jsonb_build_object(
      'code', 'window_closed', 'message', 'The reply window for this lead is closed.'));
  ELSE
    v_http := 502;
    v_body := jsonb_build_object('ok', false, 'messages', v_sent, 'error', jsonb_build_object(
      'code', 'instagram_error',
      'message', CASE WHEN jsonb_array_length(v_sent) > 0
                      THEN format('Sent %s of %s parts, then Instagram answered: %s',
                                  jsonb_array_length(v_sent), jsonb_array_length(r.parts), coalesce(v_fail->>'error', 'unknown error'))
                      ELSE 'Instagram answered: ' || coalesce(v_fail->>'error', 'unknown error') END));
  END IF;

  UPDATE reply_requests
     SET status = CASE WHEN v_fail IS NULL THEN 'sent' ELSE 'failed' END,
         result = jsonb_build_object('http', v_http, 'body', v_body),
         finished_at = v_now
   WHERE id = r.id;

  RETURN jsonb_build_object('http', v_http, 'body', v_body);
END $$;

-- Dispatcher with the reply route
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
    WHEN 'conversation/reply' THEN
      RETURN api_reply_prepare(p_env, p_coach, p_key, a);
    ELSE
      RETURN api_error(404, 'not_found', 'Unknown endpoint.');
  END CASE;
END $$;
