#!/usr/bin/env bash
# seed_demo_data.sh: fills the TEST coach "selftest-coach" with three demo conversations,
# so the Bubble API calls can be set up and the screens can be built before real Instagram data exists.
#   ssh setter 'bash -s' < seed_demo_data.sh           create or refresh the demo data
#   ssh setter 'bash -s remove' < seed_demo_data.sh    remove it again
# Only touches the test coach "selftest-coach". Safe to run again.
main() {
set -euo pipefail
MODE="${1:-seed}"
DIR="${SETTER_DIR:-/opt/setter}"
BASE="${SETTER_BASE_URL:-https://setter.example.com}"
cd "$DIR"
set -a; . ./.env; set +a
psqlq() { docker compose exec -T postgres psql -q -U setter -d setter -v ON_ERROR_STOP=1 "$@"; }
q() { docker compose exec -T postgres psql -U setter -d setter -At -v ON_ERROR_STOP=1 -c "$1" </dev/null; }

CID=$(q "SELECT id FROM coaches WHERE environment = 'test' AND bubble_coach_id = 'selftest-coach'")
[ -n "$CID" ] || { echo "FAIL: the test coach selftest-coach does not exist."; exit 1; }

echo "1/3 Removing old demo data of the test coach"
psqlq >/dev/null <<SQL
DELETE FROM messages      WHERE coach_id = $CID AND lead_id LIKE 'demo-lead-%';
DELETE FROM conversations WHERE coach_id = $CID AND lead_id LIKE 'demo-lead-%';
DELETE FROM leads         WHERE coach_id = $CID AND lead_id LIKE 'demo-lead-%';
SQL
if [ "$MODE" = "remove" ]; then
  psqlq >/dev/null <<SQL
UPDATE coaches SET ig_account_id = NULL, ig_username = NULL, connected_at = NULL, connection_status = 'not_connected'
 WHERE id = $CID AND ig_account_id = 'demo-account-1';
SQL
  echo "DONE: demo data removed."; exit 0
fi

echo "2/3 Creating three demo conversations"
psqlq >/dev/null <<SQL
UPDATE coaches SET ig_account_id = 'demo-account-1', ig_username = 'demo.coach',
       connection_status = 'connected', connected_at = coalesce(connected_at, now())
 WHERE id = $CID AND (ig_account_id IS NULL OR ig_account_id = 'demo-account-1');

INSERT INTO leads (coach_id, lead_id, name, username, profile_pic_url, follower_count, follows_coach, coach_follows, profile_fetched_at) VALUES
  ($CID, 'demo-lead-1', 'Sanne de Vries', 'sanne.devries', 'https://placehold.co/96x96.png', 12800, true,  false, now()),
  ($CID, 'demo-lead-2', 'Tom Bakker',     'tom.bakker',    'https://placehold.co/96x96.png', 431,   false, false, now()),
  ($CID, 'demo-lead-3', 'Lisa Jansen',    'lisa.jansen',   'https://placehold.co/96x96.png', 2150,  true,  true,  now());

INSERT INTO conversations (coach_id, lead_id) VALUES ($CID, 'demo-lead-1'), ($CID, 'demo-lead-2'), ($CID, 'demo-lead-3');

-- oldest conversation first, so demo-lead-1 ends up on top of the list
INSERT INTO messages (coach_id, lead_id, direction, origin, sender_id, recipient_id, dedup_key, text, attachments, sent_at, status, via_dashboard) VALUES
  ($CID, 'demo-lead-3', 'in',  'lead',   'demo-lead-3', 'demo-account-1', 'demo-3-1', 'Hey, ik zag je reel over krachttraining. Doe je ook online coaching?', NULL, now() - interval '3 days 2 hours', 'logged', false),
  ($CID, 'demo-lead-3', 'out', 'coach',  'demo-account-1', 'demo-lead-3', 'demo-3-2', 'Ja zeker! Wat is je doel op dit moment?', NULL, now() - interval '3 days 1 hour', 'logged', true),
  ($CID, 'demo-lead-3', 'in',  'lead',   'demo-lead-3', 'demo-account-1', 'demo-3-3', 'Vooral fitter worden, ik laat het je weten', NULL, now() - interval '3 days', 'logged', false),

  ($CID, 'demo-lead-2', 'in',  'lead',   'demo-lead-2', 'demo-account-1', 'demo-2-1', 'Hi! How does your program work?', NULL, now() - interval '5 hours', 'logged', false),
  ($CID, 'demo-lead-2', 'out', 'setter', 'demo-account-1', 'demo-lead-2', 'demo-2-2', 'Hey Tom! It is a 12 month program with a training plan, nutrition guidance and weekly check-ins. What would you like to work on?', NULL, now() - interval '4 hours 58 minutes', 'logged', false),
  ($CID, 'demo-lead-2', 'in',  'lead',   'demo-lead-2', 'demo-account-1', 'demo-2-3', '[image]', '[{"type":"image","payload":{"url":"https://placehold.co/600x400.png"}}]'::jsonb, now() - interval '4 hours 50 minutes', 'logged', false),
  ($CID, 'demo-lead-2', 'out', 'coach',  'demo-account-1', 'demo-lead-2', 'demo-2-4', 'Nice progress Tom! Let us plan a call this week.', NULL, now() - interval '4 hours 30 minutes', 'logged', false),

  ($CID, 'demo-lead-1', 'in',  'lead',   'demo-lead-1', 'demo-account-1', 'demo-1-1', 'Hoi! Ik wil graag afvallen voor de zomer', NULL, now() - interval '40 minutes', 'logged', false),
  ($CID, 'demo-lead-1', 'out', 'setter', 'demo-account-1', 'demo-lead-1', 'demo-1-2', 'Hoi Sanne! Leuk dat je een berichtje stuurt. Hoeveel wil je ongeveer afvallen?', NULL, now() - interval '38 minutes', 'logged', false),
  ($CID, 'demo-lead-1', 'in',  'lead',   'demo-lead-1', 'demo-account-1', 'demo-1-3', 'Een kilo of 8. Wat kost het per maand?', NULL, now() - interval '12 minutes', 'logged', false),
  ($CID, 'demo-lead-1', 'in',  'lead',   'demo-lead-1', 'demo-account-1', 'demo-1-4', 'En kan ik ook in termijnen betalen?', NULL, now() - interval '11 minutes', 'logged', false);

-- demo-lead-1: unread, needs the coach (price question), starred
UPDATE conversations SET starred = true, needs_you = true, needs_you_reason = 'price', needs_you_at = now() - interval '11 minutes',
       ai_handling = false,
       last_read_message_id = (SELECT id FROM messages WHERE coach_id = $CID AND dedup_key = 'demo-1-2')
 WHERE coach_id = $CID AND lead_id = 'demo-lead-1';
-- demo-lead-2: read, AI handling
UPDATE conversations SET last_read_message_id = (SELECT max(id) FROM messages WHERE coach_id = $CID AND lead_id = 'demo-lead-2')
 WHERE coach_id = $CID AND lead_id = 'demo-lead-2';
-- demo-lead-3: read, closed (reply window is closed too, the last message is 3 days old)
UPDATE conversations SET status = 'closed', last_read_message_id = (SELECT max(id) FROM messages WHERE coach_id = $CID AND lead_id = 'demo-lead-3')
 WHERE coach_id = $CID AND lead_id = 'demo-lead-3';
SQL

echo "3/3 Checking through the live endpoints"
API="$BASE/webhook/api/v1"; K="Authorization: Bearer $SETTER_API_KEY"
CK=$(q "SELECT coach_key FROM coaches WHERE id = $CID")
H=(-H "$K" -H 'X-Coach-Id: selftest-coach' -H 'X-Coach-Env: test' -H "X-Coach-Key: $CK")
jget() { python3 -c 'import sys,json
try:
    d=json.load(sys.stdin)
    for k in sys.argv[1].split("."):
        d=d[int(k)] if isinstance(d,list) else d[k]
    print(len(d) if isinstance(d,list) else d)
except Exception:
    print("?")' "$1"; }
FAILS=0
check() { if [ "$2" = "$3" ]; then echo "    PASS  $1"; else echo "    FAIL  $1: expected $2, got $3"; FAILS=$((FAILS+1)); fi; }
LIST=$(curl -s "$API/conversations" "${H[@]}" || true)
check "the list shows 3 conversations"                 3              "$(printf '%s' "$LIST" | jget conversations)"
check "Sanne is on top"                                "demo-lead-1"  "$(printf '%s' "$LIST" | jget conversations.0.lead_id)"
check "Sanne has 2 unread messages"                    2              "$(printf '%s' "$LIST" | jget conversations.0.unread_count)"
check "1 unread conversation, 1 that needs the coach"  "1/1"          "$(printf '%s' "$LIST" | jget counts.unread)/$(printf '%s' "$LIST" | jget counts.needs_you)"
DET=$(curl -s "$API/conversation?lead_id=demo-lead-2" "${H[@]}" || true)
check "Tom's conversation has 4 messages"              4              "$(printf '%s' "$DET" | jget messages)"
check "Tom's reply window is open"                     True           "$(printf '%s' "$DET" | jget reply_window.open)"
DET3=$(curl -s "$API/conversation?lead_id=demo-lead-3" "${H[@]}" || true)
check "Lisa's reply window is closed"                  False          "$(printf '%s' "$DET3" | jget reply_window.open)"
check "connection shows the demo account"              "demo.coach"   "$(curl -s "$API/connection" "${H[@]}" | jget username)"
echo
if [ "$FAILS" = "0" ]; then echo "DONE: demo data is ready for the test coach selftest-coach."
else echo "NOT DONE: $FAILS check(s) failed. Send this output to the developer."; exit 1; fi
}
main "$@" </dev/null
