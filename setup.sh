#!/usr/bin/env bash
# One command setup: starts the containers, loads the SQL, imports the Postgres
# credential and the 4 workflows into n8n, publishes them. Safe to run again.
set -euo pipefail
cd "$(dirname "$0")"
[ -f .env ] || { echo "Missing .env: run 'cp .env.example .env' and fill it in first."; exit 1; }
set -a; . ./.env; set +a

wait_n8n() {
  for _ in $(seq 1 90); do
    curl -s -o /dev/null -w '%{http_code}' http://localhost:5678/healthz 2>/dev/null | grep -q 200 && return 0
    sleep 2
  done
  echo "n8n did not start. Run: docker compose logs n8n"; exit 1
}

echo "1/5 Starting containers..."
docker compose up -d
echo "2/5 Waiting for n8n..."
wait_n8n

echo "3/5 Loading database schema..."
if ! OUT=$(docker compose exec -T postgres psql -q -U setter -d setter -v ON_ERROR_STOP=1 < sql/schema.sql 2>&1); then
  echo "$OUT"; echo "Schema failed to load."; exit 1
fi

echo "4/5 Importing the credential and the 4 workflows..."
TMP=n8n/.credentials.tmp.json
trap 'rm -f "$TMP"' EXIT
printf '[{"id":"igSetterPgCred01","name":"Setter Postgres","type":"postgres","data":{"host":"postgres","port":5432,"database":"setter","user":"setter","password":"%s","ssl":"disable","allowUnauthorizedCerts":false}}]' \
  "$POSTGRES_PASSWORD" > "$TMP"
docker compose exec -T n8n n8n import:credentials --input=/files/.credentials.tmp.json
for f in 2-send-subworkflow 4-mock-meta-api 3-token-refresh 1-intake; do
  docker compose exec -T n8n n8n import:workflow --input=/files/$f.json
done
# Sub-workflows must be published too, or n8n refuses to call them
for id in igSetterSend0001 igMockMetaApi001 igTokenRefresh01 igSetterIntake01; do
  docker compose exec -T n8n n8n publish:workflow --id=$id
done

echo "5/5 Restarting n8n so the workflows go live..."
docker compose restart n8n
wait_n8n
sleep 3
CODE=$(curl -s -o /dev/null -w '%{http_code}' "http://localhost:5678/webhook/instagram?hub.mode=subscribe&hub.verify_token=$META_VERIFY_TOKEN&hub.challenge=ok")
echo
if [ "$CODE" = "200" ]; then
  echo "DONE. Webhook live at: http://localhost:5678/webhook/instagram"
  echo "Next: ./tests/run_tests.sh"
else
  echo "Setup finished but the webhook answered $CODE instead of 200. Run: docker compose logs n8n"
  exit 1
fi
