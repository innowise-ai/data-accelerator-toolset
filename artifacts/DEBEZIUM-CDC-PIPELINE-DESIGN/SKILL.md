---
name: debezium-cdc-pipeline-design
description: Replicating a PostgreSQL, MySQL or SQL Server database through Debezium change data capture so that the target converges to the source - enabling the log on each database, the initial and incremental snapshot, landing events raw, a merge on the primary key guarded by log position in every branch so replays and out-of-order events converge, deletes and tombstones without resurrected rows, and the replication slot, binlog and retention traps that fill the source's disk or force a re-snapshot. Reads by default and confirms every change to the source. Use when setting up or reviewing a Debezium connector or the job that applies its events to a warehouse or lake, when a pipeline needs the deletes that watermark extraction cannot see, or when a CDC target has drifted from its source.
---

# Debezium change data capture

Change data capture reads a database's transaction log and turns every committed
insert, update and delete into an event. Debezium does this for PostgreSQL,
MySQL, SQL Server and other databases, usually as Kafka Connect source
connectors that write one topic per table. Unlike extraction by an `updated_at`
watermark, it sees deletes, sees every intermediate version of a row, and does
not depend on the application setting a timestamp.

Debezium delivers at least once. After a crash or restart it re-sends the events
since its last committed offset, a snapshot that was interrupted starts again,
and a Kafka topic can be read again from any offset. So the stream is right only
if applying it is: the target has to end in the source's state whether an event
arrives once, twice, or after a newer event for the same row. Most CDC targets
that drift from their source drift because of the apply step, not the connector.

This skill covers both halves: setting up capture without harming the source,
and applying the events so the target converges.

Neighbours:

- Batch extraction from PostgreSQL by an `(updated_at, id)` keyset, when CDC is
  more than the job needs: [postgres-source-extraction](../POSTGRES-SOURCE-EXTRACTION/SKILL.md).
- Idempotent writes in general, and the run-twice test:
  [idempotent-write-design](../IDEMPOTENT-WRITE-DESIGN/SKILL.md). The merge
  below is that skill's merge with a log position in place of a timestamp.
- Applying a change feed on Databricks with `AUTO CDC`, which does the ordering
  and delete handling below from a declaration:
  [databricks-declarative-pipeline-design](../DATABRICKS-DECLARATIVE-PIPELINE-DESIGN/SKILL.md).
- Building Type 2 history from the events rather than a current-state replica:
  [scd2-implementation](../SCD2-IMPLEMENTATION/SKILL.md).
- A column added, renamed or dropped at the source while capture runs:
  [schema-evolution-planning](../SCHEMA-EVOLUTION-PLANNING/SKILL.md).
- A Spark Structured Streaming query that reads the topics:
  [spark-streaming-query-design](../SPARK-STREAMING-QUERY-DESIGN/SKILL.md).

## Read only, unless the source's owner confirms a change

Everything needed to review a CDC setup is a read: the source's settings, its
replication catalog views, the connector's configuration and status, and the
target. Run those freely against the connections the user gives you.

Enabling capture changes someone else's production database. `wal_level`, a
publication, a replication slot, `binlog_format`, binlog retention,
`sp_cdc_enable_table` and the cleanup job's retention all affect the
application that owns it, some need a restart, and some make that database keep
log it would otherwise discard. Each one is a proposal: say what it changes, what
it costs the source, whether it needs a restart, and who has to run it, then
wait for the user to confirm. Dropping a replication slot or resetting
connector offsets is destructive in a different way: it loses the connector's
position, and the only way back is a new snapshot.

Recommend a dedicated role for the connector with only the privileges capture
needs, listed per database in [references/source-setup.md](references/source-setup.md).

## First: is CDC the right tool?

CDC costs more to run than a batch extraction. The source keeps log for the
connector, so a stalled connector becomes the source's problem; there is a
connector to operate and monitor; and the source's owners have to agree to all
of it. It is worth that cost when:

- the target must reflect **hard deletes**, which a watermark query cannot see
  because the row is gone;
- the source does not maintain a trustworthy `updated_at`, so a watermark misses
  updates;
- consumers need **every version** of a row, not just the state at each
  extraction;
- the latency needed is minutes or less.

If none of these holds, a batch extraction by keyset with a periodic comparison
of the key set for deletes is simpler and puts less on the source.

## Enabling the log on the source

Debezium reads what the database already writes for its own replication, so the
log has to be on and carry enough of each row.

| Source | What has to be on | What it costs the source |
|---|---|---|
| PostgreSQL | `wal_level = logical` (restart), a publication listing the captured tables, a logical replication slot, `plugin.name=pgoutput` in the connector | The slot holds WAL until the connector confirms it; an unread slot fills the disk |
| MySQL | Binary log on, `binlog_format = ROW`, `binlog_row_image = FULL`, GTID mode recommended, retention long enough to outlast an outage | Binlog disk space for the retention period |
| SQL Server | `sp_cdc_enable_db`, `sp_cdc_enable_table` per table, SQL Server Agent running | Change tables, and a transaction log that cannot truncate past what the capture job has not read |

Each row has traps that do not show until production: on PostgreSQL a table
without a primary key in a publication makes the application's own `UPDATE` and
`DELETE` on it fail; on MySQL managed services keep binlogs for a short time by
default; on SQL Server a new column is not captured until a new capture
instance is created. The commands, the checks, the grants and these traps are
in [references/source-setup.md](references/source-setup.md).

## What an event carries

A Debezium change event has a key (the row's primary key) and a value with:

- `op`: `c` create, `u` update, `d` delete, `r` read (a snapshot row), and `t`
  truncate where captured;
- `before` and `after`: the row's state before and after the change. A create
  has no `before`, a delete has no `after`;
- `source`: where the change came from, including the log position (below), the
  transaction id and whether the event belongs to a snapshot;
- `ts_ms`: when the connector processed the event, not when the source
  committed it. `source.ts_ms` is the commit time; neither is an ordering key.

After a delete, the connector also writes a **tombstone**: the same key with a
null value, so that Kafka log compaction can eventually remove every record of
that key. A consumer has to accept a null value without failing and without
treating it as a row.

An update that changes the **primary key** arrives as a delete of the old key
(with its tombstone) and a create of the new key, not as an update. The two
events have different keys, so they can land in different partitions and be
applied in either order. That is harmless when each is applied to its own key,
and wrong if the apply step assumes a key never changes.

What `before` contains depends on the source. With PostgreSQL's default replica
identity, an update's `before` is empty and a delete's `before` holds only the
key columns. An apply step that reads old values from `before` gets nulls there.

## The order you apply by

Every event carries the position of its change in the source's log. That
position, not arrival order and not a timestamp, is what tells the apply step
which of two events for the same row is newer. On its own it is not enough: it
says nothing about a snapshot row against a streamed change on PostgreSQL, and
it restarts on another server. So build one sortable value per event where the
events land, `src_order`, from three parts in this order:

1. **An epoch**, a small number you increment when positions stop being
   comparable or a snapshot is repeated (below). Zero-pad it.
2. **A phase**: `0` for a snapshot row (`op = r`), `1` for a streamed change.
3. **The source position**, built so that it sorts as text:

| Source | Position fields in `source` | Into `src_order` |
|---|---|---|
| PostgreSQL | `lsn` | The 64-bit integer, zero-padded to 20 digits |
| MySQL | `file`, `pos`, `row` | The file's sequence number (the digits after its last dot), then `pos`, then `row`, each zero-padded |
| SQL Server | `commit_lsn`, `change_lsn`, `event_serial_no` | In that order. The LSNs are fixed-width hex strings; `event_serial_no` is an integer, so zero-pad it. Snapshot rows have `change_lsn` and `event_serial_no` null, which makes a concatenation null on most engines and the row unable to accept any later change, so write `00000000:00000000:0000` and `0` for them |

Two properties make the position usable as a guard between streamed changes,
and both are worth checking rather than assuming:

- **It increases for each change to one row.** Across different rows the order
  can differ from commit order: on PostgreSQL `lsn` is where a change was
  written, not where its transaction committed, so a long transaction's changes
  have lower LSNs than a short transaction that committed first. For one row it
  holds, because the second writer waits for the first to commit before it can
  change the row. The guard below compares positions of one key only, which is
  why it is safe.
- **It is unique per change.** Two events for one key with the same position
  are the same change delivered twice, so the apply step can skip the second.
  This is why the guard below uses `>` where the timestamp merge in
  [idempotent-write-design](../IDEMPOTENT-WRITE-DESIGN/SKILL.md) uses `>=`: there
  a tie can be two different versions, here it cannot. One MySQL setting breaks
  this: with `binlog_transaction_compression = ON` the connector unpacks each
  transaction from one compressed binlog event, and the changes inside it share
  that event's `file` and `pos`, so two updates of one row in one transaction can
  carry the same position. This is read from the connector's code rather than
  observed. Check the setting; where it is on, append the Kafka partition offset
  to `src_order` as a last tiebreaker, and deduplicate the raw table on topic,
  partition and offset rather than on key and position.

**Why the phase.** A snapshot row and a streamed change cannot be compared by
position on PostgreSQL. A transaction that writes a row before the snapshot
point and commits after it is not in the snapshot, and its change streams
afterwards with an LSN lower than the snapshot rows' position. A guard on
position alone rejects it and keeps the snapshot's older value, with no error.
Within one epoch every streamed change outranks every snapshot row, and that is
correct on all three sources: the stream carries every change committed after
the snapshot, and a streamed change from before a snapshot row carries the
complete row as of its commit (apart from unchanged TOAST values, below), so
whatever is newer than it also streams. MySQL
and SQL Server positions follow commit order, so there the phase only confirms
what the position already says.

**When to increment the epoch.** Increment it, with the connector stopped and
every event of the old epoch landed, in two cases:

- **The connector moves to another MySQL server.** `file` and `pos` belong to
  the server the connector reads. After a failover, even with GTIDs, they
  continue from the new server's binlog and can compare lower than the positions
  already stored, so the guard rejects every new change while the connector looks
  healthy. A new snapshot alone does not help: its rows carry the new server's
  positions too. Increment the epoch on every failover; take a new snapshot in
  the new epoch if you also want one.
- **A snapshot is repeated for a table the target already holds**: a new
  snapshot after a lost slot or a purged log, or an incremental snapshot to
  resynchronise a table. See [Snapshot, then stream](#snapshot-then-stream) for
  what to do when it completes.

## Land the events raw first

Write the events, unchanged and append only, to a raw table or files before
applying them: key, `op`, `before`, `after`, the position and `src_order`,
`source.ts_ms`, and the Kafka topic, partition and offset. Apply from there into
the replica.

This is what makes the apply step repairable. A bug in the merge, a missed
delete or a column read from the wrong image is fixed by correcting the merge
and re-applying from the raw events into an empty replica, then swapping it in.
Re-applying into the damaged replica repairs nothing: each damaged row already
stores the order of its newest event, so the guard rejects that event again and
the run succeeds with the wrong values in place. If a rebuild is too large,
reset `src_order` for the affected keys first. Without the raw events the only
way to repair the target is a new snapshot of the source, which is the expensive
operation the whole design tries to avoid. Deduplicate the raw table on topic,
partition and offset, or on key and position, so a redelivered batch lands once.
This is the bronze layer in
[medallion-layer-boundaries](../MEDALLION-LAYER-BOUNDARIES/SKILL.md).

Kafka topics are not this record. Their retention ends, and a compacted topic
keeps only the latest record per key, so a replay from the topic is a replay of
current state, not of history.

## Apply: merge on the key, guarded by order in every branch

```sql
MERGE INTO replica.customers t
USING (
    SELECT id, name, email, op, src_order
    FROM (
        SELECT e.*,
               ROW_NUMBER() OVER (PARTITION BY id ORDER BY src_order DESC) AS rn
        FROM raw.customers_events e
        WHERE e.batch_id = :batch_id
          AND e.op IN ('c', 'r', 'u', 'd')   -- not tombstones or truncates
    ) ranked
    WHERE rn = 1
) s
ON t.id = s.id
WHEN MATCHED AND s.src_order > t.src_order AND s.op = 'd' THEN UPDATE SET
    is_deleted = TRUE, src_order = s.src_order
WHEN MATCHED AND s.src_order > t.src_order THEN UPDATE SET
    name = s.name, email = s.email, is_deleted = FALSE, src_order = s.src_order
WHEN NOT MATCHED THEN INSERT (id, name, email, is_deleted, src_order)
    VALUES (s.id, s.name, s.email, s.op = 'd', s.src_order);
```

`name` and `email` come from `after`; for a delete they are null, and the key
comes from the event key. Each part guards against a specific way of diverging:

- **Only row events reach the merge.** The raw table holds tombstones too, and
  a tombstone has the delete's key and no `op` or position. Unfiltered, it ties
  with its delete for `rn = 1`: PostgreSQL, Snowflake and Oracle sort nulls
  first under `DESC`, so the tombstone wins and the delete is lost. A tombstone
  for a key the target has not seen is inserted with a null order, which blocks
  every later event for that key. DuckDB sorts nulls last, so a test there
  does not show the first case. Truncate events have no key either; they are
  applied separately, as described under truncates below.
- **The order guard is on every matched branch, the delete included.** A
  delete without it lets a replayed old delete mark deleted a row that was
  inserted again after it. This is the most common defect in hand-written CDC
  merges, including widely copied examples: the update branch is guarded and the
  delete branch is not, so the merge is idempotent for updates and not for
  deletes.
- **An update or create clears `is_deleted`.** A key deleted and then inserted
  again at the source (a re-created customer, a reused id) must come back. A
  branch that updates the columns but leaves the flag set keeps the row hidden.
- **A delete for a key the target has never seen is inserted as a deleted row.**
  Dropping it, as `WHEN NOT MATCHED AND s.op <> 'd'` does, forgets that the key
  was deleted at that position. If an older create for the key arrives later (a
  replay, a reordering, a snapshot row restarted), nothing stops it, and a row
  deleted at the source appears in the target.
- **One event per key per batch.** When two events for one key are in the same
  batch, the merge either fails on the duplicate source key or applies them in an
  undefined order; [idempotent-write-design](../IDEMPOTENT-WRITE-DESIGN/SKILL.md)
  explains which engines do which. Keeping the highest position per key first
  makes the batch's result the last change's result. Only the latest state is
  kept; if every version matters, that is the history table, not this replica.

**Why not just apply in order.** A Kafka partition keeps the order of one key's
events, and a restart replays the tail in order, so an unguarded upsert does
converge in the simple case. It shows the row stepping back to an older state
while the replay runs, and it breaks as soon as anything reorders the events:
a change in the topic's partition count, a second connector or a re-snapshot
writing the same table, a batch job applying an older range after a newer one,
parallel apply of batches. The guard makes the result independent of all of
these, which is cheaper than proving none of them will happen.

**Unchanged large values on PostgreSQL.** With the default replica identity, an
update that does not touch a TOASTed column (large `text`, `jsonb`, `bytea` or
array values) does not carry its value. Debezium writes a placeholder in its
place, `__debezium_unavailable_value` unless `unavailable.value.placeholder`
changes it, and a merge that copies it overwrites the real value. The
placeholder means "unchanged since this key's previous change", which a test on
the winning event alone cannot honour: when one batch holds an update that sets
the column and a later one that does not, `rn = 1` keeps the later one and its
placeholder, and a key the target has not seen yet would be inserted with the
literal placeholder.

Two ways out:

- **`REPLICA IDENTITY FULL`** on the table puts the whole old row in the WAL, so
  every update carries every value. It costs log volume on every update and
  delete. Prefer it for `bytea` and array columns: the placeholder reaches them
  as bytes (base64 with the JSON converter) or as an array built from it, not as
  the text a comparison looks for.
- **A position per large column.** Store the column's own `src_order` next to
  it, take per key the newest event in the batch whose value is not the
  placeholder, and apply it whenever it is newer than the column's stored
  order, even when the row's guard rejects the event. The merge, tested on the
  cases below, is in [references/unchanged-toast.md](references/unchanged-toast.md).

**Flattened events.** The `ExtractNewRecordState` transform replaces the
envelope with the `after` row, which is easier to load and loses what the merge
needs unless configured to keep it. Add the operation and the position with
`add.fields` (for PostgreSQL `add.fields=op,source.lsn`, which become `__op` and
`__source_lsn`), and set `delete.tombstone.handling.mode=rewrite`. Its default,
`tombstone`, drops the delete event and keeps only the null-valued tombstone, so
a sink that skips null values never deletes anything. `rewrite` keeps the delete
as a row with `__deleted` set to `true`. Releases before 2.5 use
`delete.handling.mode` and `drop.tombstones` instead.

## Deletes: soft, hard, and the rows that come back

A soft delete (the `is_deleted` flag above) keeps the key and the position of
its delete in the target. That is what lets the guard reject an older event for
the key that arrives later. Readers see current rows through a view or model
that filters `NOT is_deleted`.

A hard delete removes the row, and the position with it. The next event for the
key meets no row, goes to `WHEN NOT MATCHED`, and is inserted whatever its
position: a replayed create brings a deleted row back, and nothing reports it.
When the published table must not hold deleted rows, for retention or privacy
reasons, keep the soft-deleted replica as the table the merge writes, publish a
filtered copy or view, and purge the deleted rows from the replica only once
they are older than any replay you would run. That horizon is a decision to
write down, the same one `AUTO CDC` makes with its tombstone retention on
Databricks.

Three other places lose deletes before the merge sees them:

- **Topic compaction.** A compacted topic keeps the tombstone only for
  `delete.retention.ms` (one day by default). A consumer that falls further
  behind than that, or one that starts from the beginning later, never sees the
  delete or the tombstone, and keeps the row.
- **Truncate.** On PostgreSQL and MySQL, Debezium skips truncate events unless
  `skipped.operations` is changed (its default is `t`), so a `TRUNCATE` at the
  source leaves the target unchanged. If the source truncates tables, capture
  the event, but keep it out of the row merge: it describes the whole table and
  has no message key, so in the merge it matches no row and inserts a row with a
  null key while the truncated rows stay live. Apply it on its own, between the
  row events ordered before and after it, as a table-level soft delete that
  stamps the truncate's order on the rows it removes:

  ```sql
  UPDATE replica.customers
  SET is_deleted = TRUE, src_order = :truncate_order
  WHERE src_order < :truncate_order;
  ```

  The SQL Server connector emits no truncate events at all, so there the only
  remedy is a scheduled reconciliation.
- **The flattening transform's default**, above.

## Snapshot, then stream

A new connector first takes a snapshot: it reads every captured table and emits
each row as an `op = r` event, then streams changes from the log position the
snapshot started at. On PostgreSQL and MySQL the snapshot and the start of the
stream are consistent, so a clean run has no gap and no overlap. Overlap happens
anyway: a snapshot interrupted by a restart is read again from the start, a
re-snapshot of one table re-emits its rows, and offsets committed periodically
re-send recent events. The guard handles the changed and re-sent rows, because
`src_order` ranks a snapshot row below every streamed change of its epoch and
a later snapshot's rows above an earlier one's.

What the guard cannot handle is a row deleted between two snapshots. A
snapshot emits only rows that exist, so a row deleted after an interrupted
first attempt, or during the gap left by a lost slot or a purged log, gets no
event at all and stays live in the target. Run every repeated snapshot of a
table the target already holds in a new epoch, and when it has completed,
soft-delete the table's rows still at an older epoch: the snapshot did not
contain them and no change has touched them since, so they no longer exist at
the source.

```sql
UPDATE replica.customers
SET is_deleted = TRUE, src_order = :new_epoch_lowest_order   -- e.g. '0002' || '0' || 20 zeros
WHERE src_order < :new_epoch_lowest_order AND NOT is_deleted;
```

Loading the repeated snapshot into an empty target and swapping it in does the
same. Two snapshots are not scheduled by anyone. An initial snapshot that
Debezium restarted by itself: if the connector restarted during it, compare the
key sets once it has finished (see [Prove it](#prove-it)). And a snapshot that
`snapshot.mode=when_needed` starts after a gap in the log: it lands in the old
epoch, and a key comparison does not catch the changes it loses, so keep that
mode off (see [Operational traps](#operational-traps)).

The default initial snapshot (`snapshot.mode=initial`) reads each table in one
pass, and on a large table that pass is the problem:

- On PostgreSQL it runs inside one long transaction. While it is open, vacuum
  cannot remove dead rows anywhere in the database, so a snapshot of hours
  bloats every busy table the application has.
- On SQL Server the default `snapshot.isolation.mode` is `repeatable_read`,
  which holds shared locks on the rows read and so blocks the application's
  updates to them while the snapshot runs; Debezium's documentation says it
  prevents concurrent updates. `snapshot` isolation does not block writers, but
  the owner has to enable it on the database (`ALLOW_SNAPSHOT_ISOLATION ON`), and
  the database then keeps row versions for as long as the snapshot runs.
- On MySQL, where the snapshot cannot take a global read lock, as on RDS and
  Aurora, it locks the captured tables and keeps them locked until it has read
  all of them, blocking writes to them for the whole data snapshot.
- It reads the table as fast as it can, at the time it is started, competing
  with the application's own queries.
- If it fails near the end it starts again from the beginning.

For large tables, use an **incremental snapshot** instead. It reads the table in
chunks by primary key (`incremental.snapshot.chunk.size`, 1024 rows by default)
while streaming continues, keeps no long transaction open, resumes from the last
chunk after a restart, and can be paused. It is started by a signal, usually a
row inserted into a signal table that the connector captures
(`signal.data.collection`), which the connector's role must be allowed to insert
into; on PostgreSQL 13 and later and on MySQL with GTIDs, `read.only=true` runs
incremental snapshots without one. Debezium settles the overlap inside each
chunk: a row changed while its chunk is being read is dropped from the chunk and
arrives as the streamed change. It needs a primary key, or a surrogate key named
in the signal. Starting the connector with `snapshot.mode=no_data` and
signalling an incremental snapshot per table spreads the initial load out under
your control, and on SQL Server and on MySQL without a global read lock it
avoids the blocking described above. Snapshot mode names have changed between
Debezium releases, so check them in the documentation of the version in use.

Adding a table to an existing connector does not snapshot it by itself: add it
to the capture list (and the publication, on PostgreSQL), then signal an
incremental snapshot of that table.

## Operational traps

- **An unread PostgreSQL slot fills the disk.** The slot keeps all WAL from its
  `restart_lsn` on, whether or not the connector is running. A connector
  stopped for a weekend, or deleted without dropping its slot, keeps growing
  the source's WAL until the disk is full and the database stops. Alert on the
  retained WAL per slot (the query is in the reference), and on PostgreSQL 13
  and later ask the owners to set `max_slot_wal_keep_size`, which invalidates
  the slot instead of filling the disk. An invalidated slot means a new
  snapshot, which is the right trade.
- **A quiet captured table on a busy database.** The connector confirms a
  position only when it receives an event. If the captured tables rarely
  change while the rest of the database writes a lot, the slot does not
  advance and WAL accumulates anyway. Set `heartbeat.interval.ms` together with
  `heartbeat.action.query` that updates a small heartbeat table in the
  publication, so there is always an event to confirm.
- **Failover.** With self-managed streaming replication before PostgreSQL 17,
  a logical slot exists only on the primary, so after a failover the new primary
  has no slot and the connector needs a new snapshot, in a new epoch. From
  PostgreSQL 17 the connector can create a failover slot (`slot.failover=true`)
  that PostgreSQL synchronises to a standby with `sync_replication_slots` on;
  check that the slot shows `failover` and `synced` before relying on it. Some
  managed services, Amazon RDS and Cloud SQL among them, replicate the disk to
  the standby, so the slot survives a failover there; confirm it for the
  service in use rather than planning a snapshot that is not needed. MySQL
  failover is the epoch increment above.
- **Retention shorter than an outage.** A MySQL binlog purged, or a SQL Server
  change table cleaned up, before the connector reads it leaves a gap the
  connector cannot fill. The MySQL connector stops with an error that asks for
  a new snapshot; increment the epoch, then take it, as described under
  snapshots. Do not set `snapshot.mode=when_needed` with this design: it starts
  that snapshot by itself when the stored position is no longer on the server,
  nobody increments the epoch, and its rows land at phase `0` of the old epoch,
  where every earlier streamed change outranks them. The updates made during the
  gap then never reach the target, with no error, and a key comparison does not
  show it. If the connector must recover by itself, the landing step has to
  increment the epoch whenever `op = r` rows arrive that nobody requested.
  Retention has to outlast the longest outage you are willing to recover from
  without a snapshot.
- **The schema history topic.** The MySQL and SQL Server connectors keep the
  DDL history of the source in a Kafka topic. It needs a single partition,
  unlimited retention and no compaction, and it belongs to one connector. If it
  is lost or trimmed, the connector cannot restart from its offset. Restarting
  once with `snapshot.mode=recovery` rebuilds the topic from the source tables'
  current structure and keeps the offset, which is right only if no schema
  change was committed since the connector last stopped; otherwise the events
  in between would be read with the wrong structure, and a new snapshot in a
  new epoch is the way back.
- **Numbers encoded as bytes.** The default `decimal.handling.mode=precise`
  writes `NUMERIC` and `DECIMAL` as bytes, which look like base64 strings with
  the JSON converter. `string` keeps the exact value as text; `double` loses
  precision and is wrong for money.
- **Transactions split across batches.** Events are per row, so a batch can end
  in the middle of a source transaction: an order header applied without its
  lines. When readers need transaction consistency across tables, enable
  `provide.transaction.metadata` and apply up to a transaction boundary.

## Prove it

Test the apply step on a non-production target, with events you control, before
it runs against the real stream. Each test is a short sequence for one key,
followed by the expected final state. Positions below are streamed changes in
one epoch unless the test says otherwise:

1. **Replay.** Apply a batch, then apply it again. Nothing may change.
2. **Out of order.** Apply an update with position 20, then one with position
   10. The row must hold the position-20 values.
3. **Delete, then an older change.** Apply a delete at 30, then a create at 10.
   The row must stay deleted. This fails on a merge that drops unmatched
   deletes or uses hard deletes.
4. **Delete, then a newer create.** Apply a delete at 30, then a create at 40.
   The row must be back, with `is_deleted` false.
5. **Replayed old delete.** Apply a create at 10, a delete at 20, a create at
   30, then the delete at 20 again. The row must stay present. This is the test
   that catches an unguarded delete branch.
6. **Delete with its tombstone.** Apply a create at 10, then one batch with the
   delete at 20 and its tombstone. The row must be deleted. A batch holding only
   a tombstone must insert nothing. Run it on the target engine: one that sorts
   nulls last hides the failure.
7. **A transaction that spans the snapshot.** Apply a snapshot row at 200, then
   a streamed update at 100. The row must hold the update's values. This fails on
   a guard that compares positions without the phase.
8. **Repeated snapshot.** Apply snapshot rows for two keys in epoch 1, then a
   snapshot in epoch 2 that contains only the first, then the soft delete for
   rows still at an older epoch. The first key must hold the epoch-2 values and
   the second must be deleted.
9. **Large unchanged value** (PostgreSQL, if you keep a position per large
   column): an update whose TOASTed column holds the placeholder must keep the
   previous value; one batch with an update at 20 that sets the column and an
   update at 30 that does not must leave the value from 20; and an update at 30
   with the placeholder for a key the target has not seen, followed by a create
   at 10, must end with the create's value in that column and the update's
   values in the others.

Then reconcile against the source at a known point, once the connector has
passed the source position at which the source side was read: compare the key
sets first, which finds missing rows and lost deletes, then the values of a
sample of keys. Comparing keys before values across two databases is described
in [migration-data-reconciliation](../MIGRATION-DATA-RECONCILIATION/SKILL.md).
Run the key comparison on a schedule as well, because a lost delete shows up
nowhere else.

## What to report

When setting up or reviewing a CDC pipeline, state:

- why CDC rather than a batch extraction, in one line;
- per source: what had to be enabled, who changed it, the role the connector
  uses, and the log retention compared with the longest tolerable outage;
- how `src_order` is built, and when the epoch was or will be incremented
  (failover, repeated snapshot);
- where raw events land, and how a redelivered batch is deduplicated;
- the merge, and whether every matched branch is guarded, unmatched deletes are
  kept, and a re-insert clears the delete flag;
- soft or hard delete, and the purge horizon if hard;
- how the snapshot was or will be taken, and its cost to the source;
- the monitoring in place: slot lag or retained WAL, connector status, binlog or
  change-table retention;
- the results of the tests above and the latest reconciliation, or that they
  were not run and why.
