#!/usr/bin/env bash
# connect_test_account.sh: connects the test Instagram account to the server with an access token
# from the Meta dashboard, so real messages can be tested before the Connect Instagram button exists.
#   bash connect_test_account.sh          asks for the token, connects, shows what arrived
#   bash connect_test_account.sh check    shows the current status again (no token needed)
# Nothing is shown while you paste. The token is never saved on the Mac.
set -euo pipefail
SSH_TARGET="${SETTER_SSH:-setter}"
MODE="${1:-connect}"
TOKEN=""
if [ "$MODE" != "check" ]; then
  MODE="connect"
  echo "Paste the access token when asked. Nothing appears while you paste. That is normal."
  echo
  read -r -s -p "Paste the access token of the test account, then press Enter: " TOKEN; echo
  echo
fi

IFS= read -r -d '' REMOTE <<'EOF' || true
set -euo pipefail
umask 077
cd "${SETTER_DIR:-/opt/setter}"
IG="${IG_GRAPH_URL:-https://graph.instagram.com/v25.0}"
COACH="demo-test"
IFS= read -r MODE || true
IFS= read -r TOKEN || true
TOKEN=$(printf '%s' "$TOKEN" | tr -d '[:space:]')
q() { docker compose exec -T postgres psql -U setter -d setter -At -v ON_ERROR_STOP=1 -c "$1" </dev/null; }
jget() { python3 -c 'import sys,json
try:
    d=json.load(sys.stdin)
    for k in sys.argv[1].split("."):
        d=d[int(k)] if isinstance(d,list) else d[k]
    print(",".join(d) if isinstance(d,list) else d)
except Exception:
    pass' "$1"; }
ig() { # ig METHOD PATH [extra curl config lines]; the token goes through stdin, never through the process list
  { printf 'url = "%s%s"\n' "$IG" "$2"; printf 'request = "%s"\n' "$1"; [ "$1" = "GET" ] && echo 'get'
    printf 'data-urlencode = "access_token=%s"\n' "$TOKEN"; shift 2; for l in "$@"; do printf '%s\n' "$l"; done
  } | curl -s -m 20 -K -; }

if [ "$MODE" = "connect" ]; then
  [ -n "$TOKEN" ] || { echo "NOT CONNECTED: the token was empty."; exit 1; }
  if printf '%s' "$TOKEN" | grep -q '[^A-Za-z0-9_.-]'; then
    echo "NOT CONNECTED: the token contains unexpected characters. Copy only the token itself, not the label in front of it."; exit 1; fi
  [ "${#TOKEN}" -ge 50 ] || { echo "NOT CONNECTED: the token is too short (${#TOKEN} characters). It was probably not copied completely."; exit 1; }

  echo "1/4 Asking Instagram which account this token belongs to"
  ME=$(ig GET "/me" 'data-urlencode = "fields=user_id,username"' || true)
  USER_ID=$(printf '%s' "$ME" | jget user_id); USERNAME=$(printf '%s' "$ME" | jget username)
  if [ -z "$USER_ID" ]; then
    echo "NOT CONNECTED: Instagram did not accept the token. Its answer: $(printf '%s' "$ME" | jget error.message)"; exit 1; fi
  printf '%s' "$USER_ID" | grep -q '^[0-9]\{5,25\}$' || { echo "NOT CONNECTED: unexpected account id from Instagram."; exit 1; }
  USERNAME=$(printf '%s' "$USERNAME" | tr -cd 'A-Za-z0-9._')
  echo "    account: $USERNAME (id $USER_ID)"

  OTHER=$(q "SELECT count(*) FROM coaches WHERE ig_account_id = '$USER_ID' AND NOT (environment = 'test' AND bubble_coach_id = '$COACH')")
  [ "$OTHER" = "0" ] || { echo "NOT CONNECTED: this Instagram account is already connected to another coach on the server."; exit 1; }

  echo "2/4 Asking Instagram to send this account's messages to our server"
  FIELDS="messages,message_echoes"
  SUB=$(ig POST "/me/subscribed_apps" "data-urlencode = \"subscribed_fields=$FIELDS\"" || true)
  if [ "$(printf '%s' "$SUB" | jget success)" != "True" ]; then
    FIRST=$(printf '%s' "$SUB" | jget error.message)
    FIELDS="messages"
    SUB=$(ig POST "/me/subscribed_apps" "data-urlencode = \"subscribed_fields=$FIELDS\"" || true)
    if [ "$(printf '%s' "$SUB" | jget success)" != "True" ]; then
      echo "NOT CONNECTED: Instagram refused the subscription. Its answer: $(printf '%s' "$SUB" | jget error.message)"; exit 1; fi
    echo "    note: message_echoes was refused ($FIRST), subscribed to messages only"
  fi
  echo "    subscribed to: $FIELDS"

  echo "3/4 Saving the test coach \"$COACH\" (test environment) on the server"
  docker compose exec -T postgres psql -q -U setter -d setter -v ON_ERROR_STOP=1 >/dev/null <<SQL
SELECT api_coach_register('test', '$COACH', 'Test account $USERNAME');
UPDATE coaches SET ig_account_id = '$USER_ID', ig_username = '$USERNAME', access_token = '$TOKEN',
       token_status = 'valid', token_error = NULL, token_refreshed_at = now(),
       token_expires_at = now() + interval '60 days',
       connection_status = 'connected', connected_at = coalesce(connected_at, now()), disconnected_at = NULL
 WHERE environment = 'test' AND bubble_coach_id = '$COACH';
SQL

  echo "4/4 Looking for messages that arrived before the account was connected"
  EARLY=$(q "SELECT count(*) FROM ignored_events WHERE ig_account_id = '$USER_ID' AND reason = 'unknown_account'")
  if [ "$EARLY" != "0" ]; then
    q "SELECT ig_ingest(event) FROM (SELECT event FROM ignored_events WHERE ig_account_id = '$USER_ID' AND reason = 'unknown_account' ORDER BY id) e" >/dev/null
    q "DELETE FROM ignored_events WHERE ig_account_id = '$USER_ID' AND reason = 'unknown_account'" >/dev/null
  fi
  echo "    found and stored: $EARLY"
  echo
  echo "CONNECTED."
fi

ROW=$(q "SELECT id || '|' || coalesce(ig_account_id,'') || '|' || coalesce(ig_username,'') || '|' || connection_status || '|' || paused FROM coaches WHERE environment = 'test' AND bubble_coach_id = '$COACH'")
[ -n "$ROW" ] || { echo "The test coach \"$COACH\" does not exist yet. Run this script without \"check\" first."; exit 1; }
CID=${ROW%%|*}
echo "Status of the test coach \"$COACH\":"
echo "  Instagram account:   $(printf '%s' "$ROW" | cut -d'|' -f3) (id $(printf '%s' "$ROW" | cut -d'|' -f2))"
echo "  connection:          $(printf '%s' "$ROW" | cut -d'|' -f4)"
echo "  automatic replies:   $([ "$(printf '%s' "$ROW" | cut -d'|' -f5)" = "true" ] && echo 'locked (nothing is sent)' || echo 'ON')"
if [ "$MODE" = "check" ]; then
  TOKEN=$(q "SELECT coalesce(access_token,'') FROM coaches WHERE id = $CID")
  NOW=$(ig GET "/me/subscribed_apps" || true)
  echo "  Instagram says subscribed to: $(printf '%s' "$NOW" | jget data.0.subscribed_fields)$(printf '%s' "$NOW" | jget error.message)"
fi
echo "  messages stored:     $(q "SELECT count(*) FROM messages WHERE coach_id = $CID")"
echo "  conversations:       $(q "SELECT count(*) FROM conversations WHERE coach_id = $CID")"
echo "Last messages (newest first):"
LAST=$(q "SELECT '  ' || to_char(sent_at AT TIME ZONE 'UTC', 'DD Mon HH24:MI') || ' UTC  ' || rpad(CASE origin WHEN 'lead' THEN 'lead' WHEN 'coach' THEN 'coach' ELSE 'ai' END, 6) || left(replace(text, E'\n', ' '), 60) FROM messages WHERE coach_id = $CID ORDER BY id DESC LIMIT 5")
[ -n "$LAST" ] && printf '%s\n' "$LAST" || echo "  (none yet)"
EOF

printf '%s\n%s\n' "$MODE" "$TOKEN" | ssh "$SSH_TARGET" "$REMOTE"
unset TOKEN
