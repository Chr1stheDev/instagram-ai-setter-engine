# Loom demo helpers. Usage: bash demo.sh handshake | badsig | db | tokens-prepare | tokens | tokens-run
cd "$(dirname "$0")"
set -a; . ./.env; set +a
URL=http://localhost:5678/webhook/instagram
PSQL="${PSQL:-docker compose exec -T postgres psql -U setter -d setter -P pager=off -c}"

case "$1" in
handshake)
  echo "Meta's verification request, correct verify token:"
  curl -s -w '   <- HTTP %{http_code}\n' "$URL?hub.mode=subscribe&hub.verify_token=$META_VERIFY_TOKEN&hub.challenge=123456"
  echo
  echo "Same request, wrong verify token:"
  curl -s -w '   <- HTTP %{http_code}\n' "$URL?hub.mode=subscribe&hub.verify_token=wrong_token&hub.challenge=123456"
  ;;
badsig)
  MARK="forged_$(date +%s)"
  BODY='{"object":"instagram","entry":[{"id":"17841400000000001","time":1759140000,"messaging":[{"sender":{"id":"12345678"},"recipient":{"id":"17841400000000001"},"timestamp":'$(date +%s)'000,"message":{"mid":"'$MARK'","text":"hey"}}]}]}'
  echo "Message with a forged signature:"
  curl -s -w '   <- HTTP %{http_code}\n' -X POST "$URL" -H 'Content-Type: application/json' \
    -H "X-Hub-Signature-256: sha256=$(printf '%064d' 0)" --data-binary "$BODY"
  echo
  echo "Same message with no signature at all:"
  curl -s -w '   <- HTTP %{http_code}\n' -X POST "$URL" -H 'Content-Type: application/json' --data-binary "$BODY"
  echo
  sleep 1
  echo "Rows stored for these requests: $($PSQL "SELECT count(*) FROM messages WHERE mid = '$MARK'" -At | tr -d '\r')"
  ;;
db)
  $PSQL "SELECT right(lead_id, 2) AS sender, message_count AS msgs, status, http_status AS http,
                left(replace(combined_text, chr(10), ' | '), 60) AS combined_text
           FROM batches ORDER BY created_at DESC LIMIT 5"
  $PSQL "SELECT right(lead_id, 2) AS sender, direction, origin, status, left(text, 40) AS text
           FROM messages WHERE lead_id = (SELECT lead_id FROM conversations
                                           WHERE human_active_until > now() ORDER BY lead_id DESC LIMIT 1)
          ORDER BY id"
  ;;
tokens-prepare)
  $PSQL "INSERT INTO coaches (ig_account_id, name, access_token, token_expires_at, token_refreshed_at, token_status) VALUES
    ('17841400000000011', 'Token due',     'IGAA_test_due',     now() + interval '3 days',  now() - interval '10 days', 'valid'),
    ('17841400000000012', 'Token fresh',   'IGAA_test_fresh',   now() + interval '30 days', now() - interval '10 days', 'valid'),
    ('17841400000000013', 'Token too new', 'IGAA_test_too_new', now() + interval '3 days',  now() - interval '1 hour',  'valid'),
    ('17841400000000014', 'Token expired', 'IGAA_test_expired', now() - interval '1 day',   now() - interval '59 days', 'valid')
    ON CONFLICT (ig_account_id) DO UPDATE SET access_token = EXCLUDED.access_token, token_expires_at = EXCLUDED.token_expires_at,
      token_refreshed_at = EXCLUDED.token_refreshed_at, token_status = EXCLUDED.token_status, token_error = NULL" > /dev/null
  bash "$0" tokens
  ;;
tokens-run)
  docker compose exec -T -e N8N_RUNNERS_BROKER_PORT=5690 n8n n8n execute --id=igTokenRefresh01 > /dev/null 2>&1
  bash "$0" tokens
  ;;
tokens)
  $PSQL "SELECT name, token_status AS status, left(access_token, 24) AS token,
                to_char(token_expires_at, 'YYYY-MM-DD') AS expires, to_char(token_refreshed_at, 'MM-DD HH24:MI') AS refreshed
           FROM coaches WHERE name LIKE 'Token%' ORDER BY ig_account_id"
  ;;
*)
  echo "Usage: bash demo.sh handshake | badsig | db | tokens-prepare | tokens | tokens-run"
  ;;
esac
