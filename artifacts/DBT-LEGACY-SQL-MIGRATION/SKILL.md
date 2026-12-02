---
name: dbt-legacy-sql-migration
description: Migrating legacy SQL and ETL jobs into dbt - triaging which jobs still have a consumer, phasing the move by domain, porting each query layer by layer, reconciling it with the original once and then over a parallel run, moving the consumers and decommissioning the legacy path. Use when moving stored procedures, scripts, views or ETL jobs from a legacy warehouse into dbt, or when planning, running or finishing such a migration.
---

# Migrating legacy SQL and ETL jobs to dbt

A stored procedure or a 400-line view can be pasted into a `.sql` file, given a
`{{ config() }}`, and it will run. That is not a migration — it is the same
monolith with a new file extension, and none of what dbt offers applies to it.

A migration has two scales. For one legacy query, the work is decomposing it
into layers and proving the result matches what the original produced. For an
estate of legacy jobs, that work sits inside a longer sequence: find out which
jobs still matter, move them one domain at a time, run old and new side by side
until the new one has earned trust, move the consumers, and switch the old one
off. Migrations fail more often in that outer sequence than in the SQL: they
port jobs nobody reads, cut everything over on one date, or never switch the
legacy system off.

| Situation | Start at |
|---|---|
| One query, procedure or view to port | [Read the original](#read-the-original-for-its-inputs-and-its-grain) |
| A set of legacy jobs, or a whole warehouse | [Inventory and triage](#inventory-and-triage-before-porting-anything) |
| Ported models that match, consumers not moved yet | [Parallel run](#run-old-and-new-in-parallel) |
| A legacy job that should be gone but still runs | [Decommission](#decommission-the-legacy-path) |

Neighbours:

- [dbt-layer-boundaries](../DBT-LAYER-BOUNDARIES/SKILL.md) defines the layers
  this targets.
- When the totals-and-`except` check here fails and the differences have to be
  explained column by column, or the legacy side is an extract from another
  system, use [migration-data-reconciliation](../MIGRATION-DATA-RECONCILIATION/SKILL.md).
- Finding every reader of a table, and ending a deprecation window by query
  history rather than by a date, is described in
  [schema-evolution-planning](../SCHEMA-EVOLUTION-PLANNING/SKILL.md). The
  inventory and the decommission here use the same method on legacy outputs.
- Loading the history of a newly ported incremental model is a backfill:
  [backfill-planning](../BACKFILL-PLANNING/SKILL.md).

## What this skill changes

The agent reads the legacy system: its code, its scheduler and its query
history. It builds dbt models into a development target. It does not disable
legacy jobs, revoke grants, rename or drop legacy objects, or repoint a
consumer. Those steps change what other people see. The agent prepares the
statements and the plan for each one, and the owner of the legacy system runs
them. A read-only role on the legacy database is enough for everything the agent
does.

## Inventory and triage before porting anything

A legacy estate accumulates jobs faster than it retires them. Some write tables
nobody has read in years; some are copies of another job, made for one report and
never merged back; some feed only other jobs that are themselves dead. Porting
them is the most expensive way to find that out: each one costs a port, a
reconciliation and a parallel run, and ends with a consumer nobody can name.

Build the inventory from the systems, not from documentation or memory. For each
job, record:

- what runs it: the scheduler entry (SQL Server Agent, cron, Control-M, an SSIS
  or Informatica workflow), its schedule, and when it last succeeded;
- what it reads and what it writes, including staging and temp tables that
  other jobs also read. [Read the original](#read-the-original-for-its-inputs-and-its-grain)
  describes how to get these from the code;
- who reads each output: another job, a view, a report, an extract or a file
  sent somewhere;
- who else writes to its outputs: manual adjustments, spreadsheet uploads, a
  correction script someone runs at month-end. These are inputs the new model
  has to read too, and no lineage tool shows them.

The legacy engine's own records show who read what:

| Legacy engine | Where reads are recorded | Limits |
|---|---|---|
| SQL Server | Query Store; `sys.dm_db_index_usage_stats` for each table's last read | The DMV is cleared when the instance restarts. Query Store is per database and off by default before SQL Server 2022 |
| Oracle | Unified auditing on the objects; `DBA_HIST_SQLTEXT` (AWR) | AWR needs the Diagnostics Pack licence and keeps eight days by default |
| Teradata | DBQL with object logging (`DBC.DBQLObjTbl`) | Records only what was logged `WITH OBJECTS` during the window |
| PostgreSQL | `pg_stat_user_tables` (`last_seq_scan` and `last_idx_scan` from 16); `pg_stat_statements` | Counts and statement text, not who read or when; both can be reset |

**The window has to cover the business calendar.** A job read only at quarter-end
or at year-end close looks dead in any 30-day window. Those are often the jobs
whose loss an auditor notices first. Where the recorded history is shorter than a
year, ask the owner of each apparently unread output instead of inferring that
it is dead.

**A read is not a use.** Query history shows that a job, a service account or an
extract read a table. It does not show that anyone looks at the result. Follow
each reader until it reaches a person or an external system. A chain of three
jobs ending in a table nobody reads is three dead jobs.

Put every job into one of four groups, and have the owner of its outputs confirm
the group:

- **Migrate**: it has a consumer and an output no other job produces.
- **Merge**: it computes what another job computes. The two almost never agree
  exactly, so compare them as you would compare legacy and new. The consumers of
  the one that is dropped will see their numbers change. Which definition
  survives is the business owner's decision, recorded with the reason. It is not
  a choice to make silently during the port.
- **Retire**: no consumer was found. Do not drop it yet. Switch the job off and
  make its outputs fail when read, by revoking the read grant or renaming the
  table, for an agreed period. A stale table answers every query without error,
  so a reader you missed finds out from wrong numbers weeks later. A revoked
  grant fails the next morning and names the reader, and it can be restored in
  a minute.
- **Leave in place for now**: procedural work that is not a `select` (see
  below), writes into a system dbt does not own, or a dependency on something
  that moves later.

For each output, also record whether its sources still hold the history it
covers. Legacy tables often keep years that the source systems have since
purged, or history built by triggers and updates in place that no `select` over
today's sources can reproduce. The new model cannot recompute that history. Carry
it over as data: load it once, declare it as a source, and reconcile it as a
comparison of copies rather than of logic.

## Phase the migration by domain

Move the estate one domain at a time, and take each domain through the whole
cycle: port, reconcile, parallel run, consumer move, decommission. Moving
everything on one date puts every difference in the estate in front of every
consumer in the same week. A problem in one area can then be rolled back only by
rolling back all of them. Moving by domain keeps each change small enough that a
difference points at a handful of models, and lets each consumer move once its
own data is proven. The legacy system keeps serving everything not yet moved:
the new system grows around the old one until nothing is left inside it, which
is why this is called the strangler-fig pattern.

**Draw the boundary on the consumer side.** A domain is a set of outputs with a
closed set of consumers, such as the tables one finance team reads or the feed to
one downstream system. The consumer move is what finishes a phase. A boundary
drawn by source tables leaves consumers reading half old and half new.

**Order the domains:**

- **Shared dimensions first**, such as customer, product and calendar. Every
  later domain joins them. A fact table ported against the legacy customer table
  has to be reconciled again once customer moves.
- **First domain: small but real**, with a consumer who will notice a wrong
  number and say so. It proves the whole cycle before the stakes rise. A domain
  nobody reads proves nothing about moving consumers. The most critical domain is
  a bad place to learn the cycle.
- **The legacy dependency graph decides the rest.** When a legacy job in a later
  domain reads an output of an earlier one, the earlier domain's legacy job
  cannot be switched off until the later one has moved, or until that reader is
  pointed at the dbt model instead. Write these dependencies down per domain;
  they are what holds a decommission back.

Declare the legacy outputs that ported models still read as sources in one
group, so that dbt's lineage shows every remaining dependency on the legacy
system:

```yaml
sources:
  - name: legacy
    description: Legacy job outputs that dbt models still read. Remove each table when its job is decommissioned.
    database: legacy_dw   # or the schema where copies of the legacy outputs land
    schema: dbo
    tables:
      - name: customer_master
```

```bash
dbt ls --select "source:legacy+" --resource-type model
```

This lists every model that still depends on the legacy system. A domain is not
finished while its models appear in the list.

## Read the original for its inputs and its grain

Before writing anything, extract from the legacy SQL:

- Every table it reads, including ones buried in subqueries and `insert ... select`
- What one row of the result represents
- Filters that encode business rules — `where status <> 'cancelled'`, a hardcoded
  date, a magic account id
- Anything the SQL does that dbt models cannot: `update` in place, temp tables,
  cursors, procedural branching

That last category decides whether this is a migration at all. A model is a
`select` that dbt materialises. A procedure that updates rows conditionally may
need to become a snapshot, an incremental model, or to stay where it is.

The hardcoded filters are the part worth slowing down for. They are usually
undocumented, frequently the only record of a business rule, and the easiest thing
to drop silently — after which the numbers change and nobody can say why.

When the job is an SSIS package or an Informatica mapping, the SQL is often only
the source query, and the rules live in the components and their defaults. Read
[references/ssis-informatica.md](references/ssis-informatica.md) for where they
hide.

## Reuse what the project already has

```bash
grep -rn "raw_orders" models/ --include=*.yml --include=*.sql
```

For each source table the legacy SQL reads, check whether a source is already
declared and whether a staging model already exists. Most legacy queries read
tables the project already models.

Declaring a second source for a table that already has one, or writing
`stg_orders_v2` next to `stg_orders`, is how a project ends up with two lineages
for the same data that gradually disagree. If an existing staging model is close
but not identical, extend it rather than forking it — and if you cannot tell
whether a table is already covered, ask rather than guess.

## Build one layer at a time

Sources first, then staging, then intermediate, then the mart. Build each layer
before writing the next:

```bash
dbt build --select stg_orders
```

The reason to go in this order is that an error in staging surfaces as an error in
staging. Write all four layers first and the failure appears in the mart, where the
cause could be anywhere in the chain you just wrote.

**Staging is one model per source table** — rename columns, cast types, nothing
else. No joins, no filters, no aggregation. It is a boring layer by design, and the
temptation to fold "just one join" into it is what eventually makes the lineage
unreadable.

Business logic goes in intermediate models; aggregation in the mart.

## Convert the constructs

| Legacy | dbt |
|---|---|
| Nested subquery | Its own model, or a named CTE |
| Temp table | `materialized='ephemeral'`, or an intermediate model if reused |
| Hardcoded date or environment value | `{{ var('start_date') }}` |
| Cursor or `while` loop over rows | One set-based model; a window function when a row depends on the rows before it |
| `insert ... on conflict` / `merge` | Incremental model — see [dbt-incremental-strategy](../DBT-INCREMENTAL-STRATEGY/SKILL.md) |
| History table maintained by triggers | Snapshot — see [scd2-implementation](../SCD2-IMPLEMENTATION/SKILL.md) |
| Cross-database reference | Source declaration |

Ephemeral is the right default for a temp table used once: it inlines as a CTE and
materialises nothing. If the same temp table is used by several downstream queries,
make it a real intermediate model instead — ephemeral would re-execute it in each
consumer.

**Rewrite a loop, do not transliterate it.** A cursor that walks an account's
entries and carries a running balance becomes one window function. The port has
to state the order the cursor took implicitly:

```sql
sum(amount) over (
    partition by account_id
    order by booked_at, entry_id
    rows between unbounded preceding and current row
) as running_balance
```

`rows` matters. With only an `order by`, the default frame is `range`, which
gives rows tied on `booked_at` the same running total, while the cursor gave each
row its own. The tie-break column matters for the same reason. A cursor without
an `order by` processed rows in whatever order the engine returned them. If its
result depended on that order, the legacy output was not deterministic and no
port can match it row for row. Choose a deterministic order and record the
difference as explained.

## Reconcile against the original

**This is the step that makes it a migration rather than a rewrite.** The original
is still there and still runs, which is a luxury you will not have again once it is
decommissioned. Use it.

```sql
-- run against the legacy query and the new mart, compare
select count(*)                as rows,
       count(distinct order_id) as keys,
       sum(revenue)            as total_revenue,
       min(ordered_at)         as earliest,
       max(ordered_at)         as latest
from <legacy_result_or_new_model>;
```

Then find rows that differ, rather than trusting the totals:

```sql
select * from legacy_result
except
select * from new_model;
```

Run it in both directions — `except` is not symmetric, and rows the new model
invents will not appear in one direction alone.

Expect small differences and investigate every one. Some come from the
decomposition: a `where` clause dropped, an inner join that became a left join, a
`distinct` lost in the split. The rest come from what the legacy engine did
without being asked, which the new engine does differently:

| The legacy engine | What the port sees |
|---|---|
| Oracle stores `''` as `NULL`, and `'a' \|\| NULL` is `'a'` | Empty strings that are not null, and concatenations that become null |
| SQL Server's default collation ignores case, and `=` ignores trailing spaces | Joins that matched `'ABC '` to `'abc'` stop matching, and `group by` splits case variants |
| Integer division truncates (SQL Server, PostgreSQL, Teradata) | Snowflake, BigQuery, Spark and DuckDB return `2.5` for `5/2`, so ratios and averages over integer columns change |
| Each engine sets the scale of `a * b` and `a / b` its own way | A total rounded per row in one and once at the end in the other differs by cents |
| `GETDATE()` and `SYSDATE` return the server's local time | Snowflake sessions default to `America/Los_Angeles` and BigQuery uses UTC, so day boundaries move, and a daylight-saving change moves an hour of rows between days |
| Duplicates removed as a side effect: `IGNORE_DUP_KEY` on a unique index, an `update` or `merge` where the last row wins | The port keeps every duplicate, or keeps a different one. State the tie-break that picks the survivor |

Each is a real defect in the port until it is explained. A difference you cannot
explain is not a rounding artefact — it is a bug you have not found yet.

Some differences are legacy defects the port fixes, such as a row the legacy job
counted twice. Each one is still a change every consumer will see. Keep them in a
list of explained differences, with the rows affected; it is what the consumers
are told before they move.

If the legacy query is non-deterministic — `limit` without `order by`, a
`current_date` filter — pin the inputs before comparing, or the comparison proves
nothing.

## Add tests as you go

The migration is when you know the most about this data. `unique` and `not_null` on
each layer's key, `relationships` where the legacy SQL relied on a join finding a
match — see [dbt-model-testing](../DBT-MODEL-TESTING/SKILL.md). Written now, they
also serve as the regression suite for the rest of the migration.

## Run old and new in parallel

A reconciliation compares one state of the data. Some differences only show over
time:

- an incremental model that matches after its first full build and drifts once
  it starts merging late-arriving and updated rows;
- month-end, quarter-end and fiscal-calendar logic that runs only on those dates;
- a daylight-saving change, a leap day, a new year in a date key;
- a legacy job that restates the last few days on every run, so its history
  moves under a comparison that checks only the newest date.

So, once the reconciliation passes on pinned inputs, run both on their schedules
for an agreed window and compare after every run. Compare by business date over
a trailing window, not only the newest day, so that a restatement on either side
shows up. Where the legacy output lives in another system, land a copy of it in
the warehouse each run, so that both sides can be read in one query:

```sql
-- date arithmetic as in PostgreSQL, Snowflake and DuckDB; BigQuery needs date_sub()
with legacy as (
    select order_date, count(*) as row_count, sum(revenue) as revenue
    from legacy_copy.fct_orders
    where order_date >= current_date - 35
    group by order_date
),
new as (
    select order_date, count(*) as row_count, sum(revenue) as revenue
    from analytics.fct_orders
    where order_date >= current_date - 35
    group by order_date
)
select coalesce(l.order_date, n.order_date) as order_date,
       l.row_count as legacy_rows,    n.row_count as new_rows,
       l.revenue   as legacy_revenue, n.revenue   as new_revenue
from legacy l
full outer join new n on n.order_date = l.order_date
where l.row_count is distinct from n.row_count
   or l.revenue   is distinct from n.revenue
order by 1;
```

`is distinct from` treats two nulls as equal and a null against a value as a
difference, so a date missing on one side is reported rather than dropped. A day
that differs is then compared row by row with `except`, as above.

Compare closed days that both runs fully covered. A legacy job that runs at 02:00
and a dbt job that runs at 04:00 read different states of the sources, and a
difference in today's partition is timing, not logic.

**Agree the exit criteria before the window starts.** State a number of
consecutive runs with no unexplained difference, and the periodic events that
must fall inside the window: a month-end close if any model has month-end logic,
a daylight-saving change if timestamps cross a day boundary. A fix to a model
restarts that model's count. A parallel run doubles the compute and the support
work, so one with no agreed end is the "old and new forever" failure starting
early.

## Move the consumers

A domain moves one consumer at a time: a dashboard's data source, a downstream
job's query, an extract's definition. Before each one, send its owner the list
of explained differences that touch what they read. A number that changes without
notice reads as a broken migration even when the new number is the right one.

How a consumer moves depends on whether it can still find the old name:

- **Repoint the consumer at the dbt model.** This is the clean move, and the only
  one when the warehouse itself is changing, because the legacy name no longer
  exists where the consumer looks.
- **Serve the old name from the new data.** When legacy and new share a
  database, a view under the legacy name, or a compatibility model with the old
  column names, keeps consumers that cannot change yet working. Build these as dbt
  models in their own folder with a tag, so that `dbt ls --select tag:legacy_compat`
  lists what is left. Each one needs an owner and an end date, because a shim
  that nobody owns becomes permanent.

Until the legacy job is decommissioned, rolling a consumer back is repointing it.
That is the reason the legacy job keeps running through the consumer move, and
the reason decommissioning is the point of no return.

## Decommission the legacy path

Running both systems doubles the cost, but that is the smaller problem. Two
systems give two answers to the same question. Sooner or later someone reads the
old one, or the legacy job breaks on a source change and keeps serving stale
numbers that nobody notices. Put a decommission date for each domain into the
plan when the domain starts, or it does not happen.

When every consumer of a domain has moved:

1. **Check that nothing still reads the legacy outputs**, using the same query
   history as the inventory, over a window that started after the last consumer
   moved. A reader found here is a consumer the inventory missed, and it has to be
   moved before going further.
2. **Stop the job and make its outputs fail when read**, by revoking the read
   grant or renaming the table, for an agreed period. As with retiring a job, a
   missed reader then fails loudly instead of reading stale data.
3. **Archive what will be asked for later**: a final copy of the outputs if the
   owner needs to keep them, the legacy code, the inventory and the list of
   explained differences. The legacy code is the only record of the rules behind
   last year's numbers, and the differences list is the only record of why this
   year's numbers differ from them.
4. **Remove the rest**: the scheduler entries, the legacy objects, the service
   accounts the jobs ran as, the domain's tables in the `legacy` source, the
   parallel-run comparison, and the compatibility models whose consumers have
   moved.

The domain is finished when `dbt ls --select "source:legacy+"` lists none of its
models and nothing on the legacy side runs for it.

## Anti-patterns

- Porting a job before checking that anything reads its output
- Counting a read by another job as a use, without following the chain to a person
- Choosing between two duplicate jobs during the port instead of asking the owner
- Cutting every domain over on one date
- One dbt model containing the whole legacy query
- Skipping staging because the source is "already clean"
- Business logic in staging models
- A parallel source or staging model for a table already covered
- Declaring the migration done on a matching row count alone, or on one
  reconciliation without a parallel run
- Dismissing an unexplained difference as rounding
- Dropping a hardcoded filter without establishing what rule it encoded
- A parallel run with no agreed end
- Switching a legacy job off and leaving its tables readable and going stale
- Leaving the legacy job running after its consumers have moved
