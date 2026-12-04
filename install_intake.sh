#!/usr/bin/env bash
# install_intake.sh: puts the Instagram webhook intake online at /webhook/instagram.
# Milestone 1 mode: messages are received, verified and stored. Nothing is sent automatically.
# Run from the Mac:  ssh setter 'bash -s' < install_intake.sh
# Safe to run again. Never prints a secret.
main() {
set -euo pipefail
DIR="${SETTER_DIR:-/opt/setter}"
BASE="${SETTER_BASE_URL:-https://setter.example.com}"
cd "$DIR"
[ -f .env ] || { echo "FAIL: $DIR/.env not found"; exit 1; }
set -a; . ./.env; set +a
for k in META_APP_SECRET INSTAGRAM_APP_SECRET META_VERIFY_TOKEN; do
  [ -n "${!k:-}" ] || { echo "FAIL: $k is missing in .env. Run save_meta_secrets.sh first."; exit 1; }
done

echo "1/7 Passing the Meta settings to n8n"
if ! grep -q 'META_VERIFY_TOKEN' docker-compose.yml; then
  cp docker-compose.yml docker-compose.yml.bak3
  sed -i '/SETTER_API_KEY=${SETTER_API_KEY}/a\      - META_APP_SECRET=${META_APP_SECRET}\n      - INSTAGRAM_APP_SECRET=${INSTAGRAM_APP_SECRET}\n      - META_VERIFY_TOKEN=${META_VERIFY_TOKEN}' docker-compose.yml
fi
for k in META_APP_SECRET INSTAGRAM_APP_SECRET META_VERIFY_TOKEN; do
  [ "$(grep -c -- "- $k=\${$k}" docker-compose.yml)" = "1" ] || { echo "FAIL: could not add $k to docker-compose.yml"; exit 1; }
done

echo "2/7 Writing sql/004_m1_lock.sql and the two workflow files"
mkdir -p sql n8n
cat > sql/004_m1_lock.sql <<'EOF_SQL'
-- 004_m1_lock.sql: until the AI setter exists (milestone 2), nothing is sent automatically.
-- The trial "reply" is an echo of the lead's own text and must never reach a real lead.
-- While this lock is in place every coach is paused: incoming messages are stored and shown
-- in the dashboard, and the wait/claim/send path is never entered.
-- Milestone 2 removes it with: DROP TRIGGER m1_setter_lock ON coaches;
-- Idempotent.
ALTER TABLE coaches ALTER COLUMN paused SET DEFAULT true;

CREATE OR REPLACE FUNCTION trg_m1_setter_lock() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  NEW.paused := true;
  RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS m1_setter_lock ON coaches;
CREATE TRIGGER m1_setter_lock BEFORE INSERT OR UPDATE ON coaches
  FOR EACH ROW EXECUTE FUNCTION trg_m1_setter_lock();

UPDATE coaches SET paused = true WHERE NOT paused;
EOF_SQL
cat > n8n/2-send-subworkflow.json <<'EOF_SEND'
{
 "id": "igSetterSend0001",
 "name": "AI Setter Send (transport sub-workflow)",
 "nodes": [
  {
   "parameters": {
    "inputSource": "passthrough"
   },
   "id": "63509790-e948-4e47-89b7-ff7ea3d1b259",
   "name": "Start",
   "type": "n8n-nodes-base.executeWorkflowTrigger",
   "typeVersion": 1.1,
   "position": [
    0,
    200
   ]
  },
  {
   "parameters": {
    "method": "POST",
    "url": "={{ $env.OUTBOUND_URL }}",
    "sendHeaders": true,
    "headerParameters": {
     "parameters": [
      {
       "name": "Authorization",
       "value": "=Bearer {{ $json.access_token }}"
      },
      {
       "name": "X-Batch-Id",
       "value": "={{ $json.batch_id }}"
      },
      {
       "name": "X-IG-Account-Id",
       "value": "={{ $json.ig_account_id }}"
      }
     ]
    },
    "sendBody": true,
    "specifyBody": "json",
    "jsonBody": "={{ JSON.stringify({ recipient: { id: $json.recipient_id }, message: { text: $json.text } }) }}",
    "options": {
     "response": {
      "response": {
       "fullResponse": true
      }
     },
     "timeout": 10000
    }
   },
   "id": "b993cfbb-65a2-4916-891a-c77f748d5bce",
   "name": "POST to test endpoint",
   "type": "n8n-nodes-base.httpRequest",
   "typeVersion": 4.2,
   "position": [
    240,
    200
   ],
   "onError": "continueErrorOutput"
  },
  {
   "parameters": {
    "jsCode": "// Normalise the transport result for the main workflow\nconst start = $('Start').item.json;\nconst j = $json;\nconst status = Number(j.statusCode ?? (j.error && j.error.httpCode) ?? NaN);\nlet body = j.body;\nif (typeof body === 'string') { try { body = JSON.parse(body); } catch (e) { /* not JSON */ } }\nconst ok = !j.error && status >= 200 && status < 300;\nreturn { json: {\n  batch_id:    start.batch_id,\n  ok,\n  http_status: Number.isFinite(status) ? status : null,\n  sent_mid:    body && typeof body === 'object' && body.message_id ? String(body.message_id) : null,\n  error:       ok ? null : String((j.error && (j.error.message || j.error)) || ('HTTP ' + status)).slice(0, 500),\n} };",
    "mode": "runOnceForEachItem"
   },
   "id": "49599f10-2297-4794-a997-8bcab6890397",
   "name": "Result",
   "type": "n8n-nodes-base.code",
   "typeVersion": 2,
   "position": [
    480,
    200
   ]
  },
  {
   "parameters": {
    "content": "## Transport (swap point)\nTrial: POSTs the Instagram Send API body (recipient.id + message.text) to OUTBOUND_URL.\nProduction: change only the URL to\nhttps://graph.instagram.com/v25.0/{{ig_account_id}}/messages\nThe response's message_id is returned as sent_mid, which is how the setter's own echo is recognised.",
    "height": 220,
    "width": 700,
    "color": 6
   },
   "id": "e2c02e2a-59de-43fa-92e0-ebc1fc52c366",
   "name": "Note 32b5e2",
   "type": "n8n-nodes-base.stickyNote",
   "typeVersion": 1,
   "position": [
    0,
    -60
   ]
  }
 ],
 "connections": {
  "Start": {
   "main": [
    [
     {
      "node": "POST to test endpoint",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "POST to test endpoint": {
   "main": [
    [
     {
      "node": "Result",
      "type": "main",
      "index": 0
     }
    ],
    [
     {
      "node": "Result",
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
EOF_SEND
cat > n8n/1-intake.json <<'EOF_INTAKE'
{
 "id": "igSetterIntake01",
 "name": "AI Setter Intake (Instagram)",
 "nodes": [
  {
   "parameters": {
    "httpMethod": "GET",
    "path": "instagram",
    "responseMode": "responseNode",
    "options": {}
   },
   "id": "895f922c-00cf-4b75-926f-60c7951b6507",
   "name": "Meta verification (GET)",
   "type": "n8n-nodes-base.webhook",
   "typeVersion": 2.1,
   "position": [
    0,
    0
   ],
   "webhookId": "3c6f1a52-7d1e-4b8a-9f20-6a1d2c3b4e01"
  },
  {
   "parameters": {
    "jsCode": "// Meta's GET verification handshake. Verify token compared in constant time.\nconst crypto = require('crypto');\nconst sha = (s) => crypto.createHash('sha256').update(String(s)).digest();\nconst expected = $env.META_VERIFY_TOKEN || '';\nconst q = $input.first().json.query || {};\nconst challenge = q['hub.challenge'] === undefined ? '' : String(q['hub.challenge']);\nconst ok = q['hub.mode'] === 'subscribe'\n  && expected.length > 0\n  && challenge.length > 0\n  && crypto.timingSafeEqual(sha(q['hub.verify_token'] ?? ''), sha(expected));\nreturn [{ json: { ok, challenge } }];"
   },
   "id": "ac566d84-909a-4051-a12f-6e5e80b9e29d",
   "name": "Check verify token",
   "type": "n8n-nodes-base.code",
   "typeVersion": 2,
   "position": [
    220,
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
       "id": "3cfe4be6-7d89-410a-a5c4-86d3c46565bf",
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
   "id": "e50663bc-1054-474c-9c50-c07c0414efec",
   "name": "Token OK?",
   "type": "n8n-nodes-base.if",
   "typeVersion": 2.2,
   "position": [
    440,
    0
   ]
  },
  {
   "parameters": {
    "respondWith": "text",
    "responseBody": "={{ $json.challenge }}",
    "options": {
     "responseCode": 200,
     "responseHeaders": {
      "entries": [
       {
        "name": "Content-Type",
        "value": "text/plain; charset=utf-8"
       }
      ]
     }
    }
   },
   "id": "89072a7e-0bc4-420f-8131-9c11a1f59a9d",
   "name": "Return challenge",
   "type": "n8n-nodes-base.respondToWebhook",
   "typeVersion": 1.5,
   "position": [
    660,
    -80
   ]
  },
  {
   "parameters": {
    "respondWith": "text",
    "responseBody": "Forbidden",
    "options": {
     "responseCode": 403,
     "responseHeaders": {
      "entries": [
       {
        "name": "Content-Type",
        "value": "text/plain; charset=utf-8"
       }
      ]
     }
    }
   },
   "id": "d90f6693-5ff9-4ced-9649-a166977039c2",
   "name": "Reject handshake 403",
   "type": "n8n-nodes-base.respondToWebhook",
   "typeVersion": 1.5,
   "position": [
    660,
    80
   ]
  },
  {
   "parameters": {
    "httpMethod": "POST",
    "path": "instagram",
    "responseMode": "responseNode",
    "options": {
     "rawBody": true
    }
   },
   "id": "12d2a13b-8bcb-4b25-9ee9-e4bf252ea67a",
   "name": "Meta events (POST)",
   "type": "n8n-nodes-base.webhook",
   "typeVersion": 2.1,
   "position": [
    0,
    360
   ],
   "webhookId": "8e2b4d61-5a3c-4f7e-b1d9-0c4e5f6a7b02"
  },
  {
   "parameters": {
    "jsCode": "// X-Hub-Signature-256 = \"sha256=\" + HMAC-SHA256(raw body bytes, app secret).\n// Computed on the RAW bytes exactly as received (re-serialized JSON would not match).\n// META_APP_SECRET, plus INSTAGRAM_APP_SECRET if set: Instagram Login apps show two secrets.\nconst crypto = require('crypto');\nconst secrets = [$env.META_APP_SECRET, $env.INSTAGRAM_APP_SECRET]\n  .filter((s) => typeof s === 'string' && s.length > 0);\nconst item = $input.first();\nconst header = String((item.json.headers || {})['x-hub-signature-256'] || '').trim();\nconst match = /^sha256=([0-9a-fA-F]{64})$/.exec(header);\nlet valid = false;\nif (match && secrets.length > 0 && item.binary && item.binary.data) {\n  const raw = await this.helpers.getBinaryDataBuffer(0, 'data');\n  const given = Buffer.from(match[1].toLowerCase(), 'hex');\n  for (const secret of secrets) {\n    const expected = crypto.createHmac('sha256', secret).update(raw).digest();\n    if (crypto.timingSafeEqual(expected, given)) valid = true;\n  }\n}\n// The raw binary is dropped here; only the parsed body travels on\nreturn [{ json: { valid, body: valid ? item.json.body : null } }];"
   },
   "id": "10042aed-f23d-468a-b058-d67ac94e06fb",
   "name": "Verify signature",
   "type": "n8n-nodes-base.code",
   "typeVersion": 2,
   "position": [
    220,
    360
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
       "id": "fbf2b2b2-a715-40cd-a901-beb5c4d75da8",
       "leftValue": "={{ $json.valid }}",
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
   "id": "1358c182-b339-4c65-8896-eebfed2e4214",
   "name": "Signature valid?",
   "type": "n8n-nodes-base.if",
   "typeVersion": 2.2,
   "position": [
    440,
    360
   ]
  },
  {
   "parameters": {
    "respondWith": "text",
    "responseBody": "Forbidden",
    "options": {
     "responseCode": 403,
     "responseHeaders": {
      "entries": [
       {
        "name": "Content-Type",
        "value": "text/plain; charset=utf-8"
       }
      ]
     }
    }
   },
   "id": "ea4d447d-f1c6-4de9-95a1-52910fe44c88",
   "name": "Reject 403",
   "type": "n8n-nodes-base.respondToWebhook",
   "typeVersion": 1.5,
   "position": [
    660,
    520
   ]
  },
  {
   "parameters": {
    "respondWith": "text",
    "responseBody": "EVENT_RECEIVED",
    "options": {
     "responseCode": 200,
     "responseHeaders": {
      "entries": [
       {
        "name": "Content-Type",
        "value": "text/plain; charset=utf-8"
       }
      ]
     }
    }
   },
   "id": "d87f4eb8-2f15-4d54-903b-635481150d04",
   "name": "Respond 200 instantly",
   "type": "n8n-nodes-base.respondToWebhook",
   "typeVersion": 1.5,
   "position": [
    660,
    300
   ]
  },
  {
   "parameters": {
    "jsCode": "// One POST can batch several entries (accounts) and several messaging events.\n// Only events with a \"message\" are messages; reads, reactions, postbacks and edits are skipped.\nconst body = $input.first().json.body || {};\nif (body.object !== 'instagram' || !Array.isArray(body.entry)) return [];\nconst str = (v) => (v === undefined || v === null) ? null : String(v);\nconst out = [];\nfor (const entry of body.entry) {\n  const events = Array.isArray(entry.messaging) ? entry.messaging : [];\n  for (const ev of events) {\n    if (!ev || typeof ev.message !== 'object' || ev.message === null) continue;\n    const msg = ev.message;\n    let ts = Number(ev.timestamp);\n    if (!Number.isFinite(ts) || ts <= 0) ts = null;\n    else if (ts < 1e12) ts = ts * 1000;            // seconds -> milliseconds (Meta sends ms)\n    out.push({ json: { event: {\n      ig_account_id: str(entry.id),\n      sender_id:     str(ev.sender && ev.sender.id),\n      recipient_id:  str(ev.recipient && ev.recipient.id),\n      timestamp_ms:  ts,\n      mid:           str(msg.mid),\n      text:          typeof msg.text === 'string' ? msg.text : null,\n      attachments:   Array.isArray(msg.attachments) ? msg.attachments : null,\n      is_echo:       msg.is_echo === true,\n      is_self:       msg.is_self === true,\n      is_deleted:    msg.is_deleted === true,\n    } } });\n  }\n}\nreturn out;"
   },
   "id": "80d271dd-080e-491a-a2a4-6b61d05f0562",
   "name": "Split events",
   "type": "n8n-nodes-base.code",
   "typeVersion": 2,
   "position": [
    880,
    300
   ]
  },
  {
   "parameters": {
    "operation": "executeQuery",
    "query": "SELECT ig_ingest($1::jsonb) AS r;",
    "options": {
     "queryBatching": "independently",
     "queryReplacement": "={{ [ $json.event ] }}"
    }
   },
   "id": "72ac66ed-a706-42df-b985-9ce3e41a4fea",
   "name": "Ingest (coach, dedup, echo, store)",
   "type": "n8n-nodes-base.postgres",
   "typeVersion": 2.6,
   "position": [
    1100,
    300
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
    "conditions": {
     "options": {
      "caseSensitive": true,
      "leftValue": "",
      "typeValidation": "strict",
      "version": 2
     },
     "conditions": [
      {
       "id": "53488b59-ab19-42ec-bcf5-d541884a2f8c",
       "leftValue": "={{ $json.r.status }}",
       "operator": {
        "type": "string",
        "operation": "equals"
       },
       "rightValue": "stored"
      }
     ],
     "combinator": "and"
    },
    "options": {}
   },
   "id": "7ba9c4ce-6037-4287-97d4-ab23c2c2d949",
   "name": "New lead message?",
   "type": "n8n-nodes-base.if",
   "typeVersion": 2.2,
   "position": [
    1320,
    300
   ]
  },
  {
   "parameters": {
    "amount": "={{ Math.max(...$input.all().map((i) => Number(i.json.r.wait_seconds) || 20)) }}",
    "unit": "seconds"
   },
   "id": "3c0f3c46-3d83-4fb3-a48d-67002eacd139",
   "name": "Wait window",
   "type": "n8n-nodes-base.wait",
   "typeVersion": 1.1,
   "position": [
    1540,
    280
   ],
   "webhookId": "b7d2e9a4-1c3f-4e6b-8a50-2f9d7c1e3a03"
  },
  {
   "parameters": {
    "rule": {
     "interval": [
      {
       "field": "seconds",
       "secondsInterval": 30
      }
     ]
    }
   },
   "id": "6b955e70-2d89-4f8a-9558-d55a983994c8",
   "name": "Every 30s (recovery)",
   "type": "n8n-nodes-base.scheduleTrigger",
   "typeVersion": 1.2,
   "position": [
    1320,
    560
   ]
  },
  {
   "parameters": {
    "operation": "executeQuery",
    "query": "SELECT r FROM ig_stale();",
    "options": {
     "queryBatching": "independently"
    }
   },
   "id": "6d2011e2-d184-4e49-af0e-a2dddc08b183",
   "name": "Find stale conversations",
   "type": "n8n-nodes-base.postgres",
   "typeVersion": 2.6,
   "position": [
    1540,
    560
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
    "operation": "executeQuery",
    "query": "SELECT ig_claim($1::bigint) AS r;",
    "options": {
     "queryBatching": "independently",
     "queryReplacement": "={{ [ $json.r.message_pk ] }}"
    }
   },
   "id": "eebdb5b3-6c9f-43b3-b7f4-ccd434dc1baf",
   "name": "Claim batch",
   "type": "n8n-nodes-base.postgres",
   "typeVersion": 2.6,
   "position": [
    1760,
    400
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
    "conditions": {
     "options": {
      "caseSensitive": true,
      "leftValue": "",
      "typeValidation": "strict",
      "version": 2
     },
     "conditions": [
      {
       "id": "712eff65-c90f-4593-acf4-18ba380997f7",
       "leftValue": "={{ $json.r.action }}",
       "operator": {
        "type": "string",
        "operation": "equals"
       },
       "rightValue": "send"
      }
     ],
     "combinator": "and"
    },
    "options": {}
   },
   "id": "7e818a1d-11cc-4227-841f-04424258de47",
   "name": "Send?",
   "type": "n8n-nodes-base.if",
   "typeVersion": 2.2,
   "position": [
    1980,
    400
   ]
  },
  {
   "parameters": {
    "jsCode": "// Clean input for the transport sub-workflow\nconst r = $json.r;\nreturn { json: {\n  batch_id: r.batch_id, ig_account_id: r.ig_account_id, access_token: r.access_token,\n  recipient_id: r.recipient_id, text: r.text, message_count: r.message_count,\n} };",
    "mode": "runOnceForEachItem"
   },
   "id": "865b475e-dae9-46e2-ba81-7db8fb33236d",
   "name": "Prepare send",
   "type": "n8n-nodes-base.code",
   "typeVersion": 2,
   "position": [
    2200,
    380
   ]
  },
  {
   "parameters": {
    "workflowId": {
     "__rl": true,
     "value": "igSetterSend0001",
     "mode": "id"
    },
    "workflowInputs": {
     "mappingMode": "defineBelow",
     "value": {},
     "matchingColumns": [],
     "schema": [],
     "attemptToConvertTypes": false,
     "convertFieldsToString": true
    },
    "mode": "each",
    "options": {
     "waitForSubWorkflow": true
    }
   },
   "id": "73ed08f7-9821-4b81-9dd2-e37a4cb050e6",
   "name": "Send reply (sub-workflow)",
   "type": "n8n-nodes-base.executeWorkflow",
   "typeVersion": 1.2,
   "position": [
    2420,
    380
   ]
  },
  {
   "parameters": {
    "operation": "executeQuery",
    "query": "SELECT ig_finish($1::uuid, $2::boolean, $3::int, $4::text, $5::text);",
    "options": {
     "queryBatching": "independently",
     "queryReplacement": "={{ [ $json.batch_id, $json.ok === true, $json.http_status ?? null, $json.sent_mid ?? null, $json.error ?? null ] }}"
    }
   },
   "id": "d55c142e-8092-4f6a-8327-de9bd0ffbc4c",
   "name": "Log result",
   "type": "n8n-nodes-base.postgres",
   "typeVersion": 2.6,
   "position": [
    2640,
    380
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
    "content": "## 1. Handshake\nMeta's GET verification. Returns hub.challenge as plain text when hub.mode is subscribe and the verify token matches (constant time). Anything else: 403.",
    "height": 150,
    "width": 560,
    "color": 5
   },
   "id": "a63f43db-888c-4dc6-b3f6-849fa7763fac",
   "name": "Note c29bb6",
   "type": "n8n-nodes-base.stickyNote",
   "typeVersion": 1,
   "position": [
    160,
    -200
   ]
  },
  {
   "parameters": {
    "content": "## 2. Signature, then instant 200\nHMAC-SHA256 of the raw body bytes with the app secret, compared in constant time. Missing or invalid: 403, nothing stored. Valid: 200 immediately, all processing happens after.",
    "height": 170,
    "width": 620,
    "color": 5
   },
   "id": "bb018264-1e92-4a74-9af7-57f66ad82b0f",
   "name": "Note 39c0f8",
   "type": "n8n-nodes-base.stickyNote",
   "typeVersion": 1,
   "position": [
    160,
    620
   ]
  },
  {
   "parameters": {
    "content": "## 3. Ingest\nOne SQL call per event: coach lookup by entry.id (unknown accounts logged and ignored), dedup on mid (fallback hash of sender, text, timestamp), echo handling, storage. Coach echo pauses the conversation for 60 min; the setter's own echo is recognised and does not.",
    "height": 220,
    "width": 640,
    "color": 4
   },
   "id": "621fb1f6-880f-4382-90fd-778e9f92938e",
   "name": "Note 7298cc",
   "type": "n8n-nodes-base.stickyNote",
   "typeVersion": 1,
   "position": [
    860,
    20
   ]
  },
  {
   "parameters": {
    "content": "## 4. Debounce + recovery\nWait window per coach (default 20 s). Only the execution of the NEWEST pending message claims the burst, under a per conversation advisory lock. Every 30 s a recovery check re-claims replies lost to an n8n restart.",
    "height": 190,
    "width": 560,
    "color": 3
   },
   "id": "fbbd2fe8-442a-4624-88f4-2e25722cf5e2",
   "name": "Note b008bf",
   "type": "n8n-nodes-base.stickyNote",
   "typeVersion": 1,
   "position": [
    1500,
    620
   ]
  },
  {
   "parameters": {
    "content": "## 5. Send\nTransport lives in its own sub-workflow, so the test endpoint can be swapped for the Instagram API without touching this one. Every call is logged.",
    "height": 150,
    "width": 520,
    "color": 6
   },
   "id": "4c256e8a-845e-4964-bdd8-da3fe28070b5",
   "name": "Note 23d140",
   "type": "n8n-nodes-base.stickyNote",
   "typeVersion": 1,
   "position": [
    2180,
    180
   ]
  }
 ],
 "connections": {
  "Meta verification (GET)": {
   "main": [
    [
     {
      "node": "Check verify token",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "Check verify token": {
   "main": [
    [
     {
      "node": "Token OK?",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "Token OK?": {
   "main": [
    [
     {
      "node": "Return challenge",
      "type": "main",
      "index": 0
     }
    ],
    [
     {
      "node": "Reject handshake 403",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "Meta events (POST)": {
   "main": [
    [
     {
      "node": "Verify signature",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "Verify signature": {
   "main": [
    [
     {
      "node": "Signature valid?",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "Signature valid?": {
   "main": [
    [
     {
      "node": "Respond 200 instantly",
      "type": "main",
      "index": 0
     }
    ],
    [
     {
      "node": "Reject 403",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "Respond 200 instantly": {
   "main": [
    [
     {
      "node": "Split events",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "Split events": {
   "main": [
    [
     {
      "node": "Ingest (coach, dedup, echo, store)",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "Ingest (coach, dedup, echo, store)": {
   "main": [
    [
     {
      "node": "New lead message?",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "New lead message?": {
   "main": [
    [
     {
      "node": "Wait window",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "Wait window": {
   "main": [
    [
     {
      "node": "Claim batch",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "Every 30s (recovery)": {
   "main": [
    [
     {
      "node": "Find stale conversations",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "Find stale conversations": {
   "main": [
    [
     {
      "node": "Claim batch",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "Claim batch": {
   "main": [
    [
     {
      "node": "Send?",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "Send?": {
   "main": [
    [
     {
      "node": "Prepare send",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "Prepare send": {
   "main": [
    [
     {
      "node": "Send reply (sub-workflow)",
      "type": "main",
      "index": 0
     }
    ]
   ]
  },
  "Send reply (sub-workflow)": {
   "main": [
    [
     {
      "node": "Log result",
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
EOF_INTAKE

echo "3/7 Locking automatic replies until milestone 2"
docker compose exec -T postgres psql -q -U setter -d setter -v ON_ERROR_STOP=1 < sql/004_m1_lock.sql 2>&1 | grep -v NOTICE || true
q() { docker compose exec -T postgres psql -U setter -d setter -At -c "$1" </dev/null; }

wait_n8n() {
  for _ in $(seq 1 60); do
    [ "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:5678/healthz 2>/dev/null || true)" = "200" ] && return 0
    sleep 2
  done
  echo "FAIL: n8n did not start. Run: docker compose logs --tail 50 n8n"; exit 1
}

echo "4/7 Restarting n8n with the new settings"
docker compose up -d </dev/null >/dev/null 2>&1
wait_n8n

echo "5/7 Importing and publishing the workflows"
for f in 2-send-subworkflow 1-intake; do
  docker compose exec -T n8n n8n import:workflow --input=/files/$f.json </dev/null 2>&1 | grep -i -E 'success|error' || true
done
for id in igSetterSend0001 igSetterIntake01; do
  docker compose exec -T n8n n8n publish:workflow --id=$id </dev/null 2>&1 | grep -i -E 'publishing|error' || true
done

echo "6/7 Restarting n8n so the webhook goes live"
docker compose restart n8n </dev/null >/dev/null 2>&1
wait_n8n
HOOK="$BASE/webhook/instagram"
code() { curl -s -o /dev/null -w '%{http_code}' "$@" 2>/dev/null || true; }
for _ in $(seq 1 45); do [ "$(code -X POST "$HOOK" -d '{}')" = "403" ] && break; sleep 2; done

echo "7/7 Self test over $BASE"
FAILS=0
check() { if [ "$2" = "$3" ]; then echo "    PASS  $1"; else echo "    FAIL  $1: expected $2, got $3"; FAILS=$((FAILS+1)); fi; }
ACC="selftest-unknown-account"
BODY='{"object":"instagram","entry":[{"id":"'$ACC'","time":1,"messaging":[{"sender":{"id":"selftest-lead"},"recipient":{"id":"'$ACC'"},"timestamp":1791000000000,"message":{"mid":"selftest-mid","text":"selftest"}}]}]}'
sig() { printf '%s' "$BODY" | openssl dgst -sha256 -hmac "$1" | sed 's/^.* //'; }
q "DELETE FROM ignored_events WHERE ig_account_id = '$ACC'" >/dev/null

check "Meta handshake with the right verify token is answered" "200:4815162342" \
  "$(curl -s -w ':%{http_code}' -G "$HOOK" --data-urlencode 'hub.mode=subscribe' --data-urlencode "hub.verify_token=$META_VERIFY_TOKEN" --data-urlencode 'hub.challenge=4815162342' 2>/dev/null | awk -F: '{print $2":"$1}')"
check "handshake with a wrong verify token is refused" 403 "$(code -G "$HOOK" --data-urlencode 'hub.mode=subscribe' --data-urlencode 'hub.verify_token=wrong' --data-urlencode 'hub.challenge=1')"
check "event without a signature is refused" 403 "$(code -X POST "$HOOK" -H 'Content-Type: application/json' -d "$BODY")"
check "event with a wrong signature is refused" 403 "$(code -X POST "$HOOK" -H 'Content-Type: application/json' -H "X-Hub-Signature-256: sha256=$(sig wrong-secret)" -d "$BODY")"
check "event signed with the App secret is accepted" 200 "$(code -X POST "$HOOK" -H 'Content-Type: application/json' -H "X-Hub-Signature-256: sha256=$(sig "$META_APP_SECRET")" -d "$BODY")"
check "event signed with the Instagram app secret is accepted" 200 "$(code -X POST "$HOOK" -H 'Content-Type: application/json' -H "X-Hub-Signature-256: sha256=$(sig "$INSTAGRAM_APP_SECRET")" -d "$BODY")"
N=0
for _ in $(seq 1 15); do N=$(q "SELECT count(*) FROM ignored_events WHERE ig_account_id = '$ACC' AND reason = 'unknown_account'"); [ "$N" = "2" ] && break; sleep 1; done
check "both accepted events reached the database (unknown account, so ignored)" 2 "$N"
q "DELETE FROM ignored_events WHERE ig_account_id = '$ACC'" >/dev/null
check "automatic replies are locked for every coach" 0 "$(q "SELECT count(*) FROM coaches WHERE NOT paused")"
check "no test data left behind" 0 "$(q "SELECT count(*) FROM ignored_events WHERE ig_account_id = '$ACC'")"
echo
if [ "$FAILS" = "0" ]; then echo "DONE: all 9 checks passed. Webhook address for Meta: $HOOK"
else echo "NOT DONE: $FAILS check(s) failed. Send this output to the developer."; exit 1; fi
}
main "$@" </dev/null
