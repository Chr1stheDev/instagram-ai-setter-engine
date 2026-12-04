# Silent Loom walkthrough: big captions + live commands. Press Enter to advance.
# Usage: bash tour.sh
cd "$(dirname "$0")"
set -a; . ./.env; set +a
Q="${Q:-docker compose exec -T postgres psql -U setter -d setter -Atq -c}"
REFRESH="${REFRESH_CMD:-docker compose exec -T -e N8N_RUNNERS_BROKER_PORT=5690 n8n n8n execute --id=igTokenRefresh01}"

cap()   { printf '\n'; for l in "$@"; do printf '\033[1;30;43m  %-76s\033[0m\n' "$l"; done; printf '\n'; }
scene() { clear; cap "$@"; }
next()  { read -r _; }

scene "AI SETTER INTAKE ON META'S INSTAGRAM WEBHOOKS" \
      "AI setter intake demo, by Kristi Çoma" \
      "" \
      "Runs locally in Docker: n8n 2.41.3 + Postgres 17, fake Meta secrets" \
      "Design: state and locking live in Postgres (atomic SQL functions)," \
      "n8n orchestrates. Parallel executions can never double send."
next

scene "THE 4 WORKFLOWS (shown in n8n)" \
      "1. Intake: handshake, signature, instant 200, ingest, debounce, recovery" \
      "2. Send: transport sub-workflow, the swap point for the Instagram API" \
      "3. Token refresh: daily at 03:00 UTC, plus a manual trigger" \
      "4. Mock Meta API: test only, simulates Meta's refresh endpoint"
next

scene "REQUIREMENT 1: VERIFICATION HANDSHAKE" \
      "GET with hub.mode=subscribe and the right verify token returns" \
      "hub.challenge as plain text with 200. Anything else: 403."
bash demo.sh handshake
next

scene "REQUIREMENT 2: SIGNATURE" \
      "X-Hub-Signature-256 = HMAC-SHA256 of the RAW body with the app secret," \
      "compared in constant time. Missing or invalid: 403, never stored."
bash demo.sh badsig
next

scene "REQUIREMENTS 3 TO 13: FULL TEST SCRIPT (41 checks, about 90 seconds)" \
      "Fast 200, coach lookup, storage, dedup, burst, parallel senders," \
      "echo pause, kill switch, sending, token refresh, emoji and é ë ij." \
      "During the 20 s wait window, n8n shows one execution per message."
./tests/run_tests.sh
next

scene "TEST ENDPOINT (webhook.site): exactly 5 calls from this run" \
      "Body in Instagram's Send API format: recipient.id + message.text," \
      "with the coach's token as Bearer. Only the URL changes for production." \
      "162 bytes = sender A's burst (3 texts). 89 bytes = A's second burst."
next

scene "DATABASE: every outbound call is logged" \
      "Sender 10 = A, 11 = B. Sender 12 = C, where the coach replied herself:" \
      "her reply is stored as outgoing, the lead's messages are not answered."
bash demo.sh db
next

scene "TOKEN REFRESH: 4 test coaches BEFORE the refresh"
bash demo.sh tokens-prepare
cap "Running the refresh workflow in n8n (Execute workflow)"
next
DONE=$($Q "SELECT token_refreshed_at > now() - interval '5 minutes' FROM coaches WHERE name = 'Token due'" | tr -d '\r')
[ "$DONE" = "t" ] || $REFRESH > /dev/null 2>&1

scene "TOKEN REFRESH: AFTER" \
      "Expiring in 3 days: new token, valid about 60 days." \
      "Fresh, or refreshed under 24 h ago: untouched (Meta's rule)." \
      "Already expired: flagged, the coach must reconnect in Bubble."
bash demo.sh tokens
next

scene "CORRECTED AFTER CHECKING META'S DOCUMENTATION (details in README)" \
      "1. The login code exchange returns an app-scoped user_id that does not" \
      "   match entry.id: store user_id from GET /me?fields=user_id instead." \
      "2. Echoes need the message_echoes subscription, not only messages." \
      "3. Echoes also arrive for the setter's own replies: they are matched to" \
      "   our sends, so only real coach replies pause the conversation." \
      "4. One POST can batch many events, and Meta retries for up to 36 h," \
      "   so every event is processed and dedup is permanent." \
      "" \
      "Also: restart-safe (recovery check every 30 s), failed sends are logged." \
      "Everything is in the zip: ./setup.sh, then ./tests/run_tests.sh"
next
clear
