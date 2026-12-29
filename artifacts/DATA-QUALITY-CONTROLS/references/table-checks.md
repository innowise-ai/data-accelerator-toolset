# Table checks: coverage, placement, warn or block

Record rules look at one record at a time, so a whole class of failure is
invisible to them: data that did not arrive, a load that wrote half its rows, a
total that drifted from the source while every row on its own is valid. These are
properties of a table or a batch, and they need checks of their own. This file
covers which checks a table needs, where they run, and what a failing check does
to the pipeline.

Table checks are the cheapest of these controls to build. They need no keys per
record, no quarantine and no published history, only a query and a threshold, so
a pipeline that has nothing yet should start here.

## The six dimensions are a coverage map

| Dimension | The question | Typical check | What goes unnoticed without it |
|---|---|---|---|
| Freshness | Did the data arrive on time? | Latest load timestamp against the agreed delay | A green run on yesterday's input; stale numbers that look plausible |
| Volume | Is the row count plausible for this load? | Count against the same period's history | A partial load, a duplicated load, an upstream filter |
| Schema | Did columns or types change? | The structural check in SKILL.md, or a contract | Every downstream rule failing at once, for one cause |
| Completeness | Are required fields filled? | Null share per required column | A column that a source stopped sending |
| Uniqueness and integrity | Is the grain intact, do references resolve? | Duplicate keys, orphan count | A join that fanned out; facts whose dimension row is gone |
| Validity and distribution | Are values allowed, and is their spread plausible? | Accepted sets and ranges; the share of each category against history | A unit change, a default value filling a column |

Use the table as a map, not a checklist to apply everywhere. For each table that
feeds a decision or an external commitment, write down which dimensions are
covered and by what. An uncovered dimension should be a decision someone made,
not one nobody noticed. Intermediate tables usually need only the dimensions their
own logic can break, which is mostly uniqueness after joins.

**Freshness is the dimension most often missing, and the others cannot stand in
for it.** Every other check runs on the rows that are there. A table that did not
load today still has unique keys, no nulls and valid values, so it passes all of
them. Two details decide whether a freshness check works:

- **Measure the data, not the job.** A job that finished at 06:00 says nothing
  about whether it loaded anything. Take the latest business event time for "did
  the source send anything new", and the latest load timestamp the pipeline writes
  on each row for "did anything load". A stale event time under a fresh load
  timestamp says the source stopped. A stale load timestamp does not say which
  side failed: it is written on rows, so a loader that runs on time and loads
  nothing because the source sent nothing leaves it as stale as a stuck loader
  does. Tell the two apart from the job's run record, or a batch log that records
  each run with its row count, zero included, and route the alert to the
  pipeline team or the source owner accordingly.
- **Run it on its own schedule.** A freshness step inside the load job does not run
  when the job does not run, so a stuck scheduler produces no failure and no alert.
  Run freshness from a separate schedule or monitor, so that silence is what it
  detects.

## Check where the data enters

Put the blocking checks at the entry, the boundary from raw to staging that the
structural check already guards. A failure there stops one source's batch before
joins mix it into everything else. The same problem found at the marts has
already been written to every intermediate table, possibly read from them, and
is now several models away from its cause, so tracing it back is the expensive
part of the fix.

Checks at the entry cannot see what the pipeline itself breaks: a join that fans
out, an aggregation over the wrong grain, a filter that drops a segment. Those need
checks on the outputs, mainly grain and reconciliation with the source (below). So
the split is by cause: problems of the source are checked where the source enters,
problems of the transformation where it comes out. A pipeline that checks only at
the end lets the source's problems reach anything that reads its intermediate
tables first.

## Warn or block, by what a wrong number costs

A failing check does one of two things. It **blocks**: this load and everything
that depends on it stop, and the published data stays at its last good state. Or it
**warns**: the load carries on and someone is told. Choose per check by asking what
costs more, publishing this table wrong or publishing it late.

Block when wrong is worse than late: duplicate keys in a table that feeds billing,
financial totals that do not reconcile with the source, a structural change. Warn
when the signal is soft or late is worse than slightly wrong: a volume drop of 15%
on what may be a public holiday, a new category value, a null share creeping up in
an optional field.

Blocking everything feels safe and is not. Each blocking check is another way for
the pipeline to stop, and soft checks fail often for reasons that turn out fine.
After a few weeks of stops nobody acts on, people rerun past them or turn them
off, and when a real failure comes the reflex is to override it. Warnings decay the
same way: one that fires every day and needs nothing done stops being read. So
every warning needs an owner and an action that owner takes when it fires. If
nobody would do anything, remove the check or widen its threshold until a firing
means something.

Many checks want both outcomes at different sizes, a warning band and a blocking
band: a row count 20% under or 25% over the baseline warns, 60% under or 80% over
blocks. dbt tests,
Great Expectations and Soda all support this; see
[check-tools.md](check-tools.md) and [dbt.md](dbt.md).

A block has to leave the pipeline in a known state: published data unchanged,
nothing downstream run, and the failure recorded against the batch so that a rerun
after the fix is the same batch (see
[idempotent-write-design](../../IDEMPOTENT-WRITE-DESIGN/SKILL.md)). A check that
runs after the table is written cannot keep the published data unchanged on its
own; in dbt that takes a publish step, described in [dbt.md](dbt.md#table-checks).
Record whether each check warns or blocks in the rule configuration, with the
reason, next to its threshold. "Why does this block?" is the question asked
during the incident, by someone who was not in the meeting that decided it.

## A failure goes to an owner, with its rows

An alert that says "not_null failed on orders" starts the triage with someone
re-running the query to find the rows. Store what failed when it fails:

- For record rules, the failing records are the quarantine
  ([quarantine.md](quarantine.md)).
- For table checks, keep a results table: check id, table, stage, batch id, the
  observed value, the expected range, the outcome (pass, warn or block), and the
  owner. Where the check is about rows, such as duplicate keys, keep the keys of a
  bounded sample of failing rows with the result.

The results table is also the history that baseline thresholds need (below), so it
pays for itself twice.

Route each result to whoever can fix the cause: a source problem to the source's
owner, a transformation problem to the team that owns the model. Put the owner in
the check's configuration rather than in the alerting tool, so that adding a check
without one is visible in review. A check whose alerts go to a shared channel with
no named owner is muted within a month, which is worse than not having it, because
it still implies coverage.

## Reconcile critical flows with the source

Every row-level check can pass while the target disagrees with the source: rows
lost in an inner join, a conversion applied twice, a late partition never loaded.
Each row that is there is valid; the total is wrong. For flows where the total is
what people use, such as money, or counts reported outside the team, compare
source and target for the same window:

- **Row count and the sum of each key measure**, in a decimal type, per day and per
  segment, not only overall. Errors in opposite directions cancel in the overall
  total, which is why [pipeline-output-review](../../PIPELINE-OUTPUT-REVIEW/SKILL.md)
  does not accept totals as row accounting.
- **The same window on both sides.** A source counted by business date and a target
  counted by load date differ every day by the late rows, and the check learns to be
  ignored. Compare closed windows, or allow the known lateness explicitly.
- **Documented filters as a term of the equation.** When the pipeline is meant to
  drop rows, the check is source = target + dropped, with each dropped row counted
  under its reason, not a tolerance that absorbs them.

Reading the source to reconcile costs load on a system you may not own. Prefer
control totals the source publishes itself, such as a manifest or trailer record
with a count and a sum, then a replica, then the source. Reconciliation of
critical flows is usually a blocking check. For proving a migrated table matches
the legacy system row by row, which is a one-off comparison rather than a check on
every load, see
[migration-data-reconciliation](../../MIGRATION-DATA-RECONCILIATION/SKILL.md).

## Thresholds relative to a baseline

A fixed number breaks on data with a season. "At least 100,000 rows" is wrong on
Sundays, at month end and over holidays, so it either fires every weekend, and is
muted, or is set low enough never to fire. For volume and distribution, compare
with history instead:

- **Compare like with like.** For daily data with a weekly pattern, compare today
  with the same weekday over the last several weeks, not with yesterday.
- **Use the median, not the mean.** One bad day in the window, such as a duplicated
  load, moves the mean and makes the next bad day look normal. The median ignores
  it.
- **Leave failed and blocked loads out of the history.** Otherwise one bad load
  becomes part of what normal looks like.
- **Let the owner accept a new level.** Leaving blocked loads out has a cost: a
  real and lasting change, such as a source that now sends a third of its former
  volume for good, blocks the first load, the median never sees the new level,
  and every load after it blocks too. Give the check's owner a way to accept a
  blocked load as valid: mark it accepted in the results table with who accepted
  it and why, and start the baseline again from that date, on the wide fixed
  bounds described below until enough periods have passed.
- **Express the threshold as a ratio of the baseline**, with the warning and
  blocking bands from above, so one rule fits a table with a thousand rows a day
  and one with a billion.
- **Bound both sides.** A partial load falls under the baseline and a duplicated
  load rises above it, to about twice the usual count. A check with only a lower
  bound passes a file ingested twice, and if the second copy got new surrogate
  keys, the uniqueness checks pass as well.

A baseline needs history. Start a new table, or one just backfilled, with wide
fixed bounds that only warn, and switch to the baseline once there are enough
periods behind it. For known events, such as a holiday or a planned migration,
keep a calendar of expected deviations, or let the warning fire and annotate it.

Fixed thresholds stay right for invariants, which are not statistical: a key is
unique, an amount is not negative, a load that should never be empty has more than
zero rows. Those are the checks that block, and they need no history.

## Before calling it done

Make each blocking check fail on purpose, for instance by loading a batch with a
duplicate key into a development target, and confirm that nothing downstream ran
and the published data stayed as it was.

Stop a load completely and confirm that the freshness alert still fires. If it
does not, the check runs inside the job it is meant to watch.

List every warning with its owner and the action that owner takes. A warning with
neither is noise waiting to be muted.
