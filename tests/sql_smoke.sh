#!/usr/bin/env bash
# sql_smoke.sh: checks the core database logic (store, dedup, burst claim, coach echo pause, kill switch)
# with Postgres only. No n8n and no Docker needed. It creates and drops its own scratch database.
#
#   PGHOST=127.0.0.1 PGUSER=postgres PGPASSWORD=... ./tests/sql_smoke.sh
#
# Uses the standard PG* environment variables for the connection.
set -euo pipefail
cd "$(dirname "$0")/.."
DB="setter_smoke_$$"
psql -q -d postgres -c "CREATE DATABASE $DB"
trap 'psql -q -d postgres -c "DROP DATABASE IF EXISTS $DB"' EXIT
psql -q -d "$DB" -v ON_ERROR_STOP=1 -f sql/schema.sql >/dev/null 2>&1
psql -q -d "$DB" -v ON_ERROR_STOP=1 2>&1 <<'SQL' | sed -e 's/^psql:<stdin>:[0-9]*: //' -e 's/^NOTICE:  //'
DO $$
DECLARE
  coach  text := '17841400000000001';   -- active test coach from schema.sql
  paused text := '17841400000000002';   -- paused test coach from schema.sql
  r jsonb; pk1 bigint; pk2 bigint; pk3 bigint; n int;
  ts bigint := (extract(epoch from now()) * 1000)::bigint;
BEGIN
  -- 1. unknown account: answered, logged, nothing stored
  r := ig_ingest(jsonb_build_object('ig_account_id','999','sender_id','L1','recipient_id','999','mid','m0','timestamp_ms',ts,'text','hi'));
  ASSERT r->>'status' = 'unknown_account', 'unknown account: ' || r::text;

  RAISE NOTICE 'ok 1  unknown account is answered and nothing is stored';

  -- 2. a burst of three messages from one lead
  r := ig_ingest(jsonb_build_object('ig_account_id',coach,'sender_id','L1','recipient_id',coach,'mid','m1','timestamp_ms',ts,'text','Hi'));
  ASSERT r->>'status' = 'stored', 'first message: ' || r::text;  pk1 := (r->>'message_pk')::bigint;
  r := ig_ingest(jsonb_build_object('ig_account_id',coach,'sender_id','L1','recipient_id',coach,'mid','m2','timestamp_ms',ts+1000,'text','are you there?'));
  pk2 := (r->>'message_pk')::bigint;
  r := ig_ingest(jsonb_build_object('ig_account_id',coach,'sender_id','L1','recipient_id',coach,'mid','m3','timestamp_ms',ts+2000,'text','I want to start'));
  pk3 := (r->>'message_pk')::bigint;

  -- 3. Meta retries a delivery: the same mid is stored once
  r := ig_ingest(jsonb_build_object('ig_account_id',coach,'sender_id','L1','recipient_id',coach,'mid','m2','timestamp_ms',ts+1000,'text','are you there?'));
  SELECT count(*) INTO n FROM messages WHERE lead_id = 'L1';
  ASSERT n = 3, 'duplicate must not be stored, rows: ' || n;

  RAISE NOTICE 'ok 2  a retried delivery (same message id) is stored once';

  -- 4. only the newest message claims the whole burst, in order, exactly once
  r := ig_claim(pk1);  ASSERT r->>'action' = 'superseded', 'older message must not claim: ' || r::text;
  r := ig_claim(pk3);  ASSERT r->>'action' = 'send', 'newest message must claim: ' || r::text;
  ASSERT (r->>'message_count')::int = 3, 'burst size: ' || r::text;
  ASSERT r->'messages' = '["Hi","are you there?","I want to start"]'::jsonb, 'order: ' || r::text;
  PERFORM ig_finish((r->>'batch_id')::uuid, true, 200, 'sent-mid-1', NULL);
  r := ig_claim(pk3);  ASSERT r->>'action' = 'already_claimed', 'second claim: ' || r::text;
  r := ig_claim(pk2);  ASSERT r->>'action' = 'already_claimed', 'late claim: ' || r::text;

  RAISE NOTICE 'ok 3  a burst of 3 messages becomes one reply, claimed once, in order';

  -- 5. the coach answers a lead herself: pending messages are skipped and the setter pauses
  r := ig_ingest(jsonb_build_object('ig_account_id',coach,'sender_id','L2','recipient_id',coach,'mid','m4','timestamp_ms',ts,'text','Price?'));
  pk1 := (r->>'message_pk')::bigint;
  r := ig_ingest(jsonb_build_object('ig_account_id',coach,'sender_id',coach,'recipient_id','L2','mid','m5','timestamp_ms',ts+500,'text','Hey, coach here','is_echo',true));
  ASSERT r->>'status' = 'echo_coach', 'coach echo: ' || r::text;
  r := ig_claim(pk1);  ASSERT r->>'action' IN ('already_claimed','human_active'), 'no reply after the coach answered: ' || r::text;
  r := ig_ingest(jsonb_build_object('ig_account_id',coach,'sender_id','L2','recipient_id',coach,'mid','m6','timestamp_ms',ts+900,'text','Thanks'));
  ASSERT r->>'status' = 'human_active', 'lead message during the pause: ' || r::text;

  RAISE NOTICE 'ok 4  the setter steps back when the coach answers herself';

  -- 6. kill switch: a paused coach stores but never sends
  r := ig_ingest(jsonb_build_object('ig_account_id',paused,'sender_id','L3','recipient_id',paused,'mid','m7','timestamp_ms',ts,'text','Hello'));
  ASSERT r->>'status' = 'paused', 'paused coach: ' || r::text;

  RAISE NOTICE 'ok 5  a paused coach stores messages but never sends';
  SELECT count(*) INTO n FROM batches;
  ASSERT n = 1, 'exactly one outbound batch expected, found ' || n;
  RAISE NOTICE 'ok 6  exactly one outbound batch was created in total';
END $$;
SQL
echo "sql_smoke: PASS"
