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
  from analytics.mart.orders_copy__deprecated_20260316
  file_format = (type = parquet)
  header = true;

-- 4. check how long the drop can be undone, then drop
show tables like 'orders_copy__deprecated_20260316' in schema analytics.mart;  -- retention_time, in days
-- drop table analytics.mart.orders_copy__deprecated_20260316;
-- undo, within retention_time:
-- undrop table analytics.mart.orders_copy__deprecated_20260316;
```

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
as select * from mart.orders_copy__deprecated_20260316;

-- 4. drop
-- drop table mart.orders_copy__deprecated_20260316;
-- undo, within the time travel window; the number is the drop time in epoch milliseconds:
-- bq cp mart.orders_copy__deprecated_20260316@1773650000000 mart.orders_copy
```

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
pg_dump --format=custom --table='mart.orders_copy__deprecated_20260316' \
  --file=orders_copy.dump "$SOURCE_DATABASE_URL"
pg_restore --no-owner --dbname="$SCRATCH_DATABASE_URL" orders_copy.dump
```

The scratch database needs the `mart` schema to exist, since a dump of one table
does not create it.

```sql
-- 4. drop
-- drop table mart.orders_copy__deprecated_20260316;
```

There is no undo. Without `CASCADE`, PostgreSQL refuses the drop while a view or a
foreign key depends on the table, and the error names each one. That refusal is
the last check in the process. Adding `CASCADE` removes the views instead of
reporting them.
