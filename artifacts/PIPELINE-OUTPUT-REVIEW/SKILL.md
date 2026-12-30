---
name: pipeline-output-review
description: Reviewing what a pipeline run actually produced - freshness of its input, row accounting, contracts, reconciliation with the source, drift against a baseline, and why a green test suite does not settle the question. Use after a pipeline run, backfill or change, before trusting its output.
---

# Reviewing pipeline output

Tests passing means the code did what it was written to do. It does not mean the
output is right. A transformation can be correct on every fixture and still drop
half a partition in production, because the fixture never contained the row shape
that triggers it.

This is the review of the data itself, after a change or a run.
[dbt-model-testing](../DBT-MODEL-TESTING/SKILL.md) covers assertions declared ahead
of time in the project, and
[data-quality-controls](../DATA-QUALITY-CONTROLS/SKILL.md) the checks built to run
on every load; this covers looking at what came out, once. Watching every run
afterwards, with SLAs, stored run metrics and alerts, is
[pipeline-observability-design](../PIPELINE-OBSERVABILITY-DESIGN/SKILL.md): this
review is a judgement made once, that is the monitoring that keeps making it.

## Check that the run read current data

Before counting anything, confirm the input was what the run was meant to read:
the latest load timestamp of each source table against the window the run
covers. A run on yesterday's input succeeds, passes every check below, and
reproduces yesterday's numbers under today's date. Nothing else in this review
catches it, because every other check looks at the rows that are there.

## Collect the inputs first, and name the gaps

- the change or diff being reviewed
- the current output
- the input, or the output before the filtering stage
- the previous approved baseline
- the schema or data contract
- business keys and relationships
- the project's test and validation commands
- agreed thresholds for acceptable drift

**Never invent one of these.** If there is no baseline, the review does not get a
verdict on drift — it gets "no baseline, drift unassessed". A guessed expected row
count is worse than an absent one, because it produces a confident PASS that means
nothing. Missing evidence is a finding in its own right.

## Row accounting is the first check

Every row that went in ended up somewhere. That is the whole idea, and it catches
more real defects than any other single check:

```text
input_count = accepted_count + rejected_count + quarantined_count
```

When that equation does not balance, rows vanished silently — a join dropped
non-matching keys, a filter caught more than intended, a write partially failed.
None of those raise an error.

If the pipeline legitimately changes grain — aggregation, an explode, a fan-out
join — the equation does not apply as written, and the review needs the documented
grain transition instead, reconciled at the new grain.

**Comparing totals alone is not row accounting.** Two errors that cancel produce a
matching total, and a grain change that doubles one segment while dropping another
looks perfect at the top line. Reconcile per stage and per meaningful slice.

## Deterministic contracts

These have right answers, so check them before anything statistical:

| Check | Fails when |
|---|---|
| Required columns and types | Schema drifted upstream, or a cast changed silently |
| Business key uniqueness | A join fanned out — the most common data defect there is |
| Allowed nullability | A left join produced nulls the contract forbids |
| Referential integrity | Child rows outlived their parent |
| Enumerations and ranges | A new source value appeared |
| Timestamp ordering, partition coverage | A window was missed, or a backfill overlapped |
| Latest load timestamp per input | The run read a source that had stopped |

Key uniqueness is the one to run first. It is cheap, and duplicates are the defect
most likely to be mistaken for real growth.

## Reconcile totals with the source

Where the totals are what people use, such as amounts or counts reported outside
the team, compare the row count and the sum of each key measure between source
and output for the same window, per day and per segment. Row accounting proves no
row vanished inside the pipeline; this proves the pipeline read everything the
source had and did not change the amounts on the way, which row-level checks
cannot see because each row on its own is valid. Count the same window on both
sides: a source counted by business date against an output counted by load date
differs by the late rows every day.

The comparison is source = output + documented drops + quarantined rows, with
each dropped or quarantined row counted under its reason. Without those terms, a
run that filters test orders or quarantines 50 rows by design reports a mismatch,
and the review fails a pipeline that did what it should. When the pipeline
changes grain, such as order lines rolled up to orders, row counts on the two
sides are not comparable: aggregate the source to the output grain first and
compare the sums of the key measures there.

A matching total is necessary, not sufficient, for the reason given under row
accounting: errors in opposite directions cancel. Reconcile per slice, not only
overall.

## Rejection funnels

For each filter or validation stage, get the rejection count and rate, the
distribution of reasons, and how that distribution breaks down by source, partition
and time.

What you are looking for is concentration. A rejection rate that stays flat overall
while one source moves from 2% to 40% is a broken source, and the aggregate hides
it completely.

Distinguish business rejection from technical failure. A row rejected because it
failed a validation rule is the pipeline working; a row rejected because a parser
threw is the pipeline broken. Counting them together makes both invisible.

## Drift against the baseline

Compare current output to the approved baseline on row and distinct-key counts,
null rates, cardinality, numeric quantiles, categorical distributions, date
coverage and duplicate rate.

Two rules keep this honest:

**Record the baseline's version and date in the report.** A baseline is only a
reference point if you know what it is a baseline of. "Compared against last
month's numbers, which someone remembers" is not a comparison.

**Large drift is not automatically bad.** A change that adds a source is *supposed*
to move the counts. Compare against an approved threshold or an expected delta
stated in the change description. Where neither exists, report the observed delta
and say explicitly that no threshold was available — do not invent a pass or fail.

The same applies to near-duplicate detection: thresholds are domain-specific. If
you use one, record the method, the value, and why it suits this data.

## Cross-output consistency

Where several outputs describe the same entity, stable facts should agree across
them — identifiers, effective dates, amounts, status transitions.

Flag conflicting facts for one entity, child rows without a parent, status changes
with no corresponding event, aggregates that do not reconcile with their detail
rows, and time windows that differ between stages.

## Sample deliberately

Systematic checks cannot see semantic wrongness — a correctly-typed, unique,
non-null value that means the wrong thing. Sampling can, but only if the sample is
chosen rather than taken from the top: common successful rows, boundary values, one
row per major rejection reason, new categories, the largest drift segments, and
rows the change actually touched.

Sampling supplements the systematic checks. It does not replace them, and it never
establishes an absence of defects.

## Run the project's own checks

Run the repository's tests, lint, type checks and validation scripts. Record the
exact commands and their outcomes.

**Do not report a check as passed when it did not run.** A check that could not run
— no baseline, no contract, no access to the target — is `NOT RUN`, with what
stopped it. `SKIPPED` is only for a check deliberately left out, with the reason.
Both are real results and belong in the table, in the words
[completion-verification](../COMPLETION-VERIFICATION/SKILL.md#keep-the-four-outcomes-distinct)
defines; a review whose reader cannot tell the difference between "passed" and
"never ran" is worse than no review.

## The report

```markdown
## Output review: <run or change>

### Verdict
<PASS | PASS WITH WARNINGS | FAIL | INSUFFICIENT EVIDENCE>

### Inventory
| Stage | Rows | Distinct keys | Time coverage | Notes |
|-------|------|---------------|---------------|-------|

### Checks
| Check | Result | Evidence |
|-------|--------|----------|
| Schema / contract | PASS/FAIL/SKIPPED/NOT RUN | |
| Input freshness | PASS/FAIL/SKIPPED/NOT RUN | |
| Row accounting | PASS/FAIL/SKIPPED/NOT RUN | |
| Source reconciliation | PASS/FAIL/SKIPPED/NOT RUN | |
| Key uniqueness | PASS/FAIL/SKIPPED/NOT RUN | |
| Baseline drift | PASS/FAIL/SKIPPED/NOT RUN | |
| Repository tests | PASS/FAIL/SKIPPED/NOT RUN | |

### Findings
| Severity | Finding | Evidence | Action |
|----------|---------|----------|--------|

### Baseline
- Version / date:
- Material deltas:

### Missing evidence
- <contract, threshold, baseline or test that was not available>

### Actions
1.
```

`INSUFFICIENT EVIDENCE` is a real verdict and the honest one when the baseline or
contract is missing. Reaching for `PASS` because nothing visibly broke is how a
review becomes a rubber stamp.

Treat stale input, unexplained row loss, key duplication, broken accounting, totals
that do not reconcile with the source and cross-output inconsistency as blockers. Keep code correctness, contract correctness and business
semantics separate in the findings — they have different owners and different fixes.
