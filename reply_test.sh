#!/usr/bin/env bash
# reply_test.sh: sends ONE real reply from the test account demo.account through the dashboard API,
# to the lead who wrote to demo.account most recently (the reply window must still be open).
# Run from the Mac:  ssh setter 'bash -s' < reply_test.sh
# Prints no secret.
main() {
set -euo pipefail
DIR="${SETTER_DIR:-/opt/setter}"
BASE="${SETTER_BASE_URL:-https://setter.example.com}"
cd "$DIR"
set -a; . ./.env; set +a
q() { docker compose exec -T postgres psql -U setter -d setter -At -c "$1" </dev/null; }

ROW=$(q "SELECT c.coach_key || '|' || m.lead_id || '|' || to_char(m.sent_at AT TIME ZONE 'UTC', 'DD Mon HH24:MI') || '|' || left(replace(m.text, E'\n', ' '), 40)
           FROM coaches c JOIN messages m ON m.coach_id = c.id
          WHERE c.environment = 'test' AND c.bubble_coach_id = 'demo-test' AND m.direction = 'in'
          ORDER BY m.sent_at DESC LIMIT 1")
[ -n "$ROW" ] || { echo "NOT SENT: demo-test has no incoming message yet."; exit 1; }
CK=${ROW%%|*}; REST=${ROW#*|}; LEAD=${REST%%|*}; REST=${REST#*|}; WHEN=${REST%%|*}; LAST=${REST#*|}
echo "Last incoming message: $WHEN UTC from lead $LEAD: \"$LAST\""

TEXT="Test reply from the setter engine, sent at $(date -u '+%H:%M') UTC. Please ignore."
REQ="replytest-$(date +%s)"
echo "Sending through the API: \"$TEXT\""
OUT=$(curl -s -w '\n%{http_code}' -X POST "$BASE/webhook/api/v1/conversation/reply" \
  -H "Authorization: Bearer $SETTER_API_KEY" -H 'X-Coach-Id: demo-test' -H 'X-Coach-Env: test' -H "X-Coach-Key: $CK" \
  -H 'Content-Type: application/json' \
  -d "$(printf '{"lead_id":"%s","text":"%s","request_id":"%s"}' "$LEAD" "$TEXT" "$REQ")")
CODE=${OUT##*$'\n'}; BODY=${OUT%$'\n'*}
echo "HTTP $CODE"
echo "$BODY"
echo
if [ "$CODE" = "200" ]; then echo "SENT. Check the Instagram inbox of the lead's account: the text above should be there, sent by demo.account."
else echo "NOT SENT. Send this output to the developer."; exit 1; fi
}
main "$@" </dev/null
