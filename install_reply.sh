#!/usr/bin/env bash
# install_reply.sh: adds the reply endpoint POST /webhook/api/v1/conversation/reply (dashboard -> Instagram).
# Run from the Mac:  ssh setter 'bash -s' < install_reply.sh
# Safe to run again. Never prints a secret. Sends nothing to Instagram.
main() {
set -euo pipefail
DIR="${SETTER_DIR:-/opt/setter}"
BASE="${SETTER_BASE_URL:-https://setter.example.com}"
cd "$DIR"
[ -f .env ] || { echo "FAIL: $DIR/.env not found"; exit 1; }
set -a; . ./.env; set +a
[ -n "${SETTER_API_KEY:-}" ] || { echo "FAIL: SETTER_API_KEY missing in .env"; exit 1; }

echo "1/5 Writing sql/006_reply.sql and n8n/5-api.json"
mkdir -p sql n8n
cat > sql/006_reply.sql <<'EOF_SQL'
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
EOF_SQL
cat > n8n/5-api.json <<'EOF_WORKFLOW'
{
 "id": "igSetterApi00001",
 "name": "AI Setter Dashboard API",
 "nodes": [
  {
   "parameters": {
    "httpMethod": "POST",
    "path": "api/v1/coach/register",
    "responseMode": "responseNode",
    "options": {}
   },
   "id": "1db0bf57-54aa-418d-8abd-aa6572f0676a",
   "name": "POST coach/register",
   "type": "n8n-nodes-base.webhook",
   "typeVersion": 2.1,
   "position": [
    0,
    -200
   ],
   "webhookId": "a1c0de01-0000-4000-8000-000000000001"
  },
  {
   "parameters": {
    "httpMethod": "GET",
    "path": "api/v1/connection",
    "responseMode": "responseNode",
    "options": {}
   },
   "id": "c488da26-8c9e-44e6-802d-c0fb5dd6e6d4",
   "name": "GET connection",
   "type": "n8n-nodes-base.webhook",
   "typeVersion": 2.1,
   "position": [
    0,
    0
   ],
   "webhookId": "a1c0de01-0000-4000-8000-000000000002"
  },
  {
   "parameters": {
    "httpMethod": "GET",
    "path": "api/v1/conversations",
    "responseMode": "responseNode",
    "options": {}
   },
   "id": "d750932e-4c4e-42b3-bb46-b02ab63f1524",
   "name": "GET conversations",
   "type": "n8n-nodes-base.webhook",
   "typeVersion": 2.1,
   "position": [
    0,
    200
   ],
   "webhookId": "a1c0de01-0000-4000-8000-000000000003"
  },
  {
   "parameters": {
    "jsCode": "// Dashboard API: check the app key (constant time), work out the route, collect the arguments.\nconst crypto = require('crypto');\nconst sha = (s) => crypto.createHash('sha256').update(String(s)).digest();\nconst item = $input.first().json;\nconst h = item.headers || {};\nconst expected = $env.SETTER_API_KEY || '';\nconst given = String(h['authorization'] || '').replace(/^Bearer\\s+/i, '').trim();\nconst ok = expected.length >= 32 && crypto.timingSafeEqual(sha(given), sha(expected));\nconst m = String(item.webhookUrl || '').match(/\\/api\\/v1\\/([a-z_\\/]+)/);\nconst body = (item.body && typeof item.body === 'object' && !Array.isArray(item.body)) ? item.body : {};\nconst args = { ...(item.query || {}), ...body };\nconst head = (name) => { const v = h[name]; return v === undefined ? null : String(v).trim(); };\nreturn [{ json: {\n  ok,\n  route: m ? m[1] : '',\n  env: head('x-coach-env'),\n  coach: head('x-coach-id'),\n  key: head('x-coach-key'),\n  args: JSON.stringify(args),\n} }];"
   },
   "id": "9c76480a-7c1c-4246-af18-7a42173e236c",
   "name": "Check key and route",
   "type": "n8n-nodes-base.code",
   "typeVersion": 2,
   "position": [
    260,
    0
   ]
  },
  {
   "parameters": {
    "conditions": {
     "options": {
      "caseSensitive": true,
      "leftValue": "",
      "typeValidation": "strict",
      "version": 2
     },
     "conditions": [
      {
       "id": "ef1938e5-0801-4045-b45e-7412c3622f78",
       "leftValue": "={{ $json.ok }}",
       "operator": {
        "type": "boolean",
        "operation": "true",
        "singleValue": true
       }
      }
     ],
     "combinator": "and"
    },
    "options": {}
   },
   "id": "9360a476-d73f-4946-9fab-47063314b830",
   "name": "Key OK?",
   "type": "n8n-nodes-base.if",
   "typeVersion": 2.2,
   "position": [
    500,
    0
   ]
  },
  {
   "parameters": {
    "operation": "executeQuery",
    "query": "SELECT api_call($1, $2, $3, $4, $5::jsonb) AS r;",
    "options": {
     "queryBatching": "independently",
     "queryReplacement": "={{ [ $json.route, $json.env, $json.coach, $json.key, $json.args ] }}"
    }
   },
   "id": "7b114135-0119-4e88-9a0f-81b274293ebb",
   "name": "Call endpoint function",
   "type": "n8n-nodes-base.postgres",
   "typeVersion": 2.6,
   "position": [
    740,
    -100
   ],
   "credentials": {
    "postgres": {
     "id": "igSetterPgCred01",
     "name": "Setter Postgres"
    }
   }
  },
  {
   "parameters": {
    "respondWith": "text",
    "responseBody": "={{ JSON.stringify($json.r.body) }}",
    "options": {
     "responseCode": "={{ $json.r.http }}",
     "responseHeaders": {
      "entries": [
       {
        "name": "Content-Type",
        "value": "application/json; charset=utf-8"
       },
       {
        "name": "Cache-Control",
        "value": "no-store"
       }
      ]
     }
    }
   },
   "id": "9e4383cc-9ad1-4e81-a5fd-683540fc81f8",
   "name": "Respond",
   "type": "n8n-nodes-base.respondToWebhook",
   "typeVersion": 1.5,
   "position": [
    2180,
    -100
   ]
  },
  {
   "parameters": {
    "respondWith": "text",
    "responseBody": "{\"ok\":false,\"error\":{\"code\":\"unauthorized\",\"message\":\"API key missing or wrong.\"}}",
    "options": {
     "responseCode": 401,
     "responseHeaders": {
      "entries": [
       {
        "name": "Content-Type",
        "value": "application/json; charset=utf-8"
       },
       {
        "name": "Cache-Control",
        "value": "no-store"
       }
      ]
     }
    }
   },
   "id": "a6d6101a-6057-40df-9062-d587934ed7ec",
   "name": "Respond 401",
   "type": "n8n-nodes-base.respondToWebhook",
   "typeVersion": 1.5,
   "position": [
    740,
    120
   ]
  },
  {
   "parameters": {
    "httpMethod": "GET",
    "path": "api/v1/conversation",
    "responseMode": "responseNode",
    "options": {}
   },
   "id": "f05a73ec-499e-4b25-b250-96011bd2cf8e",
   "name": "GET conversation",
   "type": "n8n-nodes-base.webhook",
   "typeVersion": 2.1,
   "position": [
    0,
    400
   ],
   "webhookId": "a1c0de01-0000-4000-8000-000000000004"
  },
  {
   "parameters": {
    "httpMethod": "POST",
    "path": "api/v1/conversation/update",
    "responseMode": "responseNode",
    "options": {}
   },
   "id": "2b41f51b-906c-4f37-b57b-a8ba5d708c5e",
   "name": "POST conversation/update",
   "type": "n8n-nodes-base.webhook",
   "typeVersion": 2.1,
   "position": [
    0,
    600
   ],
   "webhookId": "a1c0de01-0000-4000-8000-000000000005"
  },
  {
   "parameters": {
    "httpMethod": "POST",
    "path": "api/v1/conversation/reply",
    "responseMode": "responseNode",
    "options": {}
   },
   "id": "c3d2e1f0-7a6b-4c5d-8e9f-0a1b2c3d4e5f",
   "name": "POST conversation/reply",
   "type": "n8n-nodes-base.webhook",
   "typeVersion": 2.1,
   "position": [
    0,
    800
   ],
   "webhookId": "a1c0de01-0000-4000-8000-000000000006"
  },
  {
   "parameters": {
    "conditions": {
     "options": {
      "caseSensitive": true,
      "leftValue": "",
      "typeValidation": "strict",
      "version": 2
     },
     "conditions": [
      {
       "id": "5f0e1d2c-3b4a-4958-8766-55443322110f",
       "leftValue": "={{ $json.r.send !== undefined && $json.r.send !== null }}",
       "operator": {
        "type": "boolean",
        "operation": "true",
        "singleValue": true
       }
      }
     ],
     "combinator": "and"
    },
    "options": {}
   },
   "id": "6a7b8c9d-0e1f-4a2b-9c3d-4e5f60718293",
   "name": "Send to Instagram?",
   "type": "n8n-nodes-base.if",
   "typeVersion": 2.2,
   "position": [
    980,
    -100
   ]
  },
  {
   "parameters": {
    "jsCode": "// One item per message part. The token travels only inside this run.\nconst s = $input.first().json.r.send;\nconst base = String($env.IG_GRAPH_URL || 'https://graph.instagram.com/v25.0').replace(/\\/$/, '');\nreturn s.parts.map((text, i) => ({ json: {\n  reply_id: s.reply_id, i, url: base + '/' + s.ig_account_id + '/messages',\n  token: s.access_token, recipient_id: s.recipient_id, text,\n} }));"
   },
   "id": "7b8c9d0e-1f2a-4b3c-8d4e-5f6a7b8c9d0e",
   "name": "Split into parts",
   "type": "n8n-nodes-base.code",
   "typeVersion": 2,
   "position": [
    1220,
    -200
   ]
  },
  {
   "parameters": {
    "method": "POST",
    "url": "={{ $json.url }}",
    "sendHeaders": true,
    "headerParameters": {
     "parameters": [
      {
       "name": "Authorization",
       "value": "=Bearer {{ $json.token }}"
      }
     ]
    },
    "sendBody": true,
    "specifyBody": "json",
    "jsonBody": "={{ JSON.stringify({ recipient: { id: $json.recipient_id }, message: { text: $json.text } }) }}",
    "options": {
     "batching": {
      "batch": {
       "batchSize": 1,
       "batchInterval": 0
      }
     },
     "response": {
      "response": {
       "fullResponse": true,
       "neverError": true
      }
     },
     "timeout": 15000
    }
   },
   "id": "8c9d0e1f-2a3b-4c4d-9e5f-6a7b8c9d0e1f",
   "name": "Instagram send",
   "type": "n8n-nodes-base.httpRequest",
   "typeVersion": 4.2,
   "position": [
    1460,
    -200
   ],
   "onError": "continueRegularOutput"
  },
  {
   "parameters": {
    "jsCode": "// Normalise Instagram's answers, one per part, in order\nconst parts = $('Split into parts').all();\nconst results = $input.all().map((o, i) => {\n  const j = o.json || {};\n  const status = Number(j.statusCode ?? (j.error && j.error.httpCode) ?? NaN);\n  let body = j.body;\n  if (typeof body === 'string') { try { body = JSON.parse(body); } catch (e) { /* not JSON */ } }\n  const err = body && typeof body === 'object' && body.error ? body.error : null;\n  const ok = !j.error && status >= 200 && status < 300 && !err;\n  const msg = (err && err.message) || (j.error && (j.error.message || j.error.description)) || ('HTTP ' + status);\n  return {\n    i, ok, http: Number.isFinite(status) ? status : null,\n    mid: ok && body && body.message_id ? String(body.message_id) : null,\n    error: ok ? null : String(msg).slice(0, 500),\n    code: err && err.code != null ? Number(err.code) : null,\n    subcode: err && err.error_subcode != null ? Number(err.error_subcode) : null,\n  };\n});\nreturn [{ json: { reply_id: parts[0].json.reply_id, results } }];"
   },
   "id": "9d0e1f2a-3b4c-4d5e-8f6a-7b8c9d0e1f2a",
   "name": "Collect results",
   "type": "n8n-nodes-base.code",
   "typeVersion": 2,
   "position": [
    1700,
    -200
   ]
  },
  {
   "parameters": {
    "operation": "executeQuery",
    "query": "SELECT api_reply_finish($1, $2::jsonb) AS r;",
    "options": {
     "queryBatching": "independently",
     "queryReplacement": "={{ [ $json.reply_id, JSON.stringify($json.results) ] }}"
    }
   },
   "id": "0e1f2a3b-4c5d-4e6f-9a7b-8c9d0e1f2a3b",
   "name": "Finish reply",
   "type": "n8n-nodes-base.postgres",
   "typeVersion": 2.6,
   "position": [
    1940,
    -200
   ],
   "credentials": {
    "postgres": {
     "id": "igSetterPgCred01",
     "name": "Setter Postgres"
    }
   }
  }
 ],
 "connections": {
  "POST coach/register": {
   "main": [
    [
     {
      "node": "Check key and route",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "GET connection": {
   "main": [
    [
     {
      "node": "Check key and route",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "GET conversations": {
   "main": [
    [
     {
      "node": "Check key and route",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "Check key and route": {
   "main": [
    [
     {
      "node": "Key OK?",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "Key OK?": {
   "main": [
    [
     {
      "node": "Call endpoint function",
      "type": "main",
      "index": 0
     }
    ],
    [
     {
      "node": "Respond 401",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "Call endpoint function": {
   "main": [
    [
     {
      "node": "Send to Instagram?",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "GET conversation": {
   "main": [
    [
     {
      "node": "Check key and route",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "POST conversation/update": {
   "main": [
    [
     {
      "node": "Check key and route",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "POST conversation/reply": {
   "main": [
    [
     {
      "node": "Check key and route",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "Send to Instagram?": {
   "main": [
    [
     {
      "node": "Split into parts",
      "type": "main",
      "index": 0
     }
    ],
    [
     {
      "node": "Respond",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "Split into parts": {
   "main": [
    [
     {
      "node": "Instagram send",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "Instagram send": {
   "main": [
    [
     {
      "node": "Collect results",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "Collect results": {
   "main": [
    [
     {
      "node": "Finish reply",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "Finish reply": {
   "main": [
    [
     {
      "node": "Respond",
      "type": "main",
      "index": 0
     }
    ]
   ]
  }
 },
 "active": false,
 "settings": {
  "executionOrder": "v1",
  "callerPolicy": "workflowsFromSameOwner",
  "saveDataSuccessExecution": "none"
 },
 "pinData": {},
 "meta": {
  "templateCredsSetupCompleted": true
 },
 "tags": []
}
EOF_WORKFLOW

echo "2/5 Loading the database functions"
docker compose exec -T postgres psql -q -U setter -d setter -v ON_ERROR_STOP=1 < sql/006_reply.sql 2>&1 | grep -v NOTICE || true
q() { docker compose exec -T postgres psql -U setter -d setter -At -c "$1" </dev/null; }
[ "$(q "SELECT count(*) FROM pg_proc WHERE proname IN ('api_reply_prepare', 'api_reply_finish', 'api_split_text')")" = "3" ] \
  || { echo "FAIL: the reply functions were not created"; exit 1; }

echo "3/5 Importing and publishing the workflow"
docker compose exec -T n8n n8n import:workflow --input=/files/5-api.json </dev/null 2>&1 | grep -i -E 'success|error' || true
docker compose exec -T n8n n8n publish:workflow --id=igSetterApi00001 </dev/null 2>&1 | grep -i -E 'publishing|error' || true

wait_n8n() {
  for _ in $(seq 1 60); do
    [ "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:5678/healthz 2>/dev/null || true)" = "200" ] && return 0
    sleep 2
  done
  echo "FAIL: n8n did not start. Run: docker compose logs --tail 50 n8n"; exit 1
}
echo "4/5 Restarting n8n so the endpoint goes live"
docker compose restart n8n </dev/null >/dev/null 2>&1
wait_n8n
API="$BASE/webhook/api/v1"
code() { curl -s -o /dev/null -w '%{http_code}' "$@" 2>/dev/null || true; }
for _ in $(seq 1 45); do [ "$(code -X POST "$API/conversation/reply")" = "401" ] && break; sleep 2; done

echo "5/5 Self test over $BASE (uses the demo coach selftest-coach, sends nothing to Instagram)"
FAILS=0
check() { if [ "$2" = "$3" ]; then echo "    PASS  $1"; else echo "    FAIL  $1: expected $2, got $3"; FAILS=$((FAILS+1)); fi; }
K="Authorization: Bearer $SETTER_API_KEY"
CK=$(curl -s -X POST "$API/coach/register" -H "$K" -H 'Content-Type: application/json' -d '{"coach_id":"selftest-coach","environment":"test"}' | grep -o 'ck_[0-9a-f]*' || true)
[ -n "$CK" ] || { echo "    FAIL  could not get the key of the demo coach"; exit 1; }
H1='X-Coach-Id: selftest-coach'; H2='X-Coach-Env: test'; H3="X-Coach-Key: $CK"; J='Content-Type: application/json'
R="selftest-$(date +%s)"
check "reply without the app key is refused"       401 "$(code -X POST "$API/conversation/reply" -H "$J" -d '{"lead_id":"x","text":"hi","request_id":"'$R'-1"}')"
check "reply with a wrong coach key is refused"    403 "$(code -X POST "$API/conversation/reply" -H "$K" -H "$H1" -H "$H2" -H 'X-Coach-Key: ck_wrong' -H "$J" -d '{"lead_id":"x","text":"hi","request_id":"'$R'-2"}')"
check "reply without text is rejected"             400 "$(code -X POST "$API/conversation/reply" -H "$K" -H "$H1" -H "$H2" -H "$H3" -H "$J" -d '{"lead_id":"demo-lead-1","request_id":"'$R'-3"}')"
check "reply without request_id is rejected"       400 "$(code -X POST "$API/conversation/reply" -H "$K" -H "$H1" -H "$H2" -H "$H3" -H "$J" -d '{"lead_id":"demo-lead-1","text":"hi"}')"
check "reply to an unknown conversation is not found" 404 "$(code -X POST "$API/conversation/reply" -H "$K" -H "$H1" -H "$H2" -H "$H3" -H "$J" -d '{"lead_id":"selftest-none","text":"hi","request_id":"'$R'-5"}')"
TOK=$(q "SELECT count(*) FROM coaches WHERE environment = 'test' AND bubble_coach_id = 'selftest-coach' AND access_token IS NOT NULL")
if [ "$TOK" = "0" ]; then
  check "reply for a coach without Instagram is refused" 409 "$(code -X POST "$API/conversation/reply" -H "$K" -H "$H1" -H "$H2" -H "$H3" -H "$J" -d '{"lead_id":"demo-lead-1","text":"hi","request_id":"'$R'-6"}')"
else
  echo "    SKIP  the demo coach has a token, the 409 test was not run"
fi
check "the conversation detail still works"        200 "$(code "$API/conversation?lead_id=demo-lead-1" -H "$K" -H "$H1" -H "$H2" -H "$H3")"
check "the conversations list still works"         200 "$(code "$API/conversations" -H "$K" -H "$H1" -H "$H2" -H "$H3")"
check "the Instagram webhook still refuses unsigned events" 403 "$(code -X POST "$BASE/webhook/instagram" -H "$J" -d '{}')"
echo
if [ "$FAILS" = "0" ]; then echo "DONE: all checks passed. New endpoint: POST $API/conversation/reply"
else echo "NOT DONE: $FAILS check(s) failed. Send this output to the developer."; exit 1; fi
}
main "$@" </dev/null
