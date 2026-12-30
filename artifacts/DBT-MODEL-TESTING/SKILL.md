---
name: dbt-model-testing
description: Choosing dbt data tests that catch real defects - what to test per column role, the freshness and volume checks that column tests cannot replace, whether a failing test warns or blocks, and what to do when a test fails. Use when adding tests to a dbt model, setting test severity or thresholds, or deciding what a failing test means.
---

# Testing dbt models

[dbt-layer-boundaries](../DBT-LAYER-BOUNDARIES/SKILL.md) covers where test
YAML lives and how it is wired into the project. This is about which tests are
worth adding and how to respond when one fails.

For testing Python pipeline code rather than warehouse models, see
[pytest-data-pipelines](../PYTEST-DATA-PIPELINES/SKILL.md) — a different layer with
different tools.

## Match the project before adding anything

```bash
find . -name "*.yml" -path "*/models/*" | head
cat packages.yml 2>/dev/null           # is dbt_utils or dbt_expectations available?
ls tests/                              # singular tests already written
```

Read the existing test YAML before writing more. You are looking for which test
packages the project actually depends on, whether tests are applied to every column
or only key ones, and whether `severity: warn` is in use.

The package check matters most: adding a `dbt_utils.expression_is_true` test to a
project that does not depend on `dbt_utils` breaks the build for everyone, and the
error names a missing macro rather than your new test.

## Test by column role

Not every column deserves a test. These do:

| Role | Tests | Why |
|---|---|---|
| Primary key | `unique` **and** `not_null` | Together they assert the grain. Either alone does not |
| Foreign key | `relationships`; `not_null` only when the relationship is required | `relationships` catches orphans — rows pointing at parents that no longer exist |
| Categorical | `accepted_values` | Catches new values appearing upstream without warning |
| Required business field | `not_null` | The columns whose absence makes the row meaningless |

**A foreign key gets `not_null` only when a null has no business meaning.** Some
nulls are valid: an order placed as a guest checkout has no customer.
[dbt-model-descriptions](../DBT-MODEL-DESCRIPTIONS/SKILL.md) asks every foreign
key's description to say what a null means, so read what it says, not whether it
says something. When it names a case where the null is valid, a `not_null` test
contradicts the documentation and fails on rows that are correct. Nothing is lost
by leaving it off: `relationships` skips nulls, so it still catches every non-null
key with no parent. When the description says the key is never null, or names no
valid case, the relationship is required and `not_null` belongs on it: without it,
an upstream bug that nulls the key passes every test.

**`unique` and `not_null` on the primary key are the pair that matters.** They are
the executable statement of the model's grain. A model whose key is unique and
non-null cannot have silently fan-out-duplicated during a join, which is the single
most common way a dbt model goes wrong.

`accepted_values` earns its place for a different reason: it is the only one of
these that fails when *upstream* changes rather than when your SQL is wrong. A new
status code appearing in the source is information you want, on the day it appears.
Confirm the permitted values with whoever owns the data rather than reading them off
today's rows — today's rows show you what exists, not what is allowed.

## What column tests cannot see

The roles above cover three kinds of defect: a required field missing, a broken
grain or reference, a value outside what is allowed. A model can pass all of them
and still be wrong, because they only look at the rows that are there. Three more
checks cover what is not:

- **Freshness.** A source that stopped sending yesterday leaves a table whose keys
  are unique and whose columns are filled. Declare `freshness` on the sources that
  should keep arriving
  ([dbt-layer-boundaries](../DBT-LAYER-BOUNDARIES/SKILL.md#sources) shows the
  YAML). `dbt build` does not run it; `dbt source freshness` does. Run that from a
  schedule of its own as well as before the build, because a freshness step inside
  a job that did not start reports nothing.
- **Schema.** A contract on a model that others consume fails the build when a
  column or type changes, before the table is reshaped
  ([dbt-layer-boundaries](../DBT-LAYER-BOUNDARIES/SKILL.md#contracts)).
- **Volume.** dbt has no built-in row count test, and a fixed minimum is wrong on
  any table with a weekly or monthly rhythm. Compare the last complete day with
  the median of the same weekday over the previous weeks instead:

```sql
-- tests/generic/row_count_vs_weekday_median.sql
{% test row_count_vs_weekday_median(model, column_name, min_ratio, max_ratio=none, day=none, weeks=8) %}

with daily as (
    select cast({{ column_name }} as date) as day, count(*) as row_count
    from {{ model }}
    where {{ column_name }} >= {{ dbt.dateadd('day', -7 * weeks - 7, dbt.current_timestamp()) }}
    group by 1
),

checked as (
    {% if day %}
    -- the load that just ran, passed in by the run
    select cast('{{ day }}' as date) as day
    {% else %}
    -- yesterday, named explicitly: max(day) would skip a day with no rows at all
    select cast({{ dbt.dateadd('day', -1, dbt.current_timestamp()) }} as date) as day
    {% endif %}
),

baseline as (
    select percentile_cont(0.5) within group (order by d.row_count) as median_rows
    from daily d
    cross join checked c
    where d.day < c.day
      and mod({{ dbt.datediff('d.day', 'c.day', 'day') }}, 7) = 0
)

select c.day, coalesce(d.row_count, 0) as row_count, b.median_rows
from checked c
cross join baseline b
left join daily d on d.day = c.day
where coalesce(d.row_count, 0) < b.median_rows * {{ min_ratio }}
{% if max_ratio %}
   or coalesce(d.row_count, 0) > b.median_rows * {{ max_ratio }}
{% endif %}

{% endtest %}
```

```sql
-- tests/generic/not_empty.sql
{% test not_empty(model) %}
select 1 as no_rows where not exists (select 1 from {{ model }})
{% endtest %}
```

```yaml
sources:
  - name: shop
    tables:
      - name: orders
        data_tests:
          - not_empty
        columns:
          - name: _loaded_at
            data_tests:
              - row_count_vs_weekday_median:
                  min_ratio: 0.8
                  max_ratio: 1.25
                  day: "{{ var('load_date', '') }}"
                  config:
                    severity: warn
              - row_count_vs_weekday_median:
                  min_ratio: 0.4
                  max_ratio: 1.8
                  day: "{{ var('load_date', '') }}"
```

The same test twice gives a warning band and a blocking band: 20% under or 25%
over the usual count warns, 60% under or 80% over fails the build. Both sides
matter. A partial load falls under the band, and a file ingested twice lands
near 200% of it; with only a lower bound the second one passes, and if the copy
got new surrogate keys the uniqueness tests pass as well. The median keeps one
duplicated load in the history from making the next bad day look normal.

Which day to check depends on the column. On a business date, leave `day` out:
the test checks yesterday, which suits a source whose day is complete by the
time the build runs. On a load timestamp, pass the day of the load that just ran,
here as `--vars '{load_date: 2026-12-29}'` from the orchestrator. The current
run's rows carry today's date, so "yesterday" would judge the previous load: a
load that writes a tenth of its rows would be published, and the complete load
after it blocked in its place. Without the variable the test falls back to
yesterday, so set it on every scheduled run.

With no history yet, the median is null and the test passes, so a new model needs
a few weeks before the test means anything. A null median can also mean the table
is empty: after a full refresh that wrote no rows, `0 < null` is null and both
bands pass. That is what `not_empty` at `error` is for. `percentile_cont ...
within group` runs on PostgreSQL, Snowflake, Redshift, Databricks and DuckDB;
BigQuery needs `approx_quantiles` instead.

The tests sit on the source because a blocking test only stops what runs after
it. In `dbt build` a model's tests run once the model is built, so when a test on
`fct_orders` fails, the short `fct_orders` is already live; the failure only
skips the models downstream of it. A test on the source runs before the staging
model that selects from it. Keeping a published table at its last good state
needs a separate publish step: build into a schema nobody reads, test there, and
swap or copy into the published schema only when the tests pass.

The YAML here is for dbt Core 1.8 through 1.x, which reads tests under
`data_tests:` and accepts test arguments such as `min_ratio`, `to` and `field`
flat, next to the test name. From 1.10.8, dbt warns about the flat form and reads
the arguments nested under an `arguments:` property; 1.10.5 to 1.10.7 read the
nested form only with the `require_generic_test_arguments_property` flag set to
`true`, and older versions read only the flat one. dbt Core v2 requires the
nested form and rejects flat arguments with a validation error. The examples stay
flat because that form runs on every 1.x version; on 1.10.8 or later, or on v2,
move each test's arguments under `arguments:` and leave `config:` where it is.

Source-against-target reconciliation, thresholds and the rest of the coverage map
for a whole pipeline are in
[data-quality-controls](../DATA-QUALITY-CONTROLS/references/table-checks.md).

## Run them

```bash
dbt test --select my_model      # this model
dbt test --select +my_model     # and everything it depends on
```

The `+` prefix is worth using when a test fails: it tells you whether the upstream
models are sound, which decides where to look.

## When a test fails, the test is probably right

A failing test is a finding. The reflex to make it pass is the thing to resist —
adding `coalesce` around a failing `not_null`, or extending `accepted_values` to
include whatever appeared, converts a signal into silence and leaves the bad data
in place.

| Failure | Usual cause | Right response |
|---|---|---|
| `unique` | A join fanned out, or the source has duplicates | Fix the join or deduplicate deliberately — do not drop the test |
| `not_null` | Nulls upstream, or an inner join became outer | Find out why the null is there before deciding what it should be |
| `relationships` | Orphan rows; parent deleted or filtered | Usually an upstream filter problem, not a reason to loosen the test |
| `accepted_values` | A genuinely new category | Confirm it is legitimate, then add it deliberately |

Query what failed before deciding:

```bash
dbt show --inline "
  select contact_id, count(*)
  from {{ ref('dim_contacts') }}
  group by 1 having count(*) > 1 limit 10
"
```

Widening a test is sometimes the correct response — categories really are added.
The distinction is whether you confirmed the new value is legitimate, or simply
made the red go away.

## Warn or block

`severity: warn` reports without failing the build; `error`, the default, fails
it, and in `dbt build` the models downstream of the tested model are skipped. The
tested model itself is already built by then.
Choose by what a wrong number costs against a late one. Fail the build when wrong
is worse than late: a duplicated key in a model that feeds billing, an orphaned
foreign key in a model finance reconciles. Warn when the signal is soft: a source
that is occasionally late, a category list you expect to grow, a volume dip that
may be a holiday.

Where the failure stops matters as much as whether it does. A test on a staging
model that fails at `error` stops the bad source before any mart reads it. The
same defect caught on the mart has already been joined into every intermediate
model on the way, and is several models from its cause. Put the tests that block
on the sources and staging models, and keep the tests on marts for what the
transformation itself can break: grain after joins, totals after aggregation.

`warn_if` and `error_if` set the thresholds on the number of failing rows, so one
test can warn on a few and fail on many. The skip rule changes for a test with
two parents, such as the `relationships` test below, which reads this model and
`dim_customers`: dbt skips a downstream model only if it depends on both parents.
When the test fails, a model that reads only this one still builds, orphaned rows
included, so put the models that must not see orphans downstream of both, or
check the orphans in the model that would carry them.

```yaml
      - name: customer_id
        data_tests:
          - relationships:
              to: ref('dim_customers')
              field: customer_id
              config:
                warn_if: ">0"
                error_if: ">100"
                store_failures: true
                meta:
                  owner: crm-integration
```

`store_failures: true` writes the failing rows to a table in the warehouse, so the
person who triages starts from the rows rather than by re-running the test's
query. The table is rebuilt on every run and keeps no history. An owner in `meta`
does nothing by itself, but alerting built on dbt's run results can route by it,
and a test added without one is visible in review.

Warning is wrong as a way to keep a known-failing test in the project. A warning
that fires on every run stops being read within a week, and the test is then worse
than absent: it produces noise while implying coverage. Blocking everything fails
the same way from the other side. A build that stops for soft signals gets rerun
past them or has the test turned off, and the next real failure is overridden by
reflex.

## Anti-patterns

- Adding `dbt_utils` tests without checking `packages.yml`
- A primary key with `unique` but not `not_null`, or the reverse
- `not_null` on a foreign key whose description says a null is valid
- Dropping `not_null` from a required foreign key because `relationships` is already there
- Loosening a test so it passes, without establishing why it failed
- `accepted_values` populated from today's distinct values rather than confirmed rules
- Downgrading a genuine failure to `warn` and leaving it
- Every test at `error`, so the build stops for signals nobody acts on
- Freshness declared on sources but `dbt source freshness` never scheduled
- Testing only the obvious columns while the business-critical ones go uncovered
- Models with no tests at all
