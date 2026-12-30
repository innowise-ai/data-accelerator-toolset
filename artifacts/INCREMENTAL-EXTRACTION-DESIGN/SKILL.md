---
name: incremental-extraction-design
description: Designing or reviewing the extract half of an ingestion pipeline from any source - choosing between a full snapshot, a watermark and change data capture, proving the watermark is trustworthy (who sets it, commit order, ties, precision), persisting it only after the data lands, an overlap window for late changes made safe by an idempotent load, finding deletes a watermark cannot see, landing raw data immutably so a replay never re-pulls the source, API extraction with cursor pagination, backoff on 429 and 5xx, mid-stream checkpoints and a completeness check, and managed EL tools against custom code. Use when building or reviewing an extraction from a database, an API, files or a SaaS tool, when an incremental load misses or duplicates rows, or when choosing between Fivetran, Airbyte or similar and writing the connector yourself.
---

# Designing incremental extraction

An extraction that reads less than everything has to answer two questions on
every run: what changed since last time, and how it knows it has seen all of
it. A wrong answer to either fails silently. The run succeeds, the row counts
look plausible, and the rows that were missed never come back, because the
next run starts after them.

This skill covers the decisions that hold for any source: the extraction mode,
the watermark, late changes, deletes, where the raw data lands, APIs, and
whether to write the extractor at all. Its neighbours go deeper on one part
each:

- [postgres-source-extraction](../POSTGRES-SOURCE-EXTRACTION/SKILL.md) for a
  PostgreSQL source: keyset batches, query plans, indexes, and the load the
  job puts on the production database.
- [idempotent-write-design](../IDEMPOTENT-WRITE-DESIGN/SKILL.md) for the load
  that makes repeated rows harmless. Every overlap below depends on it.
- [medallion-layer-boundaries](../MEDALLION-LAYER-BOUNDARIES/SKILL.md) for
  what the raw (bronze) layer holds and the load metadata on each row.
- [backfill-planning](../BACKFILL-PLANNING/SKILL.md) for re-reading a
  historical period on purpose.
- [connector-connection-hardening](../CONNECTOR-CONNECTION-HARDENING/SKILL.md)
  for timeouts and reconnects in the code that talks to the source.

Change data capture (reading the database's log) is named here as an option,
not designed; it is a different tool with its own operational cost.

## What this skill changes

The work product is extraction code and its state handling in the repository.
Against the source and the landing zone, everything this skill needs is a read:
the source's schema, triggers and defaults, counts over a closed window, the
landed rows and the stored watermarks. Run those freely on the connection the
user gives you, keeping each query bounded to a window or a key range so it does
not scan a production table end to end. The one exception is the key-and-hash
comparison under [Prove it, do not assume it](#a-watermark-you-can-trust),
which reads every key on purpose, because a window would hide the very writes
it looks for. It is not a free read: run it on a replica, or by key range at a
quiet hour, and only with the source owners' agreement.

Anything that changes the source is a proposal for its owners, never a step to
run: a trigger that maintains `updated_at`, an index for the extraction query,
enabling change tracking or a replication slot, a new API scope. Say what it
changes and what it costs them, and wait. Rewriting or deleting landed raw data,
or moving a stored watermark by hand, changes what every later run reads;
confirm it with the user first and record the old value.

## First: choose the mode

| Mode | Reads per run | Sees deletes | Main risk |
|---|---|---|---|
| Full snapshot | The whole table or endpoint | Yes, by absence | Cost grows with the source, not with change |
| Incremental by watermark | Rows changed since the last position | No | A watermark that does not move on every change |
| Change data capture | The database's change log | Yes | Log retention and connector operations on the source |

**Start with a full snapshot and move off it only when it is measurably too
slow or too expensive.** A snapshot needs no state, sees deletes, and repairs
itself: whatever went wrong yesterday, today's copy is complete. Small tables,
dimension and reference tables, and anything with a few million rows that the
source can serve in minutes usually stay here. Landing each snapshot as its own
dated batch keeps history, and comparing two consecutive snapshots by key gives
inserts, updates and deletes without any source support. Compare only
snapshots proven complete: one that ended early makes every row it missed look
deleted, so check its row count against the source before comparing.

**Incremental by watermark** is for tables whose full read costs too much for
how often the data is needed: large fact and event tables, or a source that
cannot bear a full scan every hour. Its cost follows the volume of change, and
its correctness rests entirely on the watermark, so the next two sections are
the work.

**Change data capture** is for when deletes and every intermediate version of
a row matter, change volume is high, or no column can serve as a watermark. It
reads the database's log (PostgreSQL logical decoding, the MySQL binlog, SQL
Server CDC, Oracle redo through a connector such as Debezium), so it sees what
a query never can. It also needs the source owners to enable the log, give the
connector a role and keep the log long enough, and an unread PostgreSQL
replication slot keeps WAL on the primary until its disk fills. Choose it as an
operational commitment, not as a fix for a watermark that was never checked.

Between the last two, some engines track changed keys for you. SQL Server
Change Tracking returns the keys of rows inserted, updated or deleted since a
version, which covers deletes without reading the log; if the stored version
falls below `CHANGE_TRACKING_MIN_VALID_VERSION`, the retained history no longer
reaches it and the table has to be re-read in full.

## A watermark you can trust

A watermark is a column whose value moves forward with every change, plus a
stored position in it. `WHERE updated_at > :last` is the usual shape, and it is
correct only if five things hold. Check each one on the real source before
writing the job.

**Every write path sets it.** A trigger, MySQL's `ON UPDATE` clause, or a column
the engine maintains itself, such as SQL Server's `rowversion`, sets the value
on every update and is reliable. A plain column default (`DEFAULT now()`) is
not: it fills the column only when a row is inserted without a value, so it
covers inserts and says nothing about updates. A value the application sets is
only as reliable as every writer: a bulk fix, an admin script or a second
service that updates the table without touching the column produces changes
the extraction never sees. Read the triggers and column defaults, and ask the
owners who else writes the table. MySQL's `ON UPDATE CURRENT_TIMESTAMP` fires
only when some other column's value actually changes, and a statement that
sets the column itself writes whatever value it gives. A soft delete must move
the watermark too, or it is invisible.

**It is never NULL, or NULL rows have their own path.** A range predicate is
never true for NULL. In a source that fills `updated_at` only on the first
edit, a new row is not extracted until someone changes it, and every run stays
green. Count the rows where the column is NULL. When the count is not zero,
extract by `COALESCE(updated_at, created_at)`, which needs an index on that
expression to stay cheap, or read inserts separately by `created_at` or by key.

**It is in commit order, or the job stops short of now.** Most timestamps are
taken when a statement or transaction starts, but the row becomes visible when
the transaction commits. A row stamped 10:00:00 by a transaction that commits
at 10:00:40 is invisible to a run at 10:00:20, and that run's position is
already past it. Sequences and auto-increment ids have the same gap: the value
is allocated at insert, so id 101 can commit before id 100. Two fixes, often
used together: cap each run at an upper bound of now minus a lag longer than
the longest write transaction, and re-read an overlap below the stored position
(next section). SQL Server's `rowversion` has a precise form of the first:
`MIN_ACTIVE_ROWVERSION()` is the lowest value still held by an open
transaction, so reading below it never skips an uncommitted row.

Change data capture has no late-commit gap for a different reason: it delivers
whole transactions in commit order. A single change inside the log still has
its own position, separate from its transaction's commit (Oracle's `SCN` beside
`COMMIT_SCN`, a PostgreSQL change's LSN beside the commit's LSN), and those
follow the order of the writes, not of the commits. T1 writes at 100, T2
writes at 110 and commits at 120, T1 commits at 130: a consumer that stored 110
and skips everything at or below it drops T1's row. Resume from the last commit
position processed, never from a change's own position. Oracle's
`ORA_ROWSCN` exposes the commit SCN to a query, but by default per data block
rather than per row, as an upper bound for every row in the block. It errs
toward reading too much, which an idempotent load absorbs, rather than too
little.

**Ties have a tie-breaker.** A bulk update gives thousands of rows the same
timestamp. A batch that ends in the middle of them skips the rest with `>` or
repeats the first part with `>=`. Resume from the pair (watermark, unique key)
and compare the pair, as
[postgres-source-extraction](../POSTGRES-SOURCE-EXTRACTION/SKILL.md) shows.
Second-precision timestamps, the MySQL default, make ties the normal case.

**Its value survives the round trip.** A microsecond timestamp stored through a
millisecond client or a JSON serialiser comes back truncated. A timestamp
without a time zone is read in the session's zone, so a job and a source in
different zones, or a daylight-saving change, shift the window by hours. A
timestamp written by application servers is only as ordered as their clocks: a
host running a minute behind writes rows below a watermark the others already
passed. Store the watermark in the source column's own type and precision.

**Prove it, do not assume it.** Read every key of the source table with a hash
of its row at one moment, wait until the incremental runs have covered that
moment plus the overlap, and compare with the latest landed version of each key.
Do not select the source side by the watermark: the writes that never move it
are exactly the ones such a filter hides. A key that never landed is an insert
the extraction missed; a hash that differs from the latest landed version is an
update it missed, unless the row changed again after the moment of the read
(the later landed version then has a watermark past it). On a large table,
compare a range of keys rather than all of them. Run this once before trusting
a new extraction, and on a schedule afterwards if the source has writers you do
not control.

## Store the position only after the data lands

The stored position is the value from the last row actually extracted, with its
tie-breaker, never the run's start time or the upper bound. A run that read up
to 09:58 because nothing changed after it must not record 10:00. "Last" needs
an order: read in `(updated_at, id)` order and store the greater of the old
position and the last row read, because the overlap below starts under the old
position and the row that set it may since have been updated or deleted. A run
that returned no rows keeps the old position; a job that stores `max()` of an
empty result writes NULL, and every later run matches nothing. A missing
position fails the run rather than defaulting to the beginning or to now.

The hand-over from the initial full load is the one exception to "never the
run's start time". A full load paged by key runs for hours, and a row it read
in the first minutes can change while it reads the rest. The highest
`updated_at` it extracted is then past that change, so a position taken from
its rows skips it. Set the first incremental position to the time the initial
load started, on the source's clock, minus the commit lag; the first
incremental runs then re-read everything changed during the load, which the
idempotent load absorbs. A load read from one consistent snapshot narrows the
re-read but does not remove the lag. The option that gives a snapshot depends
on the engine: `REPEATABLE READ` in PostgreSQL and MySQL InnoDB, `SNAPSHOT`
isolation in SQL Server (where `REPEATABLE READ` instead holds shared locks on
every row read until the end and blocks the application's updates), or an
export taken at a known log position. A transaction open for hours has its own
cost on the source; in PostgreSQL it stops vacuum, as
[postgres-source-extraction](../POSTGRES-SOURCE-EXTRACTION/SKILL.md#long-transactions)
explains, so ask the owners first. Even then, start from the snapshot's time
minus the commit lag: a row stamped before the snapshot can commit after it.

Order matters more than storage. Land the batch durably first, then advance the
position. If the job crashes between the two, the next run reads the same rows
again, which an idempotent load absorbs. The opposite order loses the batch for
good: the position says it is done, and nothing will read it again. Writing
both in one transaction, or deriving the position from the landed batch's own
metadata, removes the gap entirely.

Keep the positions as an append-only history per source table (run id, window
read, position started from and reached, rows landed), not one overwritten
value. It answers "which run loaded this", lets a replay start from a known
point, and shows a stalled position as a flat line instead of nothing. Never
take the position from the target, `max(updated_at)` of the table being loaded:
[idempotent-write-design](../IDEMPOTENT-WRITE-DESIGN/SKILL.md#a-watermark-read-from-the-target-is-not-a-parameter)
explains why a retry then skips what a failed run did not finish.

A scheduler's interval (Airflow's `data_interval_start` and `data_interval_end`)
is an alternative to stored state: each run reads a fixed window, so a re-run
reads the same window and a backfill is a range of runs. On Airflow 3 a cron
`schedule` gives a zero-width interval by default (`create_cron_data_intervals
= False`), so `start <= updated_at < end` returns no rows on every run and
every run succeeds; set `CronDataIntervalTimetable` on the DAG or turn that
setting on, as [airflow-dag-testing](../AIRFLOW-DAG-TESTING/SKILL.md) explains.
A fixed interval suits sources whose
lateness is bounded. A state-driven position suits sources where runs are
skipped or the volume per interval varies widely. Either way, record the window
each run actually read.

## The overlap window for late changes

Even a well-maintained watermark sees changes late: long transactions, replica
lag, an API's search index catching up, a source that reprocesses yesterday.
An overlap makes each run start some distance below the stored position, so a
change that became visible after the previous run had passed it is still read.

```sql
SELECT id, updated_at, status, amount
FROM orders
WHERE updated_at >= :last_position - INTERVAL '2 hours'
  AND updated_at <  :upper_bound      -- now minus the commit lag
ORDER BY updated_at, id
```

The overlap re-reads rows the previous run already landed. That is safe only
when the load is idempotent: raw batches land as their own units, and the next
layer keeps one version per key, choosing the latest by the source's version or
watermark column, never by load time alone, so a re-read older version does not
overwrite a newer one. Extraction time is the tie-breaker when two versions
share a watermark value, which second precision makes common, as
[medallion-layer-boundaries](../MEDALLION-LAYER-BOUNDARIES/SKILL.md) orders it.
With an append-only load and no deduplication, every overlap duplicates rows.

**Size it from measured lateness, not from a round number.** Every landed row
carries its run id (see
[medallion-layer-boundaries](../MEDALLION-LAYER-BOUNDARIES/SKILL.md)), and the
position history kept per source table records the position each run started
from. For each
version of a row, a (key, watermark value) pair, find the run that first landed
it, and measure how far its watermark was below the position stored when that
run started: that distance is the overlap it needed. A version at or above the
stored position needed none, however long it waited for the next run. Leave out
the initial load and backfills, whose rows are old by design. This distance
can never exceed the overlap in use, because rows below it are never read: with
a 2-hour overlap an update 5 hours late is not landed and not measured, and
with no overlap every distance is zero. So measure with a deliberately wide
overlap first, for a few weeks, or take the lateness from the key-and-hash
comparison, which does not depend on the overlap. Take the high percentiles,
including month-end and any reprocessing, and set the overlap above the
maximum with margin. Later on, a measured maximum close to the current overlap
is a sign that rows beyond it are being missed, not the real maximum. The cost
is re-reading the overlap on every run, so a three-day overlap on an hourly job
reads each row seventy-two times; when the lateness is that long, a daily run
with a wide overlap plus an hourly run with a narrow one is usually cheaper.

**Watch for rows later than the overlap.** The scheduled comparison of key sets
above finds them. When it does, widen the overlap or fix the source behaviour
that made them late; a backfill of the affected window repairs the data in the
meantime.

## Deletes are invisible to a watermark

A hard-deleted row has no watermark value to find. If the target must reflect
deletes, there are three ways, in order of cost to the source:

- **A soft delete in the source.** The application sets `deleted_at` (and moves
  the watermark) instead of removing the row. The delete is then an ordinary
  update. This needs the source owners' agreement, and every delete path,
  including cleanup jobs, has to follow it.
- **A periodic key reconciliation.** Read only the primary keys of the source
  (a narrow, cheap read) and mark target rows whose key is gone. Compare only
  target rows that were extracted before the key list was read. A row inserted
  and extracted between the two reads is missing from the key list, and a
  naive anti-join marks it deleted. Before marking anything, prove the key list
  is complete: the read ended on its own end signal and its count matches a
  count of the source taken the same way. A key read that stopped at 60% of the
  keys would otherwise mark the other 40% deleted. Stop for a person when the
  share of keys newly marked deleted in one run passes a threshold set from the
  usual delete rate. Mark the row deleted with the time of detection rather than
  removing it, so a key that reappears later (a re-insert, or a reconciliation
  that slipped through on incomplete input) can be told apart and restored. The
  cadence is how stale deletes may be.
- **Change data capture**, which carries every delete as an event.

A source that truncates and reloads a table, or rebuilds it under the same
name, breaks every watermark at once: positions jump or go backwards and keys
are reused. The stored position never goes down by the rule above, and an
overlapped run reads below it as normal, so neither is the signal. Compare the
source's own `max(updated_at)` with the stored position, together with its row
count: a source maximum below the stored position, or a row count down
sharply, means the table was rebuilt. Fall back to a full snapshot rather than
continuing incrementally.

## Land raw data immutably, transform downstream

Write each extract as received to a raw layer that is only ever appended to,
with load metadata on every row: source, extraction time, run id, the window
read. Transformation, deduplication, casting and filtering happen downstream,
from the raw layer.

The reason is replay. A bug in a transformation is then fixed by re-running it
over raw data the platform already has. Without the raw layer, the fix means
pulling the source again, and the source may no longer hold that history,
may have changed it since, or may rate-limit a large re-read. A filter applied
during extraction ("skip test accounts") is applied forever, because nothing
downstream can bring those rows back.

Selecting columns is not transforming. List them rather than reading `*`, so a
new source column enters the pipeline on purpose instead of changing the load's
shape without review, as
[postgres-source-extraction](../POSTGRES-SOURCE-EXTRACTION/SKILL.md) also
does. The list has a cost: a column left off it never reaches raw, so raw
cannot replay it. Compare the list with the source's columns on every run and
alert on a difference, so a new column is a decision rather than a silent
drop, and know that adding a column later needs a re-read of the rows that
already landed without it.

Make each raw batch replaceable as a unit until it completes. Write it under a
path or partition keyed by the source table, the window and a batch number,
with the run id as a column, to a temporary name first, and make it visible
only when complete. A rename does that only where the file system makes it
atomic (HDFS, a local disk). On object storage such as S3 a directory rename
is a copy that can fail halfway and that readers can see in progress, so
publish with a table-format commit (Delta Lake, Iceberg) or a marker file
written last that readers check.
A failed run then leaves either nothing or a whole batch. A retry of a batch
that never completed reuses its number and replaces the partial one; a re-read
of a window whose batch completed takes the next number, so a re-read that
fails halfway can never touch the completed batch, and the completed batch's
marker never makes the new one's partial files visible.

A completed batch is never overwritten. A re-read of the same window returns
the source's versions as they are now, not as they were then: a row stamped
10:05 and updated again at 12:00 has left the 10:00-11:00 window, so
overwriting that batch would delete the only copy of its 10:05 version. Land a
re-read of a completed window as a new batch, under the next batch number, and
let the next layer deduplicate.

## APIs

An API adds three failure modes to everything above: pages that shift while
being read, rate limits, and a run that stops early while looking complete.

### Pagination

Use cursor or keyset pagination when the API offers it: a `next` token or a
"`since_id` / `updated_after` plus sort" pair. Offset and page-number paging
shift under the reader when rows are inserted or deleted during the run, so
some rows are read twice and some never; it is acceptable only for a small,
static result. When offset is all there is, cut the run into windows small
enough to be stable, sort by a unique key, and deduplicate.

An API's own incremental filter (`updated_since`, `modified_after`) has the same
trust questions as a column: which writes move it, whether the bound is
inclusive, and at what precision. Read the documentation, and where it is
vague, use the inclusive form with an overlap and deduplicate. Search and list
endpoints backed by an index are often eventually consistent, so the newest
changes appear minutes after they happen; that is a commit lag, handled with
the same upper bound.

Many search endpoints stop at a fixed number of results per query whatever the
paging. A window that matches more is silently truncated. Split the window
until each query returns fewer than the cap. Splitting by time has a floor: a
bulk edit that stamped 5,000 records with the same second still fills a
1,000-result cap in a one-second window. When the smallest window still reaches
the cap, split by a second filter (an id range, a status), or fail the run and
use the API's export or bulk endpoint. A query that returned exactly the cap is
never treated as complete.

### Rate limits and transient errors

Retry on 429, 408 and 5xx responses, and on connection errors for requests that
are safe to repeat (GET, or a write carrying an idempotency key). Two other
4xx responses can succeed later. A 403 that carries rate-limit headers or a
rate-limit error in its body is a throttle (GitHub, for one, answers an
exceeded rate limit with 403 or 429); treat it as a 429. A 401 from an access
token that expired mid-run gets one token refresh and one retry. Do not retry
the rest; they will fail the same way and burn the quota.

When the response has a `Retry-After` header, wait what it says; it is either
a number of seconds or an HTTP date. Otherwise wait for the reset the API
documents in its own header: GitHub, for one, says not to retry while
`x-ratelimit-remaining` is 0 until the UTC epoch second in `x-ratelimit-reset`.
Retrying before the reset only spends the capped attempts on a quota that is
still empty. Only when neither header is present, back off exponentially with
jitter: wait a random time between zero and `min(cap, base * 2 ** attempt)`.
Without the randomness, workers that failed together retry together, and the
API sees the same spike again at each step. Cap the attempts and the total
wait, then fail the run loudly; a job that retries forever looks the same as
one that is working.

The quota never belongs to the worker. Depending on the API it is counted per
credential, per user, per app, or for the whole account, where every
integration installed on it draws from one daily limit. Parallel workers with
their own backoff still exceed it together, so share one limiter between them
whose scope matches what the API documents; when the quota is shared with other
integrations, leave them headroom. Slow down before the limit when the API
reports the remaining quota in a header.

### Checkpoints mid-stream

A long pull that fails after an hour should not start again from the
beginning. Stage each page durably under the window's unpublished batch, then
record the window and the cursor reached. Staged pages are kept across
restarts, and a restart resumes from the cursor into the same staged batch, so
the pages already read are still there when it finishes. The same order as for
the watermark applies: stage, then checkpoint, so a crash between the two
repeats one page rather than losing it. The batch is published, and the
watermark advanced, only when every page is present and the pull ended on the
API's end signal. Some cursors expire after minutes or are tied to a session;
when a resumed cursor is rejected, discard the window's staged pages and
restart it from its beginning.

### Is the pull complete?

A run ends correctly only when the API said there is no more: no next cursor,
or the documented end signal. These also end the loop and look the same in the
logs:

- An empty page returned during an outage, or a 200 response with an error in
  the body.
- An exception or timeout caught by a generic handler, after which the loop
  exits normally.
- A result cap reached, as above.

So record, per window, how many pages and rows were read and why the loop
stopped. When the API reports a total count, compare it, knowing that many
totals are estimates. Where the source can be queried another way (an export,
a report, a count endpoint), compare a closed window now and then. A run that
did not end on the API's own end signal fails, and does not advance the
watermark.

## Files and object storage

For files dropped by another system, the position is the set of files already
loaded, not a modification time. A file can be rewritten in place under the
same name, or uploaded late with a timestamp older than files already loaded.
Record each loaded file with its size and ETag or checksum, and load what is
new or changed. Wait until a file is complete before reading it: a marker file,
a rename into the read location, or a size that has stopped changing. Databricks
Auto Loader and Snowflake `COPY INTO` keep this record themselves (Snowflake
keeps its load metadata for 64 days); a hand-written job has to. Auto Loader
does not load changed files by default: with `cloudFiles.allowOverwrites` at
its default of `false` each file is processed exactly once, so a corrected file
uploaded under the same name is silently ignored. Turning it on re-reads the
file, and the rows from its earlier version are still in the target, so the
next layer has to replace them rather than add to them.

## Managed EL or your own code

Managed tools (Fivetran, Airbyte, and code-first libraries such as dlt or
Singer taps) bring maintained connectors, stored state, retries and schema drift
handling. For a common database or SaaS source, that is months of connector
work you do not write or maintain. They come in two kinds: hosted services
(Fivetran, Airbyte Cloud) and tools or libraries you run yourself (Airbyte's
open-source platform, dlt, Singer taps). Write your own when no maintained
connector exists or it lacks the objects you need, or when the extraction's
load on the source has to be controlled precisely. Two more reasons, that data
may not pass through a third-party service or that volume-based pricing at
your volume costs more than the code, rule out a hosted service only; a
self-hosted tool or library running inside your network answers both.

A managed tool does not remove the questions above, it answers them its own
way. Before relying on one for a source, find out:

- Which cursor or change mechanism it uses for each table, and whether that
  column is trustworthy in this source. A cursor column the application does not
  maintain misses changes in a managed tool as well.
- How it represents deletes: a soft-delete column, a CDC mode that needs the
  log enabled, or not at all in its plain incremental mode.
- Whether its incremental mode may deliver the same row more than once, and
  so whether the next layer must deduplicate by key.
- How it handles a new, removed or retyped source column, and whether that
  reaches the readers downstream without review.
- What it does after a failed sync, and whether a re-sync of one table is
  possible without re-reading all of them.

## Reviewing an existing extraction

| In the job | Why it goes wrong |
|---|---|
| Incremental where a full snapshot would be cheap | State and deletes to manage, with nothing gained |
| Watermark column set by the application, unchecked | Writes from other paths are never extracted |
| Watermark NULL until a row's first update | New rows are not extracted until someone edits them |
| Upper bound at the current time, no overlap | Rows committed late are skipped for good |
| Position set to the run's clock time or the upper bound | Same as above, and skips rows on a lagging replica |
| Position stored before the batch is landed | A crash loses the batch permanently |
| Position read from `max()` of the target | A retry skips what the failed run did not finish |
| Overlap with an append-only load and no deduplication | Every overlap duplicates rows |
| Deduplication that keeps the last row loaded, not the latest version | A re-read older version overwrites a newer one |
| No delete handling, and the target must reflect deletes | Deleted rows live on in the warehouse |
| Key reconciliation without a completeness check | A key read that ended early marks live rows deleted |
| A re-read of a completed window overwrites its raw batch | Versions changed since are lost from raw for good |
| Filters, casts or deduplication during extraction | A fix downstream needs a full re-pull of the source |
| Offset paging over data that changes | Rows read twice or never |
| Retries without jitter, or per-worker limiters | Retries arrive in synchronised spikes and exceed the shared quota |
| Loop that ends on any exception or empty page | A partial pull is recorded as complete |

## Verify before calling it done

- **Run the same window twice against a frozen source** (a copy, or a window
  nothing writes to any more, as
  [idempotent-write-design](../IDEMPOTENT-WRITE-DESIGN/SKILL.md) describes).
  A retry of a batch that never completed replaces it under the same batch
  number; a re-read of a completed window lands under the next one; either
  way the deduplicated layer is unchanged by the second run.
- **Kill a run mid-way and resume it.** The result equals an uninterrupted run:
  no missing pages, and repeated ones absorbed.
- **Compare with the source.** The key-and-hash comparison from
  [A watermark you can trust](#a-watermark-you-can-trust) finds no key or version the runs
  missed. A row count works only where rows are not updated: for an
  insert-only table, the raw rows of one closed window, without the overlap's
  repeats, equal the source's count for the same predicate. For a table whose
  rows are updated, a later count of the same window is lower, because updated
  rows have moved out of it; record the source's count at extraction time, in
  the same transaction or snapshot as the read, or rely on the key-and-hash
  comparison.
- **Make a late change and a delete in a test source.** The late change (a row
  whose watermark value is older than the stored position, within the overlap)
  is picked up by the next run, and the delete is reflected by the chosen
  mechanism within its cadence.
- **Fail a run on purpose.** The stored position did not move.

## What to report

The mode chosen and why, the watermark column and the evidence that it is
trustworthy (who sets it, commit lag, precision), the overlap and the
measurement behind it, how deletes are handled and how stale they may be, where
the raw data lands and how a batch is replaced, and for an API the pagination,
retry and completeness handling. Then the verification run: which checks ran,
on which data, and their results. If a check could only run on a small copy, or
not at all, say so; a clean run on a test source is not evidence about late
commits on production.
