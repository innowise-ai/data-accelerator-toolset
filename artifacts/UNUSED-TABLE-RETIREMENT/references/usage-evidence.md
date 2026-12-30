# Where reads are recorded, and what is missing

One section per engine: the grants the queries need, a query that lists tables
with their last recorded read, and what the engine does not record. All of the
queries only read. They return candidates to examine, not tables to drop.

| Engine | Source of reads | Goes back | By column |
|---|---|---|---|
| Snowflake | `ACCOUNT_USAGE.ACCESS_HISTORY`, Enterprise Edition or higher | 365 days | Yes |
| BigQuery | `INFORMATION_SCHEMA.JOBS`, `referenced_tables` | 180 days | No |
| Databricks | `system.access.table_lineage` and `column_lineage`, Unity Catalog only | 395 days by default; an account admin can set 30 to 3,650 | Yes |
| PostgreSQL | `pg_stat_user_tables` | Since the counters were last reset, which may not be recorded | No |

By default none of the three warehouses keeps much more than one year, and
BigQuery keeps half of one. A yearly job that ran a few weeks later than last time can fall
outside even a 365-day window.

## Contents

- [Snowflake](#snowflake)
- [BigQuery](#bigquery)
- [Databricks](#databricks)
- [PostgreSQL](#postgresql)
- [Another engine](#another-engine)

## Snowflake

**Grants.** Three database roles in the `SNOWFLAKE` database: `GOVERNANCE_VIEWER`
for `ACCESS_HISTORY` and `QUERY_HISTORY`, `OBJECT_VIEWER` for `TABLES` and
`OBJECT_DEPENDENCIES`, `USAGE_VIEWER` for `TABLE_STORAGE_METRICS`. They are
narrower than `IMPORTED PRIVILEGES` on the whole database.

```sql
with accessed as (
    select ah.query_id,
           ah.query_start_time,
           ah.user_name,
           f.value:"objectName"::string as table_name
    from snowflake.account_usage.access_history as ah,
         lateral flatten(input => ah.base_objects_accessed) as f
    where ah.query_start_time >= dateadd('day', -365, current_timestamp())
),
written as (
    select distinct ah.query_id,
           m.value:"objectName"::string as table_name
    from snowflake.account_usage.access_history as ah,
         lateral flatten(input => ah.objects_modified) as m
    where ah.query_start_time >= dateadd('day', -365, current_timestamp())
),
last_read as (
    select a.table_name,
           max(a.query_start_time)     as last_read,
           count(distinct a.query_id)  as reads,
           count(distinct a.user_name) as readers
    from accessed as a
    left join written as w
      on w.query_id = a.query_id and w.table_name = a.table_name
    where w.query_id is null          -- a statement that also writes the table is its loader
    group by a.table_name
),
replaced as (                         -- dropped and replaced versions that still hold storage
    select d.table_catalog, d.table_schema, d.table_name,
           sum(m.active_bytes + m.time_travel_bytes
               + m.failsafe_bytes + m.retained_for_clone_bytes) as replaced_version_bytes
    from snowflake.account_usage.table_storage_metrics as m
    join snowflake.account_usage.tables as d
      on d.table_id = m.id
    where d.deleted is not null
    group by d.table_catalog, d.table_schema, d.table_name
)
select t.table_catalog, t.table_schema, t.table_name, t.table_owner,
       t.created, t.last_altered,
       r.last_read, r.reads, r.readers,
       s.active_bytes, s.time_travel_bytes, s.failsafe_bytes, s.retained_for_clone_bytes,
       p.replaced_version_bytes
from snowflake.account_usage.tables as t
left join last_read as r
  on r.table_name = t.table_catalog || '.' || t.table_schema || '.' || t.table_name
left join snowflake.account_usage.table_storage_metrics as s
  on s.id = t.table_id
left join replaced as p
  on p.table_catalog = t.table_catalog
 and p.table_schema = t.table_schema
 and p.table_name = t.table_name
where t.deleted is null
  and t.table_type = 'BASE TABLE'
order by r.last_read nulls first, s.active_bytes desc nulls last;
```

The join is by name on purpose. `CREATE OR REPLACE TABLE`, which is how dbt
rebuilds a table model, makes a new version of the table, so a join on
`objectId` would find only the reads since last night's build. The price is that
reads from before a rename are listed under the old name. If a table was
renamed inside the window, look up both names. Names that need quoting may not
match the concatenation; check a few by hand before believing that they have no
reads.

`replaced_version_bytes` is there for the same reason. Each rebuild leaves the
previous version in Time Travel and then in Fail-safe, on a row of its own. For a
table rebuilt every night those versions can add up to far more than the current
one. They stop accumulating when the job stops and expire on their own, so report
them beside the table's own bytes and not as something the drop frees.

The query leaves views out, because a read through a view is recorded against the
base table. A view's own reads are in `direct_objects_accessed`:

```sql
with view_reads as (
    select f.value:"objectName"::string as view_name,
           max(ah.query_start_time)     as last_read,
           count(distinct ah.user_name) as readers
    from snowflake.account_usage.access_history as ah,
         lateral flatten(input => ah.direct_objects_accessed) as f
    where ah.query_start_time >= dateadd('day', -365, current_timestamp())
    group by view_name
)
select t.table_catalog, t.table_schema, t.table_name, t.table_type, t.table_owner,
       r.last_read, r.readers
from snowflake.account_usage.tables as t
left join view_reads as r
  on r.view_name = t.table_catalog || '.' || t.table_schema || '.' || t.table_name
where t.deleted is null
  and t.table_type in ('VIEW', 'MATERIALIZED VIEW')
order by r.last_read nulls first;
```

To see who the readers are, select `user_name` for one table instead of counting,
and join `QUERY_HISTORY` on `query_id` for the role, the warehouse and the
`query_tag`.

**What it misses.**

- Failed queries. They are in `QUERY_HISTORY` and not in `ACCESS_HISTORY`, which
  matters most after a table was renamed (see
  [the watch query](retirement-statements.md#snowflake)).
- Views in the middle of a chain. For a query on view A over view B over a
  table, the history has A in `direct_objects_accessed` and the table in
  `base_objects_accessed`, and nothing for B. A view that the view query shows as unread may be such a
  B: look for views that depend on it in `OBJECT_DEPENDENCIES` first.
- Queries by a data-sharing consumer. They are logged in the consumer's account
  only. If the table is in a share, ask the consumer.
- `RESULT_SCAN`, movement of data by replication, and short queries that touch
  only hybrid tables, which are in `AGGREGATE_ACCESS_HISTORY`.
- The last three hours, which is the view's latency.

On Standard Edition there is no `ACCESS_HISTORY`. What remains is a text search of
`QUERY_HISTORY` for the table's name, which cannot see a read through a view. Say
in the report that the evidence is of that weaker kind.

**By column.** The same `base_objects_accessed` entries carry a `columns` array
with `columnName`. Flatten it once more and subtract the result from
`ACCOUNT_USAGE.COLUMNS`. `SELECT *` lists every column, so it hides unused ones.

**Storage.** A drop frees bytes the table owns. Rows with
`clone_group_id` different from `id` are clones, and bytes stay with the table
where they were first written: dropping an original that has clones moves its
shared bytes to `retained_for_clone_bytes` instead of freeing them.

## BigQuery

**Grants.** `roles/bigquery.resourceViewer` on the organization for
`JOBS_BY_ORGANIZATION`, or on the project for `JOBS`; `roles/bigquery.user` on the
project that runs the query; `roles/bigquery.metadataViewer` on the project whose
tables are reviewed, for `TABLE_STORAGE` and `TABLES`.

`TABLE_STORAGE` also has to be switched on, or the query stops with "hasn't been
enabled for project". An administrator sets `enable_info_schema_storage` to `TRUE`
for the project or the organization, per region, and the data takes about a day to
appear. It is a change to the project's configuration, so ask for it early and do
not run it as part of the review. Without it, list the tables from
`INFORMATION_SCHEMA.TABLES` and take the size of each candidate from `numBytes` in
`bq show --format=prettyjson`.

`JOBS` holds the jobs that ran in one project, not the jobs that read its tables.
A dashboard billed to another project reads the table without leaving a trace
here, so use the organization view, and if the grant is refused list the
projects that could be querying and check each.

```sql
with reads as (
    select t.project_id, t.dataset_id, t.table_id,
           max(j.creation_time)         as last_read,
           count(distinct j.job_id)     as read_jobs,
           count(distinct j.user_email) as readers
    from `region-eu`.INFORMATION_SCHEMA.JOBS_BY_ORGANIZATION as j,
         unnest(j.referenced_tables) as t
    where j.creation_time >= timestamp_sub(current_timestamp(), interval 180 day)
      and j.error_result is null
      and (t.project_id = j.destination_table.project_id
           and t.dataset_id = j.destination_table.dataset_id
           and t.table_id = j.destination_table.table_id) is not true
    group by t.project_id, t.dataset_id, t.table_id
)
select s.table_schema, s.table_name, s.creation_time, s.storage_last_modified_time,
       r.last_read, r.read_jobs, r.readers,
       s.total_logical_bytes, s.long_term_logical_bytes, s.total_physical_bytes
from `reviewed-project`.`region-eu`.INFORMATION_SCHEMA.TABLE_STORAGE as s
left join reads as r
  on r.project_id = s.project_id
 and r.dataset_id = s.table_schema
 and r.table_id = s.table_name
where s.deleted = false
order by r.last_read nulls first, s.total_logical_bytes desc;
```

Replace `reviewed-project` with the project whose tables are under review. Without
a project name the view describes the project that runs the query, and the result
is a list of the wrong tables with no error. Replace `region-eu`, in both places,
with the dataset's region, and repeat for each region in use; both views cover one
region at a time. The `is not true` keeps the jobs whose
destination is null, which `not (...)` would silently drop.

There is no owner in the result, because BigQuery does not record one for a table.
Start from a team label if the project uses them, and from the `user_email` of the
jobs that write the table.

`TABLE_STORAGE` has no rows for logical views, and their reads are in a column of
their own:

```sql
with view_reads as (
    select v.project_id, v.dataset_id, v.table_id,
           max(j.creation_time)         as last_read,
           count(distinct j.user_email) as readers
    from `region-eu`.INFORMATION_SCHEMA.JOBS_BY_ORGANIZATION as j,
         unnest(j.referenced_logical_views) as v
    where j.creation_time >= timestamp_sub(current_timestamp(), interval 180 day)
      and j.error_result is null
    group by v.project_id, v.dataset_id, v.table_id
)
select t.table_schema, t.table_name, t.creation_time, r.last_read, r.readers
from `reviewed-project`.`region-eu`.INFORMATION_SCHEMA.TABLES as t
left join view_reads as r
  on r.project_id = t.table_catalog
 and r.dataset_id = t.table_schema
 and r.table_id = t.table_name
where t.table_type = 'VIEW'
order by r.last_read nulls first;
```

Before calling a view unread, search the other views' definitions for its name.

**What it misses.**

- Queries answered from the cache. `referenced_tables` is filled only for query
  jobs that are not cache hits. A cached result usually lives for 24 hours, so a
  table read every day still shows up; a single read may not.
- Everything that is not a query job: an extract or copy job, a `tabledata.list`
  call, and the Storage Read API that Spark and other connectors use to read a
  table directly. The Cloud Audit Logs have these (look for `CreateReadSession` and
  `TableDataService.List`). The read entries are Data Access logs, so check how
  long the log bucket keeps them.
- Anything before the project moved into its present organization. The history
  starts again on that day.

Judge a family of date-sharded tables (`events_20260101`, `events_20260102`) as
one object. Old shards with no reads of their own are usually read by a wildcard
or kept as history.

**By column.** The view records tables only. `JOBS` has the `query` text to
search; that gives leads, not evidence.

**Storage.** Which columns are billed depends on the dataset's billing model,
logical or physical. Bytes not modified for 90 days count as long-term and have a
lower price, so an old untouched table saves less than its size suggests. Clones
and snapshots report their bytes as if they were complete copies, although only
the difference from the base table is billed.

## Databricks

**Grants.** `USE CATALOG` on `system`, and `USE SCHEMA` and `SELECT` on
`system.access`, which an admin has to grant, with the schema enabled first.
`system.information_schema` shows only the objects the user has a privilege on, so
the role also needs `BROWSE` or more on each catalog under review. A table that
the role cannot see is not in the result at all.

```sql
with reads as (
    select source_table_full_name,
           max(event_time)            as last_read,
           count(distinct event_id)   as reads,
           count(distinct created_by) as readers
    from system.access.table_lineage
    where event_date >= date_sub(current_date(), 395)
      and source_table_full_name is not null
      and (target_table_full_name is null
           or target_table_full_name <> source_table_full_name)
    group by source_table_full_name
)
select t.table_catalog, t.table_schema, t.table_name, t.table_type, t.table_owner,
       t.created, t.last_altered,
       r.last_read, r.reads, r.readers
from system.information_schema.tables as t
left join reads as r
  on r.source_table_full_name
     = concat_ws('.', t.table_catalog, t.table_schema, t.table_name)
where t.table_catalog = 'main'
  and t.table_schema <> 'information_schema'
order by r.last_read asc nulls first;
```

If it stops with "System Table query returned too much data", shorten the dates or
filter on `source_table_catalog`, and combine the parts.

`entity_type` tells a dashboard from a job, a notebook or a pipeline, which is
most of the work of [sorting readers](../SKILL.md#a-read-by-a-job-is-not-a-use).
A read whose result was not written anywhere has a null `target_type`. Do not use
a null `target_table_full_name` for that: it is also null for a job that writes to
a storage path. Such a job is an export, so follow its `target_path` to whoever
picks the files up.

**What it misses.** Databricks documents the lineage tables as a subset of all
reads: a record is written only when lineage can be inferred. In particular:

- code that uses RDDs, Spark SQL dataset checkpointing, or global temporary views;
- tables referenced inside the body of a user-defined function;
- a read by path, which is recorded with `source_path` and no table name. Search
  `source_path` for the table's location;
- anything that reads the files without going through Databricks. For an external
  table, look at the storage account's own access logs;
- history from before a rename: lineage is not carried over when a catalog,
  schema, table or column is renamed;
- the user, for Spark Submit tasks, where `created_by` is null.

**By column.** `system.access.column_lineage` has the same shape with
`source_column_name`. It records a column that is read whether or not the result
is written anywhere. It is a subset of the reads like the table lineage, so a
column with no record is a candidate to look for in the query text and the code,
not an unused column.

**Storage.** `DESCRIBE DETAIL` gives `sizeInBytes`, which is the current version
only. From Databricks Runtime 18.0, `ANALYZE TABLE ... COMPUTE STORAGE METRICS`
adds the time-travel and vacuumable bytes. It lists the table's files and can take
long on a large table. The usage query returns no size, so run these on the
shortlist, one table at a time.

## PostgreSQL

**Grants.** The counters in `pg_stat_user_tables` and the size functions need no
special role. `pg_read_all_stats` is needed to see the text of other users'
statements in `pg_stat_statements`.

```sql
select c.oid::regclass                                      as table_name,
       pg_get_userbyid(c.relowner)                          as owner,
       sum(s.seq_scan + coalesce(s.idx_scan, 0))            as scans,
       max(greatest(s.last_seq_scan, s.last_idx_scan))      as last_scan,
       sum(s.n_tup_ins + s.n_tup_upd + s.n_tup_del)         as rows_written,
       pg_size_pretty(sum(pg_total_relation_size(s.relid))) as size,
       (select stats_reset from pg_stat_database
         where datname = current_database())                 as stats_reset
from pg_stat_user_tables as s
join pg_class as c on c.oid = coalesce(pg_partition_root(s.relid), s.relid)
group by c.oid, c.relowner
order by last_scan nulls first, sum(pg_total_relation_size(s.relid)) desc;
```

`last_seq_scan` and `last_idx_scan` exist from PostgreSQL 16. On older versions
remove the `last_scan` line, start the `order by` with `scans` instead of
`last_scan nulls first`, and take the counters twice, some weeks apart, to see
which ones moved. The scans of a partitioned table are counted on its partitions, and the
parent shows zero, which is why the query adds them up under the root.

**How old the counters are.** `stats_reset` answers this only when someone called
the reset function. A crash, an immediate shutdown, or starting from a base backup
also sets every counter to zero, and after a crash `stats_reset` can still be null.
Look in the server log for a recovery after an unclean shutdown before trusting a
zero. A normal restart keeps the counters.

**What it misses, and what it adds.**

- There is no history per read: a count and the time of the last scan, and no
  user. `pg_stat_statements` has the user and the text, but drops the
  least-executed statements when it is full, which is where a quarterly query is.
  To learn who reads a table, log it from now on, with `pgaudit` or
  `log_statement`, for the length of the window.
- Logical replication and change data capture. A subscriber or a Debezium
  connector reads the write-ahead log and not the table, and adds no scans, so
  a table whose only consumer is one of them looks unread. Look it up in `pg_publication_tables`,
  and list the consumers in `pg_replication_slots`. A slot whose plugin does not
  use publications, such as `wal2json`, can be reading any table in its database,
  so check that consumer's own configuration.
- Views. PostgreSQL keeps no statistics for them; a read through a view counts
  on its tables. Whether a view is used can only be searched for in
  `pg_stat_statements`, the server log and the code.
- A read replica keeps its own statistics. Run the query on each one, because
  reporting is often sent there on purpose.
- Scans that nobody asked for are counted too. `pg_dump` and `CREATE INDEX` each
  add a sequential scan, an insert into a child table adds index scans on the
  parent through its foreign key, and an `UPDATE` by key counts as a scan by the
  writer. A nightly `pg_dump` makes every table look read last night, so compare
  the time of the last scan with the backup's schedule. `ANALYZE` and `VACUUM` do
  not count.

**By column.** Not recorded.

**Storage.** `pg_total_relation_size` includes indexes and TOAST. A drop returns
all of it to the operating system.

## Another engine

Ask the same questions before relying on whatever it offers: how far back does it
go, is it on by default, does it record who read, does it log a read through a
view, and what resets it. Where nothing records identity, switch on auditing for
the candidates and start the window from that day.
