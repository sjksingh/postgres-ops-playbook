#!/bin/bash
# "The new index isn't being used": what an engineer sees during the wait vs after. Uses the cic-lab container.
set -u
C=cic-lab; OUT="$HOME/cic-lab/out"; mkdir -p "$OUT"
q(){ docker exec -i "$C" psql -U postgres -d lab -X -P pager=off "$@"; }
cat > /tmp/ev.sql <<'SQL'
\d shares
EXPLAIN SELECT * FROM shares
WHERE created_by = md5('42')::uuid::text AND resource_type = 'report'
  AND created_at > now() - interval '30 days'
ORDER BY created_at DESC, id;
SQL
docker cp /tmp/ev.sql "$C":/ev.sql >/dev/null
q -c "DROP INDEX CONCURRENTLY IF EXISTS idx_shares_demo" >/dev/null
docker exec -e PGAPPNAME=session_a_old_tx "$C" psql -U postgres -d lab -X \
  -c "BEGIN ISOLATION LEVEL REPEATABLE READ" -c "SELECT count(*) FROM unrelated" -c "SELECT pg_sleep(30)" -c "COMMIT" >/dev/null &
PA=$!; sleep 3
docker exec -e PGAPPNAME=session_b_cic "$C" psql -U postgres -d lab -X \
  -c "CREATE INDEX CONCURRENTLY idx_shares_demo ON shares (created_by, resource_type, created_at)" >/dev/null &
PB=$!; sleep 12
q -f /ev.sql > "$OUT/ev_during_wait.txt" 2>&1
wait $PA; wait $PB; sleep 1
q -f /ev.sql > "$OUT/ev_after_valid.txt" 2>&1
cat "$OUT/ev_during_wait.txt"; echo "=========="; cat "$OUT/ev_after_valid.txt"
