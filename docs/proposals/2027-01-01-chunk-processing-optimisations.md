# Chunk processing optimisation findings (PostgreSQL 18)

- **Status:** Investigation only; no code was changed.
- **Date:** 2027-01-01
- **Repository revision:** `415fe1f` (`main`)
- **PostgreSQL under test:** 18.6 (`dml-utils-postgres:18-alpine`, built with
  `scripts/build-postgres-image.sh postgres:18-alpine`).
- **Host:** 12th Gen Intel i7-12700H, 20 logical CPUs, 62 GiB RAM.
- **Scope:** chunk processing (the long-lived worker loop, claim/render/complete
  path, boundary-calculation per-row work where relevant) and the chunk
  `WHERE` clause for keys of up to four columns. Overall functionality is out
  of scope.

All numbers below were measured against a scratch PostgreSQL 18 container and
scratch tables. Measurements that alter function or trigger definitions were
done only inside that scratch database (or with temporary copies of the SQL)
and were reverted before finishing; the repository was not modified except for
this document.

---

## 1. Executive summary

1. **Chunk SQL planning is not the bottleneck; the worker's fixed statement and
   helper overhead is.** On PostgreSQL 18, with the 4-column benchmark fixture (1,000,000 rows, 1,000-row chunks, 1
   thread), `primary_key` / `noop` takes
   about **3.42 ms/chunk** with `synchronous_commit = on` and **1.48–1.58
   ms/chunk** with `synchronous_commit = off`. The rendered chunk statement
   itself plans in roughly **0.015–0.09 ms** (about 0.02 ms/chunk for the actual
   benchmark chunks), and executes in almost no time for `noop`. The worker
   currently executes about **22 SQL statement calls per chunk**, plus 3
   per-boundary trigger/check statements from boundary calculation (25 per
   chunk when amortised). Reducing the fixed per-chunk statements is worthwhile;
   rewriting the `WHERE` clause for its own sake is not.

2. **Highest-value measured optimisation: remove per-call SQL-function planning
   from the two stop checks in `run_migration_worker`.** The top-of-loop and
   post-claim stop checks call `migration_run_attempt_failed` and
   `migration_run_coordinator_alive`. Both are SQL functions with `SET
   search_path`, so the coordinator-liveness query over `pg_locks` is planned on
   nearly every call (`plans = 201` for 201 calls in a 100-chunk run). A warm
   microbenchmark of the top stop query measured **213–219 µs/call** in the
   current shape versus **65–72 µs/call** when the predicates are inlined and the
   advisory-lock key and database OID are cached in worker locals. With two stop
   checks per chunk this is roughly **290 µs/chunk** of CPU/planning saving.
   In the real worker loop, inlining reduced the 100-chunk
   `pg_stat_statements` totals from **2,678 to 1,875 calls** (-8.03 calls/chunk)
   and from **620 to 417 plans** (-2 plans/chunk), and lowered total plan time
   from 68.9 ms to 44.4 ms. In async-commit 1,000-chunk `noop` runs the median
   chunk time fell from about **1.49 ms to 1.18 ms** per chunk (host was noisy;
   see the paired measurements below). **All constructs are PostgreSQL 17
   compatible; no deprecation is required.**

3. **Second measured win: avoid re-evaluating the canonical-key CHECK on every
   boundary UPDATE.** `migration_boundary_key_check` calls
   `migration_key_is_canonical(boundary_id)` on every `migration_boundary`
   UPDATE, even though `boundary_id` is immutable. For 100 chunks it accounts
   for 201 calls (101 boundary INSERTs + 100 worker UPDATEs). Replacing the
   CHECK with an INSERT/`UPDATE OF boundary_id` trigger reduced canonical calls
   from 201 to 101 and total calls from 2,678 to 2,578 per 100 chunks. A
   1,000-completion microbenchmark in one transaction measured about **112 µs
   per completion without the CHECK** versus **168–196 µs** with it (noisy
   host, roughly **50–80 µs/chunk**). This requires a schema changeset and
   careful preservation of the constraint's `23514` error semantics.

4. **Text keys pay one dynamic SQL statement per compared text column per
   chunk.** `build_chunk_boundary_literals` uses `EXECUTE format('SELECT ...
   COLLATE ...')` to compare text boundaries under each column's collation. For
   a 4-column all-text key whose first difference is in column 4, one render
   executes **4 dynamic statements** and plans each one (400 executions / 400
   plans for 100 renders). Render cost was **158 µs/render** versus **34 µs** for
   the 4-column bigint case. This is an important statement-count issue for text
   keys (the current `ordered_key` benchmark fixture is
   `(timestamptz, uuid)` and does not exercise it). Consolidating or preparing
   those comparisons is PostgreSQL 17 compatible and does not need deprecation.

5. **The box-disjunction `WHERE` clause is not worth simplifying to row-value
   comparisons.** PostgreSQL 18's planner still estimates row-value comparisons
   very poorly. On a 4-column fixture:
    - current box clause: accurate estimates (within a few percent of actual rows)
      and stable `BitmapOr`/`Index` plans;
    - plain row comparison `(k1,k2,k3,k4) >= (…) AND (…) < (…)`: for `d = 1`,
      estimated about **20% of the table** regardless of range size (e.g.
      198,767 estimated vs 10 actual rows); for `d >= 2`, estimated **1 row**
      (e.g. 1 estimated vs 10,000 actual), changing the plan to a plain
      `Index Scan`;
    - mixed suffix row-comparison form: estimates ranged from ~4% to ~20% of the
      table for 10–10,000-row ranges.
      Planning time saved by the shorter forms is at most **~0.04–0.05 ms/chunk**
      (box 0.03–0.09 ms vs row-comparison 0.015–0.047 ms in a 200-iteration
      microbenchmark), with no consistent execution-time win and a clear
      plan-quality risk. Factoring the common equality prefix out of the box
      disjunction shortens the rendered SQL by 22–30% for intermediate first-
      difference positions (`d = 2..n-1`), but measured planning time and
      end-to-end time were within noise; it is a readability cleanup at best, not
      an optimisation.

6. **No PostgreSQL 18-only optimisation was required or found.** The planner
   behaviour and viable changes are PostgreSQL 17-compatible; a quick PostgreSQL
   17 control with the same box and row-comparison query produced the same
   estimates and plan shapes. Do not deprecate PostgreSQL 17 for this work.

7. **Tooling note (not a library change):** `benchmark/run.sh` with
   `BENCH_COLLECT_STATS=1` fails on PostgreSQL 18 because `pg_stat_wal` no longer
   has the `wal_sync` column used by the harness query (`column w.wal_sync does
   not exist`). Also, `benchmark/setup.sh` mounts the data volume at
   `/var/lib/postgresql/data`, which the official PostgreSQL 18 image rejects;
   PostgreSQL 18+ images require the mount at `/var/lib/postgresql` (with its
   versioned subdirectory). For this investigation the container was started
   manually and populated with the same fixtures and changelog. If future
   benchmark runs should use PostgreSQL 18, the harness needs version-aware
   handling; that is separate from the routine optimisations below.

---

## 2. Baseline measurements on PostgreSQL 18

### 2.1 Fixture and server settings

- `benchmark.bench_source`: 1,000,000 rows, primary key
  `(k1,k2,k3,k4)` all `bigint`, deterministic row distribution used by
  `benchmark/setup.sh` with `BENCH_PK_COLUMNS=4`, `ANALYZE`d after load.
- Scratch tables used for planner experiments (`opt.k4`, `opt.k4r`, `opt.k3`,
  `opt.k3r`, `opt.ttext4`) were 1,000,000-row (or smaller text) tables with
  controlled key distributions and clustered or random heap order; see §5.
- Server: `shared_buffers = 512MB`, `work_mem = 4MB`, `random_page_cost = 4`,
  `seq_page_cost = 1`, `effective_cache_size = 512MB`,
  `max_worker_processes = 30`, `fsync = on`. `pg_stat_statements` was preloaded
  with `track = all` and `track_planning = on` for statement counts.
- All runs used `dml_utils.run_migration_chunks` on `benchmark.bench_source`
  with the required `<driving_table>` / `<chunking_clause>` template.

### 2.2 Wall-clock baseline

`primary_key`, 4-column key, 1 thread, 1,000-row chunks (1,000 chunks), 3
measured runs each:

| workload | `synchronous_commit` | range calc     | chunk time                                                 | total                              |
|----------|----------------------|----------------|------------------------------------------------------------|------------------------------------|
| `noop`   | `on` (default)       | 0.281 s median | **3.420 s** (3.42 ms/chunk)                                | 3.69 s median                      |
| `insert` | `on` (default)       | 0.277 s median | **4.241 s** (4.24 ms/chunk)                                | 4.50 s median (one 4.97 s outlier) |
| `noop`   | `off`                | ~0.30 s        | **1.48–1.58 ms/chunk** (initial 3 runs: 1.58/1.48/1.49 ms) | 1.79–1.92 s                        |
| `insert` | `off`                | ~0.32 s        | **2.27–2.31 ms/chunk**                                     | 2.59–2.63 s                        |

The async-commit figures were used for paired optimisation comparisons because
they remove the large per-chunk WAL-flush noise on this host. The difference
between ~3.4 ms and ~1.5 ms per `noop` chunk (~2 ms/chunk) is the synchronous
commit cost, not library SQL overhead; the opt-in
`i_synchronous_commit = false` setting already exposes this trade-off.

Boundary calculation on this fixture costs ~0.2 s for 100 chunks and ~0.27 s for
1,000 chunks: it scans/sorts the whole 1M-row table regardless of chunk count.
That is a one-off **~0.27 ms/chunk** only at 1,000 chunks and drops rapidly with
larger chunks; it is not the per-chunk worker loop targeted here, though its
per-boundary trigger/check work is noted in §3.4.

### 2.3 Measured per-chunk statements

The cleanest attribution came from running 100 chunks (`chunk_size = 10000`)
and 10 chunks (`chunk_size = 100000`) of the same `noop` template and comparing
per-statement call counts in `pg_stat_statements` (the server had
`track = all`, so nested PL/pgSQL/SPI statements are counted). The difference
divides cleanly into 90 chunks -> 90 extra boundaries.

Total difference: **2,678 - 425 = 2,253 calls / 90 chunks = 25.03 statement
calls/chunk** (including boundary calculation). Plans: **620 - 347 = 273 /
90 = 3.03 plans/chunk**.

#### Worker loop statements per chunk (22 calls/chunk baseline)

| Path                                                                | SQL statement executions per chunk | Notes                                                                                                           |
|---------------------------------------------------------------------|------------------------------------|-----------------------------------------------------------------------------------------------------------------|
| Stop check, top of loop                                             | 1 outer `SELECT`                   | Runs N+1 times for N chunks (one final no-work check).                                                          |
| Stop check, post-claim                                              | 1 outer `SELECT`                   | Fresh snapshot after the claim row lock; runs N times.                                                          |
| `migration_run_attempt_failed` SQL-function body                    | 2                                  | Called by both stop checks.                                                                                     |
| `migration_run_coordinator_alive` SQL-function body                 | 2                                  | Called by both stop checks; **planned on each call** (201 plans for 201 calls in the 100-chunk run).            |
| `migration_run_processing_lock_key` / `hashtextextended`            | 4                                  | Two evaluations inside each coordinator-liveness call (lock-key expression evaluated twice per liveness check). |
| `claim_next_migration_boundary` outer call                          | 1                                  | PL/pgSQL function call from the worker.                                                                         |
| Claim inner `SELECT ... FOR NO KEY UPDATE SKIP LOCKED`              | 1                                  | Boundary lookup and lock.                                                                                       |
| `migration_chunk_render_inputs` outer call                          | 1                                  | PL/pgSQL wrapper from claim.                                                                                    |
| `migration_chunk_render_inputs` inner boundary/next/leaf/pair query | 1                                  | Calls `migration_key_pair_values`; one statement.                                                               |
| `o_has_more` `EXISTS` query                                         | 1                                  | Boundary scan with next-boundary join.                                                                          |
| `build_chunk_boundary_literals` `SELECT ... INTO`                   | 1                                  | Inside `render_prepared_chunk_sql`.                                                                             |
| `build_chunk_range_boxes` blank-name `EXISTS (SELECT unnest …)`     | 1                                  | Inside `build_chunk_range_boxes`; validates column names again per chunk.                                       |
| Chunk SQL (`EXECUTE l_chunk_sql`)                                   | 1                                  | The prepared template with the rendered clause.                                                                 |
| `pg_background_report_progress`                                     | 1                                  | Progress reporting.                                                                                             |
| `complete_migration_boundary` outer call                            | 1                                  | PL/pgSQL function call from the worker.                                                                         |
| `complete_migration_boundary` data-modifying CTE                    | 1                                  | Boundary UPDATE + progress-shard upsert.                                                                        |
| `migration_boundary_key_check` -> `migration_key_is_canonical`      | 1                                  | Re-evaluated by the CHECK constraint on every boundary UPDATE.                                                  |
| **Total worker**                                                    | **22**                             | Single-relation primary-key run, normal success path, no retries/throttle.                                      |
| **Text-key extra dynamic SQL**                                      | **1 per compared text column**     | Up to key arity; measured 4/chunk for a 4-column all-text key (§3.3).                                           |

#### Boundary-calculation statements per boundary (3 calls/boundary, O (chunks) once per run)

| Path                                                                                       | Executions     | Notes                                                                        |
|--------------------------------------------------------------------------------------------|----------------|------------------------------------------------------------------------------|
| `migration_key_is_canonical` on boundary INSERT                                            | 1 per boundary | The CHECK constraint still fires on INSERT.                                  |
| `migration_boundary_leaf` -> `check_migration_boundary_leaf()` `SELECT run.partition_wise` | 1 per boundary | Trigger fires on INSERT; its UPDATE fast path skips the query on completion. |
| `migration_boundary_run_fk` check `SELECT … FROM migration_run FOR KEY SHARE`              | 1 per boundary | FK validation for each inserted boundary.                                    |

These three O (chunks) boundary-insert statements explain the difference between
25.03 calls/chunk total and 22 calls/chunk inside the worker loop.
`migration_run_worker_progress`'s FK check is **not** per chunk: the progress
row is inserted once per worker and updated after that (confirmed by the
boundary-insert attribution above and by a single-row UPDATE test).

### 2.4 How statements are parsed/planned

The expensive hidden plan in the baseline is not the user chunk SQL. On the
100-chunk run, `migration_run_coordinator_alive`'s body had `calls = 201` and
`plans = 201`, with `total_plan_time = 26.66 ms` (about **0.133 ms per call**,
twice per chunk). `migration_run_attempt_failed`'s body had `plans = 7` for 202
calls (its SQL function body plan is cached), while the `coordinator_alive`
query was re-planned on every invocation. The chunk statements themselves had
`plans = calls` (expected, because each chunk has different literals) but only **~0.02 ms plan time/chunk** across all
chunk shapes in that run; a separate
200-iteration planning microbench across scratch tables measured 0.03–0.09 ms
for the 4-column box clause depending on the first-difference position (§5).

---

## 3. Measured optimisation candidates

### 3.1 Inline stop-check predicates and cache worker-invariant values (recommended, P1)

**Where:** `dml_utils_lib.run_migration_worker` has four stop-check queries (top of loop, post-claim, retry-backoff
sleep, throttle sleep). The two
`migration_run_coordinator_alive`/`migration_run_attempt_failed` calls in each
query go through SQL functions with `SET search_path`, which prevents simple
inlining and causes the `pg_locks` query to be planned on each execution.

**Prototype (scratch database only):**

- Declare `l_processing_lock_key bigint` and `l_database_oid oid` once near the
  top of the worker body (after `assert_read_committed()`), computed once per
  worker:
  `dml_utils_lib.migration_run_processing_lock_key(i_run_id)` and
  `SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database()`.
- Replace each
  `dml_utils_lib.migration_run_attempt_failed(...)` with the inlined
  `EXISTS (SELECT 1 FROM dml_utils_data.migration_error WHERE run_id = i_run_id AND created_at >= i_attempt_started_at)`.
- Replace each `dml_utils_lib.migration_run_coordinator_alive(...)` with the
  inlined `EXISTS` over `pg_catalog.pg_locks` comparing
  `lock_row.database = l_database_oid`, the split `l_processing_lock_key`
  classid/objid, `objsubid = 1`, `granted`, `advisory`, and
  `pid = i_coordinator_pid::integer`.
- Keep the public SQL helper functions unchanged for other callers/tests.

**Microbenchmark (`pg_stat_statements` reset, 1,000 iterations in a warm
session, coordinator advisory lock held in the same session, run row fetched
each iteration):**

| Shape                                                                         | µs per stop query          |
|-------------------------------------------------------------------------------|----------------------------|
| original (`migration_run_attempt_failed` + `migration_run_coordinator_alive`) | 219.38 / 212.87 (two runs) |
| inlined predicates with cached key/OID                                        | 72.43 / 64.75 (two runs)   |

Saving: **~145 µs per stop check**, **~290 µs/chunk** because the top and
post-claim stop checks both run per chunk.

**Real worker / `pg_stat_statements` effect (100 chunks, `noop`, 4-column key):**

| Metric                      | Baseline | Inline-stop prototype | Delta                           |
|-----------------------------|----------|-----------------------|---------------------------------|
| total calls (100-chunk run) | 2,678    | 1,875                 | **-803 (-8.03/chunk)**          |
| total plans                 | 620      | 417                   | **-203 (-2.03/chunk)**          |
| total plan time             | 68.94 ms | 44.44 ms              | **-24.50 ms (-0.245 ms/chunk)** |

The removed statements are the 2 `migration_run_attempt_failed` bodies, the 2
`migration_run_coordinator_alive` bodies and the 4 lock-key
`hashtextextended` evaluations per chunk. The outer stop `SELECT`s remain (two
per chunk) but now plan once per worker statement in PL/pgSQL's plan cache.

**End-to-end async-commit `noop`, 1,000 chunks, paired runs:** host timing was
bimodal/noisy (single runs ranged from ~1.0 to ~1.8 ms/chunk without a code
change), but the paired/alternating sets consistently favoured the inline
variant: e.g. one 3-round set gave median chunk time **1.49 ms -> 1.18 ms**
(worker variant 1.18 ms; later 4-round set orig median 1.49 ms, worker median
1.18 ms, combo 1.18 ms). Treat the ~15–25% end-to-end reduction as host-noisy
and confirm with paired runs on a quiet host; the deterministic call/plan count
and the ~290 µs/chunk microbench are the reliable measurements. Insert
workload differences were within noise, as expected when row work and commits
dominate.

**Compatibility/risk:** pure SQL/PLpgSQL, PostgreSQL 17 compatible. Keep
`migration_run_attempt_failed` and `migration_run_coordinator_alive` for other
callers and tests; only the worker inlines them. No API or schema change. One
carefully re-read point: the worker's `l_database_oid` is captured once at
worker start; the worker cannot change databases, so this is equivalent.

**Further optional reduction (not prototyped end to end):** the top-of-loop
stop query also fetches `total_chunks`/completed progress for
`pg_background_report_progress`. Folding its stop predicates and progress sums
into the claim call (or computing progress in claim's result) could remove one
more outer statement per chunk (~65–72 µs/chunk at the inline cost). Keep the
post-claim fresh-snapshot recheck: it closes the check-then-claim race after a
`SKIP LOCKED` wait and must remain a separate statement/snapshot.

### 3.2 Move canonical-key validation off the boundary UPDATE path (recommended, P2)

**Where:** `migration_boundary_key_check CHECK
(dml_utils_lib.migration_key_is_canonical(boundary_id))` in
`changes/sql_changes/007-create-migration-tables.sql`; every boundary
completion UPDATE re-evaluates all CHECK constraints on the updated tuple, so
the canonical validator runs once per chunk (`complete_migration_boundary`) even
though `boundary_id` is immutable (and the immutable trigger rejects changing
it).

**Measured statement effect:** in the 100-chunk run, `WITH arity AS …`
(`migration_key_is_canonical` body) had **201 calls** = 101 boundary INSERTs +
100 worker UPDATEs. Dropping the CHECK and replacing it (for the prototype)
with a `BEFORE INSERT` trigger calling the same validator changed:

- canonical calls: **201 -> 101** (-1/chunk);
- total calls for 100 chunks: **2,678 -> 2,578**;
- per-chunk statement inventory: the worker's completion path loses 1
  statement/chunk (boundary population keeps 1 per boundary).

**Measured completion cost:** a microbenchmark calling
`complete_migration_boundary` for 1,000 synthetic pending boundaries in one
transaction (no WAL sync per call) gave noisy but consistent separation:

| State                                            | Completion µs/call (repeated 1,000-call runs)                 |
|--------------------------------------------------|---------------------------------------------------------------|
| CHECK present (baseline and restored)            | 175–299 µs (median ~172–196 in the batches; restored 173/164) |
| CHECK removed (not a valid final implementation) | 105–209 µs (median ~112 in the same batch)                    |

Observed saving is roughly **50–80 µs/chunk** (host-noisy). The end-to-end
async-commit `noop` runs did not show a clear delta above host noise, but the
statement/plan removal is deterministic.

**Implementation constraints / risks:** this is a schema change. The
canonical-key validation must still reject invalid direct INSERTs/updates with
the same SQLSTATE (`23514`) and preferably the same constraint name/message;
existing schema-contract and validation tests need checking. A
`BEFORE INSERT` trigger (or `BEFORE INSERT OR UPDATE OF boundary_id` with an
unchanged-value fast path) can call the validator only on insert; because the
immutable trigger already rejects changing `boundary_id`, the only loss is
defence-in-depth if the immutable trigger is deliberately disabled. If a
constraint must remain a CHECK for catalog/test expectations, an alternative
is to optimize `migration_key_is_canonical` itself (e.g. make it inlineable or
cheaper), but the CHECK will still execute once per boundary UPDATE.

**Related, lower-confidence:** the `migration_boundary_leaf` trigger is
`BEFORE INSERT OR UPDATE`; its update fast path still enters PL/pgSQL on every
boundary UPDATE and returns immediately. Prototyping an `INSERT`-only trigger
saved roughly 30–60 µs/call in noisy microbenchmarks, but its comment
explicitly documents the fallback when the immutable trigger is disabled, so
changing it would weaken that documented defence unless the check is folded
elsewhere. Not recommended without a deliberate decision on that hardening.

### 3.3 Consolidate text-collation comparisons for text keys (recommended, P3 for text-key users)

**Where:** `dml_utils_lib.build_chunk_boundary_literals` compares text
boundaries with `EXECUTE pg_catalog.format('SELECT (%L::text COLLATE %s = ...),
(... < ...)', ...)` for each text column while `o_first_difference = 0`. Because
the collation is an identifier, it is interpolated and executed dynamically for
every column comparison.

**Measured behaviour:** on a 4-column all-text key (`ARRAY['text','text','text','text']`, first difference in column 4):

- `render_prepared_chunk_sql` executed **4 dynamic `SELECT … COLLATE …`
  statements per render** (400 calls / 400 plans over 100 renders);
- render cost: **158 µs/call** versus **34 µs/call** for the 4-column bigint
  case;
- `build_chunk_boundary_literals` itself was the dominant called statement (100 calls, 9.19 ms exec in the 100-render
  microbenchmark including
  instrumentation).

For a 2-column text+bigint key, one dynamic statement per render and 57.8 µs
render cost were measured. The current `ordered_key` benchmark fixture (`created_at timestamptz, id uuid`) does not
exercise this path, but the nexus
four-column text/bytea key (ADR 0006) can.

**Optimisation directions (not prototyped end to end):**

1. Build one combined comparison statement for all relevant columns in the
   prepared context (e.g. one query with the start/end collation comparisons
   for all columns), executed once per chunk, instead of one dynamic statement
   per column. This removes up to `n-1` statements/plans per chunk.
2. Prepare that statement once per worker (or once per prepared render context)
   with `PREPARE` and execute it with parameters per chunk, caching the plan.
3. At minimum, skip re-validating the invariant kinds/collation arrays on every
   chunk (they are established by `prepare_chunk_sql_render`/`build_key_render_columns`).

Keep the collation semantics (including non-deterministic collations where
byte-different values compare equal) identical; do not replace collation
equality with raw byte equality. These are PostgreSQL 17-compatible SQL/PLpgSQL
changes.

### 3.4 Smaller render / claim / completion trims

These are real statement-count reductions but much smaller wall-clock effects
than §3.1–3.3. Measured costs:

- **Render path (bigint key):** `render_prepared_chunk_sql` microbenchmark = **34.15 µs/call**; of that
  `build_chunk_boundary_literals` ~17.6 µs and
  `build_chunk_range_boxes` ~12.0 µs; the `EXISTS (SELECT unnest … btrim)`
  validation inside `build_chunk_range_boxes` costs ~3–3.5 µs/call and is **1 SQL statement/chunk**. Moving column-name
  validation to
  `prepare_chunk_sql_render` (or replacing the SQL `EXISTS` with a PL/pgSQL
  loop / a fast validated-internal path) removes that statement. Inlining the
  literal builder into the renderer removes the `SELECT … INTO` statement and
  its function-call/record overhead, at the cost of keeping the public helper
  as a wrapper for direct tests/callers; expected saving is only ~10–30 µs/chunk
  but removes 1–2 statements/chunk.
- **Claim/render inputs (5 statements/chunk):** microbenchmark of
  `claim_next_migration_boundary` over 1,000 pending boundaries (all in one
  transaction) = **~160 µs/call** baseline. `migration_chunk_render_inputs`
  alone = **~78–110 µs/call** (including the nested `migration_key_pair_values`
  call at ~10 µs/call; a simplified non-partitionwise query without the leaf
  join/terminal arrays measured ~70 µs). Inlining the render-inputs query
  directly into `claim_next_migration_boundary` removed the outer
  `migration_chunk_render_inputs` statement (pss combo totals 1,875 -> 1,779
  calls per 100 chunks, -1/chunk) and measured **137–162 µs/call** for claim (saving ~10–30 µs/chunk). Combining the
  claim lookup, render-input lookup and
  `o_has_more` query into one statement is possible (the claim row lock is on
  `b`; `next`/leaf joins can ride along) and could remove 2–3 statements/chunk,
  but needs careful preservation of the `FOR NO KEY UPDATE OF b SKIP LOCKED`
  locking plan and partition-wise terminal-key override. Medium complexity,
  small expected gain.
- **Completion:** `complete_migration_boundary` is already one
  data-modifying CTE plus the caller's outer call (2 statements/chunk), plus the
  canonical CHECK from §3.2. Do not split it into multiple statements: the
  progress-shard FK is checked only on the first insert per worker (not per
  chunk), so there is no per-chunk FK statement to remove. A prototype that
  attempted to UPDATE the shard first and INSERT only when absent did not
  reduce statement calls in the real worker run, confirming the FK query in the
  100-chunk stats belongs to boundary INSERTs during calculation, not to
  per-chunk progress updates.
- **Boundary-calculation adjacent work (not worker loop):** the 3 nested
  statements per boundary in §2.3 (canonical CHECK on INSERT, leaf-trigger
  `SELECT run.partition_wise`, FK `FOR KEY SHARE`) cost on the order of
  ~27 µs/boundary in the 100-chunk pss capture, i.e. ~27 ms for 1,000 chunks (~10% of the ~0.27 s boundary calculation).
  If boundary calculation becomes a
  target later, batch/optimise those per-row checks separately; they do not
  affect the chunk worker loop itself.

### 3.5 Larger chunks / existing async commit (no code change)

Doubling chunk size halves the fixed per-chunk cost. On this host
`synchronous_commit = off` already removes ~2 ms/chunk of WAL-flush wait at the
documented crash-redo trade-off (`migration_run.synchronous_commit`). This is
already available; no functionality change is needed. Guidance to size chunks
so the chunk DML materially exceeds fixed per-chunk overhead remains valid.

---

## 4. What not to change

- **Do not replace the box disjunction with row-value comparisons or the
  prefix+row-comparison mixed form for performance.** See §5 for measured PG18
  estimates and plans: the planner loses per-column selectivity, estimates can
  be off by orders of magnitude (1 row or ~20% of the table for a 10-row
  range), and plans change (`BitmapOr` -> plain `Index Scan` or different
  index/heap choices). End-to-end scratch runs showed no reliable win and
  potential plan regressions on other data distributions. The existing code
  comments in `build_chunk_range_boxes.sql` are consistent with these PG18
  findings.
- **Do not convert chunk SQL to prepared statements / generic plans** as a
  default. The measured chunk-SQL planning cost is ~0.02 ms/chunk in the
  benchmark run (0.03–0.09 ms in planning microbenchmarks) versus ~1.5–3.4
  ms/chunk fixed/commit overhead; generic plans would risk losing the accurate
  per-chunk estimates the box predicate was designed to give.
- **Do not split `complete_migration_boundary`** into UPDATE+INSERT statements
  expecting a per-chunk statement saving; the existing single CTE is already
  optimal on the per-chunk path and the progress FK check is one-time per
  worker.

---

## 5. PostgreSQL 18 `WHERE` clause / box-disjunction analysis

### 5.1 Current shape and complexity

`dml_utils_lib.build_chunk_range_boxes` emits an axis-aligned box disjunction
that exactly tiles the lexicographic `[start, end)` range. Let `n` be the key
arity and `d` (1-based) the first column whose start/end values differ,
non-final range:

- if all columns equal (`d = 0`): 1 box, all columns `= start`;
- if the last column differs (`d = n`): 1 box, `(n-1)` equalities plus a
  scalar `>=` / `<` (or `<=` for the final chunk);
- otherwise: **`2*(n-d)+1` boxes** (lower tail, middle, upper tail); lower and
  upper tails each expand the suffix range into `n-d` boxes.

For a 4-column key with a 4-column first-difference position, predicate counts (SQL comparison tokens, ignoring
parentheses/ANDs) and rendered clause lengths
for representative boundaries:

| first diff `d` | boxes | comparison tokens | current clause chars | factored-prefix chars                     | row-value chars | mixed-suffix chars                    |
|----------------|-------|-------------------|----------------------|-------------------------------------------|-----------------|---------------------------------------|
| 1              | 7     | 20                | 474                  | 474                                       | 166             | 166 (rowcmp; mixed form 228, 3 boxes) |
| 2              | 5     | 17                | 409                  | 315                                       | 170             | 154                                   |
| 3              | 3     | 12                | 287                  | 193                                       | 170             | 138                                   |
| 4              | 1     | 5                 | 114                  | 116 (extra parens; can be kept identical) | 169             | 114                                   |

For 3-column keys the worst case is 5 boxes / 12 comparisons; for 4 columns
7 boxes / 20 comparisons. This is the source of the "complex WHERE clause"
concern for keys with more than two columns, and the cost grows with the first-
difference position and arity.

### 5.2 PostgreSQL 18 planner behaviour (box vs alternatives)

Scratch fixtures `opt.k4` (1M rows, clustered) and `opt.k4r` (same keys,
random heap order) with `(k1,k2,k3,k4)` PK; `opt.k3`/`opt.k3r` for 3-column
keys. Tested ranges of 10, 100, 1,000, 10,000 rows (and up to 100,000 for
`d = 1`) where the first differing position was controlled. Representative
`EXPLAIN (ANALYZE, BUFFERS)` results (second execution, warm cache):

| shape (4-col, size) | variant | plan top               | estimated rows | actual rows | planning ms (1 run) |
|---------------------|---------|------------------------|----------------|-------------|---------------------|
| d=1, 10 rows        | box     | Bitmap Heap + BitmapOr | 10             | 10          | ~0.06–0.12          |
| d=1, 10 rows        | rowcmp  | Bitmap Heap + index    | **198,767**    | 10          | ~0.02–0.05          |
| d=1, 10 rows        | mixed2  | Bitmap Heap + index    | **198,767**    | 10          | ~0.02–0.05          |
| d=2, 100 rows       | box     | Bitmap Heap + BitmapOr | 103            | 100         | ~0.05               |
| d=2, 100 rows       | rowcmp  | **Index Scan**         | **1**          | 100         | ~0.02–0.04          |
| d=2, 100 rows       | mixed2  | Bitmap Heap + index    | ~63,905        | 100         | ~0.02               |
| d=3, 1,000 rows     | box     | Bitmap Heap + BitmapOr | 985            | 1,000       | ~0.10               |
| d=3, 1,000 rows     | rowcmp  | **Index Scan**         | **1**          | 1,000       | ~0.03–0.05          |
| d=3, 1,000 rows     | mixed2  | Bitmap Heap + index    | ~15,054        | 1,000       | ~0.03–0.06          |
| d=4, 1,000 rows     | box     | Index Scan             | 1,022          | 1,000       | ~0.03               |
| d=4, 1,000 rows     | rowcmp  | Index Scan             | **1**          | 1,000       | ~0.03               |

Key observations:

- The current box clause gives estimates close to actual rows across shapes (e.g. 9,912 vs 10,000 for a large `d=1`
  range; 985 vs 1,000 for `d=3`), and
  chooses `BitmapOr` for `d < n` / `Index Scan` for `d = n`.
- Plain row-value comparison is badly mis-estimated on PostgreSQL 18:
  `d = 1` gives a roughly constant **~20% of the table** estimate regardless of
  range size (`198,767` for a 10-row range on the 1M table), while `d >= 2`
  collapses to **1 row**, making the planner choose a plain `Index Scan` even
  for 10,000-row ranges. Both directions are wrong; this matches the historical
  reason the box form was chosen.
- Mixed suffix row-comparison estimates ranged ~4–20% of the table for ranges
  whose actual size was 10–10,000 rows.
- We did **not** observe a flip to `Seq Scan` on these fixtures even for the
  20% estimate (the row-comparison filter evaluation raises the seq-scan cost
  too), but the plan node and row estimates are unstable and can differ on
  other schemas/statistics; the strong estimates of the box form are the reason
  to keep it.
- A PostgreSQL 17 control on an identical 1M-row 4-column table produced the
  same box estimate (`rows=10`, `BitmapOr`) and row-comparison estimate (`rows≈197,800`, `Bitmap Heap`/index) for the
  same query. No PostgreSQL 18
  planner improvement changes the conclusion.

### 5.3 Planning-time microbenchmark

200 iterations per `(d, size, variant)` with `EXPLAIN (FORMAT JSON, SUMMARY
ON)` (same session, warm catalog; first 20 discarded; values are average
`Planning Time` in ms):

| variant      | d=1 range (100–10k) | d=2 range   | d=3 range   | d=4 range   |
|--------------|---------------------|-------------|-------------|-------------|
| box          | 0.047–0.054         | 0.046–0.076 | 0.052–0.091 | 0.031–0.041 |
| box_factored | 0.046–0.060         | 0.056–0.080 | 0.060–0.085 | 0.038–0.043 |
| rowcmp       | 0.014–0.018         | 0.025–0.039 | 0.030–0.042 | 0.021–0.034 |
| mixed        | 0.022–0.025         | 0.041–0.076 | 0.064–0.118 | 0.035–0.040 |
| mixed2       | 0.015–0.017         | 0.024–0.035 | 0.034–0.048 | 0.035–0.039 |

The most a shorter clause can save in planning is ~0.04–0.05 ms/chunk (box 0.05–0.09 vs rowcmp/mixed2 ~0.015–0.04), i.e.
roughly 1–3% of the
async-commit noop chunk time and less with synchronous commit or real row work.
Box factoring does not consistently reduce planning time because the planner
still expands the same disjunctive index conditions; it only reduces SQL text.

### 5.4 End-to-end scratch variants

To test real chunk statements rather than just `EXPLAIN`, the scratch
`build_chunk_range_boxes` function was temporarily replaced with factored-box,
plain-rowcmp, and mixed-suffix-rowcmp implementations (semantics verified by
equal row counts for 4-column ranges at all four first-difference positions and
final/non-final flags), then 1,000-chunk async-commit inserted/noop runs were
run alternating with the original. Results were dominated by host noise (medians for insert chunk time around 2.0–2.1 ms
original, 1.96–2.03 factored,
1.92–1.95 rowcmp, 1.97–1.99 mixed2; noop 1.3–1.5 ms for all variants with
individual run outliers up to 2+ ms). No variant showed a reliable,
reproducible win, and the row-comparison variants carry the estimate/plan
risks above. **Recommendation: keep the current box predicate unchanged.** If
readability is desired later, factoring the common prefix is semantically safe (same estimates/plans) and shortens SQL
for `d = 2..n-1`, but measured
planning/execution gain is negligible; treat it as cleanup, not optimisation.

---

## 6. Compatibility and test-matrix impact

- All recommended changes use ordinary SQL/PLpgSQL constructs available in
  PostgreSQL 17 (and older supported versions): inlined `EXISTS` predicates
  over `pg_locks`/`migration_error`, cached local lock key/database OID,
  trigger/constraint changes, consolidation of text collation comparisons, and
  render/claim helper inlining. None relies on PostgreSQL 18-only syntax or
  planner features.
- The row-comparison/box planner behaviour measured on 18.6 was confirmed on
  17-alpine with a control table; there is no reason to deprecate PostgreSQL
  17 for these optimisations.
- Test matrix tooling note for future PG18 benchmarks: `benchmark/run.sh`
  `BENCH_COLLECT_STATS=1` fails on PG18 with
  `ERROR: column w.wal_sync does not exist` from `pg_stat_wal`; PG18's
  `pg_stat_wal` columns are `wal_records`, `wal_fpi`, `wal_bytes`,
  `wal_buffers_full`, `stats_reset`. `benchmark/setup.sh` also assumes the
  PostgreSQL ≤17 data mount `/var/lib/postgresql/data`, which PG18+ official
  images reject (use `/var/lib/postgresql` as the mount for the versioned data
  directory). These are harness issues, not routine performance findings, but
  they matter if PG18 benchmark sweeps become standard.

---

## 7. Suggested work plan (for later implementation)

Priority is by measured statement/time impact and confidence; each item should
get its own focused tests and paired A/B benchmark on a quiet host.

1. **P1 — Inline worker stop-check predicates and cache invariant lock
   values.** Edit `procedures/dml_utils_lib/run_migration_worker.sql`; consider
   computing `l_processing_lock_key` and `l_database_oid` once after
   `assert_read_committed`, and replacing the four stop queries' helper calls
   with inline `EXISTS` predicates. Keep public helper functions for other
   callers. Tests: existing stop/cancel/pause/error/coordinator-loss suites
   should pass; add a regression/internal-cost test if desired. Expected:
   **-8 statements/chunk, -2 plans/chunk, ~0.2–0.3 ms/chunk saving**; no schema
   or API change; PG17+.
2. **P2 — Eliminate canonical-key validation from boundary UPDATEs.** New
   changeset dropping `migration_boundary_key_check` and adding a trigger (INSERT-only or
   `INSERT OR UPDATE OF boundary_id` with unchanged fast path)
   that preserves `23514`/constraint-name behavior for invalid input; update
   rollback/catalog/constraint tests and comments; verify direct invalid insert
   and update paths. Expected: **-1 statement/chunk** and roughly **50–80 µs/
   chunk** on completion (measured via complete path; end-to-end confirm);
   schema changeset required; PG17+.
3. **P3 — Consolidate text-collation boundary comparisons.** Preferably a
   single prepared/per-worker comparison statement (or one combined dynamic
   statement per chunk) instead of one dynamic `COLLATE` statement per text
   column; retain exact collation semantics and UTC/ISO timestamp handling.
   Tests: deterministic and non-deterministic collations, all-text keys,
   reserved sentinels, direct renderer diagnostics. Expected: for multi-text
   keys, **up to (number of text columns - 1) fewer statements/plans per
   chunk**, render cost from ~158 µs toward bigint scale (~34 µs for 4 columns
   in the microbench), large relative win for text-key runs; no impact on the
   current UUID/timestamptz ordered benchmark fixture; PG17+.
4. **P4 — Low-risk render/claim statement trims.** Move per-chunk column-name
   validation out of `build_chunk_range_boxes` into prepared-context
   validation (or PL/pgSQL loop), and inline the render-inputs query (and
   optionally combine claim/render-input/`has_more`) into
   `claim_next_migration_boundary` while preserving lock semantics and
   partition-wise behaviour. Expected: **-2 to -4 statements/chunk**, small
   wall gain (~10–50 µs/chunk); medium code/test care around diagnostic
   ordering and direct helper callers. Do after P1/P2.
5. **P5 (optional/exploratory) — Fold top-of-loop stop/progress read into the
   claim call** to remove one outer stop query (~65–72 µs/chunk upper bound);
   keep the post-claim fresh-snapshot recheck and progress reporting semantics.
   Design carefully for `SKIP LOCKED`/retry/partition-wise cases; not
   prototyped end to end.
6. **P6 (conditional) — Evaluate `migration_boundary_leaf` INSERT-only trigger**
   only if the defence-in-depth behaviour when the immutable trigger is
   disabled is acceptable; measured gain was noisy (~30–60 µs/call in
   microbench) and it weakens a documented guard. Probably not worth it.
7. **Do not do:** replace the box disjunction with row-value/mixed predicates;
   convert chunk SQL to prepared/generic statements as a default; split
   `complete_migration_boundary` into multiple statements; deprecate PostgreSQL
   17 for these changes.

For future benchmarks using PG18, fix the harness's `pg_stat_wal.wal_sync`
query (version-aware) and PG18 volume-mount path first; otherwise the measured
baseline can use `BENCH_COLLECT_STATS=0` or a direct SQL harness as done here.

---

## 8. Reproduction notes

- **Image:** `scripts/build-postgres-image.sh postgres:18-alpine` produced
  `dml-utils-postgres:18-alpine` (PostgreSQL 18.6, `pg_background` 2.0.4,
  `plpgsql_check` 2.10.10).
- **Container setup:** the benchmark `setup.sh` volume mount is incompatible
  with PG18's versioned data directory, so a scratch container
  `dml_utils_benchmark_opt_pg18` was started with the data volume mounted at
  `/var/lib/postgresql` and the same server settings; the repository's
  `ddl_utils` and `dml_utils` Liquibase changelogs and the deterministic
  `benchmark/sql/create-*.sql` fixtures were applied with the same Liquibase
  image (`liquibase/liquibase:5.0.4`), `BENCH_PK_COLUMNS=4`, `BENCH_ROWS=1e6`.
  The container and scratch objects were removed/restored after measurement;
  no repository code or benchmark scripts were edited.
- **Statement counts:** measured with `pg_stat_statements` (`track=all`,
  `track_planning=on`), reset before each run, filtered to the current database
  and excluding the stats queries themselves. 100-chunk vs 10-chunk runs were
  used to isolate per-chunk statements from run-fixed setup and
  boundary-insert work.
- **Microbenchmarks:** warm PL/pgSQL loops with `clock_timestamp()` around
  1,000 iterations (or 200 `EXPLAIN (FORMAT JSON, SUMMARY ON)` iterations per
  planning case), resetting `pg_stat_statements` where call/plan counts were
  needed. Scratch variants were applied with `CREATE OR REPLACE` only in the
  scratch database and restored from saved `pg_get_functiondef` output.
- **Baseline table:** `benchmark.bench_source` 4-column PK, 1M rows; scratch
  planner tables `opt.k4` (clustered), `opt.k4r` (random heap), `opt.k3`,
  `opt.k3r`, `opt.ttext4`, `opt.k4n`, `opt.k4z`; `EXPLAIN (ANALYZE, BUFFERS)`
  was run twice per scenario and the warm second run summarised.
- **Caveat:** host timing was visibly bimodal/noisy on this machine (shared
  host; individual runs of the same code varied from ~1.0 to ~1.8 ms/chunk in
  async noop). Deterministic statement/plan counts, planning microbenchmarks,
  and paired alternating runs were therefore weighted more heavily than single
  end-to-end runs.

## 9. Code references

- `procedures/dml_utils_lib/run_migration_worker.sql` — loop, stop checks (top ~139–171, post-claim ~227–254, retry
  sleep ~411–445, throttle ~472–504),
  claim (~193–225), render (~301–321), execute/progress (~323–351), commit (~474).
- `functions/dml_utils_lib/migration_run_attempt_failed.sql`,
  `migration_run_coordinator_alive.sql`,
  `migration_run_processing_lock_key.sql` — stop-check SQL functions.
- `functions/dml_utils_lib/claim_next_migration_boundary.sql`,
  `migration_chunk_render_inputs.sql`, `migration_key_pair_values.sql` — claim
  and render-input path.
- `functions/dml_utils_lib/prepare_chunk_sql_render.sql`,
  `render_prepared_chunk_sql.sql`, `build_chunk_boundary_literals.sql`,
  `build_chunk_range_boxes.sql` — render path and box predicate.
- `functions/dml_utils_lib/complete_migration_boundary.sql` — completion CTE.
- `sql_changes/007-create-migration-tables.sql` (`migration_boundary_key_check`),
  `sql_changes/006-create-migration-key-check.sql`
  (`migration_key_is_canonical`), `functions/dml_utils_data/check_migration_boundary_leaf.sql`,
  `triggers/dml_utils_data/migration_boundary_leaf.sql` — trigger/check work.
- `benchmark/run.sh` (`pg_stat_wal.wal_sync` query),
  `benchmark/setup.sh` (PG17 data mount path) — PG18 tooling notes.
- Prior context: `docs/adr/0007-chunk-execution-in-long-lived-workers.md`,
  `docs/adr/0008-boundary-authoritative-progress.md`,
  `docs/proposals/2026-12-14-chunk-execution-overhead.md`.
