---
name: work-estimation
description: Sizing data work before anyone commits to a date - breaking it into tasks small enough to size, turning each unknown into a timeboxed spike, giving every task a range instead of a single number, summing the ranges honestly, separating effort from time spent waiting, and stating the assumptions and risks as part of the estimate. Covers the traps that make data work overrun - backfill runtime, data-quality surprises in the source, lead time for access, schema drift, warehouse cost of the build and the backfill, and reconciliation with the legacy output. Use when asked how long a piece of data work will take, to size a ticket, epic or migration, or to check an estimate someone else wrote.
---

# Estimating data work

An estimate exists to support a decision: whether to do the work, what to
promise and to whom, what to do first, what to cut. A single number does that
badly. "Three days" sounds like a fact, and the person who hears it plans as if
it were one, so the uncertainty behind it surfaces later as a missed date
instead of earlier as a choice. A range, with the unknowns and assumptions next
to it, gives the reader something to decide with: they can accept the high end,
pay for a spike that narrows it, or cut the scope that makes it wide.

Data work overruns in predictable places, and rarely in writing the SQL or the
pipeline code. It overruns in the data itself, in waiting for access, in a
backfill that runs for days, in a warehouse bill nobody approved, and in proving
that the new output matches the old one. An estimate that sizes only the code is
wrong before the work starts. Most of this skill is about those places.

Neighbours:

- The goal or scope is still open: settle it first with
  [requirements-brainstorming](../REQUIREMENTS-BRAINSTORMING/SKILL.md). An
  estimate of a vague request is an estimate of whatever the estimator assumed
  the request meant.
- The ordered steps and the done criteria for each:
  [implementation-planning](../IMPLEMENTATION-PLANNING/SKILL.md). A plan says
  what the steps are and in which order; this skill says how long they take.
  When a plan exists, its steps are the task list here, so the two agree.
- Planning the backfill itself, once it is sized:
  [backfill-planning](../BACKFILL-PLANNING/SKILL.md).
- Running the reconciliation with a legacy system:
  [migration-data-reconciliation](../MIGRATION-DATA-RECONCILIATION/SKILL.md).
- Rolling out a change to a schema other people read:
  [schema-evolution-planning](../SCHEMA-EVOLUTION-PLANNING/SKILL.md).

## What this skill changes

Nothing. It reads the request, the code, the tickets and the orchestration, and
where it has read access it measures: row counts, table sizes, the runtime of
past runs, the cost of past queries. It does not create tickets, post the
estimate anywhere or start a backfill to time it. A query that scans a large
table to size it costs money too, so prefer metadata (table statistics,
partition listings, query history) over scanning the data, and ask before a
query that would scan more than a sample.

## Where the numbers come from

An agent can break work down, find the unknowns and measure the data. It cannot
know how fast this team works, how long this organisation takes to grant a
role, or how often this source team answers a question within a day. Those
numbers come from the team's own history: similar tickets and how long they
took, past backfill runs in the orchestrator, previous access requests. When
that history is not available, propose ranges, mark them as proposals, and ask
the engineer who will do the work to correct them. An estimate the doer has not
looked at is a guess with a table around it.

Do not start from a number the requester suggested ("this should take about a
week, right?"). It anchors every range that follows. Size the tasks first, then
compare the total with the expectation, and say so plainly if they differ.

## Effort and elapsed time are different numbers

Effort is the hours someone works on the task. Elapsed time is how long until
it is done. In application work the two are close. In data work they are often
far apart, because so much of the duration is waiting: for a grant to be
approved, for a backfill to finish, for a source team to explain a column, for
the business to decide whether a legacy number was a bug.

Report both. A task with half a day of effort and ten working days of waiting
for a firewall rule is a half-day task that blocks everything behind it for two
weeks. Mixing the two into one number either hides the wait (and the date slips)
or inflates the effort (and the team looks slow). The waiting items are also the
ones to start on the first day, since nothing the team does makes them shorter.

## Break the work into tasks you can size

A task can be sized when you can picture doing it: which files, which tables,
which command, what "done" looks like. In practice that means tasks of up to a
couple of days. A task bigger than that, or one you cannot picture, is either
several tasks or hides an unknown, and both make its number fiction.

Include the work that is not writing the transformation, because it is what
estimates leave out and then overrun by:

- Getting access, and setting up the local and development environment against
  the real source
- Profiling the source before building on it
- Tests and data-quality checks, inside each task rather than as one at the end
- Review, and the rework review asks for
- The backfill or historical load, and its verification
- Reconciliation with the system being replaced
- Orchestration, scheduling, alerting and the runbook
- Documentation the change invalidates, and handover to whoever runs it

## Find the unknowns, and spike them

Go through the tasks and sort each by what is known about it:

- **Known.** The team has done this here before, on this platform. The range
  can be narrow.
- **Uncertain size.** The shape of the work is clear, the amount is not: how
  many columns need mapping, how many differences reconciliation will find.
  The range is wide, and measuring something usually narrows it.
- **Unknown.** Nobody can say yet what the task involves: an API nobody has
  called, a legacy procedure nobody has read, a source whose data nobody has
  looked at. No honest range exists.

An unknown becomes a spike: a timeboxed piece of work that answers one question
and ends with a decision, not with production code. In data work the cheapest
spikes are usually measurements:

- Profile a week or a month of the source: row counts, key uniqueness, null
  rates, the distinct values of status and type columns, the date range.
- Run the transformation on one partition and time it.
- Pull one table's legacy output and diff it with a first draft of the new one.
- Call the source API with real credentials, and read the rate limit and paging
  it actually returns.
- Submit the access requests and see who has to approve them.

The spike goes into the estimate as its own task, with its timebox as a fixed
number. Its result is a narrower range for the tasks it was about. When the
decision cannot wait for the spike, give the estimate in branches: "if the
source keys are unique, 4 to 6 days; if they are not, 8 to 12, because
deduplication and a conversation with the source team come first".

## Give ranges, not points

For each task give a low and a high number. The low is the plausible good case:
the work goes as understood and nothing unusual turns up. The high is the
plausible bad case: the things that usually go wrong on this kind of task do,
but not a catastrophe. If a most-likely value helps the reader, add it, but the
range is the estimate.

The width says how much is unknown, and it should differ between tasks. A
familiar task might span a factor of one and a half (2 to 3 days); an
unfamiliar one a factor of three or more. A range wider than that is a sign of
an unknown that needs a spike rather than a bigger number.

Do not pad single numbers instead. Hidden padding cannot be reviewed: nobody
can tell which tasks carry it or why, and the first manager to trim "the
buffer" trims it from all of them at once. A range puts the uncertainty where
it is, so the reader can see which task to spike or descope.

## Sum honestly

The sum of the lows is not a plausible outcome. Every task going well at once is
rare, and estimates of software and data work run late far more often than
early: a task can finish a little ahead of its low but can overrun its high by
any amount. The realistic total therefore sits in the upper half of the summed
range, not in the middle. Give the summed low and high, and when someone needs
one number, give one from the upper half and say that it is one.

Then add what is not in any task:

- Review rounds, waiting for review, and rework after it.
- Coordination: meetings, questions to source owners, demos.
- The team's real focus time. Nobody works eight hours a day on one ticket;
  five or six is common, less for someone on call or on several projects.
- The team's track record. If similar work has historically taken 1.3 times its
  estimate, apply that factor rather than hoping this time is different.

Convert effort to elapsed time last: effort divided by real focus time, plus the
waiting items, with parallel work counted only where tasks are truly
independent and different people can do them.

If the total is more than the requester hoped, the honest answer is a choice of
scope ("the first three sources by the 15th, the fourth after its access
arrives"), not a smaller number for the same scope. An estimate is a forecast,
not a bid, and trimming it to fit the expectation only moves the overrun to
later, when there is less room to act on it.

## The traps of data work

Each of these is routinely left out of an estimate or sized as if it were code.
For each, the point is to give it its own line, size it from a measurement
where one is possible, and write down the assumption when it is not.

### Backfills and their runtime

A backfill is elapsed time, often days of it, and working harder does not
shorten it. Its runtime is roughly the number of units (days, partitions,
batches) times the time per unit, divided by how many units can run at once.
That concurrency is limited by things outside the team's control: warehouse
capacity it shares with production, the source's rate limits or load tolerance,
a cluster quota. Then a backfill rarely runs once. Reconciliation finds a
defect, the logic is fixed, and the window runs again.

Size it from a measurement: the per-unit runtime from orchestrator history or a
timed one-unit run, the number of units in the window, and the concurrency the
platform allows without starving the daily schedule. Budget at least one full
re-run. If the backfill can only run in a maintenance window or over a weekend,
the calendar decides the elapsed time, not the arithmetic. How to plan the run
itself is [backfill-planning](../BACKFILL-PLANNING/SKILL.md).

### Data-quality surprises in the source

The source's documentation describes what the data should be; the data shows
what it is. The usual findings are duplicates on the key everyone said was
unique, nulls in a field that is "always filled", mixed time zones, records that
arrive days late, soft deletes, test rows in production, and codes whose meaning
changed years ago. Each one costs a round trip to the people who own the source,
and those round trips are elapsed days, not hours.

Profile before estimating when the data is reachable; it is the cheapest spike
there is and it usually narrows the range more than anything else. When it is
not reachable, widen the high end of every task that reads the source and write
the assumption down: "the source matches its documentation". The checks that
should stay in the pipeline afterwards are
[data-quality-controls](../DATA-QUALITY-CONTROLS/SKILL.md).

### Access and permissions lead time

Data work needs more access than application work, from more owners: read on
the source database or API, a service account, a network route or firewall
rule, secrets in the vault, a warehouse role, and approval to see personal data.
Each is a request in another team's queue. The effort is minutes; the elapsed
time is days to weeks, and at the start of a project it is usually the critical
path.

List each grant on its own line with who approves it, count it as elapsed time
only, and request all of them on the first day. Personal data adds an approval
step and sometimes a masking requirement that changes the design; what may be
carried is [sensitive-data-handling](../SENSITIVE-DATA-HANDLING/SKILL.md).

### Schema drift

A source that is alive changes while you build on it: a column is added or
renamed, a type widens, an API version is retired, a file layout changes
without notice. Over a project of several weeks against a live source, assume
at least one such change, and budget the rework of the models it touches.
Estimate how likely it is from the source's history: its migration files, its
API changelog, the incidents the existing pipelines have had.

The same trap runs the other way. When the work changes a table that others
read, the change is not one deploy but a rollout over a deprecation window,
with readers moved one by one, and that window is elapsed time the work cannot
finish before. How to sequence it is
[schema-evolution-planning](../SCHEMA-EVOLUTION-PLANNING/SKILL.md).

### Warehouse cost of the build and the backfill

Cost belongs in the estimate because it can stop the work. A backfill that
costs more than the team's monthly budget needs an approval, and approvals are
elapsed time. Development against full-size tables costs on every iteration,
and a team that discovers this halfway switches to samples and loses days
rebuilding its test data.

Size the cost from the same measurement as the runtime: the cost of one unit
(credits or slot-hours where compute is billed by time, bytes scanned where it
is billed per query) times the number of units, plus the daily cost of the finished
pipeline. Give it as its own range next to the effort. Where to find what past
queries cost on Snowflake is
[snowflake-cost-hotspots](../SNOWFLAKE-COST-HOTSPOTS/SKILL.md).

### Reconciliation with the legacy output

In a migration, "it runs" is not done. Done is that the new output matches the
legacy output, or that every difference is explained and someone has agreed to
it. Reconciliation is often the largest part of a migration and the part most
often sized as a single line. It is a loop: compare, investigate each
difference, fix the new logic or the comparison, run again. Some differences
turn out to be bugs in the legacy system, and deciding whether to reproduce or
correct one is a business decision with its own wait.

Size it per table from a spike: reconcile one representative table, count the
differences per pass and the time spent on each, and estimate the number of
passes (one is never enough). Tables with more columns, more derived logic or
more history take longer. How to run the comparison is
[migration-data-reconciliation](../MIGRATION-DATA-RECONCILIATION/SKILL.md);
porting the legacy SQL itself is
[dbt-legacy-sql-migration](../DBT-LEGACY-SQL-MIGRATION/SKILL.md) when the
target is dbt.

## Risks and assumptions are part of the estimate

A range holds under conditions, and the conditions are part of the number.
Write them next to it, not in an appendix: a reader who sees only "8 to 12
days" will treat it as unconditional, and the first broken assumption then
reads as a missed estimate rather than a changed one.

- **An assumption** is a condition the range depends on, stated so it can be
  checked: "access to the replica within five working days", "three years of
  history, not ten", "the legacy procedures are the only source of the logic".
- **A risk** is something that may happen, with what it does to the range if
  it does: "if the source keys turn out not to be unique, add 3 to 5 days for
  deduplication and a decision on which row wins".

For each, name what would show that it has broken, and treat that as the
trigger to re-estimate. When an assumption fails, issue a new estimate with the
reason, instead of letting the old one quietly expire.

An estimate also narrows as work lands. Re-issue it after each spike and at
each milestone, and keep the original next to the actuals: the comparison is
the team's track record, which is what the next estimate's ranges should be
built from.

## Keep it proportionate

A one-line fix needs no estimate. A ticket of a day or two needs a range and one
sentence of assumptions. The full output below is for work of a week or more,
for migrations, and for anything someone will commit a date to outside the
team.

## The output

```markdown
## Estimate: <what>

**For:** <the decision this estimate informs, and who makes it>
**Effort:** <low> to <high> person-days
**Elapsed:** <low> to <high> working days, of which <n> waiting on <access, backfill runtime, ...>
**Warehouse cost:** <range> for <development, backfill, daily run>
**One number, if needed:** <value from the upper half of the range>
**Would narrow it:** <the spikes below, and what each one decides>

### Tasks
| # | Task | Kind | Low | High | Notes |
|---|------|------|-----|------|-------|
| 1 | Spike: profile one month of `orders` (timebox 0.5 d) | spike | 0.5 | 0.5 | Decides the range of 3 and 4 |
| 2 | Build staging model for `orders` | uncertain | 1 | 3 | Wider if keys are not unique |

### Waiting (elapsed, not effort)
| Item | Who approves or does it | Expected |
|------|-------------------------|----------|

### Assumptions
- <condition> - shows it broke: <signal>

### Risks
| Risk | Effect on the range if it happens | Trigger to re-estimate |
|------|-----------------------------------|------------------------|

### Not included
- <explicit exclusions>

### Basis
- <where the numbers came from: measured, team history, proposed and awaiting the engineer's correction>
```

The basis section is short but not optional. It tells the reader which numbers
were measured and which were proposed, and so how much weight the estimate can
bear.
