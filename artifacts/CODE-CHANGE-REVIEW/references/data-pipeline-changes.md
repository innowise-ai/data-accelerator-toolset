# Reviewing a change that writes data

The questions in [SKILL.md](../SKILL.md#when-the-change-writes-data) for a diff
that touches SQL, dbt models, Spark jobs, orchestration tasks or ingestion code.
They sit on top of the general review, not in place of it: intent, the file
ledger, blast radius and the report work the same way.

A pipeline change has failure modes that a line-by-line read does not show. The
diff can be correct and still duplicate rows when the task is retried, multiply
rows through a join, drop rows that arrive late, or scan a whole table on every
run. Tests rarely catch these, because a test builds once, from scratch, on a
small fixture: no retry, no second incremental run, no late row, no bill.

## Read the SQL that runs, not the template

For a dbt change, the diff shows Jinja; the warehouse runs what it compiles to.
A `ref`, a `var` with a default, a macro, an `{% if target.name == 'prod' %}`
block and `is_incremental()` all decide the final SQL, and a reviewer reading
only the template is guessing at it.

```bash
dbt compile --select fct_orders --target dev   # writes target/compiled/<project>/models/.../fct_orders.sql
```

Compiling is not read-only. `dbt compile` connects to the target and runs every
query the Jinja issues to render itself: introspection, and any `run_query` or
`statement` call in a macro, including one the diff adds. A side-effecting
statement there runs during the compile. So compile and run the branch under
review only against a development or CI target, in a schema that can be thrown
away, with a role that cannot write anywhere else. Never point it at production,
and ask the user before any `dbt run` or `dbt build`, which write tables.

Three details change what the compiled file shows:

- **`is_incremental()` is resolved at compile time against the target.**
  Compiled against a schema where the model does not exist yet, the result is
  the full-refresh query and the incremental filter is absent. Build the model
  once in the disposable schema and compile again, or read both branches in the
  source, before judging the filter.
- **`target/compiled/` holds the `SELECT`, not the write.** After a run,
  `target/run/` holds the materialization's main statement, which for most
  strategies is the `MERGE`, the `DELETE` and `INSERT`, or the
  `INSERT OVERWRITE`. It is not the whole story: dbt writes only the statement
  named `main` there. The default incremental materialization, which PostgreSQL
  and Redshift use, issues `BEGIN` and `COMMIT` outside that statement, and a
  strategy that runs several statements can leave only one of them in the file.
  The full list, with the transaction boundaries, is in `logs/dbt.log`. Read it
  there before reporting what an incremental run deletes or that it is not
  atomic.
- **A branch on `target`, `var` or `env_var` compiles only with the values of
  the target used.** Compiled against dev or CI, an
  `{% if target.name == 'prod' %}` block is not rendered at all, so a wrong join
  inside it compiles clean here and first runs in production. Read such branches
  in the source with their production values, and list them in the report as not
  compiled rather than counting them under "Compiled SQL read".

A change to a macro is small in the diff and large in effect, the data version
of the shared helper in the blast-radius section. List the models it reaches
with `dbt ls --select state:modified+ --state <path-to-prod-artifacts>`, which
counts a model as modified when a macro it calls changed, then compile them on
both branches and diff the compiled SQL. `--target-path` keeps the two outputs
apart.

## What happens on re-run?

Ask it of every write path in the diff: the task is retried, someone clears it
by hand, `dbt retry` picks it up, or a backfill runs the same window again. All
four are routine, so "it only runs once" is not an answer. If the author cannot
say what the second run does to the rows the first one wrote, the change is
probably not idempotent, and that is a finding even before a failure is traced.

The signs are usually visible in the diff:

- an `INSERT` or `append` with no delete or overwrite of the same window first,
  and no record of which units were already loaded;
- an incremental model with no `unique_key` whose strategy appends, which is the
  default on most adapters;
- keys from `uuid()`, a sequence or an identity column, so a merge on them never
  matches the previous run;
- `current_timestamp` or `now()` in a filter or key rather than only in an audit
  column, so a retry an hour later reads a different window;
- a watermark read from `max()` of the target, so a partial write moves it and
  the retry skips what the failed run did not finish;
- a `DELETE` and an `INSERT` of the same window that do not commit together:
  separate tasks, autocommit between them, or DDL in between, which commits the
  delete on its own on Snowflake and MySQL. A failure after the delete leaves the
  window empty
  ([atomic delete and insert](../../IDEMPOTENT-WRITE-DESIGN/SKILL.md#delete-and-insert-must-be-one-atomic-step));
- nothing that stops two runs of the same window from overlapping, such as a
  manual run beside the scheduled one or a backfill beside the daily load. Each
  run on its own replaces the window, and together they can write it twice
  ([two runs at once](../../IDEMPOTENT-WRITE-DESIGN/SKILL.md#two-runs-of-the-same-unit-at-once)).

Some writes are safe by construction, as long as their input and ordering are
deterministic, and the re-run question is not a finding against them: a `table`
materialization or a full overwrite; an overwrite of whole partitions or of an
exact window, such as `insert_overwrite` or Delta's `replaceWhere`, which take no
`unique_key`, as long as the adapter really replaces partitions (on Snowflake
`insert_overwrite` replaces the whole table, and is safe only if the model
selects all of it); and an append that records each loaded unit, a file name, batch id
or offset range, in the same transaction as the data and skips a unit already
recorded. The design side of every item above, and a run-twice test that proves
the answer, is in
[idempotent-write-design](../../IDEMPOTENT-WRITE-DESIGN/SKILL.md).

## Trace one row through the change

Pick one row of the output and follow it back through every join and filter in
the changed query. Start by stating the grain: what one row of the output means,
before the change and after it. If nobody can say, the review cannot check that
it holds, and that is the first finding.

At each join, the question is what is unique on the other side. A join to a
table that is unique on the join key keeps the grain. One that is not multiplies
rows, and every `SUM` and `COUNT(*)` downstream inflates with them, which no
error reports. A one-to-many join is correct only when the change means it and
aggregates back to the declared grain afterwards. Check uniqueness with a query
rather than a column name that looks like a key:

```sql
select customer_id, count(*)
from dim_customer
group by customer_id
having count(*) > 1
limit 10;
```

Three smaller shapes change the row count without a join that looks wrong:

- **A condition on the right table of a `LEFT JOIN`, placed in `WHERE`, that is
  not true for NULLs.** `WHERE` is applied after the join, and a row that found no
  match has NULLs in every right-table column, so `where b.status = 'active'`
  removes it and the join behaves as an inner join. The condition belongs in the
  `ON` clause if those rows should stay. A condition that is true for NULLs is a
  different case: `where b.id is null` keeps only the unmatched rows, a deliberate
  anti-join, and moving it into `ON` would change the result.
- **A `DISTINCT`, or a `QUALIFY row_number() ... = 1`, added in the diff.** It
  usually means the author met duplicates. Ask where they came from: if a join
  produced them, the deduplication hides a fan-out and keeps an arbitrary row
  unless the ordering is total.
- **A filter moved before or after an aggregation.** `WHERE` and `HAVING`, or a
  filter moved into a CTE, change which rows are counted, not only how fast.

Where the model can be built, compare the grain on the built output, not only in
the reasoning: the duplicate query above on the output's grain columns, and row
counts against production. [pipeline-output-review](../../PIPELINE-OUTPUT-REVIEW/SKILL.md)
covers that side. A new model's grain needs a uniqueness test before it merges.
Without one, the next fan-out ships as quietly as this one would have.

## Incremental changes

An incremental model has two code paths, and a build from scratch runs only the
first. The questions for a change to one:

- **Does `unique_key` fit the strategy?** What it should be depends on how the
  strategy uses it.
  - For `merge`, and other strategies that update rows by key, it should match
    the grain stated above. A key coarser than the grain gives the merge several
    input rows per key: a key already in the target stops the run with an error on
    most engines, and a key new to the target inserts every one of them without
    one, so the first run writes the duplicates and a later run fails. A key finer
    than the grain, one that includes `updated_at` for instance, turns a changed
    row into a new row beside the old one.
  - For `delete+insert` that replaces a window, the key is the window column,
    such as the day, and coarser than the grain on purpose: dbt deletes every
    target row whose key appears in the batch, so the window is rebuilt and a row
    removed from the source goes with it. Asking for the row id here is the
    wrong fix, because rows removed from the source would then never be deleted.
    One case still escapes: a window with no rows left in the source puts no key
    in the batch, so nothing is deleted and its stale rows stay. The same holds
    for a dynamic `insert_overwrite`, which replaces only the partitions present
    in the batch. Do not report source deletions as handled unless an empty
    window is covered too.
    The risk with this strategy is a coarse key that is not the window, such as
    `customer_id` on a batch of one day's orders: it deletes every earlier row
    of those customers and inserts only today's, with no error.
  - `insert_overwrite` takes no `unique_key`. What it replaces depends on the
    adapter: the partitions in the batch on BigQuery, Spark and Databricks, and
    always the whole table on Snowflake, which has no partition overwrite.
- **Which column does the `is_incremental()` filter read**, and when does it
  move? An ingestion timestamp moves when the row lands. An event timestamp can
  arrive already in the past and fall below the watermark for good.
- **Is there a lookback for late rows**, and does the strategy absorb it? A
  lookback window re-reads rows already loaded; `merge` replaces them by key and
  `append` duplicates them. The two strategies that replace a window replace the
  whole window, not the rows re-read, so their filter has to select whole
  windows. With `delete+insert` keyed on `order_date`, a three-hour lookback puts
  today's date in the batch, dbt deletes every row of the day and inserts only
  the last three hours, with no error. `insert_overwrite` does the same to a
  daily partition. Without `partition_by` on Spark and Databricks, and always on
  Snowflake, `insert_overwrite` replaces the whole table, so a filter that
  selects one day erases all other history on the first incremental run.
- **Do the rows already in the table need the new logic?** An incremental run
  touches only new rows. A change to a calculation leaves every earlier row
  computed the old way, so the table mixes two definitions with no column saying
  which is which. The PR should say how they are rebuilt. A full refresh rebuilds
  from what the source holds now, so it is the answer only when the source still
  holds the whole history; with 90 days in the source and three years in the
  table it erases the rest, and such a model should carry `full_refresh: false`.
  Otherwise the answer is a planned backfill of the affected windows;
  [backfill-planning](../../BACKFILL-PLANNING/SKILL.md) covers both.
- **Was the incremental path exercised?** CI that builds the model once has never
  run the filter. A second run of the model against the first, with the row
  counts compared, is the evidence.

[dbt-incremental-strategy](../../DBT-INCREMENTAL-STRATEGY/SKILL.md) covers the
choice of strategy and key, and `on_schema_change` when the change adds a column.

## Cost is a review concern

A query that is correct but scans ten times what it needs is a finding, because
it is paid on every scheduled run for as long as the model exists. Multiply what
one run scans by how often it runs before deciding whether it matters: an extra
gigabyte nightly is noise, the same query every fifteen minutes is not.

- **`SELECT *` that reaches a wide table's output.** Columnar engines bill and
  read by the columns a query touches, so a final `SELECT *` from a wide source
  in a model built as a table or incremental reads and writes every column on
  each run, including the ones no reader uses. Two cases are not findings. Through
  a view, columns are pruned: a view costs the columns its readers select plus
  the columns the view itself needs, and only a reader that itself selects `*`
  reads every column. The view's own needs can be every column: a column used by
  its `DISTINCT`, joins, filters or window functions is read whatever the reader
  selects, so `select id` from a view defined as `select distinct * from raw`
  reads all of `raw`. An import CTE such as
  `select * from {{ ref('stg_orders') }}` followed by a final select of named
  columns is pruned the same way, and flagging it is noise.
- **An expression on the partition or clustering column.** `WHERE
  to_char(order_date, 'YYYY-MM') = '2026-01'` asks the engine to compute a value
  for every row before it can filter, and whether it can still prune depends on
  the engine and the function. A range on the bare column,
  `order_date >= '2026-01-01' and order_date < '2026-02-01'`, lets every engine
  prune.
  [snowflake-query-rewrite](../../SNOWFLAKE-QUERY-REWRITE/SKILL.md#functions-on-filtered-columns)
  explains the same rule for Snowflake.
- **Unbounded scans.** A removed incremental filter, an incremental model
  switched to `table`, a join to a full history table where one day of it is
  needed, or a `view` over large tables that every downstream model recomputes.

Measure instead of estimating when the engine allows it, and know what each
number leaves out:

- BigQuery's `bq query --dry_run` reports the bytes a query would process. On a
  clustered table that is an upper bound, since block pruning by the clustering
  columns happens only when the query runs. `total_bytes_billed` of runs that
  already happened, in `INFORMATION_SCHEMA.JOBS`, is the measured figure.
- Snowflake's `EXPLAIN` gives `partitionsTotal` and `partitionsAssigned`, a
  compile-time upper bound. Pruning at run time, join pruning in particular, can
  scan far less: a large fact joined to a small filtered dimension can show every
  partition assigned and prune most of them when it runs. The query profile of a
  real run, or `partitions_scanned` in `QUERY_HISTORY`, is the measured figure.
- Spark's `df.explain()` lists `PartitionFilters` on the file scan, empty when no
  partition is pruned. That is not proof of a full scan: on Delta, file-level
  data skipping by column statistics, liquid clustering or Z-ORDER can still
  skip most files without a partition filter. The scan node's
  `number of files read` in the Spark UI, against `numFiles` from
  `DESCRIBE DETAIL`, shows what was skipped.

A cost finding with a number in it gets fixed; "this could be expensive"
does not. It is usually `Should fix`, and `Blocking` only when the scale is
already known to be unacceptable.

## Personal data and secrets in the diff

Two kinds of finding, with different severities.

**A secret in the diff is `Blocking`, and removing it is not enough.** A
password in `profiles.yml`, a connection string in a DAG file, a key in a
notebook cell or a token in a test fixture stays in the repository's history
after a later commit deletes it. The fix is to rotate the credential and read it
from the environment or a secrets backend: `env_var()` in dbt, a connection or
variable backed by a secrets backend in Airflow.

**Personal data moving to a wider audience is a design question.** Look for a new
column that carries an email, name, phone number or free text into a layer more
people can read, seeds or test fixtures built from real records, and logging
that writes whole rows. Each is a finding when the change widens who can see the
data without saying so. [sensitive-data-handling](../../SENSITIVE-DATA-HANDLING/SKILL.md)
covers what to carry, mask or drop.

## Readers the diff does not show

The backward-compatibility section of SKILL.md applies to tables as much as to
functions, and the readers are harder to find: dashboards, other teams' queries,
exports and dbt exposures. `dbt ls --select fct_orders+` lists the models and
exposures downstream inside the project. A rename, a drop, a type change or a new
meaning under the same column name breaks readers outside it, and
[schema-evolution-planning](../../SCHEMA-EVOLUTION-PLANNING/SKILL.md) covers how
to roll such a change out. Say in the report which readers were checked and
which could not be.

## In the report

Add a row to the **Checks** table for each question above that applied, with its
evidence, so a reader can tell a traced answer from an assumed one:

```markdown
| Re-run behaviour, per write path | answered / unanswered | <path: how the second run replaces the unit> |
| Grain traced through joins | done / partial | <grain; joins checked for uniqueness, and how> |
| Compiled SQL read | done / NOT RUN | <command; target compiled against> |
| Cost measured | done / estimated / NOT RUN | <bytes or partitions scanned, runs per day> |
```

A write path whose re-run behaviour nobody could state, or a join whose
uniqueness was assumed rather than checked, belongs under **Not verified** if it
is not already a finding.
