-- AI Setter intake on Meta's Instagram webhooks: schema + atomic functions
-- Design rule: state and concurrency live in Postgres (every step is one atomic
-- function), n8n orchestrates (webhook, instant 200, wait window, transport).
-- Idempotent: safe to run again.

-- 1. Coaches: identified by their Instagram professional account id (= webhook entry.id)
CREATE TABLE IF NOT EXISTS coaches (
  id                   bigserial   PRIMARY KEY,
  ig_account_id        text        NOT NULL UNIQUE,  -- GET /me?fields=user_id -> user_id
  name                 text,
  access_token         text,                         -- placeholder in the trial (encrypt at rest in production)
  token_expires_at     timestamptz,
  token_refreshed_at   timestamptz,                  -- Meta only refreshes tokens at least 24 h old
  token_status         text        NOT NULL DEFAULT 'valid'
                       CHECK (token_status IN ('valid', 'refresh_failed', 'expired')),
  token_error          text,
  paused               boolean     NOT NULL DEFAULT false,                 -- kill switch
  wait_seconds         integer     NOT NULL DEFAULT 20 CHECK (wait_seconds BETWEEN 1 AND 300),
  human_pause_minutes  integer     NOT NULL DEFAULT 60 CHECK (human_pause_minutes BETWEEN 1 AND 10080),
  created_at           timestamptz NOT NULL DEFAULT now()
);

-- 2. One row per coach + lead: the human takeover state lives here
CREATE TABLE IF NOT EXISTS conversations (
  coach_id            bigint      NOT NULL REFERENCES coaches(id),
  lead_id             text        NOT NULL,          -- Instagram-scoped id of the lead
  human_active_until  timestamptz,                   -- set by coach echoes: no setter replies until then
  last_inbound_at     timestamptz,
  last_outbound_at    timestamptz,
  PRIMARY KEY (coach_id, lead_id)
);

-- 3. Every message, both directions
CREATE TABLE IF NOT EXISTS messages (
  id            bigserial   PRIMARY KEY,             -- arrival order (assigned under the conversation lock)
  coach_id      bigint      NOT NULL REFERENCES coaches(id),
  lead_id       text        NOT NULL,
  direction     text        NOT NULL CHECK (direction IN ('in', 'out')),
  origin        text        NOT NULL CHECK (origin IN ('lead', 'coach', 'setter')),
  sender_id     text        NOT NULL,
  recipient_id  text        NOT NULL,
  mid           text,                                -- Meta message id, may be missing
  dedup_key     text        NOT NULL,                -- mid, or h:md5(sender + text + timestamp)
  text          text        NOT NULL,
  attachments   jsonb,
  sent_at       timestamptz NOT NULL,                -- Meta's messaging.timestamp
  received_at   timestamptz NOT NULL DEFAULT clock_timestamp(),
  status        text        NOT NULL
                CHECK (status IN ('pending', 'batched', 'skipped_paused', 'skipped_human', 'logged')),
  batch_id      uuid
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_messages_dedup   ON messages (coach_id, dedup_key);
CREATE INDEX        IF NOT EXISTS ix_messages_pending ON messages (coach_id, lead_id, id) WHERE status = 'pending';
CREATE INDEX        IF NOT EXISTS ix_messages_lead    ON messages (coach_id, lead_id, id);

-- 4. One row per outbound call: the audit trail for "exactly one call per burst"
CREATE TABLE IF NOT EXISTS batches (
  id             uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
  coach_id       bigint      NOT NULL REFERENCES coaches(id),
  lead_id        text        NOT NULL,
  message_count  integer     NOT NULL,
  combined_text  text        NOT NULL,
  reply_text     text        NOT NULL,               -- what the transport sends (used to recognise our own echo)
  status         text        NOT NULL DEFAULT 'sending' CHECK (status IN ('sending', 'sent', 'failed')),
  http_status    integer,
  sent_mid       text,                               -- message_id returned by the Instagram API
  echo_seen      boolean     NOT NULL DEFAULT false,
  error          text,
  created_at     timestamptz NOT NULL DEFAULT clock_timestamp(),
  finished_at    timestamptz
);
CREATE INDEX IF NOT EXISTS ix_batches_lead ON batches (coach_id, lead_id, created_at);

-- 5. Events that were verified but not processed (unknown account, self test, deleted...)
CREATE TABLE IF NOT EXISTS ignored_events (
  id             bigserial   PRIMARY KEY,
  ig_account_id  text,
  reason         text        NOT NULL,
  event          jsonb,
  received_at    timestamptz NOT NULL DEFAULT clock_timestamp()
);

-- Per-conversation lock key (same key everywhere)
CREATE OR REPLACE FUNCTION ig_lock_key(p_coach_id bigint, p_lead_id text)
RETURNS bigint LANGUAGE sql IMMUTABLE AS $$
  SELECT hashtextextended(p_coach_id::text || ':' || p_lead_id, 0)
$$;

-- A. INGEST one messaging event, in ONE transaction.
--    Input: {ig_account_id, sender_id, recipient_id, timestamp_ms, mid, text, attachments, is_echo, is_self, is_deleted}
--    Returns {status: unknown_account | ignored | duplicate | stored | paused | human_active | echo_coach | echo_setter}
CREATE OR REPLACE FUNCTION ig_ingest(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  c          coaches%ROWTYPE;
  v_echo     boolean := coalesce((p->>'is_echo')::boolean, false);
  v_sender   text    := nullif(btrim(p->>'sender_id'), '');
  v_recip    text    := nullif(btrim(p->>'recipient_id'), '');
  v_mid      text    := nullif(btrim(p->>'mid'), '');
  v_ts_ms    bigint  := (p->>'timestamp_ms')::bigint;
  v_text     text    := p->>'text';
  v_lead     text;
  v_key      text;
  v_status   text;
  v_origin   text;
  v_batch    uuid;
  v_until    timestamptz;
  v_id       bigint;
BEGIN
  SELECT * INTO c FROM coaches WHERE ig_account_id = p->>'ig_account_id';
  IF NOT FOUND THEN
    INSERT INTO ignored_events (ig_account_id, reason, event) VALUES (p->>'ig_account_id', 'unknown_account', p);
    RETURN jsonb_build_object('status', 'unknown_account');
  END IF;

  IF coalesce((p->>'is_self')::boolean, false) OR coalesce((p->>'is_deleted')::boolean, false)
     OR v_sender IS NULL OR v_recip IS NULL OR v_ts_ms IS NULL THEN
    INSERT INTO ignored_events (ig_account_id, reason, event)
    VALUES (c.ig_account_id,
            CASE WHEN coalesce((p->>'is_self')::boolean, false) THEN 'self_message'
                 WHEN coalesce((p->>'is_deleted')::boolean, false) THEN 'message_deleted'
                 ELSE 'missing_fields' END, p);
    RETURN jsonb_build_object('status', 'ignored');
  END IF;

  -- Text, or a readable marker for attachment-only messages
  IF v_text IS NULL OR v_text = '' THEN
    SELECT '[' || string_agg(coalesce(a->>'type', 'attachment'), ', ') || ']' INTO v_text
      FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p->'attachments') = 'array' THEN p->'attachments' ELSE '[]'::jsonb END) a;
  END IF;
  IF v_text IS NULL THEN
    INSERT INTO ignored_events (ig_account_id, reason, event) VALUES (c.ig_account_id, 'no_content', p);
    RETURN jsonb_build_object('status', 'ignored');
  END IF;

  -- The lead is the Instagram user on the other side, whichever direction
  v_lead := CASE WHEN v_echo THEN v_recip ELSE v_sender END;
  v_key  := coalesce(v_mid, 'h:' || md5(v_sender || chr(31) || v_text || chr(31) || v_ts_ms::text));

  -- Serialize this conversation (transaction scoped: released automatically at commit)
  PERFORM pg_advisory_xact_lock(ig_lock_key(c.id, v_lead));

  INSERT INTO conversations (coach_id, lead_id) VALUES (c.id, v_lead) ON CONFLICT DO NOTHING;

  IF v_echo THEN
    -- Our own setter's reply comes back as an echo too: match it by mid, or by text
    -- (the echo can arrive before the send call has returned the mid)
    SELECT id INTO v_batch FROM batches
     WHERE coach_id = c.id AND lead_id = v_lead AND NOT echo_seen
       AND ((v_mid IS NOT NULL AND sent_mid = v_mid)
            OR (status IN ('sending', 'sent') AND md5(reply_text) = md5(v_text)
                AND created_at > clock_timestamp() - interval '10 minutes'))
     ORDER BY created_at DESC LIMIT 1;
    v_origin := CASE WHEN v_batch IS NOT NULL THEN 'setter' ELSE 'coach' END;
    v_status := 'logged';
  ELSE
    v_origin := 'lead';
    v_status := CASE
      WHEN c.paused THEN 'skipped_paused'
      WHEN EXISTS (SELECT 1 FROM conversations WHERE coach_id = c.id AND lead_id = v_lead
                     AND human_active_until > clock_timestamp()) THEN 'skipped_human'
      ELSE 'pending' END;
  END IF;

  INSERT INTO messages (coach_id, lead_id, direction, origin, sender_id, recipient_id, mid, dedup_key,
                        text, attachments, sent_at, status)
  VALUES (c.id, v_lead, CASE WHEN v_echo THEN 'out' ELSE 'in' END, v_origin, v_sender, v_recip, v_mid, v_key,
          v_text, p->'attachments', to_timestamp(v_ts_ms / 1000.0), v_status)
  ON CONFLICT (coach_id, dedup_key) DO NOTHING
  RETURNING id INTO v_id;

  IF v_id IS NULL THEN
    RETURN jsonb_build_object('status', 'duplicate');
  END IF;

  IF v_echo THEN
    UPDATE conversations SET last_outbound_at = clock_timestamp() WHERE coach_id = c.id AND lead_id = v_lead;
    IF v_origin = 'setter' THEN
      UPDATE batches SET echo_seen = true WHERE id = v_batch;
      RETURN jsonb_build_object('status', 'echo_setter', 'message_pk', v_id);
    END IF;
    -- The coach replied herself: pause the setter for this conversation
    v_until := clock_timestamp() + make_interval(mins => c.human_pause_minutes);
    UPDATE conversations SET human_active_until = v_until WHERE coach_id = c.id AND lead_id = v_lead;
    UPDATE messages SET status = 'skipped_human'
     WHERE coach_id = c.id AND lead_id = v_lead AND status = 'pending';
    RETURN jsonb_build_object('status', 'echo_coach', 'message_pk', v_id, 'human_active_until', v_until);
  END IF;

  UPDATE conversations SET last_inbound_at = clock_timestamp() WHERE coach_id = c.id AND lead_id = v_lead;
  RETURN jsonb_build_object(
    'status',       CASE v_status WHEN 'pending' THEN 'stored' WHEN 'skipped_paused' THEN 'paused' ELSE 'human_active' END,
    'message_pk',   v_id,
    'wait_seconds', c.wait_seconds);
END $$;

-- B. CLAIM: runs after the wait window, once per stored message.
--    Only the execution of the NEWEST pending message claims the whole burst.
--    Returns {action: send | superseded | already_claimed | paused | human_active | not_found}
CREATE OR REPLACE FUNCTION ig_claim(p_message_pk bigint)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  m        messages%ROWTYPE;
  c        coaches%ROWTYPE;
  v_batch  uuid;
  v_texts  jsonb;
  v_joined text;
  v_count  integer;
BEGIN
  SELECT * INTO m FROM messages WHERE id = p_message_pk;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('action', 'not_found');
  END IF;

  PERFORM pg_advisory_xact_lock(ig_lock_key(m.coach_id, m.lead_id));

  SELECT * INTO m FROM messages WHERE id = p_message_pk;   -- re-read under the lock
  SELECT * INTO c FROM coaches  WHERE id = m.coach_id;

  IF m.status <> 'pending' THEN
    RETURN jsonb_build_object('action', 'already_claimed');
  END IF;

  IF c.paused THEN   -- kill switch flipped during the window
    UPDATE messages SET status = 'skipped_paused'
     WHERE coach_id = m.coach_id AND lead_id = m.lead_id AND status = 'pending';
    RETURN jsonb_build_object('action', 'paused');
  END IF;

  IF EXISTS (SELECT 1 FROM conversations WHERE coach_id = m.coach_id AND lead_id = m.lead_id
               AND human_active_until > clock_timestamp()) THEN
    UPDATE messages SET status = 'skipped_human'
     WHERE coach_id = m.coach_id AND lead_id = m.lead_id AND status = 'pending';
    RETURN jsonb_build_object('action', 'human_active');
  END IF;

  IF EXISTS (SELECT 1 FROM messages
              WHERE coach_id = m.coach_id AND lead_id = m.lead_id AND status = 'pending' AND id > m.id) THEN
    RETURN jsonb_build_object('action', 'superseded');
  END IF;

  SELECT jsonb_agg(text ORDER BY id), string_agg(text, E'\n' ORDER BY id), count(*)
    INTO v_texts, v_joined, v_count
    FROM messages
   WHERE coach_id = m.coach_id AND lead_id = m.lead_id AND status = 'pending';

  -- Trial: the "reply" is the combined text. Later the AI writer's reply goes here.
  INSERT INTO batches (coach_id, lead_id, message_count, combined_text, reply_text)
  VALUES (m.coach_id, m.lead_id, v_count, v_joined, v_joined)
  RETURNING id INTO v_batch;

  UPDATE messages SET status = 'batched', batch_id = v_batch
   WHERE coach_id = m.coach_id AND lead_id = m.lead_id AND status = 'pending';

  RETURN jsonb_build_object(
    'action',        'send',
    'batch_id',      v_batch,
    'ig_account_id', c.ig_account_id,
    'access_token',  c.access_token,
    'recipient_id',  m.lead_id,
    'message_count', v_count,
    'text',          v_joined,
    'messages',      v_texts);
END $$;

-- C. FINISH: record the outcome of the outbound call
CREATE OR REPLACE FUNCTION ig_finish(p_batch_id uuid, p_ok boolean, p_http_status integer, p_sent_mid text, p_error text)
RETURNS void LANGUAGE sql AS $$
  UPDATE batches
     SET status      = CASE WHEN p_ok THEN 'sent' ELSE 'failed' END,
         http_status = p_http_status,
         sent_mid    = p_sent_mid,
         error       = p_error,
         finished_at = clock_timestamp()
   WHERE id = p_batch_id;
  UPDATE conversations cv SET last_outbound_at = clock_timestamp()
    FROM batches b
   WHERE b.id = p_batch_id AND p_ok AND cv.coach_id = b.coach_id AND cv.lead_id = b.lead_id;
$$;

-- D. RECOVERY: conversations whose reply never went out (for example n8n restarted
--    during the wait window). Newest pending message per conversation, older than
--    wait_seconds + 30. The workflow feeds these into ig_claim.
CREATE OR REPLACE FUNCTION ig_stale()
RETURNS TABLE (r jsonb) LANGUAGE sql STABLE AS $$
  SELECT jsonb_build_object('message_pk', m.id)
    FROM messages m
    JOIN coaches c ON c.id = m.coach_id
   WHERE m.status = 'pending'
     AND m.received_at < clock_timestamp() - make_interval(secs => c.wait_seconds + 30)
     AND NOT EXISTS (SELECT 1 FROM messages n
                      WHERE n.coach_id = m.coach_id AND n.lead_id = m.lead_id
                        AND n.status = 'pending' AND n.id > m.id)
   LIMIT 100
$$;

-- E. TOKENS DUE: marks expired tokens, returns tokens to refresh:
--    expiring within 7 days, still valid, and at least 24 hours old (Meta's rule).
CREATE OR REPLACE FUNCTION ig_tokens_due()
RETURNS TABLE (coach_id bigint, ig_account_id text, access_token text, token_expires_at timestamptz)
LANGUAGE plpgsql AS $$
BEGIN
  UPDATE coaches SET token_status = 'expired', token_error = 'Token expired, the coach must reconnect'
   WHERE coaches.token_expires_at <= now() AND token_status <> 'expired';

  RETURN QUERY
  SELECT c.id, c.ig_account_id, c.access_token, c.token_expires_at
    FROM coaches c
   WHERE c.access_token IS NOT NULL
     AND c.token_status IN ('valid', 'refresh_failed')
     AND c.token_expires_at >  now()
     AND c.token_expires_at <= now() + interval '7 days'
     AND (c.token_refreshed_at IS NULL OR c.token_refreshed_at <= now() - interval '24 hours')
   ORDER BY c.token_expires_at;
END $$;

-- F. TOKEN RESULT: store the refreshed token, or the failure
CREATE OR REPLACE FUNCTION ig_token_result(p_coach_id bigint, p_ok boolean, p_token text, p_expires_in bigint, p_error text)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok AND p_token IS NOT NULL AND p_token <> '' THEN
    UPDATE coaches
       SET access_token       = p_token,
           token_expires_at   = now() + make_interval(secs => coalesce(p_expires_in, 5184000)),
           token_refreshed_at = now(),
           token_status       = 'valid',
           token_error        = NULL
     WHERE id = p_coach_id;
    RETURN jsonb_build_object('coach_id', p_coach_id, 'result', 'refreshed');
  END IF;
  UPDATE coaches SET token_status = 'refresh_failed', token_error = left(coalesce(p_error, 'unknown error'), 500)
   WHERE id = p_coach_id;
  RETURN jsonb_build_object('coach_id', p_coach_id, 'result', 'failed');
END $$;

-- Test coaches (test data only, fake tokens)
INSERT INTO coaches (ig_account_id, name, access_token, token_expires_at, token_refreshed_at, paused) VALUES
  ('17841400000000001', 'Test coach 1',          'IGAA_placeholder_coach_1', now() + interval '50 days', now() - interval '10 days', false),
  ('17841400000000002', 'Test coach 2 (paused)', 'IGAA_placeholder_coach_2', now() + interval '50 days', now() - interval '10 days', true)
ON CONFLICT (ig_account_id) DO NOTHING;
