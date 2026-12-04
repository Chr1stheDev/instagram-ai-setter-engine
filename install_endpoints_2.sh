#!/usr/bin/env bash
# install_endpoints_2.sh: adds two dashboard endpoints: conversation detail and conversation update.
# Run from the Mac:  ssh setter 'bash -s' < install_endpoints_2.sh
# Safe to run again. Never prints a secret.
main() {
set -euo pipefail
DIR="${SETTER_DIR:-/opt/setter}"
BASE="${SETTER_BASE_URL:-https://setter.example.com}"
cd "$DIR"
[ -f .env ] || { echo "FAIL: $DIR/.env not found"; exit 1; }
set -a; . ./.env; set +a
[ -n "${SETTER_API_KEY:-}" ] || { echo "FAIL: SETTER_API_KEY missing in .env"; exit 1; }

echo "1/5 Writing sql/005_detail_update.sql and n8n/5-api.json"
mkdir -p sql n8n
cat > sql/005_detail_update.sql <<'EOF_SQL'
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
    980,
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
      "node": "Respond",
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
  }
 },
 "active": false,
 "settings": {
  "executionOrder": "v1",
  "callerPolicy": "workflowsFromSameOwner"
 },
 "pinData": {},
 "meta": {
  "templateCredsSetupCompleted": true
 },
 "tags": []
}
EOF_WORKFLOW

echo "2/5 Loading the database functions"
docker compose exec -T postgres psql -q -U setter -d setter -v ON_ERROR_STOP=1 < sql/005_detail_update.sql 2>&1 | grep -v NOTICE || true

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
echo "4/5 Restarting n8n so the endpoints go live"
docker compose restart n8n </dev/null >/dev/null 2>&1
wait_n8n
API="$BASE/webhook/api/v1"
code() { curl -s -o /dev/null -w '%{http_code}' "$@" 2>/dev/null || true; }
for _ in $(seq 1 45); do [ "$(code "$API/conversation")" = "401" ] && break; sleep 2; done

echo "5/5 Self test over $BASE (uses the test coach selftest-coach, changes no data)"
FAILS=0
check() { if [ "$2" = "$3" ]; then echo "    PASS  $1"; else echo "    FAIL  $1: expected $2, got $3"; FAILS=$((FAILS+1)); fi; }
K="Authorization: Bearer $SETTER_API_KEY"
CK=$(curl -s -X POST "$API/coach/register" -H "$K" -H 'Content-Type: application/json' -d '{"coach_id":"selftest-coach","environment":"test"}' | grep -o 'ck_[0-9a-f]*' || true)
[ -n "$CK" ] || { echo "    FAIL  could not get the key of the test coach"; exit 1; }
H1='X-Coach-Id: selftest-coach'; H2='X-Coach-Env: test'; H3="X-Coach-Key: $CK"; J='Content-Type: application/json'
check "detail without the app key is refused"          401 "$(code "$API/conversation?lead_id=x")"
check "detail with a wrong coach key is refused"       403 "$(code "$API/conversation?lead_id=x" -H "$K" -H "$H1" -H "$H2" -H 'X-Coach-Key: ck_wrong')"
check "detail without lead_id is rejected"             400 "$(code "$API/conversation" -H "$K" -H "$H1" -H "$H2" -H "$H3")"
check "detail of an unknown conversation is not found" 404 "$(code "$API/conversation?lead_id=selftest-none" -H "$K" -H "$H1" -H "$H2" -H "$H3")"
check "update without the app key is refused"          401 "$(code -X POST "$API/conversation/update" -H "$J" -d '{"lead_id":"x","read":true}')"
check "update with a wrong value is rejected"          400 "$(code -X POST "$API/conversation/update" -H "$K" -H "$H1" -H "$H2" -H "$H3" -H "$J" -d '{"lead_id":"selftest-none","status":"archived"}')"
check "update of an unknown conversation is not found" 404 "$(code -X POST "$API/conversation/update" -H "$K" -H "$H1" -H "$H2" -H "$H3" -H "$J" -d '{"lead_id":"selftest-none","read":true}')"
check "the conversations list still works"             200 "$(code "$API/conversations" -H "$K" -H "$H1" -H "$H2" -H "$H3")"
check "the Instagram webhook still refuses unsigned events" 403 "$(code -X POST "$BASE/webhook/instagram" -H "$J" -d '{}')"
echo
if [ "$FAILS" = "0" ]; then echo "DONE: all 9 checks passed. New endpoints: GET $API/conversation and POST $API/conversation/update"
else echo "NOT DONE: $FAILS check(s) failed. Send this output to the developer."; exit 1; fi
}
main "$@" </dev/null
