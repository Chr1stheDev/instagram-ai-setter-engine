# Instagram AI Setter Engine (n8n + Postgres)

The engine behind an AI appointment setter for online coaches: it receives a coach's Instagram DMs straight from Meta's webhooks, stores every message exactly once, groups a burst of messages into one reply, steps back when the coach answers herself, keeps each coach's access token alive, and serves the conversation data to a dashboard through a small API.

Design rule: **state and concurrency live in Postgres, n8n only orchestrates.** Every data step is one atomic SQL function, so parallel executions cannot corrupt state or send twice.

```mermaid
flowchart TD
    A["Instagram DM from a lead"] --> B["Meta webhook"]
    B --> C["n8n intake workflow"]
    C --> D[("Postgres: store once, group the burst, claim once")]
    D --> E["n8n send workflow"]
    E --> F["Instagram Send API"]
    D --> G["Dashboard API"]
    G --> H["Coach dashboard"]
    H -- "coach replies herself" --> D
```

![Demo: the database test with Postgres only](docs/demo.gif)

*Real output of `./tests/sql_smoke.sh`. Postgres only, no n8n or Docker needed.*

This is a portfolio mirror of a real client project (the engine for a coaching SaaS dashboard built in Bubble). All secrets, app ids, domains, server addresses and account names are removed. Every coach, lead and token in the repository is test data.

## Scope

This repository is the first milestone of the product: the messaging engine. **It does not write replies with AI.** The AI reply writer was planned for the next milestone and is not part of this code.

| Built here | Planned for later milestones, not in this repository |
|---|---|
| Webhook intake with signature check | AI reply writer in the coach's voice |
| Every message stored exactly once | Lead qualification |
| Burst grouping, one claim per burst | Calendar booking |
| Pause when the coach answers herself, kill switch per coach | Comment and story triggers |
| Token refresh | |
| Dashboard API, including replies sent from the dashboard | |

In the local demo the outgoing reply is a placeholder that repeats the lead's text, so the whole path can be tested end to end. On the server a database lock blocks every automatic reply.

## What is in the repository

| Part | Where | What it is |
|---|---|---|
| Local intake demo | `docker-compose.yml`, `setup.sh`, `n8n/`, `sql/schema.sql`, `tests/run_tests.sh` | Runs on your own computer with Docker. Webhook intake, dedup, burst handling, coach echo pause, token refresh, against a mock Meta API. 41 automatic checks. |
| Production engine | `server/`, `install_*.sh`, `sql/002` to `sql/006`, `SERVER.md` | What ran on the client's server: Caddy for HTTPS, the hardened compose file, the live intake with a safety lock, and the dashboard API. Each installer is safe to run again and checks its own result. |
| Dashboard API contract | `BUBBLE-API.md` | The endpoints the dashboard screens call: register, connection state, conversations list, conversation detail, update, reply. |
| Database-only test | `tests/sql_smoke.sh` | Checks the core SQL logic with Postgres alone. No n8n or Docker needed. |

## Run it (about 3 minutes)

Requirements: Docker Desktop and a free https://webhook.site URL.

```bash
cp .env.example .env        # fill in the values (OUTBOUND_URL = your webhook.site URL)
./setup.sh                  # starts Postgres + n8n, loads SQL, imports and publishes the 4 workflows
./tests/run_tests.sh        # 41 automatic checks, prints PASS/FAIL
```

Open n8n at http://localhost:5678 (create the owner account on first visit).

## Files

| File | What it is |
|---|---|
| `n8n/1-intake.json` | Main workflow: handshake, signature, instant 200, ingest, debounce, recovery |
| `n8n/2-send-subworkflow.json` | Transport sub-workflow (the swap point for the Instagram API) |
| `n8n/3-token-refresh.json` | Daily token refresh workflow (plus a manual "Run now" trigger) |
| `n8n/4-mock-meta-api.json` | Test only: simulates Meta's `refresh_access_token` endpoint |
| `sql/schema.sql` | Tables and the 6 SQL functions (idempotent, safe to rerun) |
| `tests/run_tests.sh` | End to end test of every requirement |
| `setup.sh`, `docker-compose.yml` | One command setup, Postgres 17 + n8n 2.41.3 (pinned) |

## How it works

Design rule: **state and concurrency live in Postgres, n8n orchestrates.** Every data step is one atomic SQL function, so parallel executions cannot corrupt state or double send.

```
GET  /webhook/instagram   hub.mode=subscribe + verify token (constant time) -> hub.challenge as text/plain, else 403
POST /webhook/instagram
  -> HMAC-SHA256 of the RAW body with the app secret vs X-Hub-Signature-256 (constant time) -> 403 if missing/invalid
  -> 200 "EVENT_RECEIVED" immediately; everything below runs after the response
  -> split every entry[] and messaging[] event (Meta batches them)
  -> ig_ingest()   coach lookup, dedup, echo handling, store      (one transaction per event)
  -> wait window   per coach, default 20 s
  -> ig_claim()    only the NEWEST pending message claims the whole burst
  -> "AI Setter Send" sub-workflow -> POST to OUTBOUND_URL (one call per burst)
  -> ig_finish()   logs the call: sent / failed, HTTP status, returned message_id
Every 30 s: ig_stale() -> ig_claim()   (recovery after an n8n restart)
Daily 03:00 UTC: ig_tokens_due() -> refresh endpoint -> ig_token_result()
```

**Coach lookup.** `entry.id` is matched against `coaches.ig_account_id`. Unknown ids are answered 200 (so Meta does not retry) and logged in `ignored_events`.

**Storage.** `messages` holds coach, lead, sender, recipient, mid, text, Meta's timestamp, direction (`in`/`out`) and origin (`lead`/`coach`/`setter`). Attachment-only messages are stored with a readable marker such as `[image]` plus the raw attachments.

**Duplicates.** Unique index on `(coach_id, dedup_key)`, where the key is the `mid`, or when `mid` is missing a hash of sender id, text and timestamp. Permanent, because Meta retries failed deliveries for up to 36 hours.

**Burst.** Each stored message waits the window, then calls `ig_claim`. If a newer pending message exists in the conversation, that execution exits; the newest one claims every pending message in arrival order and sends one call with all texts. A second burst right after a send becomes exactly one new call with only the new texts.

**Advisory lock.** `pg_advisory_xact_lock(hash(coach, lead))` inside `ig_ingest` and `ig_claim`. It is transaction scoped: acquired at the start of the SQL call and released automatically at commit, so it can never leak on n8n's pooled connections, and it only serializes one conversation. Different senders run fully in parallel.

**Echo (coach replies herself).** `is_echo: true` is stored as outgoing with origin `coach`, nothing is replied, pending messages of that lead are marked `skipped_human`, and `conversations.human_active_until` is set to now + `human_pause_minutes` (default 60, per coach). Lead messages during that period are stored, never answered. Each new coach reply extends the pause.

**Our own echo.** Meta also sends an echo for every reply our setter sends through the API. Without handling this, the setter would pause itself after every reply. The echo is matched to our batch by the `message_id` the Send API returned, or by recipient and text when the echo arrives before the API response. Those are stored with origin `setter` and do not pause anything.

**Kill switch.** `coaches.paused = true`: messages are stored as `skipped_paused`, nothing is sent, also if the coach is paused during a wait window.

**Sending.** The main workflow calls the "AI Setter Send" sub-workflow, which POSTs the Instagram Send API body (`recipient.id` + `message.text`) to `OUTBOUND_URL`. For production only the URL changes to `https://graph.instagram.com/v25.0/{ig_account_id}/messages` with the coach's token as Bearer.

**Token refresh.** Daily, `ig_tokens_due()` marks expired tokens as `expired` (the coach must reconnect; Meta cannot refresh them) and returns tokens that expire within 7 days and are at least 24 hours old (Meta refuses younger ones). Each is refreshed via `TOKEN_REFRESH_URL` with `grant_type=ig_refresh_token`; the new token and `expires_in` are saved, failures are stored as `refresh_failed` with the error.

**Restart safety.** Short waits live in n8n's memory. If n8n restarts during a window, `ig_stale()` finds the conversation within 30 s and the same claim logic sends it, exactly once. Tested by killing n8n mid-window.

**Failed call.** The HTTP node uses its error output: the batch is logged as `failed` with the error; nothing crashes.

## What I corrected or added after checking Meta's documentation

Checked against Meta's current Instagram Platform docs (Instagram API with Instagram Login, webhooks, Business Login, messaging) in September 2026.

1. **The sample payload is correct.** `object`, `entry[].id` (the coach's Instagram professional account id), and `messaging[]` with `sender`, `recipient`, `timestamp` (milliseconds) and `message.mid`/`text` match the current format.
2. **Which account id to store.** The token exchange at connect time returns an app-scoped `user_id` that does NOT match `entry.id`. Store the `user_id` from `GET /me?fields=user_id,username`, which Meta documents as the id used in webhooks.
3. **Echoes need their own subscription.** For Instagram Login apps, `message_echoes` is a separate webhook field. Subscribe to `messages` and `message_echoes`, both in the App Dashboard and per coach via `POST /me/subscribed_apps`.
4. **Echoes include our own replies** (see "Our own echo" above).
5. **One POST can hold many events.** Meta batches up to 1000 updates across entries and messaging items, so every item is processed, not just `entry[0].messaging[0]`.
6. **`entry.time` is inconsistent** across Meta's own examples (seconds in some, milliseconds in others), so nothing depends on it. `messaging.timestamp` is used; a value in seconds is detected and converted.
7. **Not every event is a text message.** Reads, reactions, postbacks and edits arrive without a `message` object and are skipped. Messages can be attachment-only, deleted (`is_deleted`), or self-tests (`is_self`); attachments are stored with a marker, deleted and self messages are logged in `ignored_events`.
8. **Which secret signs the webhook.** Instagram Login apps show both a Meta app secret and an Instagram app secret, and reports differ on which one signs deliveries. The verifier accepts `META_APP_SECRET` and, if set, `INSTAGRAM_APP_SECRET`; confirm on the first real delivery and drop the unused one.
9. **Sending limits.** Replies are only allowed within 24 hours of the lead's last message, and text is limited to 1000 bytes per message, so the writer must split long replies.
10. **Before accounts you don't own work:** a Business type app set to Live, Business Verification, Advanced Access through App Review for `instagram_business_basic` and `instagram_business_manage_messages`, and an HTTPS callback with a valid certificate.

## Tests (`./tests/run_tests.sh`)

Unique ids per run, so it can be rerun at any time. Takes about 90 seconds.

1. Handshake: correct token returns the challenge as plain text; wrong token or mode: 403
2. Signature: missing, invalid, or body changed after signing: 403, nothing stored
3. Unknown account: 200, logged in `ignored_events`, nothing stored
4. Duplicates: same mid twice stored once; no mid + same sender, text, timestamp stored once; same text with a new timestamp stored; response under 1 s
5. Kill switch: paused coach stores, never sends
6. Burst: 3 messages within 10 s from two senders at the same time: one call each, texts in order, UTF-8 (emoji, é, ë, ij) byte-exact; a third sender gets a coach echo mid-burst: zero calls, pause set for 60 minutes
7. Our own echo does not pause; a second burst delivered as ONE webhook with 2 events: exactly one more call with only the new texts
8. Token refresh: due token refreshed (~60 days), fresh token untouched, token under 24 h untouched, expired token flagged
9. Totals: exactly 5 outbound calls per run, which webhook.site must show

## Useful queries

```bash
docker compose exec postgres psql -U setter -d setter
```
```sql
SELECT id, lead_id, direction, origin, status, left(text, 40) FROM messages ORDER BY id DESC LIMIT 20;
SELECT lead_id, message_count, status, http_status, created_at FROM batches ORDER BY created_at DESC LIMIT 10;
SELECT lead_id, human_active_until FROM conversations WHERE human_active_until > now();
SELECT name, token_status, token_expires_at, token_refreshed_at FROM coaches ORDER BY id;
UPDATE coaches SET paused = true WHERE ig_account_id = '17841400000000001';   -- kill switch
```

## Database-only test

```bash
PGHOST=127.0.0.1 PGUSER=postgres PGPASSWORD=your_password ./tests/sql_smoke.sh
```

Creates a scratch database, loads `sql/schema.sql` and checks: unknown account, duplicate delivery, burst claim (only the newest message claims, in order, once), coach echo pause, and the kill switch.

## The production engine

`SERVER.md` documents the server setup (firewall, SSH hardening, HTTPS, secrets, operations). The installers are run from a laptop over SSH, in this order:

```bash
ssh setter 'bash -s' < install_api.sh            # dashboard API: first endpoints, API key, credential
META_APP_ID=... INSTAGRAM_APP_ID=... bash save_meta_secrets.sh   # asks for the two Meta secrets, stores them on the server only
ssh setter 'bash -s' < install_intake.sh         # live webhook intake, with the no-automatic-replies lock
ssh setter 'bash -s' < install_endpoints_2.sh    # conversation detail and update endpoints
bash connect_test_account.sh                     # connects a test Instagram account
ssh setter 'bash -s' < install_reply.sh          # reply endpoint: dashboard to Instagram, with a self test
```

`setter` is an SSH alias for your own server. The API logic lives in Postgres functions (`api_...` in `sql/002` to `sql/006`); the n8n workflow in `server/n8n/5-api.json` only checks the app key, calls `api_call` and returns its answer.

## Next steps for production

HTTPS callback URL, the Instagram API URL in the send sub-workflow, tokens encrypted at rest, n8n queue mode with Redis workers as coaches grow, retry with backoff for failed batches, and splitting replies above 1000 bytes.
