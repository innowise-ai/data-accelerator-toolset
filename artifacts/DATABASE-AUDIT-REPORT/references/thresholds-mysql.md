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

On 5.7 only `my-replication.show-57` works and on 8.4 only
`my-replication.show`, so the other one failing there is expected and is not a
gap. On 8.0.22 and later 8.0 releases both statements work: when both are `ok`,
report the lag once, and when either fails there, it is a real gap in the
audit.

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
dropping the `redundant_index_name` and keep the `dominant_index_name`. When an
unused-index row names one of those two indexes, merge it into the same
finding, so the report never proposes dropping both; an unrelated unused index
on the same table stays its own finding (see `SKILL.md`).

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
  (from `my-key-settings`) and the table is large and updated or deleted
  from. With the default row search on 8.0.2 and later
  (`slave_rows_search_algorithms = INDEX_SCAN,HASH_SCAN`), a replica applying
  an UPDATE or DELETE row event on a table with no usable index scans the
  whole table once per event; inserts are not affected. On 5.7 the default is
  `TABLE_SCAN,INDEX_SCAN`, which scans the table once per changed row, so
  there it is worse. On a large table with frequent updates that is
  replication lag waiting to happen (inference about the replica's apply cost;
  the data shows only the source).

Without a primary key or a unique NOT NULL index, InnoDB clusters the table on
a hidden 6-byte row id, which no query and no tool can use. `est_rows` is an
estimate from `information_schema`.

The fix is an explicit primary key. From 8.0.30,
`sql_generate_invisible_primary_key = ON` is another option, but it acts only
on tables created after it is set. An existing table with no suitable columns
can get an invisible key column:
`ALTER TABLE ... ADD COLUMN my_row_id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT
INVISIBLE PRIMARY KEY FIRST, ALGORITHM=INPLACE, LOCK=NONE`. Adding an
auto-increment column rebuilds the table and does not permit concurrent DML,
so writes are blocked for the whole rebuild, unlike the
`ADD PRIMARY KEY ... ALGORITHM=INPLACE, LOCK=NONE` form below. The script
states `LOCK=NONE` so the server rejects the statement up front instead of
silently taking that lock. The fallback is an explicit primary key on
existing columns that are unique and NOT NULL, added with
`ADD PRIMARY KEY (...), ALGORITHM=INPLACE, LOCK=NONE`; without such columns,
the invisible column needs a window in which writes can stop.

## my-fragmentation

- **ok**: `free_pct` under 20, or `free_bytes` under 100 MiB.
- **low**: `free_pct` 20 or more and `free_bytes` 100 MiB or more but under
  1 GiB **(default)**.
- **medium**: `free_pct` 20 or more and `free_bytes` 1 GiB or more **(default)**.

InnoDB reports a few MiB of `DATA_FREE` even on tiny tables (4 MiB on every
small test table, 33 to 47 %), so a percentage alone flags every small table.
Both the percentage and the size must cross the band.

## my-connections

By `max_used_connections` as a share of `max_connections` **(default)**:

- **ok**: under 70 %.
- **medium**: 70 % or more and under 85 %.
- **high**: 85 % or more.
- **critical**: `refused_max_connections` over zero: clients were refused
  because `max_connections` was reached
  (`Connection_errors_max_connections`).

`max_used_connections` is a high-water mark since startup, not the current
load; say which one you are reporting.

## my-buffer-pool-hit-ratio

By `hit_pct` **(default)**:

- **ok**: 99 or more.
- **low**: 95 or more and under 99.
- **medium**: 90 or more and under 95.
- **high**: under 90.

Grade only when `uptime_s` is at least 3600 **(default)**; a cold buffer
pool after a restart reads from disk by design.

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
- **critical**: an anonymous account (`anonymous = 1`), or an account with
  `empty_password = 1` whose `plugin` is a password plugin
  (`mysql_native_password`, `caching_sha2_password`, `sha256_password`):
  anyone who knows the name can log in.
- **info**: `empty_password = 1` with `auth_socket`, `unix_socket` or another
  external plugin. Those plugins authenticate through the operating system or
  an external service and keep no password, so the empty value is by design
  (for example `root@localhost` on Debian and Ubuntu packages). List the
  account so the reader knows it exists.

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

- **low**: `local_infile = ON` (the documented default is `OFF` in 8.0 and
  later and `ON` in 5.7).
- **medium**: `require_secure_transport = OFF`.
- **high**: on a server that writes (`read_only = OFF`),
  `innodb_flush_log_at_trx_commit` other than 1, or `sync_binlog` other than 1
  with `log_bin = ON`. The default of 1 for each is what makes a committed
  transaction survive a crash; other values trade that for speed.

## Version notes

- `SHOW REPLICA STATUS` replaces `SHOW SLAVE STATUS` from 8.0.22, where the
  old form still works as deprecated; 5.7 has only the old form and 8.4 only
  the new one.
- `ALGORITHM=INSTANT` for `ADD COLUMN` exists from 8.0.12, as the last column
  only, and at any column position from 8.0.29; use 8.0.30 or later for that,
  because 8.0.29 was withdrawn over an INSTANT ADD/DROP COLUMN defect. On 5.7
  it is an unknown algorithm (error 1800); use `INPLACE`.
- An unsupported `ALGORITHM` or `LOCK` request fails up front: error 1846 for
  `INPLACE` on a column type change, 1845 for `INSTANT` on an index. It does
  not fall back to a locking copy.
- `ALGORITHM=INPLACE, LOCK=NONE` for adding or dropping an index and for
  `ADD PRIMARY KEY` worked on 5.7, 8.0 and 8.4, with a brief metadata lock wait
  for concurrent writes at the end of each ALTER.
- `authentication_policy` exists from 8.0.27; `default_authentication_plugin`
  is gone in 8.4. A missing name in `my-key-settings` is the version, not a
  collection error.

## Fix-script forms

The non-blocking DDL a MySQL (InnoDB) fix script uses, and what each form can
still block or break. Its `risk` and `preconditions` lines say so.

- Add or drop a secondary index with `ALGORITHM=INPLACE, LOCK=NONE`. Writes
  continue during the build, but the statement still takes an exclusive
  metadata lock briefly, at least at commit, and it has to wait for every open
  transaction that touched the table to get it. While it waits, every new
  write to the table queues behind it. Precede the statement with
  `SET SESSION lock_wait_timeout = 5` (or the team's value) so it gives up
  instead of stalling the application, and add a precondition that checks
  `information_schema.INNODB_TRX` for long transactions.
- Writing the `ALGORITHM` and `LOCK` clauses is also a guard: if the operation
  cannot be done that way, MySQL refuses it up front with error 1845 or 1846
  rather than silently falling back to a copy that locks the table. Leave them
  in so a wrong assumption fails before it blocks anything.
- `ALGORITHM=INSTANT` adds a column without rebuilding the table, from 8.0.12
  as the last column only and at any column position from 8.0.29; use 8.0.30
  or later for that, because 8.0.29 was withdrawn over an INSTANT ADD/DROP
  COLUMN defect. A table allows at most 64 instant row versions; with an
  explicit `ALGORITHM=INSTANT`, a table at the limit gives an error up front
  instead of a silent table copy, which is one more reason to write the
  clause. MySQL 5.7 has no `INSTANT` and rejects it; use `INPLACE` there.
- An online rebuild (`ADD PRIMARY KEY`, `ENGINE=InnoDB`, a column change that
  needs `INPLACE` with a rebuild) logs the concurrent writes and replays them
  at the end. Under write load the log can pass
  `innodb_online_alter_log_max_size` (default 128 MiB), and the statement then
  fails at commit with error 1799 after doing all the work. Say so in `risk`,
  and add a precondition on the table's write volume for the expected run time,
  or raise the variable before the statement (it is a global variable, so the
  script says who sets it and resets it).
- `ADD PRIMARY KEY` with `ALGORITHM=INPLACE, LOCK=NONE` is allowed but is such
  a rebuild, so it is by far the longest of these. A nullable key column
  becomes NOT NULL; with NULLs present the statement fails, so the
  preconditions count them first. The MySQL manual also lists conditions under
  which `INPLACE` is refused when a column has to become NOT NULL; the explicit
  clauses turn that into an up-front error.
