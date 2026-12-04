#!/usr/bin/env bash
# End-to-end tests for the AI Setter intake on Meta's Instagram webhooks.
# Run from the project folder: ./tests/run_tests.sh   (Linux and macOS, bash 3.2+)
set -u
cd "$(dirname "$0")/.."
[ -f .env ] && { set -a; . ./.env; set +a; }

URL="${TEST_WEBHOOK_URL:-http://localhost:5678/webhook/instagram}"
SECRET="${META_APP_SECRET:?META_APP_SECRET missing (set it in .env)}"
VERIFY="${META_VERIFY_TOKEN:?META_VERIFY_TOKEN missing (set it in .env)}"
PSQL="${PSQL:-docker compose exec -T postgres psql -U setter -d setter -Atq -c}"
REFRESH_CMD="${REFRESH_CMD:-docker compose exec -T -e N8N_RUNNERS_BROKER_PORT=5690 n8n n8n execute --id=igTokenRefresh01}"

COACH=17841400000000001          # active test coach (Instagram professional account id = entry.id)
PAUSED=17841400000000002         # paused test coach
UNKNOWN=17841499999999999        # not in the coaches table
RUN=$(date +%s)                  # unique per run: rerun any time without resetting the database
TS0=$(( RUN * 1000 ))            # Meta timestamps are in milliseconds
PASS=0; FAIL=0; SENDS_EXPECTED=0
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT; echo 0 > "$TMP/n"

green() { printf '\033[32m%s\033[0m\n' "$*"; }
red()   { printf '\033[31m%s\033[0m\n' "$*"; }
blue()  { printf '\n\033[1;34m== %s\033[0m\n' "$*"; }
check() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); green "  PASS  $1"
          else FAIL=$((FAIL+1)); red "  FAIL  $1 (got '$2', expected '$3')"; fi; }
sql()    { $PSQL "$1" | tr -d '\r'; }
md5hex() { if command -v md5sum >/dev/null 2>&1; then md5sum | cut -d' ' -f1; else md5 -q; fi; }
hmac()   { openssl dgst -sha256 -hmac "$SECRET" < "$1" | awk '{print $NF}'; }
ts()     { local n; n=$(( $(cat "$TMP/n") + 1 )); echo $n > "$TMP/n"; echo $(( TS0 + n * 1000 )); }  # file counter: works in subshells
lead()   { echo "9${RUN}$1"; }
fast()   { awk -v t="$(cut -d' ' -f2 <<<"$1")" 'BEGIN{print (t<1.0)?"yes":"no ("t"s)"}'; }
code()   { cut -d' ' -f1 <<<"$1"; }

# JSON string escape (quotes, backslashes, newlines); UTF-8 passes through untouched
jstr() { local s=$1; s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\n'/\\n}; printf '"%s"' "$s"; }
# Lead -> coach message event:  ev_in <lead> <text> [mid]
ev_in() {
  local mid=""; [ -n "${3:-}" ] && mid="\"mid\": $(jstr "$3"), "
  printf '{"sender": {"id": "%s"}, "recipient": {"id": "%s"}, "timestamp": %s, "message": {%s"text": %s}}' \
    "$1" "${ACC:-$COACH}" "$(ts)" "$mid" "$(jstr "$2")"
}
# Coach -> lead echo (sender and recipient swapped):  ev_echo <lead> <text> <mid>
ev_echo() {
  printf '{"sender": {"id": "%s"}, "recipient": {"id": "%s"}, "timestamp": %s, "message": {"mid": %s, "text": %s, "is_echo": true}}' \
    "${ACC:-$COACH}" "$1" "$(ts)" "$(jstr "$3")" "$(jstr "$2")"
}
# Full webhook body:  body <account_id> <event> [event...]
body() {
  local acc=$1; shift; local evs; evs=$(IFS=,; echo "$*")
  printf '{"object": "instagram", "entry": [{"id": "%s", "time": %s, "messaging": [%s]}]}' "$acc" "$RUN" "$evs"
}
# post <mode: valid|none|bad|tampered> <json>  -> "<http_code> <seconds>"
post() {
  local f="$TMP/b.$RANDOM$RANDOM"; printf '%s' "$2" > "$f"
  local args=(-s -o /dev/null -w '%{http_code} %{time_total}' -X POST -H 'Content-Type: application/json')
  case $1 in
    valid)    args+=(-H "X-Hub-Signature-256: sha256=$(hmac "$f")") ;;
    bad)      args+=(-H "X-Hub-Signature-256: sha256=$(printf '%064d' 0)") ;;
    tampered) args+=(-H "X-Hub-Signature-256: sha256=$(hmac "$f")"); printf '%s ' "$2" > "$f" ;;
  esac
  curl "${args[@]}" --data-binary @"$f" "$URL"
}
calls() { sql "SELECT count(*) FROM batches WHERE lead_id = '$1'"; }
# The 200 goes out BEFORE processing (as the brief requires), so database checks
# poll for up to 5 s instead of reading once.
eventually() { local got i=0; while :; do got=$(sql "$2"); [ "$got" = "$3" ] && break
               i=$((i+1)); [ $i -ge 25 ] && break; sleep 0.2; done; check "$1" "$got" "$3"; }
settle() { sleep 1.5; }   # before "exactly once" checks: lets any late duplicate land first
rows()  { sql "SELECT count(*) FROM messages WHERE lead_id = '$1'"; }

WAIT=$(sql "SELECT wait_seconds FROM coaches WHERE ig_account_id = '$COACH'")
HUMAN=$(sql "SELECT human_pause_minutes FROM coaches WHERE ig_account_id = '$COACH'")
echo "Run $RUN | webhook $URL | wait window ${WAIT}s | human pause ${HUMAN} min"

# ---------------------------------------------------------------- 1
blue "1. Verification handshake (GET)"
R=$(curl -s -w ' %{http_code}' "$URL?hub.mode=subscribe&hub.verify_token=$VERIFY&hub.challenge=ch$RUN")
check "correct verify token -> 200 with the challenge as plain text" "$R" "ch$RUN 200"
check "wrong verify token   -> 403" "$(curl -s -o /dev/null -w '%{http_code}' "$URL?hub.mode=subscribe&hub.verify_token=wrong&hub.challenge=1")" 403
check "wrong hub.mode       -> 403" "$(curl -s -o /dev/null -w '%{http_code}' "$URL?hub.mode=unsubscribe&hub.verify_token=$VERIFY&hub.challenge=1")" 403

# ---------------------------------------------------------------- 2
blue "2. Signature (X-Hub-Signature-256)"
L=$(lead 01)
check "missing signature     -> 403" "$(code "$(post none     "$(body $COACH "$(ev_in $L 'hi' "$RUN-s1")")")")" 403
check "invalid signature     -> 403" "$(code "$(post bad      "$(body $COACH "$(ev_in $L 'hi' "$RUN-s2")")")")" 403
check "body changed after signing -> 403" "$(code "$(post tampered "$(body $COACH "$(ev_in $L 'hi' "$RUN-s3")")")")" 403
settle; check "rejected requests are never stored" "$(rows $L)" 0

# ---------------------------------------------------------------- 3
blue "3. Unknown account id is logged and ignored"
L=$(lead 02)
check "unknown entry.id -> 200 (Meta must not retry)" "$(code "$(post valid "$(body $UNKNOWN "$(ACC=$UNKNOWN ev_in $L 'hallo' "$RUN-u1")")")")" 200
eventually "logged in ignored_events" "SELECT count(*) FROM ignored_events WHERE reason = 'unknown_account' AND event->>'sender_id' = '$L'" 1
check "no message stored" "$(rows $L)" 0

# ---------------------------------------------------------------- 4
blue "4. Duplicates"
L=$(lead 03)
EV=$(ev_in $L 'hey' "$RUN-m_001")
R1=$(post valid "$(body $COACH "$EV")"); R2=$(post valid "$(body $COACH "$EV")")
check "same mid twice: both answered 200" "$(code "$R1") $(code "$R2")" "200 200"
settle; check "same mid twice: stored once" "$(rows $L)" 1
check "response under 1 second" "$(fast "$R1")" yes
SENDS_EXPECTED=$((SENDS_EXPECTED+1))

L=$(lead 04)
EV=$(ev_in $L 'geen mid')                  # no mid: same sender + text + timestamp = retry
post valid "$(body $COACH "$EV")" >/dev/null; post valid "$(body $COACH "$EV")" >/dev/null
settle; check "no mid, same sender + text + timestamp: stored once" "$(rows $L)" 1
post valid "$(body $COACH "$(ev_in $L 'geen mid')")" >/dev/null     # same text, new timestamp
eventually "no mid, same text but a new timestamp: stored (a real new message)" "SELECT count(*) FROM messages WHERE lead_id = '$L'" 2
SENDS_EXPECTED=$((SENDS_EXPECTED+1))

# ---------------------------------------------------------------- 5
blue "5. Kill switch (coach $PAUSED is paused)"
L=$(lead 05)
P1=$(post valid "$(body $PAUSED "$(ACC=$PAUSED ev_in $L 'hallo' "$RUN-p1")")")
P2=$(post valid "$(body $PAUSED "$(ACC=$PAUSED ev_in $L 'nog iets' "$RUN-p2")")")
check "paused coach: answered 200" "$(code "$P1") $(code "$P2")" "200 200"
eventually "paused coach: messages stored" "SELECT count(*) FROM messages WHERE lead_id = '$L' AND status = 'skipped_paused'" 2

# ---------------------------------------------------------------- 6
blue "6. Burst from two senders in parallel + coach replying herself"
A=$(lead 10); B=$(lead 11); C=$(lead 12)
A1='hey'
A2=$'Ik wil graag afvallen 💪\nKun je me helpen?'
A3='Groetjes, Zoë uit IJmuiden 😊 (café, één, ijs)'
B1='hallo'; B2='Wat kost coaching? 🤔'; B3='Dank je wel, Loïs ✨'
# Bodies are built first (unique timestamps), then each round is sent in parallel
BA1=$(body $COACH "$(ev_in $A "$A1" "$RUN-a1")"); BB1=$(body $COACH "$(ev_in $B "$B1" "$RUN-b1")")
BC1=$(body $COACH "$(ev_in $C 'Hoi, ik heb een vraag' "$RUN-c1")")
T0=$(date +%s)
post valid "$BA1" > "$TMP/t1" & post valid "$BB1" > /dev/null & post valid "$BC1" > /dev/null & wait
sleep 3
BA2=$(body $COACH "$(ev_in $A "$A2" "$RUN-a2")"); BB2=$(body $COACH "$(ev_in $B "$B2" "$RUN-b2")")
BCE=$(body $COACH "$(ev_echo $C 'Hoi! Ik neem het even over 🙂' "$RUN-c-echo")")
post valid "$BA2" > "$TMP/t2" & post valid "$BB2" > /dev/null & post valid "$BCE" > /dev/null & wait
sleep 3
BA3=$(body $COACH "$(ev_in $A "$A3" "$RUN-a3")"); BB3=$(body $COACH "$(ev_in $B "$B3" "$RUN-b3")")
BC2=$(body $COACH "$(ev_in $C 'Oké, top!' "$RUN-c2")")
post valid "$BA3" > "$TMP/t3" & post valid "$BB3" > /dev/null & post valid "$BC2" > /dev/null & wait
echo "  9 events sent in $(( $(date +%s) - T0 ))s. Waiting ${WAIT}s window + 8s margin..."
check "burst responses under 1 second" "$(fast "$(cat "$TMP/t1")") $(fast "$(cat "$TMP/t2")") $(fast "$(cat "$TMP/t3")")" "yes yes yes"
eventually "coach echo stored as outgoing, from the coach" \
      "SELECT direction || ':' || origin FROM messages WHERE mid = '$RUN-c-echo'" "out:coach"
eventually "conversation marked human active for ${HUMAN} minutes" \
      "SELECT human_active_until > now() + make_interval(mins => $HUMAN - 1) FROM conversations WHERE lead_id = '$C'" t
sleep $((WAIT + 8))

EXP_A=$(printf '%s\n%s\n%s' "$A1" "$A2" "$A3" | md5hex)
EXP_B=$(printf '%s\n%s\n%s' "$B1" "$B2" "$B3" | md5hex)
check "sender A: exactly ONE outbound call" "$(calls $A)" 1
check "sender A: 3 texts, correct order, UTF-8 intact" "$(sql "SELECT message_count || ' ' || md5(combined_text) FROM batches WHERE lead_id = '$A'")" "3 $EXP_A"
check "sender A: call delivered (HTTP 2xx)" "$(sql "SELECT status FROM batches WHERE lead_id = '$A'")" sent
check "sender B: exactly ONE outbound call" "$(calls $B)" 1
check "sender B: 3 texts, correct order, UTF-8 intact" "$(sql "SELECT message_count || ' ' || md5(combined_text) FROM batches WHERE lead_id = '$B'")" "3 $EXP_B"
check "echo pause: zero calls for sender C" "$(calls $C)" 0
check "echo pause: C's messages kept, not answered" "$(sql "SELECT string_agg(status, ',' ORDER BY id) FROM messages WHERE lead_id = '$C' AND direction = 'in'")" "skipped_human,skipped_human"
SENDS_EXPECTED=$((SENDS_EXPECTED+2))

# ---------------------------------------------------------------- 7
blue "7. Setter's own echo does NOT pause; second burst in ONE batched webhook"
post valid "$(body $COACH "$(ev_echo $A "$(printf '%s\n%s\n%s' "$A1" "$A2" "$A3")" "$RUN-a-setter-echo")")" > /dev/null
eventually "echo of our own reply recognised as the setter's" "SELECT origin FROM messages WHERE mid = '$RUN-a-setter-echo'" setter
check "no human pause for A" "$(sql "SELECT coalesce(human_active_until::text, 'none') FROM conversations WHERE lead_id = '$A'")" none
A4='Nog één vraag'; A5='Is het online?'
post valid "$(body $COACH "$(ev_in $A "$A4" "$RUN-a4")" "$(ev_in $A "$A5" "$RUN-a5")")" > /dev/null
eventually "one webhook with 2 events: both stored" "SELECT count(*) FROM messages WHERE mid IN ('$RUN-a4', '$RUN-a5')" 2
echo "  Waiting ${WAIT}s window + 8s margin..."
sleep $((WAIT + 8))
EXP_A2=$(printf '%s\n%s' "$A4" "$A5" | md5hex)
check "sender A: exactly TWO calls in total" "$(calls $A)" 2
check "second call holds only the 2 new texts" \
      "$(sql "SELECT message_count || ' ' || md5(combined_text) FROM batches WHERE lead_id = '$A' ORDER BY created_at DESC LIMIT 1")" "2 $EXP_A2"
SENDS_EXPECTED=$((SENDS_EXPECTED+1))

# ---------------------------------------------------------------- 8
blue "8. Token refresh workflow"
sql "INSERT INTO coaches (ig_account_id, name, access_token, token_expires_at, token_refreshed_at, token_status) VALUES
  ('17841400000000011', 'Token due',      'IGAA_test_due',     now() + interval '3 days',  now() - interval '10 days', 'valid'),
  ('17841400000000012', 'Token fresh',    'IGAA_test_fresh',   now() + interval '30 days', now() - interval '10 days', 'valid'),
  ('17841400000000013', 'Token too new',  'IGAA_test_too_new', now() + interval '3 days',  now() - interval '1 hour',  'valid'),
  ('17841400000000014', 'Token expired',  'IGAA_test_expired', now() - interval '1 day',   now() - interval '59 days', 'valid')
  ON CONFLICT (ig_account_id) DO UPDATE SET access_token = EXCLUDED.access_token, token_expires_at = EXCLUDED.token_expires_at,
    token_refreshed_at = EXCLUDED.token_refreshed_at, token_status = EXCLUDED.token_status, token_error = NULL" > /dev/null
echo "  Running the refresh workflow..."
$REFRESH_CMD > "$TMP/refresh.log" 2>&1 || { red "  Could not run the workflow from the command line:"; tail -5 "$TMP/refresh.log"; }
tok() { sql "SELECT $2 FROM coaches WHERE ig_account_id = '$1'"; }
check "expiring within 7 days: refreshed with a new token" "$(tok 17841400000000011 "(access_token LIKE 'IGAA_mock_%')::text || ' ' || token_status")" "true valid"
check "expiring within 7 days: new expiry about 60 days out" "$(tok 17841400000000011 "(token_expires_at > now() + interval '59 days')::text")" true
check "expiring in 30 days: left alone" "$(tok 17841400000000012 access_token)" IGAA_test_fresh
check "less than 24 h old: left alone (Meta's rule)" "$(tok 17841400000000013 access_token)" IGAA_test_too_new
check "already expired: flagged for reconnect" "$(tok 17841400000000014 token_status)" expired

# ---------------------------------------------------------------- 9
blue "9. Totals"
check "duplicate-mid sender: one call, one message" "$(sql "SELECT count(*) || ':' || max(message_count) FROM batches WHERE lead_id = '$(lead 03)'")" "1:1"
check "no-mid sender: one call, two messages" "$(sql "SELECT count(*) || ':' || max(message_count) FROM batches WHERE lead_id = '$(lead 04)'")" "1:2"
check "paused coach: zero calls" "$(calls "$(lead 05)")" 0
check "total outbound calls this run" "$(sql "SELECT count(*) FROM batches WHERE lead_id LIKE '9$RUN%'")" "$SENDS_EXPECTED"

echo
echo "The test endpoint should show exactly $SENDS_EXPECTED new POST requests from this run."
if [ "$FAIL" -eq 0 ]; then green "ALL $PASS CHECKS PASSED"; else red "$FAIL FAILED, $PASS PASSED"; exit 1; fi
