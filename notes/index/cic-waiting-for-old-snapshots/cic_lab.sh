#!/bin/bash
# CIC lab: reproduce "waiting for old snapshots" in a throwaway container.
set -u
C=cic-lab; OUT="$HOME/cic-lab/out"; mkdir -p "$OUT"
docker rm -f "$C" >/dev/null 2>&1
# --init: a tiny init is PID 1 and reaps orphans. Without it the postmaster is PID 1, and an orphaned
# process that dies from SIGKILL is treated as a crashed backend, which triggers crash recovery (see E4).
docker run -d --init --name "$C" -e POSTGRES_PASSWORD=lab -e POSTGRES_DB=lab postgres:16 >/dev/null
until docker logs "$C" 2>&1 | grep -q "PostgreSQL init process complete"; do sleep 1; done
until docker exec "$C" psql -U postgres -d lab -tAc 'select 1' >/dev/null 2>&1; do sleep 1; done

q(){ docker exec -i "$C" psql -U postgres -d lab -X -P pager=off "$@"; }
# Session A: old transaction holding a snapshot for $2 seconds, in database $1
session_a(){ docker exec -e PGAPPNAME=session_a_old_tx "$C" psql -U postgres -d "$1" -X \
  -c "BEGIN ISOLATION LEVEL REPEATABLE READ" -c "SELECT count(*) FROM unrelated" \
  -c "SELECT pg_sleep($2)" -c "COMMIT"; }
# Session B: the concurrent build (extra -c args first, e.g. SET lock_timeout)
session_b(){ docker exec -e PGAPPNAME=session_b_cic "$C" psql -U postgres -d lab -X \
  -c '\timing on' "$@" \
  -c "CREATE INDEX CONCURRENTLY idx_shares_demo ON shares (created_by, resource_type, created_at)"; }

q <<'SQL'
CREATE TABLE shares (id bigserial PRIMARY KEY, created_by text NOT NULL,
                     resource_type text NOT NULL, created_at timestamptz NOT NULL);
INSERT INTO shares (created_by, resource_type, created_at)
SELECT md5((g % 50000)::text)::uuid::text, (ARRAY['report','portfolio','dashboard'])[1 + g % 3],
       now() - make_interval(secs => g)
FROM generate_series(1, 1500000) g;
CREATE TABLE unrelated (id int); INSERT INTO unrelated SELECT generate_series(1, 100);
VACUUM ANALYZE;
CREATE DATABASE otherdb;
SQL
docker exec "$C" psql -U postgres -d otherdb -c "CREATE TABLE unrelated (id int); INSERT INTO unrelated VALUES (1);"

# E1: old transaction on an unrelated table, same database. Watch it from a 3rd terminal:
#   docker exec -it cic-lab psql -U postgres -d lab
#   SELECT pid, phase, current_locker_pid FROM pg_stat_progress_create_index;
session_a lab 40 & sleep 3
session_b
wait; q -c "DROP INDEX CONCURRENTLY idx_shares_demo"

# E2: old transaction in a different database: no wait
session_a otherdb 40 & sleep 3
session_b
wait; q -c "DROP INDEX CONCURRENTLY idx_shares_demo"

# E3 + E3b: lock_timeout leaves an INVALID index; IF NOT EXISTS skips it
session_a lab 40 & sleep 3
session_b -c "SET lock_timeout = '5s'"
q -c "CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_shares_demo ON shares (created_by, resource_type, created_at)" -c '\d shares'
wait; q -c "DROP INDEX CONCURRENTLY idx_shares_demo"

# E4: kill the client mid-wait; the server still finishes and commits
# (wait $P reaps the killed psql; never leave a SIGKILLed orphan for PID 1 to reap)
session_a lab 40 & sleep 3
docker exec "$C" bash -c 'psql -U postgres -d lab -c "CREATE INDEX CONCURRENTLY idx_shares_demo ON shares (created_by, resource_type, created_at)" & P=$!; sleep 10; kill -9 $P; wait $P'
wait; sleep 3
q -c "SELECT indisvalid FROM pg_index WHERE indexrelid = 'idx_shares_demo'::regclass"
docker logs "$C" 2>&1 | grep -E "could not send|connection to client"
# clean up: docker rm -f cic-lab
