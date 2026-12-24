---
name: delta-table-maintenance
description: Keeping Delta Lake tables fast to read and safe to recover - reading a table's file layout and history, compacting small files with OPTIMIZE, choosing liquid clustering, Z-ORDER or partitioning, setting VACUUM and log retention against time travel, streaming readers and long jobs, purging deletion vectors, and leaving the work to predictive optimization where it applies. Use when a Delta table on Databricks or open-source Spark is slow to read, has many small files, grows in storage, needs a maintenance job, a clustering or partitioning decision, or a retention change, or when deleted data must be physically removed. Not for MERGE logic, job scheduling or a slow Spark stage.
---

# Maintaining Delta tables

A Delta table is a set of Parquet files plus a transaction log that says which
files make up each version. Every write adds files, and an update or delete
marks old ones as removed without deleting them. Left alone, a table collects
small files that slow every read and removed files that cost storage. The
maintenance commands fix this, but they are not equal. `OPTIMIZE` only
rewrites files and can be repeated. Two things cannot be taken back: `VACUUM`
deletes files for good, and with them the versions that time travel, streaming
readers and running jobs still need, and enabling liquid clustering upgrades the
table protocol for good, shutting out engines that do not support it. Most of
this skill is about when `OPTIMIZE` is worth running, and what has to be
established before the irreversible steps: who still reads old versions, and
which engines read and write the table.

**Names.** Databricks Delta and open-source Delta Lake share the commands but
not the defaults or every feature. Databricks writes some things automatically
that open-source Delta does only at `OPTIMIZE`, and predictive optimization
exists only on Databricks. Say which one a statement is about. When a command,
property or version is in doubt, look it up in the documentation index at
`https://docs.databricks.com/llms.txt` or in the Delta Lake documentation at
`https://docs.delta.io`, rather than answering from memory.

Neighbours:

- Writing with `MERGE`, overwrite or `replaceWhere` so a re-run does not
  duplicate data is
  [idempotent-write-design](../IDEMPOTENT-WRITE-DESIGN/SKILL.md).
- Scheduling the maintenance job, its compute and retries is
  [databricks-job-design](../DATABRICKS-JOB-DESIGN/SKILL.md).
- Tables that a Lakeflow pipeline creates are maintained by the pipeline; their
  design is
  [databricks-declarative-pipeline-design](../DATABRICKS-DECLARATIVE-PIPELINE-DESIGN/SKILL.md).
- How long bronze must keep its rows for replay is
  [medallion-layer-boundaries](../MEDALLION-LAYER-BOUNDARIES/SKILL.md); `VACUUM`
  does not set that.
- A streaming query that reads the table is
  [spark-streaming-query-design](../SPARK-STREAMING-QUERY-DESIGN/SKILL.md).
- A query that is slow because of shuffle, skew or joins rather than file layout
  is [spark-job-tuning](../SPARK-JOB-TUNING/SKILL.md).
- Changing columns or protocol features that other readers depend on is
  [schema-evolution-planning](../SCHEMA-EVOLUTION-PLANNING/SKILL.md).
- Erasure of personal data across every copy is
  [sensitive-data-handling](../SENSITIVE-DATA-HANDLING/SKILL.md); the Delta
  part of it is the last section below on physical deletion.
- Granting the privileges these commands need is
  [databricks-unity-catalog-access-change](../DATABRICKS-UNITY-CATALOG-ACCESS-CHANGE/SKILL.md).

## First: read the table as it is

Before changing anything, establish:

- **The layout.** `DESCRIBE DETAIL <table>` gives the number of files, total
  size, partition columns, clustering columns, the protocol versions and the
  table features. Size divided by file count is the first number to look at.
- **The history.** `DESCRIBE HISTORY <table>` shows each write, its operation
  and metrics: how many files each append adds, whether `OPTIMIZE` and
  `VACUUM` already run, and how often. Look before scheduling something that
  already happens.
- **The properties.** `SHOW TBLPROPERTIES <table>` gives the retention
  settings, auto compaction, optimized writes and deletion vectors as they are
  set on the table, not as the defaults say they should be.
- **Managed or external, and which catalog.** In Unity Catalog, address the
  table by its three-level name. Running commands against a storage path
  bypasses the catalog, and on a managed table predictive optimization may
  already do the work.
- **Who reads old versions.** Time travel queries and the oldest version anyone
  has promised to restore, streaming queries and change data feed consumers
  reading the table and how far behind they can fall, the longest job that reads
  or writes it, readers on other engines, and shallow clones of the table. A
  shallow clone reads the source table's files. Outside Unity Catalog
  (open-source Delta, the Hive metastore), `VACUUM` on the source deletes files
  the clone still references, and reading the clone fails with
  `FileNotFoundException` until it is re-created with `CREATE OR REPLACE TABLE
  ... SHALLOW CLONE`. In Unity Catalog (managed tables from Databricks Runtime
  13.3 LTS, external tables from 14.3 LTS), `VACUUM` keeps every file a shallow
  clone still needs. This is the input to every retention decision below.
- **Whether predictive optimization is on** (Databricks): `DESCRIBE TABLE
  EXTENDED <table>` shows it. If it is, most of the scheduling in this skill is
  already done for the table.

## Small files

Each file costs a request to open and a footer to read, so a table of thousands
of small files is slow to read even when it holds little data. They come from
the writer: frequent small appends, streaming micro-batches, a write with many
partitions each holding a sliver of a batch, and on tables without deletion
vectors, updates that rewrite whole files.

Fix them in this order, because each step is cheaper than the next:

1. **The writer.** A job that repartitions to hundreds of tasks before writing a
   few megabytes writes hundreds of files. Fewer, larger writes avoid the
   problem instead of repairing it. For a stream, set the trigger interval as
   long as the freshness requirement allows, leaving room for the batch's
   processing time.
2. **Optimized writes** (`delta.autoOptimize.optimizeWrite`) shuffle data before
   the write so each partition gets fewer, larger files. On Databricks, when
   neither the table property nor the session setting is set, they are on by
   default only on partitioned tables, for `MERGE` and for `UPDATE` and
   `DELETE` with subqueries; outside SQL warehouses, `UPDATE` and `DELETE` on
   an unpartitioned table do not use them. They are also on for
   `CREATE TABLE AS` and `INSERT` on SQL warehouses. So an unpartitioned table
   written from a job cluster usually writes without them: check the property
   before ruling this step out. In open-source Delta (3.1 and later) they are
   off by default. The shuffle costs time on every write, which is worth it for
   partitioned tables and streaming writes and not for one large batch.
3. **Auto compaction** (`delta.autoOptimize.autoCompact`) compacts small files
   right after a write succeeds, synchronously on the cluster that wrote. Set it
   to `auto` on Databricks, which lets Databricks pick the target size; `true`
   is the older fixed 128 MB setting. It makes the write itself longer, which
   matters for a job with a tight deadline.
4. **Scheduled `OPTIMIZE`.** Compacts files into larger ones. It is safe to run
   while the table is being read: readers keep their snapshot, and running it
   again on an already compacted table does nothing. `OPTIMIZE ... WHERE` limits
   it to recent data, but the predicate may reference partition columns only;
   on an unpartitioned table it fails, and the whole table is compacted.

`OPTIMIZE` does not delete the files it replaces. Storage grows after it, by up
to the size of what was rewritten, and stays that way until `VACUUM` removes
the old files after the retention period. Do not read that growth as a fault.

`delta.targetFileSize` sets the size compaction aims for. On Unity Catalog
managed tables only `OPTIMIZE` respects it, and Databricks otherwise tunes the
target by table type and size: 64 MB for a Unity Catalog managed table under
640 GB, 256 MB for other Delta tables under 2.56 TB, growing to 1 GB at 10 TB.
Judge file sizes against that target, not a fixed number: 64 MB files on a small
managed table are what Databricks aims for. Leave the property unset unless a
measured problem says otherwise.

## Data layout: clustering, Z-ORDER or partitioning

A read skips a file when the file's statistics show that it cannot hold the
rows the query wants. Delta records minimum, maximum and null counts for the
first 32 columns by default; on Unity Catalog managed tables, predictive
optimization also collects them for further columns that queries filter on.
Layout decides whether that skipping works: if the
values a query filters on are spread across every file, every file's range
covers them and nothing is skipped. Each technique below groups rows so that a
filter matches few files.

| | Liquid clustering | Z-ORDER | Partitioning |
|---|---|---|---|
| How | `CLUSTER BY` on up to 4 columns | `OPTIMIZE ... ZORDER BY` | `PARTITIONED BY`, one directory per value |
| Change the columns | `ALTER TABLE ... CLUSTER BY`, existing files are not rewritten | Next `OPTIMIZE` with other columns, a full rewrite | Rewrite the table |
| Incremental | Yes: plain `OPTIMIZE` reclusters only what needs it | Databricks: partly, a partition with no new data since its last Z-ORDER is left alone; open-source Delta: no, every run rewrites every file it covers | Not applicable |
| High-cardinality columns | Fine | Fine | Wrong: one tiny directory per value |
| Combines with | Neither of the others | Partitioning (not on a partition column) | Z-ORDER |
| Availability | Databricks Runtime 15.4 LTS and later; Delta Lake 3.2 and later (3.1 preview) | All | All |

**For a new table, use liquid clustering.** Databricks recommends it over
partitioning and Z-ORDER for all new tables, and its two advantages decide most
cases: keys can change when queries change, and maintenance is incremental. On
Databricks, a write to a clustered table is clustered as it happens only when it
is large enough: the threshold is 16 times the table's target file size,
whatever the number of keys. That is 1 GB for a Unity Catalog managed table
under 640 GB and 4 GB for other Delta tables under 2.56 TB. Smaller writes,
which includes most incremental batches, are clustered only by the next
`OPTIMIZE`, so a clustered table still needs `OPTIMIZE`, from predictive
optimization or a scheduled job. Open-source Delta clusters only at
`OPTIMIZE`.

**Choose clustering keys from the filters queries actually use**, starting with
the most frequent. Of two correlated columns, such as an order date and an
order timestamp, keep one: the second adds little skipping and weakens the
first. High cardinality is fine. Columns must have statistics collected, so a
key beyond the first 32 columns needs the statistics settings below. Up to four
keys; with fewer, each one clusters better. On Databricks, `CLUSTER BY AUTO`
lets predictive optimization choose and change keys from the query history of a
managed table, which is a good default when the access pattern is not known.

**Changing keys** with `ALTER TABLE ... CLUSTER BY (...)` applies to new data
and new `OPTIMIZE` runs. Existing files keep their old layout until
`OPTIMIZE FULL` rewrites the whole table (Databricks Runtime 16.0 and later,
Delta Lake 3.3 and later), which costs about as much as rewriting the table.
`CLUSTER BY NONE` stops clustering without rewriting anything.

**Enabling clustering on an existing table** works with `ALTER TABLE ...
CLUSTER BY` only if the table is not partitioned (in open-source Delta, from
3.3), and followed by `OPTIMIZE FULL` to recluster what is already there. A
partitioned table refuses it. Databricks Runtime 18.1 and later can convert in
place with `ALTER TABLE ... REPLACE PARTITIONED BY WITH CLUSTER BY`; elsewhere,
create a clustered copy with `CREATE TABLE ... CLUSTER BY ... AS SELECT`
(open-source Delta 3.3 and later) and switch readers to it.

**Clustering upgrades the table protocol**, and the upgrade cannot be undone:
clustering is not among the features `DROP FEATURE` can remove. On Databricks a
clustered table uses reader version 3 and writer version 7, and clients that do
not support those protocols cannot read it, so readers are at risk as well as
writers: an external engine or an older connector that reads the files directly
is cut off for good. In open-source Delta the clustering and domain metadata
features are writer features only (writer version 7, reader version 1), so
there it is the other writers that must support them. List every engine that
reads or writes the table before enabling clustering. Deletion vectors differ:
they can be dropped later, at a cost (see below).

**Keep Z-ORDER for tables that already use it** and cannot move yet, including
partitioned tables on runtimes without the in-place conversion. It cannot be
used on a partition column, or on a clustered table at all. In open-source Delta
every run rewrites every file it covers, so run it over a `WHERE` on recent
partitions, not the whole table each time. On Databricks it is not idempotent
but works incrementally: running it again on a partition that has had no new
data since its last Z-ORDER has no effect, so a whole-table job costs less there
than it looks, and the `WHERE` is still the way to bound it. Predictive
optimization does not run it and leaves Z-ordered files alone, so the Z-ORDER
job stays yours.

**Partition only large tables, on a low-cardinality column.** Databricks advises
no partitioning under 1 TB, and liquid clustering rather than partitions up to
about 100 TB. A partition should hold at least 1 GB. Never partition on a
timestamp or an id: each value makes a directory of small files, and the
metadata of those directories becomes the slow part. Partitioning still has one
use clustering does not: `replaceWhere` and `DELETE` on a whole partition touch
only that directory's files.

**Statistics.** `delta.dataSkippingNumIndexedCols` (default 32) and, on
Databricks Runtime 13.3 and later, `delta.dataSkippingStatsColumns` decide which
columns get statistics. Put filtered columns early or list them. The list
supersedes the count rather than adding to it: once it is set, only the listed
columns get statistics, and statistics on any other column are no longer used.
Setting it to add one column therefore drops the rest; list every column queries
filter on. On a Unity Catalog managed table with predictive optimization, check
first whether it already collects the column. Changing either applies only to
files written afterwards; `ANALYZE TABLE <table> COMPUTE DELTA STATISTICS`
(Databricks Runtime 14.3 and later) recomputes statistics for existing files.
Long string columns are truncated in statistics, so skipping on them is weak;
collecting statistics on wide text columns costs write time for little benefit.

## VACUUM and retention: the irreversible step

`VACUUM` deletes data files that the table no longer references and that were
removed longer ago than the retention period. After it runs, no version that
needed those files can be read: not by time travel, not by a restore, not by a
streaming query that had not yet reached it, and not by a long job that started
on an older snapshot. Nothing brings them back except a storage-level backup.

Two properties set the window, and both have to be set, because each deletes a
different half of an old version:

| Property | Default | Deletes | Removed by |
|---|---|---|---|
| `delta.deletedFileRetentionDuration` | 7 days | Data files no longer referenced | `VACUUM` |
| `delta.logRetentionDuration` | 30 days | Transaction log entries | Automatically, at checkpoints |

Time travel to a version needs both its log entries and its data files. On
Databricks Runtime 18.0 and later, on Unity Catalog managed tables from
Databricks Runtime 12.2 LTS, and in Delta Lake 4.1 and later, a time travel
query to a version older than `delta.deletedFileRetentionDuration` is refused
whether or not `VACUUM` has run, so on default settings the window is 7 days,
not 30. On older versions the window is the shorter of the two, counted from
when files were removed, and on default settings it shrinks to 7 days once
`VACUUM` runs. Set the data file retention to the longest of: the oldest
version anyone may need to restore, the furthest a streaming reader can fall
behind, and the longest running job or query on the table, plus a margin. Set
the log retention to at least that. Databricks Runtime 18.0 and later and Delta
Lake 4.1 and later refuse a log retention shorter than the data file retention;
older open-source Delta does not check it. Change both in one
`ALTER TABLE <table> SET TBLPROPERTIES (...)`, so the check sees the pair you
intend rather than the new value against the old one.

Set the retention on the table, not in the command. On Databricks Runtime 18.0
and later, on Unity Catalog managed tables from Databricks Runtime 12.2 LTS, and
in Delta Lake 4.1 and later, `VACUUM` ignores a `RETAIN` clause unless it is 0
hours and deletes by `delta.deletedFileRetentionDuration` alone: `VACUUM <table>
RETAIN 720 HOURS` on a table left at the default still deletes what is older
than 7 days, not 30. To keep more, raise the property. `RETAIN 0 HOURS` is the
one value still applied, and it deletes every file the current version does not
use; never run it on a table anything still reads. On older versions a `RETAIN`
clause applies to that one command, and while the safety check
`spark.databricks.delta.retentionDurationCheck.enabled` is on, a `RETAIN`
shorter than the table's retention property is refused. Either way, only the
property governs every `VACUUM`, including predictive optimization's and a
colleague's run from a notebook. Do not turn the check off to get past it. The
Delta Lake documentation is explicit about why: "If VACUUM cleans up active
files, concurrent readers can fail or, worse, tables can be corrupted." A short
retention can also delete files that a running write has written but not yet
committed, which loses that write. Databricks recommends at least 7 days.

Longer retention is not free: removed files stay in storage for the whole
period, and on a table rewritten often by `MERGE` or `OPTIMIZE` that can be
several times the live size. That is the trade-off to state when choosing the
number, not a reason to drop below what readers need.

**Preview before deleting.** `VACUUM <table> DRY RUN` lists files that would be
deleted, without deleting them, but it is not a full measure. On Databricks it
returns at most 1000 files, so 1000 rows means at least 1000. In open-source
Delta it returns every path but no sizes; the count and byte total are in the
driver log line that reports the files safe to delete, and that line is the
measure there. On Databricks, a listing of the table's storage gives an upper
bound: everything in it beyond the live files that `DESCRIBE DETAIL` counts is
the most `VACUUM` can delete. To get closer, subtract what was removed within
the retention period, from the operation metrics of that period's commits in
`DESCRIBE HISTORY`. `VACUUM` deletes a removed file by the time it was removed
from the log plus the retention, not by its modification time, which dates only
untracked files: if `OPTIMIZE` replaced months-old files yesterday, a listing
dates them months back, but none goes before the retention period has passed.
Do not take the sum of all removed-file metrics in the history as the measure
either: history reaches back only as far as the log retention, untracked files
never appear in it, and before Delta Lake 4.0 an overwrite records no removed
files, so that sum can be far below what `VACUUM` deletes. Compare the measure
with what you expect before running it for real.

**FULL and LITE.** `VACUUM` defaults to `FULL`, which lists the table's whole
directory and deletes every file Delta does not track that is older than the
retention period, including files someone else put there. Directories whose
name starts with `_` or `.`, such as a `_checkpoints` directory, are left
alone, with exceptions: `_change_data`, where the change data feed keeps its
files, is vacuumed under the same retention, so a change feed consumer that
falls further behind than the retention loses its range; so are
`_delta_index` and partition directories whose column name starts with `_`.
Everything else is not left alone. Never keep landing files, exports or anything
else inside a table's directory. `VACUUM ... LITE` (Databricks, and Delta Lake
3.3 and later) reads the transaction log instead of listing storage, so it is
much faster on large tables, but it does not remove files from failed writes.
Databricks documents that it needs a successful `VACUUM` within the log
retention period and refuses, asking for `FULL`, when there is none. Run `LITE`
regularly and `FULL` occasionally.

`VACUUM` is not automatic in open-source Delta, nor on Databricks tables that
predictive optimization does not manage. Someone has to schedule it, and the
first run on a table that has never been vacuumed can take a long time and
delete a lot. Run that one with `DRY RUN` first and outside busy hours.

## Deletion vectors

With deletion vectors, `DELETE`, `UPDATE` and `MERGE` mark rows as deleted in a
small side file instead of rewriting the Parquet file that holds them. Writes
become much cheaper on tables where each change touches a few rows in many
files. The cost moves to reads, which have to apply the vectors, until a
rewrite folds them in: `OPTIMIZE`, auto compaction, or `REORG TABLE ... APPLY
(PURGE)`.

Enabling them (`delta.enableDeletionVectors = true`) upgrades the table protocol
to reader version 3 and writer version 7. Readers and writers that do not
support the feature are locked out: older Databricks runtimes (before 12.2 LTS),
open-source Delta Lake before 2.3 for reading and before 2.4 for writing, and
other engines and connectors that read or write Delta files directly. Check
every reader and writer before enabling them, because setting the property back
to `false` stops new vectors but does not downgrade the protocol. Removing the
feature is a separate operation, `ALTER TABLE <table> DROP FEATURE
deletionVectors`, available in Databricks Runtime 16.4 LTS and later and in
Delta Lake 4.0 and later (Databricks Runtime 14.3 LTS has a legacy form that
truncates history). It rewrites every file that carries deletion vectors, writes
protected checkpoints and downgrades the protocol; table history stays readable.
Only writers that do not support the `checkpointProtection` feature need the
further `DROP FEATURE ... TRUNCATE HISTORY` step, which runs twice at least 24
hours apart and removes the history older than 24 hours, ending time travel to
it. Plan a drop as a maintenance window, not like an `OPTIMIZE`. It rewrites
files and adds storage until `VACUUM` as a large `OPTIMIZE` does, but on
Databricks every `DROP FEATURE` conflicts with every concurrent write, and
streaming reads fail when they reach the commit that changes the table's
metadata. Stop the writers for the drop, and restart the streams that read the
table afterwards.

## Physically deleting data

`DELETE` removes rows from the current version only. The rows are still in
older versions, readable by time travel, until the files that hold them are
vacuumed; with deletion vectors, the rows are still in the current files too,
only marked as deleted. When data must actually be gone, such as for an erasure
request:

1. `DELETE` the rows, with a `WHERE` that matches exactly them. Check the count
   in the operation metrics.
2. If `DESCRIBE DETAIL` lists the `deletionVectors` or `columnMapping` table
   feature, `REORG TABLE <table> APPLY (PURGE)`. Decide from the feature, not
   from `delta.enableDeletionVectors`: vectors written before the property was
   set to `false` still hide rows that are in the current files, and so does
   the data of a column dropped under column mapping. It rewrites only the
   files that carry soft-deleted data and commits a new version. The old files
   are now unreferenced, but time travel still reaches them.
3. `VACUUM` once the retention period has passed since step 2, or since step 1
   when step 2 was not needed. Only then are the files gone.
4. Wait out the log retention. The transaction log still holds the values: the
   `DELETE` predicate is stored in the table history, with whatever literal it
   matched on, and the log entries of the removed files carry their minimum
   and maximum statistics. Both stay until log entries older than
   `delta.logRetentionDuration` (30 days by default) are cleaned up at a later
   checkpoint, which `VACUUM` does not govern. Matching the `DELETE` on an
   internal key rather than on the personal value keeps the value out of the
   predicate, but not out of the statistics.

A shallow clone holds the data too. In Unity Catalog, `VACUUM` on the source
keeps every file a shallow clone still references. Delete and vacuum the rows in
each clone, or drop the clone, and then run `VACUUM` on the source once more:
its earlier runs kept the files the clone used, and cleaning or dropping the
clone does not delete them. A dropped clone keeps its link to those files while
it can still be restored with `UNDROP`, so that last `VACUUM` frees them only
after the recovery period. Outside Unity Catalog the clone does not keep the
source's files, but anything it has written itself is its own and needs the same
steps.

The earliest completion date is therefore the later of the data file retention
after the last rewrite, including the final `VACUUM` on a cloned source, and the
log retention after the last of those commits. It is only the earliest: old log
entries are removed at a checkpoint, and a checkpoint is written only by a
commit, every `delta.checkpointInterval` versions, so on a table with few writes
they can stay much longer. Before reporting the erasure complete, check that the
`DELETE` commit no longer appears in `DESCRIBE HISTORY`. The retention periods
belong in the erasure process for this reason, not only in a cost discussion.
Shortening retention to finish sooner breaks every reader described in the
previous section; leave the period as it is and report the date the deletion
will be complete. Copies outside the table (downstream tables, exports, deep
clones, backups) are separate and are covered by sensitive-data-handling.

## Predictive optimization and pipeline tables

On Databricks, predictive optimization runs `OPTIMIZE`, `VACUUM` and `ANALYZE`
on Unity Catalog managed tables when it judges them worth running, on
serverless compute billed to the account. It is on by default for accounts on
the Premium plan and is inherited from account to catalog to schema to table.
`DESCRIBE TABLE EXTENDED` shows whether a table has it, and `ALTER CATALOG`,
`ALTER SCHEMA` or `ALTER TABLE ... ENABLE | DISABLE | INHERIT PREDICTIVE
OPTIMIZATION` changes it, which needs ownership or the `MANAGE` privilege.

Where it is on:

- **Do not schedule the same work alongside it**, except for Z-ORDER below.
  Databricks recommends disabling scheduled `OPTIMIZE` jobs on tables it
  manages; running both pays twice and can conflict.
- **Retention still comes from the table.** Its `VACUUM` honours
  `delta.deletedFileRetentionDuration`, so the retention decision above is
  still yours.
- **It skips Z-ordered files.** It does not run `ZORDER`, and on a table that
  uses Z-order it ignores the Z-ordered files instead of compacting them. Keep
  the table's own `OPTIMIZE ... ZORDER BY` job until the table moves to liquid
  clustering, with the Z-order columns as clustering keys, and drop the job
  only then.
- **See what it did** in the system table
  `system.storage.predictive_optimization_operations_history`, before blaming
  it for a cost or a conflict.

It does nothing for external tables or for open-source Delta, which need the
scheduling described next.

Tables created by a Lakeflow declarative pipeline are maintained by the
pipeline (table property `pipelines.autoOptimize.managed`, on by default), or
by predictive optimization when that manages the pipeline. Do not add separate
`OPTIMIZE` or `VACUUM` jobs for them; change their properties in the pipeline
definition instead.

## Running maintenance yourself

Where nothing does it automatically:

- **Run it as a job**, on job or serverless compute, not from an interactive
  notebook. `OPTIMIZE` is compute-heavy; size the compute for it rather than
  sharing the ingestion cluster.
- **Order:** `OPTIMIZE` first, `VACUUM` later. The files `OPTIMIZE` replaces
  become eligible for `VACUUM` only after the retention period, so running
  them back to back does not reclaim the space it just freed.
- **Frequency** follows the write rate, not the calendar. A table appended to
  every few minutes needs compaction daily or more; a table loaded once a day
  may need it weekly. The history tells you which: file counts added per write
  and how fast they accumulate.
- **Conflicts.** `OPTIMIZE` never conflicts with appends. With a concurrent
  `UPDATE`, `DELETE` or `MERGE` it can conflict, with a concurrent-modification
  error such as `ConcurrentDeleteReadException`. On Databricks with deletion
  vectors enabled, that happens only when the `OPTIMIZE` uses Z-ORDER. The
  operation that fails is the one that read the affected data, which can be
  the production write when `OPTIMIZE` commits first. Schedule it away from
  large merges, retry the `OPTIMIZE` (compaction is safe to repeat), and make
  sure the writers on the table also retry safely
  ([idempotent-write-design](../IDEMPOTENT-WRITE-DESIGN/SKILL.md)) or run in a
  window that does not overlap.
- **Measure before and after.** File count and size from `DESCRIBE DETAIL`,
  and for a representative query, the files read and pruned from the query
  profile or Spark UI. A compaction that did not change those numbers is not
  worth scheduling.

## What this skill changes

Reading is the default: the `DESCRIBE` commands, `SHOW TBLPROPERTIES`, the
history and `VACUUM ... DRY RUN` change nothing and can be run freely.

Everything else runs only with the user's confirmation each time, with what it
changes stated: `OPTIMIZE` and `REORG` rewrite files and add storage until the
next `VACUUM`; a clustering or property change alters every later write;
enabling clustering upgrades the protocol, which cannot be undone; enabling
deletion vectors upgrades it until a `DROP FEATURE` rewrites the affected files;
`TRUNCATE HISTORY` and `VACUUM` delete old versions for good. For `VACUUM`,
state the retention in force, the oldest version that will remain readable, and
how many files and bytes it will delete, measured as described above, saying
which bound the number is (a storage listing is an upper bound, and a `DRY RUN`
that returned 1000 rows a lower one). Run maintenance in a development or test
copy first where one exists.

The privileges these commands need are not all documented. In Unity Catalog,
setting table properties and column changes (`ADD`, `ALTER` and `DROP COLUMN`)
need `MODIFY`, and so does `DROP FEATURE` according to its own page; changing
predictive optimization needs ownership or `MANAGE`; other `ALTER TABLE`
changes, including clustering, need ownership. Grant the maintenance identity
what it needs on the tables it maintains and no more.

## Verify before handing over

1. File count and average file size from `DESCRIBE DETAIL`, before and after.
2. A representative query's files read and files pruned, before and after.
3. The retention in force (`SHOW TBLPROPERTIES`), and a time travel query to the
   oldest version that was promised, which must still succeed.
4. Streaming readers of the table are still running, and readers on other
   engines can still read it after any protocol change.
5. Report what was run where, what was only previewed, and when any deletion
   will be physically complete.
