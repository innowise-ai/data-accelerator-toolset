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
dbt compile --select fct_orders        # writes target/compiled/<project>/models/.../fct_orders.sql
```

Two details change what the compiled file shows:

- **`is_incremental()` is resolved at compile time against the target.**
  Compiled against a schema where the model does not exist yet, the result is
  the full-refresh query and the incremental filter is absent. Compile against a
  target where the model is built, or read both branches in the source, before
  judging the filter.
- **`target/compiled/` holds the `SELECT`, not the write.** The `MERGE`,
  `DELETE` or `INSERT OVERWRITE` the materialization wraps around it appears in
  `target/run/` after the model has been run. That is where to see what an
  incremental run deletes and whether the adapter runs it in one transaction.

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

- an `INSERT` or `append` with no delete or overwrite of the same window first;
- an incremental model with no `unique_key`, which appends on most adapters;
- keys from `uuid()`, a sequence or an identity column, so a merge on them never
  matches the previous run;
- `current_timestamp` or `now()` in a filter or key rather than only in an audit
  column, so a retry an hour later reads a different window;
- a watermark read from `max()` of the target, so a partial write moves it and
  the retry skips what the failed run did not finish.

A `table` materialization or a full overwrite is idempotent by construction, as
long as its input and ordering are deterministic. Do not raise the re-run
question as a finding against it. The design side of every item above, and a
run-twice test that proves the answer, is in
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

- **A condition on the right table of a `LEFT JOIN`, placed in `WHERE`.** It
  removes the rows that found no match, so the join behaves as an inner join.
  The condition belongs in the `ON` clause if those rows should stay.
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

- **Does `unique_key` match the grain** stated above? A key coarser than the grain
  gives the merge several input rows per key: a key already in the target stops
  the run with an error on most engines, and a key new to the target inserts every
  one of them without one, so the first run writes the duplicates and a later run
  fails. A key finer than the grain, one that includes `updated_at` for instance,
  turns a changed row into a new row beside the old one.
- **Which column does the `is_incremental()` filter read**, and when does it
  move? An ingestion timestamp moves when the row lands. An event timestamp can
  arrive already in the past and fall below the watermark for good.
- **Is there a lookback for late rows**, and does the strategy absorb it? A
  lookback window re-reads rows already loaded; `merge`, `delete+insert` on the
  window or `insert_overwrite` replaces them, `append` duplicates them.
- **Do the rows already in the table need the new logic?** An incremental run
  touches only new rows. A change to a calculation leaves every earlier row
  computed the old way, so the table mixes two definitions with no column saying
  which is which. The change needs a full refresh or a planned backfill, and the
  PR should say which; [backfill-planning](../../BACKFILL-PLANNING/SKILL.md) covers
  the second.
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
  read by the columns a query touches, so a final `SELECT *` from a wide source,
  or a view consumers query, reads every column for every reader. An import CTE
  such as `select * from {{ ref('stg_orders') }}` followed by a final select of
  named columns is not the same case: the optimizer prunes the unused columns,
  and flagging it is noise.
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

Measure instead of estimating when the engine allows it. BigQuery's
`bq query --dry_run` reports the bytes a query would process. Snowflake's
`EXPLAIN` gives `partitionsTotal` and `partitionsAssigned`. Spark's
`df.explain()` lists `PartitionFilters` on the file scan, empty when nothing
prunes. A cost finding with a number in it gets fixed; "this could be expensive"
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
