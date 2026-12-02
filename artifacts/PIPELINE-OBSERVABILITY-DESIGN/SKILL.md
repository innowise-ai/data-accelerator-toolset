---
name: pipeline-observability-design
description: Designing the standing monitoring of data pipelines - an SLA for each dataset people act on, the four signals (freshness, volume, quality, run health), a stored history of run metrics, thresholds taken from trailing baselines, and alerts that name the dataset, the breach, the blast radius, a runbook and an owner, grouped so one upstream failure is one alert. Use when stale or wrong data is found by the people who read it before any alert fires, when setting up monitoring, SLAs or on-call for pipelines, or when alerts are so noisy that people ignore them. Not for reviewing one run's output or for investigating an incident already found.
---

# Designing pipeline observability

"Every job succeeded" is not "the data is fine". A job that reads an empty
extract succeeds. A join that drops half the rows exits with code 0. A source
that stopped sending produces no run at all, so there is nothing to fail.
Monitoring that watches only job status reports on the code, and the data can be
late or wrong for days while every light is green.

The aim here is narrower and more useful than "monitor everything": the owner of
a dataset learns that it is late or wrong before the person who reads it does.
Every design choice below follows from that.

Its neighbours:

- Judging what one run or change produced, once, is
  [pipeline-output-review](../PIPELINE-OUTPUT-REVIEW/SKILL.md). This skill builds
  what watches every run after that.
- Record-level validation, quarantine and the comparison before each publish are
  [data-quality-controls](../DATA-QUALITY-CONTROLS/SKILL.md). Their results are
  one of the signals here; this skill does not redesign them.
- Finding the cause once an alert has fired and the cause is not obvious is
  [data-incident-tracing](../DATA-INCIDENT-TRACING/SKILL.md).
- Production observability is layer 4 of
  [pipeline-check-selection](../PIPELINE-CHECK-SELECTION/SKILL.md); this is how
  that layer is built.

## Start from the datasets people act on

List the outputs someone makes a decision from: the dashboard reviewed in the
weekly meeting, the extract sent to finance, the table a model scores from, the
feed a partner receives. For each one, write down who reads it, when they read
it, and what happens if it is late or wrong on that day.

Ask the user for this; do not infer it from table names. Lineage helps find the
candidates (dbt exposures, BI data sources, the targets of export jobs), but only
a person can say that the finance extract matters on the third working day of
the month and not otherwise.

The list decides everything that follows. Monitoring every table equally means
alerting on every table equally, so a staging table nobody reads pages someone at
the same severity as the revenue table, and within weeks the team stops trusting
the pager. Datasets that feed no decision still get run health, which is cheap,
and nothing more until someone needs them.

## An SLA is what makes an alert possible

"The data should be fresh" cannot be breached, so it cannot fire. Each dataset
on the list gets a written expectation, kept as configuration next to the
pipeline code and versioned with it, because alert routing and runbooks read it:

| Part | Example | Why it is needed |
|---|---|---|
| Freshness | Newest order no older than 3 hours, 06:00 to 22:00 | The most common failure is lateness, and it raises no error |
| Ready by | Yesterday's partition complete by 07:00 UTC | The time the reader opens it, which is when lateness starts to cost |
| Volume | Daily rows within the band seen on comparable days | Catches partial and doubled loads that freshness misses |
| Quality | The dataset's blocking tests and controls pass | Catches wrong values in data that arrived on time |
| Owner | A team or an on-call rotation | Someone has to act; a person goes on holiday, a rotation does not |
| Severity | Page during reading hours, channel otherwise | What a breach costs decides who is woken |

**Set the SLA from what the reader needs, not from what the pipeline does
today.** If the load lands at 05:30 and the report is opened at 09:00, the
ready-by time is 09:00 minus the time it takes to fix a typical failure. An SLA
set at today's 05:30 fires on every harmless delay and teaches people to ignore
it. Today's 05:30 is still worth keeping, as the baseline for an early duration
warning (see below).

**If nobody can say what the reader needs, record "no SLA agreed"** and monitor
run health only. A guessed number produces alerts that nobody agreed to act on,
which is the noise this skill exists to remove. The missing SLA is itself a
finding to report.

## Freshness of the data, not of the job

There are two clocks, and they disagree in exactly the case that matters. The
load time says when the pipeline last wrote. The business timestamp (the newest
`ordered_at` in the table) says how current the data is. A job that runs every
hour and reads a source frozen since yesterday stamps fresh load times on stale
data.

Measure from the business timestamp where one exists, and say in the SLA which
clock it uses. Two cautions come with it:

- **Quiet periods are not staleness.** No orders at 03:00 means the newest order
  is old at 04:00, and that is correct. Limit the SLA to the hours when data is
  expected, or compare against the same hour on previous days.
- **Late-arriving data moves the newest timestamp backwards in meaning.** If
  events can arrive two days late, the newest event says little about
  completeness. Check freshness on arrival, and completeness of a closed window
  separately, once the lateness allowance has passed.

**A freshness check must not depend on the pipeline it watches.** A check that
runs as the last task of the DAG never runs when the DAG does not: a paused DAG,
a scheduler that is down, a sensor waiting forever. Those are the failures that
produce no failed task and no callback. Run freshness on its own schedule, from
a separate job or tool, against the data itself.

## The four signals

Each signal covers a blind spot of the others, which is why one is not enough:

| Signal | Measures | Catches | Misses |
|---|---|---|---|
| Freshness | Age of the newest data against the SLA | Stopped feeds, stuck runs, a source that froze | Data that arrived on time but is incomplete or wrong |
| Volume | Rows per load or partition against a trailing baseline | Partial loads, a duplicated delivery, a filter that caught too much | Wrong values in the right number of rows |
| Quality | Results of declared tests and controls, as rates over time | Broken keys, nulls, out-of-range and unexpected values | Anything no rule was written for |
| Run health | Status, duration, retry rate, runs that never started | Failing and flaky jobs, creeping slowness, missed schedules | Data that is wrong while every run succeeds |

Volume is checked in both directions. Twice the usual rows is as wrong as half,
usually a delivery loaded twice or a join that fanned out, and an alert only on
drops misses it. Zero rows is its own case and always alerts, unless a calendar
says the day is expected to be empty.

Quality is monitored as a rate, not only as pass or fail. A quarantine rate
rising from 1% to 6% over a month passes every run and is still a source going
wrong. A `warn`-severity test that fires on every run is the same problem from
the other side; see [dbt-model-testing](../DBT-MODEL-TESTING/SKILL.md#severity).

Run health watches duration and retries, not only status. A job whose duration
grows a few percent a week misses its ready-by time in two months, and the stored
history shows it coming long before. Retries that succeed hide a flaky source
until the day the last retry fails too. A missed schedule is a run-health event
that only a check outside the scheduler can see.

## Store run metrics, not only logs

A gradual regression cannot be seen without history. Logs are scattered across
runs, rotated away, and cannot be charted. One row per run attempt, in a table
the team can query, can:

```sql
create table pipeline_run_metrics (
    pipeline        varchar   not null,
    dataset         varchar   not null,  -- the output this run wrote
    run_id          varchar   not null,
    attempt         integer   not null,  -- 1 for the first try; retry rate comes from this
    status          varchar   not null,
    partition_date  date,                -- the window the run wrote, to compare like with like
    started_at      timestamp not null,
    finished_at     timestamp,
    duration_s      numeric,
    rows_in         bigint,
    rows_out        bigint,
    data_max_ts     timestamp,           -- newest business timestamp written: freshness of the data
    primary key (pipeline, run_id, attempt)
);
```

Three things make the table trustworthy:

- **Write it on failure as well as on success.** If only successful runs write a
  row, the history shows a healthy pipeline with gaps, and the failure rate reads
  as zero. Write from a failure callback or a `finally` block as well.
- **Make the write idempotent.** Key it on run and attempt and upsert, so a
  rerun of the metrics step does not double a run. See
  [idempotent-write-design](../IDEMPOTENT-WRITE-DESIGN/SKILL.md).
- **Record `rows_in` and `rows_out` at the same grain as
  [row accounting](../PIPELINE-OUTPUT-REVIEW/SKILL.md#row-accounting-is-the-first-check).**
  A yield (`rows_out / rows_in`) that drifts is often the first sign of a filter
  or join that changed behaviour.

Check what already exists before building it. dbt writes `run_results.json` with
each node's status and timing, and, on adapters that report it, rows affected in
`adapter_response`; each invocation writes it again to the same path in
`target/`, so history means copying it out after every run. The open-source
Elementary dbt package uploads run and test results to warehouse tables. Airflow
keeps task state, start, end and try number in its metadata database, but that
database is not an analytics store and is often cleaned on a schedule, so copy
what you need out of it.

## Thresholds from trailing baselines

A fixed threshold ("alert below 100,000 rows") is wrong on weekends, at month
end, on holidays and after the business grows. Each wrong alert is muted a little
more, until the real one is ignored too. Compare instead with the same measure
over recent comparable periods, which follows growth and repeats the weekly
pattern:

```sql
-- One partition's volume against the same weekday over the previous eight weeks.
with checked as (
    select current_date - 1 as d          -- the partition being checked
),
latest as (
    -- the latest successful run per partition, so a rerun counts once
    select partition_date, rows_out
    from (
        select partition_date, rows_out,
               row_number() over (partition by partition_date
                                  order by finished_at desc) as rn
        from pipeline_run_metrics
        where dataset = 'fct_orders'
          and status = 'success'
    ) runs
    where rn = 1
),
baseline as (
    select percentile_cont(0.5) within group (order by l.rows_out) as median_rows,
           count(*) as history_points
    from latest l, checked c
    where l.partition_date >= c.d - 56
      and l.partition_date <  c.d
      and extract(dow from l.partition_date) = extract(dow from c.d)
)
select c.d as partition_date,
       t.rows_out,                         -- null: the partition was never loaded
       b.median_rows,
       b.history_points,
       t.rows_out / nullif(b.median_rows, 0) - 1 as relative_change
from checked c
cross join baseline b
left join latest t on t.partition_date = c.d;
```

PostgreSQL, Snowflake and DuckDB accept the query as written.
BigQuery has no `within group` aggregate and needs `APPROX_QUANTILES` or the
analytic form of `PERCENTILE_CONT`. The choices inside it are the point:

- **The median, not the mean.** One outage day with zero rows in the window pulls
  the mean down and widens the band for the next eight weeks. The median ignores
  it.
- **The same weekday.** Most business data has a weekly pattern; comparing
  Monday with the average of the week alerts every Monday.
- **A minimum history.** With fewer than four comparable points, report "no
  baseline yet" and alert on freshness and run health only, rather than on a
  median of two days.
- **A relative band and an absolute floor together.** On a small table, 5 rows
  against 3 is a 67% change and means nothing. Alert only when the change is
  beyond both the band and a minimum number of rows.

Where the band sits is a decision for the team, made with the history in hand:
replay the rule over the last few months and count what it would have raised. If
the count is more than anyone would act on, widen it before enabling it, not
after people have learned to ignore it.

**A real change in level needs a deliberate reset.** A new source that doubles
the volume breaches the band for eight weeks, until the baseline catches up.
State the expected change before releasing (as
[pipeline-check-selection](../PIPELINE-CHECK-SELECTION/SKILL.md#record-the-baseline-before-changing-behavior)
asks), and start the baseline again from the release date instead of silencing
the alert.

## Alerts someone can act on

Every alert carries five things, because the person who receives it at 03:00 has
to decide in a minute whether to act:

- **The dataset**, by the name its readers use, not only the job name.
- **The breach**: which SLA or signal, observed against expected, and since when.
- **The blast radius**: the downstream datasets and their readers, from lineage.
  This is what decides whether to wake anyone. In dbt,
  `dbt ls --select "fct_orders+" --resource-type exposure` lists the exposures
  downstream of a model.
- **A runbook link**: how to confirm the alert is real, which actions are safe
  (a rerun is safe only if the write is idempotent), and who downstream to tell.
- **The owner**: a team or rotation, read from the SLA configuration.

An alert that says only "check failed" sends the on-call engineer to rediscover
all five, at the worst possible time.

**Severity follows what the breach costs, not which signal fired.** A freshness
breach on the revenue table during reading hours pages; the same breach on a
staging table, or at a time nobody reads it, goes to a channel. Two levels are
usually enough. A third "info" level that nobody reads is noise and can be
deleted.

**One upstream failure should be one alert.** When a source stops, every dataset
downstream of it breaches freshness in turn, and fifty pages for one cause bury
the cause. Three mechanisms prevent it:

- **Group by lineage.** When a dataset's upstream is already alerting, attach
  the downstream breach to that alert as blast radius instead of opening a new
  one.
- **Deduplicate.** Give each alert a key of dataset and breach, so a check
  evaluated every 15 minutes updates one open alert rather than opening a new
  one each time, and resolve it automatically once the dataset is back within
  its SLA.
- **Alert after the last retry.** A task that will be retried has not failed
  yet. Alert on the final failure, and watch the retry rate as run health.

## Tune with the alert history

Record, for every alert, whether anyone acted on it. An alert that fired and led
to nothing has either a wrong threshold or no reason to exist. Fix it or delete
it; keeping it is the one wrong answer, because it trains people to skip the
next one.

Track three numbers over time: how long from a breach starting to the alert
firing, how long from the alert to the fix, and how many problems the readers
reported before any alert fired. The third is the one this work exists to drive
to zero. Each such report is a missing or mis-set monitor: add it before closing
the incident.

## Platform notes

- **dbt.** Configure `freshness` with a `loaded_at_field` on sources, and run
  `dbt source freshness` on its own schedule, not only inside the build it is
  meant to watch. [dbt-layer-boundaries](../DBT-LAYER-BOUNDARIES/SKILL.md) shows
  the configuration. Declare exposures for the outputs people read, so the blast
  radius can be listed.
- **Airflow.** `on_failure_callback` fires when a task finally fails, after its
  retries; `on_retry_callback` fires on each retry. Airflow 2's `sla` task
  parameter and `sla_miss_callback` were removed in Airflow 3.0, and Airflow 3.1
  adds Deadline Alerts, marked experimental, in their place. Both are tied to
  runs, and a paused DAG or a stopped scheduler creates none, which is why
  freshness is checked from outside.
- **Databricks.** Job notifications, timeouts and duration warnings are covered
  in [databricks-job-design](../DATABRICKS-JOB-DESIGN/SKILL.md#failure-handling-retries-timeouts-alerts).

## The plan

Hand the design back as one table per dataset before building any of it, so the
owner can agree to the SLA they will be paged for:

```markdown
## Observability plan: <pipeline or domain>

### Datasets
| Dataset | Read by, and when | Freshness SLA (clock) | Ready by | Volume rule | Quality signal | Owner | Severity |
|---------|-------------------|-----------------------|----------|-------------|----------------|-------|----------|

### Run metrics
- Where they are stored, and what already exists (dbt artifacts, orchestrator metadata):
- Written on failure as well as success: yes / no

### Alerts
| Alert | Fires when | Carries blast radius from | Runbook | Grouped under |
|-------|------------|---------------------------|---------|---------------|

### Replay against history
| Rule | Period replayed | Alerts it would have raised | Change made |
|------|-----------------|-----------------------------|-------------|

### Not covered
- <datasets with no SLA agreed, signals with no baseline yet, checks that still run inside the pipeline they watch>
```

## Before calling it done

Break it on purpose, in a non-production environment. Stop a source or point a
check at a frozen copy, and confirm that exactly one alert fires, to the owner,
with all five parts, and that it resolves when the data recovers.

Pause the pipeline and confirm that the freshness alert still fires. If it does
not, the check depends on the thing it watches.

Fail one run and confirm that it appears in the run metrics with its status,
attempt and duration. A failure missing from the history makes every rate
computed from it wrong.
