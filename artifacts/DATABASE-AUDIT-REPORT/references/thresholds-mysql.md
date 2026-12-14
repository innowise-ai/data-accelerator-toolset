# MySQL thresholds

Severity per metric for an audit whose `engine` is `mysql`. Metric ids and
columns are in [input-format.md](input-format.md).

Where a band comes from the MySQL documentation, the reason says so. Bands
marked **(default)** are the catalog's starting values: common practice, not a
documented limit. They give two reports over the same data the same severity;
a team that has agreed other values overrides them, and the report names the
values it used. A metric not listed here is graded with the general severity
guide in `SKILL.md`, as an inference.

The bands were checked against MySQL 5.7, 8.0 and 8.4 with InnoDB. MySQL 5.7
has been in Oracle Sustaining Support since October 2023, so a 5.7 server is
itself worth a line in the report. Version notes are at the end.

Counters in `performance_schema` and `sys` (statement digests, index usage,
buffer pool reads) count since the server started. `uptime_s` in
`my-buffer-pool-hit-ratio` dates them for every metric.

## my-replication

- **ok**: no channels, or `io_state` and `sql_state` both `ON` with no error.
- **medium**: `Seconds_Behind_Source` (or `Seconds_Behind_Master` on 5.7) over
  60 **(default)**. Lag in seconds is only in `my-replication.show` or
  `my-replication.show-57`.
- **high**: the receiver (`io_state`) or applier (`sql_state`) not `ON`.
- **critical**: a thread stopped with a non-zero `io_last_errno` or
  `sql_last_errno`: the replica no longer applies changes.

Only one of the two `SHOW` variants can succeed on a given version, so the
other being `failed` is expected and is not a gap.

## my-top-queries

- **info**: the top five by `total_ms`, as context for the index findings.
- **medium**: a digest with `avg_ms` over 1000 and `calls` over 100 **(default)**.
- **high**: one digest over half of the total latency **(default)**.

Digests whose text reads `performance_schema`, `sys` or `information_schema`
are usually the collector's own statements; leave them out of the findings.

## my-unused-indexes and my-duplicate-indexes

Unused indexes:

- **low**: an index under 10 MiB **(default)**.
- **medium**: 10 MiB or more **(default)**.

The metric carries no size; when no other metric gives one, grade low and say
the size is unknown. Grade at all only when `uptime_s` is at least 7 days
(604,800 s) **(default)**; on a younger server, downgrade to info.
`sys.schema_unused_indexes` is most useful once the server has run long enough
for its workload to be representative. It also under-reports: in testing it
missed an index that had never been read. An index absent from this list is
therefore not proven used.

Duplicate indexes: **medium** for any row in `my-duplicate-indexes`. Propose
dropping the `redundant_index_name`, keep the `dominant_index_name`, and merge
with an unused-index row for the same table so the report never proposes
dropping both (see `SKILL.md`).

## my-full-scans

- **medium**: a digest with `no_index_used` over zero and `examined_per_sent`
  over 1000 **(default)**.
- **high**: the same digest is in the top five of `my-top-queries` by latency.

A candidate missing index. The digest text shows the filter column; a fix
script still carries a precondition to `EXPLAIN` the statement on a copy.

## my-tables-without-pk

- **low**: `est_rows` under 10,000 **(default)**.
- **medium**: any other.
- **high**: the server is a replication source with `binlog_format = ROW`
  (from `my-key-settings`) and the table is large: a replica applying a row
  event on a table without a key searches the table for each row (inference
  about the replica's apply cost; the data shows only the source).

Without a primary key or a unique NOT NULL index, InnoDB clusters the table on
a hidden 6-byte row id, which no query and no tool can use. `est_rows` is an
estimate from `information_schema`.

## my-fragmentation

- **ok**: `free_pct` under 20, or `free_bytes` under 100 MiB.
- **medium**: `free_pct` 20 or more and `free_bytes` 1 GiB or more **(default)**.

InnoDB reports a few MiB of `DATA_FREE` even on tiny tables (4 MiB on every
small test table, 33 to 47 %), so a percentage alone flags every small table.
Both conditions must hold.

## my-connections

By `max_used_connections` as a share of `max_connections` **(default)**:

- **ok**: under 70 %.
- **medium**: 70 to 85 %.
- **high**: 85 to 100 %.
- **critical**: `refused_max_connections` over zero: clients were refused
  because `max_connections` was reached
  (`Connection_errors_max_connections`).

`max_used_connections` is a high-water mark since startup, not the current
load; say which one you are reporting.

## my-buffer-pool-hit-ratio

By `hit_pct` **(default)**:

- **ok**: 99 or more.
- **low**: 95 to 99.
- **medium**: 90 to 95.
- **high**: under 90.

Grade only when `uptime_s` is at least 3600; a cold buffer pool after a restart
reads from disk by design.

## my-long-transactions

- **medium**: `trx_age_s` over 300 **(default)**.
- **high**: over 3600 **(default)**.

An open transaction holds its metadata locks until it ends, so any DDL on a
table it touched waits, and new writes to that table queue behind the waiting
DDL. In testing, an `ALTER TABLE` waited the full `lock_wait_timeout` behind
one idle transaction while an `INSERT` on the same table queued about six
seconds behind the ALTER. A long transaction also holds back purge. `command =
Sleep` means the session is idle inside the transaction, usually an
application that forgot to commit.

## my-long-queries

- **medium**: `time_s` over 300 **(default)**.
- **high**: over 3600 **(default)**.

## my-metadata-lock-waits

- **medium**: any `PENDING` row.
- **high**: a `PENDING` `EXCLUSIVE` lock with `SHARED_WRITE` requests pending
  on the same object: writes are queued behind DDL.

On 5.7 the metadata lock instrument is off by default and the metric returns
no rows even during a wait; zero rows on 5.7 is "cannot tell", not ok, unless
the collector says the instrument was enabled.

## my-security-accounts

- **low**: accounts on `mysql_native_password`, deprecated since 8.0.34,
  disabled by default in 8.4 and removed in 9.0, so those accounts stop
  working on an upgrade.
- **medium**: an account with `any_host = 1` and `has_super` or `has_grant`.
- **critical**: an anonymous account (`anonymous = 1`) or an account with
  `empty_password = 1`.

An anonymous account is more than an open door. MySQL sorts accounts by the
most specific host first and puts named users before anonymous ones only for
the same host, so `''@'localhost'` matches a local login as `someone` before
`'someone'@'%'` does, and that login then fails with error 1045. In testing,
this made every metric of a local collector fail.

## my-non-innodb-tables

- **low**: a MyISAM table under 10,000 rows **(default)**.
- **medium**: any other MyISAM table.

MyISAM has no transactions, so a crash or a failed statement can leave a table
half-written.

## my-key-settings

- **low**: `local_infile = ON` (default `OFF` in 8.0 and later; it was `ON` on
  the 5.7 server tested).
- **medium**: `require_secure_transport = OFF`.
- **high**: on a server that writes (`read_only = OFF`),
  `innodb_flush_log_at_trx_commit` other than 1, or `sync_binlog` other than 1
  with `log_bin = ON`. The default of 1 for each is what makes a committed
  transaction survive a crash; other values trade that for speed.

## Version notes

- `SHOW REPLICA STATUS` replaces `SHOW SLAVE STATUS` from 8.0.22; 5.7 has only
  the old form and 8.4 only the new one.
- `ALGORITHM=INSTANT` for `ADD COLUMN` exists from 8.0.12, as the last column
  only, and at any position from 8.0.29. On 5.7 it is an unknown algorithm
  (error 1800); use `INPLACE`.
- An unsupported `ALGORITHM` or `LOCK` request fails up front: error 1846 for
  `INPLACE` on a column type change, 1845 for `INSTANT` on an index. It does
  not fall back to a locking copy.
- `ALGORITHM=INPLACE, LOCK=NONE` for adding or dropping an index and for
  `ADD PRIMARY KEY` worked on 5.7, 8.0 and 8.4, with a brief metadata lock wait
  for concurrent writes at the end of each ALTER.
- `authentication_policy` exists from 8.0.27; `default_authentication_plugin`
  is gone in 8.4. A missing name in `my-key-settings` is the version, not a
  collection error.
