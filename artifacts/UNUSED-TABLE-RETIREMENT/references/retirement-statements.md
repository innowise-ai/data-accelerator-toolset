# Statements for each step, by engine

Templates for the file the agent prepares and the owner runs. Each block goes in
the order of [the steps](../SKILL.md#retire-in-steps): announce, make reading
fail, archive, drop. Replace the names, keep one object per block, and leave the
drop commented out in the file until the wait is over.

Renaming is the default way to make reading fail. A revoke looks milder, and it is
easy to believe it worked when it did not: the owner still reads, an administrator
still reads, and so does everyone who has access through another role, a group or
a grant on the whole schema. After a rename the old name is gone for all of them.
Use a revoke where a rename is not possible, and then test it as one of the
readers.

| | Views over a renamed table | Undo a drop |
|---|---|---|
| Snowflake | Fail | `UNDROP TABLE` within the table's Time Travel retention: 1 day by default, up to 90 on Enterprise Edition, at most 1 for a transient table |
| BigQuery | Fail | Copy from time travel within the dataset's window: 7 days by default, 2 at least |
| Databricks | Fail | `UNDROP TABLE` within 7 days by default; the period can be set to 0, which turns it off |
| PostgreSQL | **Keep working** | None. Restore from a backup |

Look up the actual setting before the drop and write the date in the report. A
default is not what this table has. After that date the archive is all there is.

## Snowflake

```sql
-- 1. announce
comment on table analytics.mart.orders_copy is
  'DEPRECATED 2026-03-02, reads fail from 2026-03-16. Use analytics.mart.orders. Contact: data platform';

-- 2. make reading fail, in the same change that stops the writer
alter table analytics.mart.orders_copy rename to analytics.mart.orders_copy__deprecated_20260316;
-- undo:
-- alter table analytics.mart.orders_copy__deprecated_20260316 rename to analytics.mart.orders_copy;
```

The rename needs `OWNERSHIP` of the table and `CREATE TABLE` on the schema. List
the views that will fail before running it, in
`SNOWFLAKE.ACCOUNT_USAGE.OBJECT_DEPENDENCIES`, and go on up the chain, since each
row is one level.

While waiting, look in `QUERY_HISTORY`. A query that fails because the name is
gone never reaches `ACCESS_HISTORY`:

```sql
select start_time, user_name, role_name, error_message, query_id
from snowflake.account_usage.query_history
where start_time >= '2026-03-16'
  and execution_status ilike 'fail%'
  and query_text ilike '%orders_copy%'
order by start_time desc;
```

The text of a query on a view does not name the table, so search for the
dependent views' names as well.

```sql
-- 3. archive, outside the storage being freed
copy into @analytics.archive.cold_stage/orders_copy/
  from (
    select order_id,
           amount,
           to_varchar(updated_at, 'YYYY-MM-DD"T"HH24:MI:SS.FF9TZH:TZM') as updated_at  -- timestamp_tz
    from analytics.mart.orders_copy__deprecated_20260316
  )
  file_format = (type = parquet)
  header = true;

-- 4. check how long the drop can be undone, then drop
show tables like 'orders_copy__deprecated_20260316' in schema analytics.mart;  -- retention_time, in days
-- drop table analytics.mart.orders_copy__deprecated_20260316;
-- undo, within retention_time:
-- undrop table analytics.mart.orders_copy__deprecated_20260316;
```

The `select` is there because an unload to Parquet stops with an error on a
`TIMESTAMP_TZ` or `TIMESTAMP_LTZ` column. Written as text with its offset, the value
loses nothing. A cast to `TIMESTAMP_NTZ` also gets past the error and drops the
offset without a word. List the converted columns and their original types in the
archive's record.

A zero-copy clone is not an archive here. It keeps the original's bytes alive, so
the drop frees nothing. After Time Travel, a permanent table spends seven days in
Fail-safe, from which only Snowflake can recover it, and those days are billed.

## BigQuery

```sql
-- 1. announce
alter table mart.orders_copy set options (
  description = 'DEPRECATED 2026-03-02, reads fail from 2026-03-16. Use mart.orders. Contact: data platform');

-- 2. make reading fail, in the same change that stops the writer
alter table mart.orders_copy rename to orders_copy__deprecated_20260316;
-- undo:
-- alter table mart.orders_copy__deprecated_20260316 rename to orders_copy;
```

`set options` replaces the old description, so save it first if it says anything
worth keeping. The rename has conditions of its own:

- streaming into the table has to stop first, and the wait after that is usually
  about 5 hours and can be longer;
- external tables cannot be renamed;
- search and vector indexes on the table, and its Knowledge Catalog aspects, are
  lost, and undoing the rename does not bring them back;
- the table keeps its original creation time. In a dataset with a default table
  expiration, an old table **may be deleted at once**. Check
  `default_table_expiration_days` in `INFORMATION_SCHEMA.SCHEMATA_OPTIONS`, and do
  not rename there.

When a rename is not possible, remove read access. A revoke on the table does
nothing for a reader whose role is granted on the dataset or the project, because
those grants are inherited.

Failed reads during the wait are in `JOBS_BY_ORGANIZATION` with `error_result` set;
the message names the missing table. Search it for the old name.

```sql
-- 3. archive, outside BigQuery storage
export data options (
  uri = 'gs://example-archive/orders_copy/*.parquet',
  format = 'PARQUET')
as select * replace (to_json_string(payload) as payload)  -- a JSON column; plain `select *` if there is none
from mart.orders_copy__deprecated_20260316;

-- 4. drop
-- drop table mart.orders_copy__deprecated_20260316;
-- undo, within the time travel window:
-- bq cp mart.orders_copy__deprecated_20260316@<EPOCH_MS> mart.orders_copy
```

`<EPOCH_MS>` is a moment at which the table existed under that name, in
milliseconds: after the rename and shortly before the drop. The time of the drop
itself is too late. Note the time just before running the drop, and keep it with
the undo.

BigQuery cannot export a JSON column to Parquet, including one nested in a struct
or an array, so convert each one with `TO_JSON_STRING` and note it in the archive's
record.

Read the window from `max_time_travel_hours` in `SCHEMATA_OPTIONS`; no row means the
default of 168. After it come seven days of fail-safe, and then nothing can restore
the table. A table snapshot stays in BigQuery storage, so it does not
free the bytes it still refers to.

## Databricks

```sql
-- 1. announce
comment on table main.mart.orders_copy is
  'DEPRECATED 2026-03-02, reads fail from 2026-03-16. Use main.mart.orders. Contact: data platform';
set tag on table main.mart.orders_copy `system.certification_status` = `deprecated`;

-- 2. make reading fail, in the same change that stops the writer
alter table main.mart.orders_copy rename to main.mart.orders_copy__deprecated_20260316;
-- undo:
-- alter table main.mart.orders_copy__deprecated_20260316 rename to main.mart.orders_copy;
```

The tag shows the table as deprecated in the workspace. It needs `ASSIGN` on that
governed tag, and ownership or `APPLY TAG` on the table.

Save the lineage of the table before the rename. It is not carried over to the new
name, and the reads that justified the decision remain under the old one.

A rename does not stop a reader that uses the storage path. For an external table
whose path is known to others, those readers are stopped only by the permissions
on the storage.

While waiting, look for failed reads in the query history. Lineage has no record
of a query that failed:

```sql
select start_time, executed_by, statement_type, error_message, statement_id
from system.query.history
where start_time >= '2026-03-16'
  and execution_status = 'FAILED'
  and (error_message ilike '%orders_copy%' or statement_text ilike '%orders_copy%')
order by start_time desc;
```

This needs `USE SCHEMA` and `SELECT` on `system.query`. For anyone who is not an
account admin or in the `databricks_pii_access` group, `statement_text` reads
`<REDACTED>`, so the search rests on the error message; search for the dependent
views' names too. The table covers SQL warehouses, serverless compute and Lakeflow
pipelines, for the workspaces in one region. A job on a classic cluster that fails
is not in it. For those, check the run logs of the jobs that lineage listed as
readers before the rename. An empty result here is not a quiet window by itself.

```sql
-- 3. archive, to a location with its own lifecycle
create table archive.cold.orders_copy
  deep clone main.mart.orders_copy__deprecated_20260316;

-- 4. drop
-- drop table main.mart.orders_copy__deprecated_20260316;
-- undo, within the recovery period:
-- undrop table main.mart.orders_copy__deprecated_20260316;
```

A shallow clone refers to the original's files, so it is not an archive. Dropping
a managed table deletes its files some time after the recovery period ends.
Dropping an external table deletes none: the storage is freed only when someone
removes the files, which is a separate decision with its own owner.

## PostgreSQL

Views are the exception here. A view holds the table's identity and not its name,
so it goes on reading a table that was renamed or moved to another schema. A revoke
does not stop it either, because by default a view reads with the rights of its
owner, not of the person asking. So find the views first and retire them along
with the table:

```sql
select distinct v.oid::regclass as dependent_view, v.relkind
from pg_depend as d
join pg_rewrite as r on r.oid = d.objid
join pg_class as v on v.oid = r.ev_class
where d.classid = 'pg_rewrite'::regclass
  and d.refclassid = 'pg_class'::regclass
  and d.refobjid = 'mart.orders_copy'::regclass
  and v.oid <> d.refobjid;
```

Repeat it for each view found, as it lists one level. Functions are not in the
result, because PostgreSQL does not track what most function bodies read.

```sql
-- 1. announce
comment on table mart.orders_copy is
  'DEPRECATED 2026-03-02, reads fail from 2026-03-16. Use mart.orders. Contact: data platform';

-- 2. make reading fail, in the same change that stops the writer
begin;
set local lock_timeout = '5s';
alter table mart.orders_copy rename to orders_copy__deprecated_20260316;
commit;
-- undo:
-- alter table mart.orders_copy__deprecated_20260316 rename to orders_copy;
```

The rename waits for running queries on the table, and new queries queue behind
it. The timeout makes it give up instead of blocking everyone. The counters in
`pg_stat_user_tables` follow the table to its new name, so a scan count that still
rises after the rename means that a view, a foreign key or the backup is reading
it. Failed reads are in the server log as `relation ... does not exist`.

```sh
# 3. archive, then prove that it restores
pg_dump --format=custom --table-and-children='mart.orders_copy__deprecated_20260316' \
  --file=orders_copy.dump "$SOURCE_DATABASE_URL"
pg_restore --no-owner --exit-on-error --dbname="$SCRATCH_DATABASE_URL" orders_copy.dump
```

```sql
-- run on both databases; the two results have to be equal
select count(*) as row_count, sum(amount) as total
from mart.orders_copy__deprecated_20260316;
```

The scratch database needs the schema of the table, and of each partition, to
exist, since a dump of single tables does not create it.

`--table-and-children` matters for a partitioned table. With `--table` the dump
holds the definition of the parent and not one row, and dropping the parent then
removes every partition. The option came with `pg_dump` 16, which can also dump an
older server. With an older `pg_dump`, give `--table` once for the parent and once
for each partition. Partitions also keep their own names through the rename, so a
reader that names one directly does not fail; rename those as well.

```sql
-- 4. drop
-- drop table mart.orders_copy__deprecated_20260316;
```

There is no undo. Without `CASCADE`, PostgreSQL refuses the drop while a view or a
foreign key depends on the table, and the error names each one. That refusal is
the last check in the process. Adding `CASCADE` removes the views instead of
reporting them.
