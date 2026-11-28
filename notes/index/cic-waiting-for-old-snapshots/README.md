# CREATE INDEX CONCURRENTLY: "waiting for old snapshots" lab
## Why a new index can exist but not be used

**Companion lab to the Medium post "Built in 10 Seconds, Usable 12 Minutes Later".**

---

## What you'll learn

- Why `CREATE INDEX CONCURRENTLY` can finish building in seconds and then wait for minutes or hours before the index is usable
- What `indisready` and `indisvalid` in `pg_index` mean, and why `\d` shows `INVALID` during the wait
- That the wait covers older transactions **in the same database** only, whichever tables they touch
- That the application is not blocked during the wait: reads and writes keep running
- Three traps: `lock_timeout` leaves an invalid index, `IF NOT EXISTS` skips an invalid index, and a dropped client doesn't stop the build

**Key insight:** before marking an index valid, a concurrent build waits for every transaction in the same database whose snapshot is older than the build's. Those transactions might still see row versions the new index has no entries for. PostgreSQL can't know which tables they'll read next, so it waits for all of them.

---

## Requirements

- Docker
- About 3 minutes, about 1 GB of disk
- Nothing else: the scripts use the official `postgres:16` image in a throwaway container named `cic-lab`

---

## Run it

```bash
bash cic_lab.sh        # E1–E4, about 3 minutes; leaves the cic-lab container running
bash engineer_view.sh  # optional: \d + EXPLAIN during the wait vs after (needs the cic-lab container)
docker rm -f cic-lab   # clean up
```

`cic_lab.sh` creates:

| Object | What it is |
|---|---|
| `shares` | 1.5M rows (133 MB), the table being indexed |
| `unrelated` | 100 rows, read by the long transaction |
| `otherdb` | a second database, for E2 |

- **Session A** opens a `REPEATABLE READ` transaction, reads `unrelated`, and stays open for 40 s.
- **Session B** runs `CREATE INDEX CONCURRENTLY` on `shares`.

To watch the wait live, open a third terminal while E1 runs:

```bash
docker exec -it cic-lab psql -U postgres -d lab
SELECT pid, phase, current_locker_pid FROM pg_stat_progress_create_index;
```

---

## Expected results (PostgreSQL 16.16)

| # | Experiment | Result |
|---|---|---|
| E0 | Build with nothing else open | ~3.4 s, valid |
| E1 | Session A on `unrelated`, same database | ~37 s. Phase `waiting for old snapshots`, wait event `Lock:virtualxid` on A's pid. `indisready = t`, `indisvalid = f`. INSERT/UPDATE on `shares` ~1.5 ms throughout. Valid the moment A commits |
| E2 | Session A in a **different database** | ~3.4 s, no wait |
| E3 | As E1, with `SET lock_timeout = '5s'` | `ERROR: canceling statement due to lock timeout` after ~8.5 s. An INVALID index (111 MB) is left behind |
| E3b | Rerun with `IF NOT EXISTS` | `NOTICE: relation "idx_shares_demo" already exists, skipping`, then "CREATE INDEX". `\d` still shows `INVALID`, and the plan is a seq scan |
| E4 | `kill -9` the psql client during the wait | The backend keeps waiting, and the index becomes **valid** when A commits. Only afterwards does the log show `could not send data to client: Broken pipe` |

`engineer_view.sh` shows the question "the index exists, why isn't it used?" from the engineer's side:

```
-- during the wait
    "idx_shares_demo" btree (created_by, resource_type, created_at) INVALID
Gather Merge  (cost=32108.56..32109.50 ...)  ->  Parallel Seq Scan on shares

-- after session A commits
    "idx_shares_demo" btree (created_by, resource_type, created_at)
Sort  (cost=44.35..44.37 ...)  ->  Bitmap Index Scan on idx_shares_demo
```

---

## The three traps

1. **`lock_timeout` cancels the wait.** The wait for old snapshots is a lock wait, so a short `lock_timeout` cancels the build and leaves an INVALID index that still costs write overhead. Use `lock_timeout = 0` for the build, and check beforehand that nothing holds a conflicting lock on the table.
2. **`IF NOT EXISTS` skips an invalid index.** It checks the name only. Always check `indisvalid`, not the exit code. Fix it with `DROP INDEX CONCURRENTLY` and rebuild, or with `REINDEX INDEX CONCURRENTLY`.
3. **The client is not the build.** The server finishes and commits even if the client is gone. The catalog is the source of truth. Use client keepalives (`keepalives_idle`) for long builds.

---

## "The new index isn't being used": checks

```sql
-- 1. Is it valid?
SELECT c.relname, i.indisready, i.indisvalid, pg_size_pretty(pg_relation_size(c.oid)) AS size
FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
WHERE c.relname = '<index_name>';

-- 2. If not: is a build still running, and what is it waiting on?
SELECT p.pid, p.phase, p.current_locker_pid, a.wait_event_type, a.wait_event,
       now() - a.query_start AS elapsed
FROM pg_stat_progress_create_index p JOIN pg_stat_activity a USING (pid);
```

- **No row in step 2, and still invalid:** the build failed or was cancelled. Drop the index and rebuild it.
- **Valid but not chosen:** it's a normal planner question. Check the leading column, types and casts, selectivity, and that you're connected to the same database as the app.

---

## Lab gotcha: PID 1 in the postgres container

In the official image, the postmaster runs as **PID 1**. If you `kill -9` a process inside the container and don't reap it, the dead process is re-parented to PID 1. The postmaster treats it as a crashed backend, terminates every session, and runs crash recovery. The script uses `docker run --init` and `wait $P` to avoid this.

---

## References

- [PostgreSQL docs: CREATE INDEX, "Building Indexes Concurrently"](https://www.postgresql.org/docs/current/sql-createindex.html)
- [PostgreSQL docs: Progress Reporting (`pg_stat_progress_create_index`)](https://www.postgresql.org/docs/current/progress-reporting.html)
- [PostgreSQL docs: `pg_index` catalog](https://www.postgresql.org/docs/current/catalog-pg-index.html)
- [PostgreSQL docs: Explicit Locking](https://www.postgresql.org/docs/current/explicit-locking.html)
- [PostgreSQL docs: `lock_timeout`](https://www.postgresql.org/docs/current/runtime-config-client.html)
- [PostgreSQL docs: libpq keepalives](https://www.postgresql.org/docs/current/libpq-connect.html)
