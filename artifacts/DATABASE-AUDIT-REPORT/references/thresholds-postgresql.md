# PostgreSQL thresholds

Severity per metric for an audit whose `engine` is `postgresql`. Metric ids and
columns are in [input-format.md](input-format.md).

Where a band comes from the PostgreSQL documentation, the reason says so. Bands
marked **(default)** are the catalog's starting values: common practice, not a
documented limit. They give two reports over the same data the same severity;
a team that has agreed other values overrides them, and the report names the
values it used. A metric not listed here is graded with the general severity
guide in `SKILL.md`, as an inference.

The bands were checked against PostgreSQL 13, 16 and 17; version notes are at
the end.

## pg-replication

- **ok**: no slots, or every slot `active`; no standby lagging.
- **medium**: a standby's `replay_lag_s` over 60 **(default)**.
- **high**: an inactive slot whose `retained_wal_bytes` is over 1 GiB **(default)**.
- **critical**: an inactive slot retaining more than half the free disk. The
  free disk is not in the data, so this grade is always an inference; without
  it, stay at high and list the disk size under "Cannot tell from the data".

A replication slot keeps WAL until its consumer has received it. A slot whose
consumer is gone keeps WAL indefinitely and can fill the space for `pg_wal`;
`max_slot_wal_keep_size` caps that, so check it in `pg-key-settings` if the
collector reads it.

## pg-top-queries

- **info**: list the top five by `total_exec_ms`, as context for the index
  findings.
- **medium**: a statement with `mean_exec_ms` over 1000 and `calls` over 100
  **(default)**.
- **high**: one statement over half of the total execution time **(default)**.

`failed` with `relation "pg_stat_statements" does not exist` means the
extension was not created in that database; it is a gap in the audit, not a
finding about the server.

## pg-unused-indexes and pg-duplicate-indexes

Unused indexes, by `index_bytes`:

- **low**: under 10 MiB **(default)**.
- **medium**: 10 MiB or more **(default)**.
- **high**: 1 GiB or more **(default)**.

Every unused index costs space and slows every write to its table. But
`idx_scan` counts since the last statistics reset, so the grade holds only when
`stats_reset` is at least 7 days before `collected_at` **(default)**. Younger
counters, or a null `stats_reset` with no other evidence of age, downgrade the
finding to info. The counters are also those of the server that was audited; a
replica keeps its own (inference from the documentation, which says a physical
replica stores its own statistics), so an index unused on the primary may
serve reads on a replica.

Duplicate indexes: **medium** for any exact duplicate, whatever the counters
say, because one copy is pure overhead. When an unused-index row names one of
the indexes in the duplicate group, merge the two into one finding and propose
dropping only one copy; an unrelated unused index on the same table stays its
own finding (see `SKILL.md`). An index that backs a PRIMARY KEY or UNIQUE
constraint cannot be dropped with `DROP INDEX`, concurrently or not, so keep
that copy and drop the other.

## pg-missing-indexes

- **medium**: a table over 10,000 rows with `seq_scan` greater than `idx_scan`
  and `avg_rows_per_seq_scan` over 10,000 **(default)**.
- **high**: the same, and the table appears in a top-queries statement.

This is a candidate, not a proof: the metric does not say which column a query
filters on. The fix script names the column only when a top-queries row shows
it; otherwise it carries a `-- TODO:` for the column and a precondition to run
`EXPLAIN` on a copy.

## pg-tables-without-pk

- **low**: `est_rows` under 10,000 **(default)**.
- **medium**: any other.
- **high**: the table is in a logical replication publication that publishes
  updates or deletes. Without a replica identity, an UPDATE or DELETE on it
  fails with an error on the publisher. Publication membership is not in this
  metric set; grade high only when the data shows it, otherwise note it under
  "Cannot tell from the data".

On PostgreSQL 14 and later, `est_rows = -1` means the table was never vacuumed
or analysed. On 13 and older the same state shows as 0, so there a 0 means
"unknown or empty", not small. Treat both as an unknown size.

## pg-dead-tuples

- **ok**: `dead_pct` under 10.
- **low**: 10 or more and under 20.
- **medium**: 20 or more and under 50, or never vacuumed (`last_vacuum` and
  `last_autovacuum` null) with over 100,000 dead rows **(default)**.
- **high**: 50 or more.

The percentages are **(default)**, anchored on one documented value:
`autovacuum_vacuum_scale_factor` defaults to 0.2, so autovacuum normally starts
once about 20 % of a table is dead. Well above that, autovacuum is behind, off
for the table, or blocked by an old transaction (check `pg-long-sessions`).

## pg-connections

By `used_pct` **(default)**:

- **ok**: under 70.
- **medium**: 70 or more and under 85.
- **high**: 85 or more and under 95.
- **critical**: 95 or more.

`used_pct` is client connections as a share of the whole `max_connections`,
not of `max_connections` minus `superuser_reserved_connections`; a collector
that divides by the smaller number should say so, and the bands then sit a few
points earlier. Once client connections reach `max_connections` minus
`superuser_reserved_connections` (default 3), only superusers can connect, so
the application is refused first: with the defaults that is at 97 %.

## pg-long-sessions

- **medium**: idle in transaction, or an active query, for over 5 minutes
  **(default)**.
- **high**: idle in transaction for over an hour **(default)**.

An open transaction holds back vacuum on every table, and one holding a
snapshot makes `CREATE INDEX CONCURRENTLY` wait until it ends. The query text
may contain data, so quote only enough of it to identify the statement.

## pg-cache-hit-ratio

By `hit_pct` per database **(default)**:

- **ok**: 99 or more.
- **low**: 95 or more and under 99.
- **medium**: 90 or more and under 95.
- **high**: under 90.

The ratio sees only `shared_buffers`; a block served from the operating
system's cache counts as a read. Grade only when `stats_reset` is at least
7 days old **(default)**, otherwise info. Small system databases such as
`postgres` often show a lower ratio on few blocks; ignore them below
10,000 block reads.

## pg-wraparound-age

Grade `xid_age` and `mxid_age` separately, each against its own freeze
setting:

- **ok**: `xid_age` under `freeze_max_age` (`autovacuum_freeze_max_age`,
  default 200 million), and `mxid_age` under `mxid_freeze_max_age`
  (`autovacuum_multixact_freeze_max_age`, default 400 million).
- **medium**: either age over its freeze setting: autovacuum is forcing
  anti-wraparound vacuums.
- **high**: either age over 1.0 billion **(default)**.
- **critical**: either age over 1.5 billion **(default)**.

When the collector does not report `mxid_freeze_max_age`, compare `mxid_age`
with the 400 million default and say the setting was assumed.

Transaction IDs wrap at about two billion. How close the server lets it get
depends on the version, so read `server_version` before quoting a distance.
From the PostgreSQL documentation for each version (on 14 to 18, multixact
IDs use the same distances):

| version | warnings start | server stops assigning new XIDs |
|---|---|---|
| 13 and older | 11 million from wraparound | fewer than 1 million left |
| 14 to 18 | 40 million from wraparound | fewer than 3 million left |
| 19 | 100 million from wraparound | fewer than 3 million left |

Once the server stops assigning XIDs, all writes stop until a manual vacuum
finishes. The high and critical bands above sit well before any of these
points on every version.

## pg-security-roles

- **ok**: the only superuser is the bootstrap role.
- **low**: an extra role with `rolcreaterole`.
- **high**: an extra login role with `rolsuper`. A superuser bypasses every
  permission check except the right to log in.
- **critical**: a login role with no password (from
  `pg-security-roles.superuser`, `no_password = true`) where `pg_hba.conf`
  does not require a password. `pg_hba.conf` is not in the data, so this grade
  is an inference; state it as such.

`pg_roles` shows every password as `********`, so without the optional
superuser variant the report cannot tell whether a role has a password. Say so
under "Cannot tell from the data" when that variant is `skipped` or `failed`.

## pg-key-settings

- **low**: `password_encryption = md5`. MD5 passwords are deprecated in
  PostgreSQL 18, which warns when one is set, and support is to be removed in
  a future major version.
- **medium**: `idle_in_transaction_session_timeout = 0` while
  `pg-long-sessions` shows idle transactions.
- **high**: `autovacuum = off`.

A setting with `pending_restart = true` is not in effect yet; say so rather
than grading the new value.

## Version notes

- `pg_stat_statements` uses `total_exec_time` and `mean_exec_time` on 13 and
  later; older versions use other column names, and a collector's query has to
  match the version.
- The default `password_encryption` changed from `md5` to `scram-sha-256` in
  PostgreSQL 14 (14 release notes), so an md5 finding on 13 or older may only
  be the default.
- `REINDEX ... CONCURRENTLY` exists from PostgreSQL 12. `CREATE INDEX
  CONCURRENTLY`, `DROP INDEX CONCURRENTLY`, `NOT VALID` with `VALIDATE
  CONSTRAINT` and `ADD CONSTRAINT ... USING INDEX` behaved the same on 13, 16
  and 17.
- Adding a column with a constant default changes only the catalog; a volatile
  default rewrites the table on every version tested.

## Fix-script forms

The non-blocking DDL a PostgreSQL fix script uses, and what each form can
still block or break. Its `risk` and `preconditions` lines say so.

- Build an index with `CREATE INDEX CONCURRENTLY`. It cannot run inside a
  transaction block, so the file must not wrap it in `BEGIN`, and neither may
  the tool that runs it. It waits, at fixed points of the build, for
  transactions that have written to the table and for transactions holding a
  snapshot older than its second scan: a REPEATABLE READ or SERIALIZABLE
  transaction, or one long-running statement. Either kind can hold the build
  for as long as that session stays open. An idle READ COMMITTED transaction
  that never touched the table did not block it in testing. Add a
  precondition that lists sessions with an old `backend_xmin` or `xact_start`
  in `pg_stat_activity`, not only those whose `state` is idle in transaction.
- Precede the build with `SET lock_timeout = '5s'` (or the team's value), and
  say in `risk` what that timeout can leave behind. As we read the
  documentation, `lock_timeout` covers every lock wait of the statement,
  including the waits for older transactions and snapshots described above,
  because the build waits on their virtual transaction locks. A timeout after
  the first scan therefore cancels a build that has already created its
  catalog entry, and that leaves an index marked INVALID: never used for
  reads, but still updated on every write. This follows from the
  documentation and is for a DBA to confirm. End the script with a check:

  ```sql
  SELECT indexrelid::regclass
    FROM pg_index
   WHERE NOT indisvalid AND indrelid = '<table>'::regclass;
  ```

  When it returns a row, drop that index with `DROP INDEX CONCURRENTLY` and
  run the build again. The rollback line says the same.
- Drop an index with `DROP INDEX CONCURRENTLY`, and rebuild one with
  `REINDEX INDEX CONCURRENTLY` (PostgreSQL 12 and later). Neither form, nor a
  plain `DROP INDEX`, drops an index that backs a PRIMARY KEY or UNIQUE
  constraint; that takes `ALTER TABLE ... DROP CONSTRAINT`, under ACCESS
  EXCLUSIVE.
- Add a primary key in two steps: `CREATE UNIQUE INDEX CONCURRENTLY` on the
  key columns, then `ALTER TABLE ... ADD CONSTRAINT ... PRIMARY KEY USING
  INDEX`. The second step takes an ACCESS EXCLUSIVE lock, and if a key column
  is nullable it also sets it NOT NULL, which scans the whole table under that
  lock. On PostgreSQL 12 and later, avoid that scan: add
  `CHECK (col IS NOT NULL) NOT VALID`, run `VALIDATE CONSTRAINT` (which takes
  only SHARE UPDATE EXCLUSIVE), then `ALTER COLUMN col SET NOT NULL`, which
  sees the valid check and skips the scan, then drop the check. On 11 and
  older, note the scan in `risk`; on a large table it is the long part.
- Add a check or foreign key as `NOT VALID`, then `VALIDATE CONSTRAINT` in a
  separate statement. Validation takes only a SHARE UPDATE EXCLUSIVE lock, so
  writes continue.
- `ADD COLUMN` with a constant default changes only the catalog. With a
  volatile default such as `random()` or `clock_timestamp()` it rewrites the
  table and its indexes under ACCESS EXCLUSIVE, and writes wait for the whole
  rewrite. Add the column without a default, set the default, and backfill in
  batches instead.
