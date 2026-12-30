# Enabling capture on each source

Per-database checks, changes, grants and traps for the three sources Debezium is
most often pointed at. The checks are reads and can be run freely. Every change
is a proposal for the source's owner, as described in the skill: say what it
changes, what it costs, whether it needs a restart, and wait for confirmation.

Version-specific names (connector properties, managed-service parameters) were
checked against current documentation; confirm them for the versions in use.

## PostgreSQL

### Check

```sql
SHOW wal_level;                -- must be 'logical'
SHOW max_replication_slots;    -- free slots for the connector
SHOW max_wal_senders;
SHOW max_slot_wal_keep_size;   -- PostgreSQL 13+; -1 means unlimited

SELECT pubname, puballtables FROM pg_publication;
SELECT * FROM pg_publication_tables WHERE pubname = 'dbz_publication';

-- Replica identity and primary key of the tables you plan to capture:
-- d = default (primary key), f = full, i = index, n = nothing.
-- List the candidates explicitly; a query over the publication only shows
-- tables that are already in it.
SELECT c.oid::regclass AS table_name, c.relreplident,
       EXISTS (SELECT 1 FROM pg_index i
               WHERE i.indrelid = c.oid AND i.indisprimary) AS has_pk
FROM pg_class c
WHERE c.oid IN ('public.customers'::regclass, 'public.orders'::regclass);
```

Retained WAL and lag per logical slot. Run it on the primary, since
`pg_current_wal_lsn()` fails on a standby; before PostgreSQL 13, leave out
`wal_status`.

```sql
SELECT slot_name, active, wal_status,
       pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn))         AS retained_wal,
       pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn)) AS not_yet_confirmed
FROM pg_replication_slots
WHERE slot_type = 'logical';
```

`retained_wal` is what the slot is keeping on disk and is the number to alert
on. A slot with `active = false` and growing `retained_wal` is a connector that
is down, or one that was removed without its slot. `wal_status = 'lost'`
(PostgreSQL 13+) means the slot passed `max_slot_wal_keep_size` and was
invalidated; the connector needs a new snapshot.

### Change

- `wal_level = logical`, then a restart. On Amazon RDS and Aurora the parameter
  is `rds.logical_replication = 1` in the parameter group, then a reboot; on
  Cloud SQL the flag is `cloudsql.logical_decoding = on`. Logical WAL is
  somewhat larger than replica-level WAL.
- A role for the connector with the `REPLICATION` attribute (on RDS, membership
  in `rds_replication`) and `SELECT` on the captured tables. Two features the
  skill recommends need writes: incremental snapshots signalled through a table
  need `INSERT` on that signal table, and `heartbeat.action.query` runs as this
  role, so it needs `UPDATE` (or `INSERT`) on the heartbeat table. Both tables
  also belong in the publication. On PostgreSQL 13 and later, `read.only=true`
  runs incremental snapshots without a signal table, triggered through another
  signalling channel such as Kafka.
- A publication created by the tables' owner for exactly the captured tables,
  with the connector set to `publication.autocreate.mode=disabled`:

  ```sql
  CREATE PUBLICATION dbz_publication
      FOR TABLE public.customers, public.orders,
                debezium.signal, debezium.heartbeat;   -- only the ones you use
  ```

  The connector's default, `all_tables`, tries to create `FOR ALL TABLES`, which
  needs superuser and puts every table, present and future, into the
  publication. Listing the tables keeps the WAL the slot decodes and the
  connector's privileges to what is captured.
- `plugin.name=pgoutput` in the connector. The default, `decoderbufs`, needs a
  plugin installed on the server, which managed services generally do not
  offer; `pgoutput` is built into PostgreSQL 10 and later.

### Traps

- **A table without a primary key in a publication breaks the application.**
  A publication publishes updates and deletes by default. For a table in it
  with no replica identity (no primary key and no `REPLICA IDENTITY` set),
  PostgreSQL rejects the application's own `UPDATE` and `DELETE` on that table
  with `cannot update table ... because it does not have a replica identity and
  publishes updates`. Check `has_pk` above before adding a table, and give a
  keyless table `REPLICA IDENTITY FULL` or a unique index with `REPLICA IDENTITY
  USING INDEX`, after its owner agrees. `FULL` keeps the application working
  but gives the events no key, and the skill's merge takes its key from the
  event key: every event of the table falls into one group and none matches a
  row. Name columns that identify a row in the connector's `message.key.columns`,
  or land such a table raw and do not merge it.
- **Replica identity decides what `before` holds.** With the default, an
  update's `before` is empty, a delete's holds only the key, and unchanged
  TOASTed values are not sent (the placeholder in the skill). `FULL` sends the
  whole old row, at the cost of more WAL on every update and delete.
- **The slot outlives the connector.** Deleting a connector does not drop its
  slot. Drop it explicitly (`SELECT pg_drop_replication_slot('debezium')`, the
  default slot name) when the connector is retired, after confirming that
  nothing else uses it.
- **Quiet tables, busy database.** Use `heartbeat.interval.ms` with
  `heartbeat.action.query` updating a one-row table that is in the publication,
  so the slot advances when the captured tables do not change.
- **Failover.** With self-managed streaming replication before PostgreSQL 17,
  a logical slot exists only on the primary. From 17, `slot.failover=true` makes
  the connector create a failover slot, which PostgreSQL synchronises to a
  standby that has `sync_replication_slots` on; check `failover` and `synced` in
  `pg_replication_slots`. Managed services that replicate the disk to the
  standby, such as Amazon RDS and Cloud SQL, keep the slot through a failover
  without either.
- **The initial snapshot holds a transaction open** for its whole duration,
  which holds back vacuum across the database. Use incremental snapshots for
  large tables.

## MySQL

### Check

```sql
SHOW VARIABLES WHERE Variable_name IN (
  'log_bin', 'binlog_format', 'binlog_row_image', 'binlog_row_value_options',
  'binlog_transaction_compression',
  'gtid_mode', 'enforce_gtid_consistency',
  'binlog_expire_logs_seconds', 'server_id');
SHOW BINARY LOGS;   -- the files still on disk, oldest first
```

On Amazon RDS and Aurora MySQL, `CALL mysql.rds_show_configuration;` shows
`binlog retention hours`.

### Change

- Binary log on (the default from MySQL 8.0), `binlog_format = ROW` (the
  default from 5.7.7) and `binlog_row_image = FULL` (the default). With
  `MINIMAL`, updates carry only changed columns and the merge would write nulls
  over the others.
- `binlog_row_value_options` empty. With `PARTIAL_JSON` the server logs only
  the changed part of a JSON column, and Debezium's documentation says the
  connector cannot consume update events then.
- `binlog_transaction_compression = OFF`, or the Kafka offset as a tiebreaker:
  with compression on, changes inside one transaction can share a position (see
  the skill).
- `gtid_mode = ON` and `enforce_gtid_consistency = ON`, so the connector can
  continue on another server after a failover.
- Retention longer than the longest outage you will recover from without a new
  snapshot: `binlog_expire_logs_seconds` (MySQL 8.0, 30 days by default). On
  RDS, retention is unset by default and binlogs are removed soon after use, so
  set it: `CALL mysql.rds_set_configuration('binlog retention hours', 72);`.
  Aurora MySQL also needs binary logging turned on in the cluster parameter
  group.
- A user with `SELECT`, `RELOAD`, `SHOW DATABASES`, `REPLICATION SLAVE` and
  `REPLICATION CLIENT`. `LOCK TABLES` is also needed where the snapshot cannot
  take a global read lock, as on RDS. Add `INSERT` on the signal table and
  `UPDATE` on the heartbeat table if you use them; with GTIDs on, `read.only=true`
  runs incremental snapshots without a signal table.

### Traps

- **The snapshot's lock.** By default the snapshot holds a global read lock
  while it reads the schema at its start, which blocks writes for that time; on
  a server with many tables that is noticeable. Where the global lock is not
  allowed, as on RDS and Aurora, the snapshot locks the captured tables instead
  and cannot release them until it has read every table, so writes to them are
  blocked for the whole data snapshot. There, start with `snapshot.mode=no_data`
  and load the tables with incremental snapshots.
- **Positions are per server.** `file` and `pos` restart on another server; see
  the position epoch in the skill.
- **The schema history topic** (`schema.history.internal.kafka.topic`) needs one
  partition, unlimited retention and no compaction, and only this connector may
  write to it.
- **Statements that do not reach the binlog as rows**, such as changes made with
  `sql_log_bin = 0` by an administrator, are invisible to the connector.

## SQL Server

### Check

```sql
SELECT name, is_cdc_enabled FROM sys.databases;
SELECT s.name AS schema_name, t.name AS table_name, t.is_tracked_by_cdc
FROM sys.tables t JOIN sys.schemas s ON s.schema_id = t.schema_id;
EXEC sys.sp_cdc_help_change_data_capture;   -- capture instances and their columns
SELECT job_type, retention FROM msdb.dbo.cdc_jobs;   -- retention in minutes; cdc.cdc_jobs on Azure SQL Database
SELECT name, log_reuse_wait_desc FROM sys.databases;  -- REPLICATION = log held for CDC
```

### Change

- `EXEC sys.sp_cdc_enable_db;` (needs `sysadmin` on SQL Server and Azure SQL
  Managed Instance). On Amazon RDS run `EXEC msdb.dbo.rds_cdc_enable_db
  'database_name';` instead; on Azure SQL Database `sys.sp_cdc_enable_db` needs
  only `db_owner`. Then per table (needs `db_owner`):

  ```sql
  EXEC sys.sp_cdc_enable_table
       @source_schema = N'dbo',
       @source_name   = N'orders',
       @role_name     = N'cdc_reader',
       @supports_net_changes = 0;
  ```

  `@role_name` is the gating role: members can read the change data. Grant the
  connector's login that role and `SELECT` on the captured tables. A signal
  table has to be enabled for CDC like a captured table, and the login needs
  `INSERT` on it.
- SQL Server Agent running. The capture job reads the transaction log into the
  change tables and the cleanup job removes old rows from them; without Agent
  neither runs. Azure SQL Database has no Agent: a change data capture
  scheduler runs capture every 20 seconds and cleanup every hour, its settings
  are in `cdc.cdc_jobs` in the database rather than `msdb.dbo.cdc_jobs`, and its
  frequency cannot be changed.
- Cleanup retention longer than the longest outage: the default is 4320 minutes
  (three days). `EXEC sys.sp_cdc_change_job @job_type = N'cleanup', @retention = 10080;`
  sets seven days.

### Traps

- **New columns are not captured.** A capture instance keeps the column list it
  was created with. After a column is added, create a second capture instance
  for the table (at most two can exist), let the connector move to it, then
  drop the old one. Debezium's documentation describes this as the online
  schema update procedure, and documents its gap: changes made between the
  `ALTER TABLE` and the new capture instance are captured by the old one and
  have no field for the new column, so the values written in that interval are
  missing from the target, with no error. Where that matters, use the offline
  procedure, which stops writes to the table for the change. Otherwise, once the
  connector reads from the new capture instance, increment the epoch and take an
  incremental snapshot of the table in it, as described under "Snapshot, then
  stream" in SKILL.md. In the old epoch the snapshot rows have phase `0` and
  lose to the changes streamed during the gap, so the new column stays null.
- **The log cannot truncate past what CDC has not read.** If Agent or the
  capture job stops, the transaction log grows (`log_reuse_wait_desc` shows
  `REPLICATION`) until the disk or its size limit is reached.
- **The default snapshot blocks updates.** `snapshot.isolation.mode` defaults
  to `repeatable_read`, which prevents concurrent updates to the rows read while
  the snapshot runs. Use `snapshot` (the owner enables
  `ALLOW_SNAPSHOT_ISOLATION` on the database) or `snapshot.mode=no_data` with
  incremental snapshots for large, busy tables.
- **Latency has two stages**: the capture job's polling, then the connector's.
- **The schema history topic** has the same requirements as on MySQL.
