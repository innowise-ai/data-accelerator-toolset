# Table checks without dbt: Great Expectations and Soda

On a dbt project, table checks are dbt tests and `dbt source freshness`; see
[dbt.md](dbt.md) and [dbt-model-testing](../../DBT-MODEL-TESTING/SKILL.md). Do
not add a second check tool for the same tables. Two places that define rules for
one table drift apart, and an incident then starts with working out which of them
was right.

Pipelines without dbt, such as Spark jobs, notebooks on a lakehouse platform or
plain Python loaders, need the checks from [table-checks.md](table-checks.md) from
somewhere else. Great Expectations (GX Core) and Soda Core are the open-source
options people reach for, and they suit different shapes of pipeline:

| | Great Expectations | Soda Core |
|---|---|---|
| Rules are written as | Python objects grouped in suites | YAML (SodaCL), one file per table or dataset |
| Runs against | A batch the pipeline holds: a pandas or Spark DataFrame, or a SQL table | Tables in a warehouse or lake engine, through a configured data source |
| Fits best | A check inside the job, on the DataFrame about to be written | A check after the write, or on its own schedule, which is where freshness belongs |
| Warn or block | Two suites, and the pipeline decides what each outcome does | `warn` and `fail` thresholds on each check |

Pin the version in the project's dependencies and check its documentation before
copying anything below. Both tools have changed their APIs between major versions:
the GX examples are GX Core 1.x, and the Soda examples are SodaCL as Soda Core 3
reads it. Newer Soda versions are built around data contracts, with a different
file format.

## Great Expectations: one suite blocks, the other warns

GX reports whether each expectation passed. What a failure does to the pipeline is
up to the code that runs the suite, so put blocking and warning expectations in
separate suites and give each suite's outcome one meaning:

```python
import great_expectations as gx
import great_expectations.expectations as gxe

context = gx.get_context()
batch_definition = (
    context.data_sources.add_spark("lake")
    .add_dataframe_asset("orders")
    .add_batch_definition_whole_dataframe("load")
)

# baseline_rows: the median count for this weekday, from the check results table
block = context.suites.add(gx.ExpectationSuite(name="orders_block"))
block.add_expectation(gxe.ExpectColumnValuesToNotBeNull(column="order_id"))
block.add_expectation(gxe.ExpectColumnValuesToBeUnique(column="order_id"))
block.add_expectation(gxe.ExpectColumnValuesToBeBetween(column="amount", min_value=0))
block.add_expectation(
    gxe.ExpectTableRowCountToBeBetween(
        min_value=int(baseline_rows * 0.4), max_value=int(baseline_rows * 1.8)
    )
)

warn = context.suites.add(gx.ExpectationSuite(name="orders_warn"))
warn.add_expectation(
    gxe.ExpectTableRowCountToBeBetween(
        min_value=int(baseline_rows * 0.8), max_value=int(baseline_rows * 1.25)
    )
)
warn.add_expectation(
    gxe.ExpectColumnValuesToBeInSet(column="status", value_set=["placed", "shipped", "cancelled"])
)

batch = batch_definition.get_batch(batch_parameters={"dataframe": orders_df})
block_result = batch.validate(block)
warn_result = batch.validate(warn)
```

Record both results in the check results table before acting on either, then stop
the write if `block_result.success` is false. Recording first matters: a job that
raises on the blocking result before writing anything down leaves an alert with
no detail and no history for the baseline.

The row count appears in both suites with different bounds, which is how one
check gets a warning band and a blocking band. The upper bound is what catches a
duplicated load, which arrives at about twice the usual count. The bounds come from the history in
the results table, computed before the suites are built, as
[table-checks.md](table-checks.md#thresholds-relative-to-a-baseline) describes.
GX does not keep that history for you.

In a deployed pipeline the same suites usually run through a validation
definition or a checkpoint rather than `batch.validate`; the split into a blocking
and a warning suite carries over unchanged.

GX has no freshness expectation as such. Freshness is better measured outside the
job anyway (see [table-checks.md](table-checks.md#the-six-dimensions-are-a-coverage-map)),
with a scheduled query for the latest load timestamp, or with Soda.

For the failure store, a result can return the keys of failing rows: set
`result_format` to `COMPLETE` with `unexpected_index_column_names` naming the key
columns. How much of this an engine returns differs, so check it on the engine the
pipeline uses. Where it falls short, query the failing rows with the same
condition as the expectation and write their keys yourself.

## Soda: thresholds in the check file

SodaCL writes the warning and the failure threshold on the check itself:

```yaml
# checks/orders.yml
filter orders [daily]:
  where: loaded_at >= '${LOAD_DATE}' and loaded_at < '${NEXT_LOAD_DATE}'

checks for orders [daily]:
  - row_count:
      warn: when not between ${ROWS_WARN_MIN} and ${ROWS_WARN_MAX}
      fail: when not between ${ROWS_FAIL_MIN} and ${ROWS_FAIL_MAX}

checks for orders:
  - freshness(loaded_at):
      warn: when > 6h
      fail: when > 24h
  - missing_count(order_id) = 0
  - duplicate_count(order_id) = 0
  - invalid_count(status):
      valid values: [placed, shipped, cancelled]
      warn: when > 0
  - schema:
      fail:
        when required column missing: [order_id, amount, loaded_at]
        when wrong column type:
          amount: decimal
```

```bash
rc=0
soda scan -d warehouse -c configuration.yml \
  -v LOAD_DATE=2026-12-29 -v NEXT_LOAD_DATE=2026-12-30 \
  -v ROWS_WARN_MIN=80000 -v ROWS_WARN_MAX=125000 \
  -v ROWS_FAIL_MIN=40000 -v ROWS_FAIL_MAX=180000 \
  checks/orders.yml || rc=$?

case "$rc" in
  0) ;;                                    # every check passed
  1) notify_owner "orders: Soda warnings" ;;  # warnings only: the load goes on
  *) exit "$rc" ;;                         # 2: a check failed; 3: the scan could not run
esac
```

The row count runs on the filtered dataset `orders [daily]`, the rows of the load
being checked. On the whole table it would count every row ever loaded: with 50
million rows of history and none today, the count is far above both bands and
passes. The other checks stay on the whole table.

The scan's exit code carries the outcome: 0 when every check passed, 1 when some
warned and none failed, 2 when a check failed, and 3 when Soda hit a runtime
problem, such as a query that could not run. Most orchestrators fail a shell task
on any non-zero exit, so running `soda scan` bare stops the load on a warning.
The wrapper above lets warnings through with a notice to the owner
(`notify_owner` stands for whatever the pipeline alerts with) and stops on
everything else.

A check with a bare condition, such as `duplicate_count(order_id) = 0`, fails when
the condition is false, so it blocks. Give a check explicit `warn` and `fail`
thresholds only when it really has two levels.

The volume thresholds are variables because Soda Core does not keep measurement
history; checks that compare with earlier scans, such as anomaly detection and
change over time, need Soda's commercial products. Compute the bounds from the
check results table before the scan and pass them in, which keeps the baseline
under your control and the same as for every other check.

The type in the schema check is matched against what the data source reports.
`decimal` on one engine is `numeric` or `number(38,2)` on another, and a mismatch
in spelling fails the check with no change in the data. Copy the type names from a
scan's output for the table, not from memory.

When the scan runs from Python, decide what the pipeline does from the scan's
outcome rather than from its log, and treat a check that could not run as a
failure:

```python
exit_code = scan.execute()            # the same codes as the command line
# record the results in the check results table first, as for GX
if exit_code >= 2 or scan.has_check_fails() or scan.has_error_logs():
    raise RuntimeError("orders: blocking checks failed or could not run")
if scan.has_check_warns():
    notify_owner("orders: Soda warnings")
```

`scan.has_check_fails()` alone is not enough. It is true only when some check has
the outcome fail, and a check whose query errors, after a renamed column or a
lost permission, has no outcome at all, so the load would go ahead unchecked.
`scan.has_error_logs()` and exit code 3 are what report it.

Soda Core 3 prints no failing rows by default: its default sampler only logs that
it is in use. For the failure store, set a custom `Sampler` on `scan.sampler`,
which receives the samples of failing missing, invalid and duplicate checks and
can write their keys to your table, or query the failing rows with the same
condition as the check and write their keys yourself.
