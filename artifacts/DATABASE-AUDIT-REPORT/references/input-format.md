# Audit folder format

The report reads one folder per audit and nothing else. This file describes
that folder so that any collector can produce it: a scripted runner, an agent
running the statements through an MCP database connection, or a person saving
query results by hand. How the metrics are collected is the collector's
business; the report only needs the files below.

Format version described here: `"1"`.

```
audits/
  <profile>-<yyyymmddThhmmssZ>/
    run.json
    raw-metrics/
      <metric-id>.json      one per metric with status ok
    reports/                written by the report, not by the collector
      summary.md
      fixes/NN-<slug>.sql
```

## `run.json`

| field | type | meaning |
|---|---|---|
| `format_version` | string | `"1"`. A value the report does not know means it stops and says so |
| `audit_id` | string | `<profile>-<UTC timestamp yyyymmddThhmmssZ>`; equals the folder name |
| `profile` | string | the exact profile name; a folder belongs to the profile only when its name is this value, a hyphen and the timestamp |
| `collected_at` | string, ISO 8601 UTC | when collection started |
| `collector` | object `{name, version}` | what produced the folder |
| `engine` | string | `postgresql`, `mysql`, `sqlite`, ...; selects `thresholds-<engine>.md` |
| `server_version` | string | exact server version, for example `16.16` or `8.4.13` |
| `target` | object `{host, port, database, user}` | used only to decide whether two audits are comparable; never printed in the report |
| `audit_account` | string | the privileges the collector had, in words; explains why a metric failed |
| `metrics` | array | one entry per metric the collector meant to run, see below |

Each `metrics` entry:

| field | meaning |
|---|---|
| `id` | metric id, as listed below |
| `status` | `ok`, `failed`, `rejected` or `skipped` |
| `error` | the server's error message (`failed`), the collector's reason (`rejected`, `skipped`); absent or null for `ok` |
| `duration_ms` | how long the statement took; optional |
| `row_count` | rows returned; `ok` only |
| `file` | `raw-metrics/<id>.json` for `ok`, null otherwise |

The statuses:

- **`ok`**: the statement ran and its rows are in `file`. Zero rows is a
  result: nothing matched.
- **`failed`**: the statement was sent and the server returned an error, for
  example a missing extension or a privilege the audit account lacks.
- **`rejected`**: the collector refused to send the statement because it was
  not read-only. The server never saw it.
- **`skipped`**: the collector chose not to run it, with the reason in
  `error`: the server version does not support it, a prerequisite is missing,
  or the profile excludes it.

Only `ok` says anything about the area a metric covers.

## `raw-metrics/<metric-id>.json`

```json
{
  "metric": "pg-dead-tuples",
  "collected_at": "2026-12-14T07:35:50Z",
  "row_count": 1,
  "rows": [
    {"schemaname": "public", "table_name": "order_events", "n_live_tup": 80000,
     "n_dead_tup": 70000, "dead_pct": 46.7, "last_vacuum": null,
     "last_autovacuum": null, "total_bytes": 7864320}
  ]
}
```

`rows` is the statement's result as returned, one object per row, keyed by
column alias. Nothing guarantees a row exists; read `row_count` first. Byte
sizes are bytes, ages are seconds, percentages are 0 to 100.

## Metric ids

The ids and columns below are the ones the thresholds files read. A collector
that uses other ids or column names works too, as long as it says so; the
report then maps them by meaning and notes the mapping in "Cannot tell from the
data". These sets were checked on PostgreSQL 13, 16 and 17 and on MySQL 5.7,
8.0 and 8.4.

### PostgreSQL

| id | columns the thresholds read | notes |
|---|---|---|
| `pg-replication` | `in_recovery`, `standbys`, `standby_detail[].replay_lag_s`, `slots[].slot_name`, `slots[].active`, `slots[].retained_wal_bytes` | one row; `standby_detail` and `slots` are arrays |
| `pg-top-queries` | `queryid`, `calls`, `total_exec_ms`, `mean_exec_ms`, `rows`, `query` | needs `pg_stat_statements` preloaded and created in the database; `failed` without it |
| `pg-unused-indexes` | `schemaname`, `table_name`, `index_name`, `idx_scan`, `index_bytes`, `stats_reset` | non-unique indexes with `idx_scan = 0` |
| `pg-duplicate-indexes` | `table_name`, `indexes[]`, `total_bytes` | same columns, operator classes, expressions and predicate |
| `pg-missing-indexes` | `schemaname`, `table_name`, `seq_scan`, `seq_tup_read`, `idx_scan`, `n_live_tup`, `avg_rows_per_seq_scan` | tables over 10,000 rows |
| `pg-tables-without-pk` | `schemaname`, `table_name`, `est_rows` | for a table never vacuumed or analysed, `est_rows` is -1 on 14 and later and 0 on 13 and older |
| `pg-dead-tuples` | `schemaname`, `table_name`, `n_live_tup`, `n_dead_tup`, `dead_pct`, `last_vacuum`, `last_autovacuum`, `total_bytes` | |
| `pg-connections` | `max_connections`, `superuser_reserved`, `client_connections`, `idle_in_transaction`, `used_pct` | one row; needs `pg_monitor` to see other users' sessions |
| `pg-long-sessions` | `pid`, `usename`, `state`, `xact_age_s`, `query_age_s`, `query` | transactions or queries older than 60 s |
| `pg-cache-hit-ratio` | `datname`, `blks_hit`, `blks_read`, `hit_pct`, `stats_reset` | per database |
| `pg-wraparound-age` | `datname`, `xid_age`, `mxid_age`, `freeze_max_age`, `mxid_freeze_max_age` | per database; `freeze_max_age` is `autovacuum_freeze_max_age`, `mxid_freeze_max_age` is `autovacuum_multixact_freeze_max_age` |
| `pg-security-roles` | `rolname`, `rolsuper`, `rolcreaterole`, `rolreplication`, `rolbypassrls`, `rolcanlogin`, `rolvaliduntil` | login roles from `pg_roles`; cannot show whether a password is set |
| `pg-security-roles.superuser` | `rolname`, `no_password`, `password_type` | optional; reads `pg_authid`, so it needs a superuser audit account and is usually `skipped`. Never carries the hash |
| `pg-key-settings` | `name`, `setting`, `unit`, `boot_val`, `source`, `pending_restart` | one row per named setting |

### MySQL

| id | columns the thresholds read | notes |
|---|---|---|
| `my-replication` | `channel_name`, `io_state`, `sql_state`, `io_last_errno`, `sql_last_errno` | from `performance_schema`, works on 5.7 to 8.4; zero rows on a server that is not a replica |
| `my-replication.show` | `Replica_IO_Running`, `Replica_SQL_Running`, `Seconds_Behind_Source`, `Last_IO_Error`, `Last_SQL_Error` | `SHOW REPLICA STATUS`, 8.0.22 and later; the only source of lag in seconds |
| `my-replication.show-57` | `Slave_IO_Running`, `Slave_SQL_Running`, `Seconds_Behind_Master`, `Last_IO_Error`, `Last_SQL_Error` | `SHOW SLAVE STATUS`, for 5.7; a syntax error on 8.4 |
| `my-top-queries` | `schema_name`, `digest_text`, `calls`, `total_ms`, `avg_ms`, `rows_examined`, `rows_sent`, `no_index_used` | statement digests |
| `my-unused-indexes` | `object_schema`, `table_name`, `index_name` | `sys.schema_unused_indexes`; under-reports, see the thresholds file |
| `my-duplicate-indexes` | `table_schema`, `table_name`, `redundant_index_name`, `dominant_index_name` | `sys.schema_redundant_indexes` |
| `my-full-scans` | `schema_name`, `digest_text`, `calls`, `no_index_used`, `rows_examined`, `examined_per_sent` | |
| `my-tables-without-pk` | `table_schema`, `table_name`, `engine`, `est_rows` | |
| `my-fragmentation` | `table_schema`, `table_name`, `data_bytes`, `index_bytes`, `free_bytes`, `free_pct` | |
| `my-connections` | `max_connections`, `threads_connected`, `max_used_connections`, `refused_max_connections`, `aborted_connects` | one row |
| `my-buffer-pool-hit-ratio` | `read_requests`, `disk_reads`, `hit_pct`, `buffer_pool_bytes`, `uptime_s` | one row; `uptime_s` also dates every other counter |
| `my-long-transactions` | `trx_id`, `trx_age_s`, `trx_rows_locked`, `trx_rows_modified`, `user`, `command`, `command_time_s` | older than 60 s; `command = Sleep` means idle in a transaction |
| `my-long-queries` | `id`, `user`, `command`, `time_s`, `state`, `query` | non-sleeping foreground threads over 60 s |
| `my-metadata-lock-waits` | `object_type`, `object_schema`, `object_name`, `lock_type`, `lock_status`, `owner_thread_id` | `PENDING` rows; empty on 5.7 unless the MDL instrument was enabled |
| `my-security-accounts` | `user`, `host`, `plugin`, `account_locked`, `anonymous`, `empty_password`, `any_host`, `has_super`, `has_grant` | flags from `mysql.user`; never the hash |
| `my-non-innodb-tables` | `table_schema`, `table_name`, `engine`, `est_rows` | |
| `my-key-settings` | `name`, `value` | one row per named variable; names that do not exist in the server version are simply absent |
