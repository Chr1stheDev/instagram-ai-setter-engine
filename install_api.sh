#!/usr/bin/env bash
# install_api.sh: puts the first dashboard endpoints online (register, connection, conversations).
# Run from the Mac:  ssh setter 'bash -s' < install_api.sh
# Safe to run again. Never prints a secret.
main() {
set -euo pipefail
DIR="${SETTER_DIR:-/opt/setter}"
BASE="${SETTER_BASE_URL:-https://setter.example.com}"
cd "$DIR"
[ -f .env ] || { echo "FAIL: $DIR/.env not found"; exit 1; }

echo "1/7 API key in .env"
if grep -q '^SETTER_API_KEY=' .env; then echo "    already there, kept"
else printf 'SETTER_API_KEY=sk_%s\n' "$(openssl rand -hex 32)" >> .env; chmod 600 .env; echo "    created"; fi
if ! grep -q 'SETTER_API_KEY' docker-compose.yml; then
  cp docker-compose.yml docker-compose.yml.bak2
  sed -i '/NODE_FUNCTION_ALLOW_BUILTIN=crypto/a\      - SETTER_API_KEY=${SETTER_API_KEY}' docker-compose.yml
fi
grep -q 'SETTER_API_KEY=${SETTER_API_KEY}' docker-compose.yml || { echo "FAIL: could not add the key to docker-compose.yml"; exit 1; }
set -a; . ./.env; set +a

echo "2/7 Writing sql/003_api_dispatch.sql and n8n/5-api.json"
mkdir -p sql n8n
cat > sql/003_api_dispatch.sql <<'EOF_SQL'
-- 003_api_dispatch.sql: one entry point for all dashboard endpoints.
-- n8n checks the API key and calls api_call(route, environment, coach id, coach key, arguments).
-- Adding an endpoint = one webhook node in n8n + one WHEN line here. Idempotent.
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

echo "3/7 Loading the database function"
docker compose exec -T postgres psql -q -U setter -d setter -v ON_ERROR_STOP=1 < sql/003_api_dispatch.sql

wait_n8n() {
  for _ in $(seq 1 60); do
    [ "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:5678/healthz 2>/dev/null || true)" = "200" ] && return 0
    sleep 2
  done
  echo "FAIL: n8n did not start. Run: docker compose logs --tail 50 n8n"; exit 1
}

echo "4/7 Restarting n8n with the API key"
docker compose up -d </dev/null >/dev/null 2>&1
wait_n8n

echo "5/7 Importing the Postgres credential and the workflow"
TMP=n8n/.credentials.tmp.json
trap 'rm -f "$TMP"' EXIT
printf '[{"id":"igSetterPgCred01","name":"Setter Postgres","type":"postgres","data":{"host":"postgres","port":5432,"database":"setter","user":"setter","password":"%s","ssl":"disable","allowUnauthorizedCerts":false}}]' "$POSTGRES_PASSWORD" > "$TMP"
docker compose exec -T n8n n8n import:credentials --input=/files/.credentials.tmp.json </dev/null 2>&1 | grep -i -E 'success|error' || true
rm -f "$TMP"
docker compose exec -T n8n n8n import:workflow --input=/files/5-api.json </dev/null 2>&1 | grep -i -E 'success|error' || true
docker compose exec -T n8n n8n publish:workflow --id=igSetterApi00001 </dev/null 2>&1 | grep -i -E 'publishing|error' || true

echo "6/7 Restarting n8n so the endpoints go live"
docker compose restart n8n </dev/null >/dev/null 2>&1
wait_n8n
API="$BASE/webhook/api/v1"
code() { curl -s -o /dev/null -w '%{http_code}' "$@" 2>/dev/null || true; }
for _ in $(seq 1 45); do [ "$(code "$API/connection")" = "401" ] && break; sleep 2; done

echo "7/7 Self test over $BASE (creates no data)"
FAILS=0
check() { if [ "$2" = "$3" ]; then echo "    PASS  $1 ($3)"; else echo "    FAIL  $1: expected $2, got $3"; FAILS=$((FAILS+1)); fi; }
check "no API key is refused"            401 "$(code "$API/connection")"
check "wrong API key is refused"         401 "$(code "$API/connection" -H 'Authorization: Bearer wrong')"
check "register rejects a bad environment" 400 "$(code -X POST "$API/coach/register" -H "Authorization: Bearer $SETTER_API_KEY" -H 'Content-Type: application/json' -d '{"coach_id":"selftest","environment":"prod"}')"
check "unknown coach is refused"         403 "$(code "$API/connection" -H "Authorization: Bearer $SETTER_API_KEY" -H 'X-Coach-Id: nobody' -H 'X-Coach-Env: test' -H 'X-Coach-Key: ck_none')"
check "conversations needs a coach key"  403 "$(code "$API/conversations" -H "Authorization: Bearer $SETTER_API_KEY")"
echo
if [ "$FAILS" = "0" ]; then echo "DONE: all 5 checks passed. Endpoints are live at $API"
else echo "NOT DONE: $FAILS check(s) failed. Send this output to the developer."; exit 1; fi
}
main "$@" </dev/null
