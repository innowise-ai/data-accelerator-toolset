---
name: design-review
description: Reviewing a design document, RFC or proposal for a pipeline, data model, ingestion or migration before any code exists - restating what it decides, probing it category by category (reruns, late and out-of-order data, backfill, schema evolution, quality gates, consistency for readers, failure modes, operability, migration and rollback, warehouse cost, access to sensitive data), and ending with questions for the author and risks ranked by likelihood, cost and detectability rather than a verdict. Use when asked to review a design, proposal, RFC or architecture note for data work before it is built. Not for a diff, branch or pull request; that is code-change-review.
---

# Reviewing a design before it is built

A design is cheapest to change before anyone has written the code. Once a
pipeline has run in production, a wrong partition key means rewriting the table,
a missing rerun story means duplicates someone already reported on, and history
that was never kept cannot be recovered. A design review exists to find those
problems while fixing them still means editing a paragraph.

The review cannot run anything. There is no code to execute, no output to
compare, often no data yet. So it cannot prove a defect the way a code review
can, and it should not pretend to. What it can do is find what the design does
not say, ask the author about it in terms they can answer, and rank which of
those silences would cost the most if the answer turned out to be the wrong one.
That is the output: **questions and ranked risks, not a verdict.** The people who
own the decision decide; the review tells them what they would be deciding
without.

Neighbours:

- Writing the proposal this skill reviews:
  [design-proposal](../DESIGN-PROPOSAL/SKILL.md). That one writes it, this one
  reviews it.
- Once the design has become a diff, branch or pull request:
  [code-change-review](../CODE-CHANGE-REVIEW/SKILL.md). Review the code against
  the design there, not here.
- Turning an agreed design into ordered, verifiable steps:
  [implementation-planning](../IMPLEMENTATION-PLANNING/SKILL.md).
- When the goal itself is still unclear, the design is premature:
  [requirements-brainstorming](../REQUIREMENTS-BRAINSTORMING/SKILL.md).

Each category below links to the artifact that covers its subject in depth. This
skill asks the question; those answer it.

## What this skill changes

Nothing. It reads the design document, the repository and whatever the current
system exposes (models, DAGs, table definitions, lineage), and writes a review.
It does not edit the design document or open tickets unless the user asks.

## Collect the inputs, and name the ones you did not get

- **The document**, in the version the author wants reviewed.
- **The problem it solves and who asked for it.** A design without a stated
  problem cannot be judged, because every trade-off is a trade against the goal.
  If the document does not say, that is the first question.
- **The current system it replaces or touches**: the pipelines, tables and jobs,
  read from the repository rather than from the document's description of them.
  A design reviewed against its own summary of the current state inherits every
  mistake in that summary.
- **The readers of what it produces**: downstream models, dashboards, exports,
  other teams. Most of the expensive risks land on them.
- **Volumes and expectations**: rows or bytes per run, growth, how fresh the
  readers need the data, by when it must be available.
- **Constraints the author did not choose**: the platform, the budget,
  compliance, deadlines.

List what you could not get. "Volumes unknown" changes how much weight the cost
and performance risks can carry, and the reader of the review needs to know that.

## Restate what the design decides

Before probing anything, write a short restatement in your own words:

- the inputs, and how each is read (full, incremental, event stream);
- the outputs, and who reads them;
- the unit of work one run is responsible for, and what triggers a run;
- where state lives between runs (a watermark, a checkpoint, a control table);
- the order of steps, and which of them write.

If you cannot write this, the design is not yet specific enough to review, and
saying so is the most useful finding available. Send that back rather than
reviewing a design you had to invent.

While restating, separate **decisions** from **intentions**. "Late records are
merged on `order_id` with a three-day lookback" is a decision; it can be probed.
"We will handle late data" is an intention; it states that a problem exists and
leaves the design to whoever writes the code. Intentions are where the questions
go first.

Note the non-goals and the alternatives the document says it considered. A risk
the author already listed and accepted is not a finding; a non-goal that quietly
excludes something a reader depends on is.

## Probe by category

Work through the categories below in order. Each one names why it matters for
data work and what a good answer looks like. Not every category applies to every
design: a one-off export has no rerun story worth probing, and a pipeline
starting from today's data has no history to backfill. Mark such a category
**not applicable** with the reason, rather than leaving it out. A category that
silently disappears from the review reads exactly like one that was checked.

For each category, the design ends in one of four states: **covered** (it
decides, and the decision holds up), **partly covered**, **silent**, or **not
applicable**. Silent is the state that produces questions.

### Reruns and idempotency

Every pipeline runs twice sooner or later: an orchestrator retries a failed task,
someone repairs a run by hand, a backfill reprocesses last month. A write that is
not designed for this does not fail on the second run; it succeeds and leaves
duplicates or a half-empty partition, and nobody hears about it until a total
stops matching.

Ask what one run is responsible for (a date window, a batch, a set of files),
where that unit comes from (a parameter, or the clock, or the target's own
maximum), and how the write replaces it: overwrite of the window, merge on a key,
or append. A good answer names the unit, the key and the write mode, and says
what happens when two runs of the same unit overlap. The design detail is in
[idempotent-write-design](../IDEMPOTENT-WRITE-DESIGN/SKILL.md).

### Late and out-of-order data

Designs are usually written as if data arrives once, in order, on time. Sources
do not behave like that: a mobile client uploads yesterday's events this
morning, an order is refunded three weeks after it was placed, a CDC feed delivers
two updates to the same key out of sequence.

Ask which time the pipeline windows on (event time, load time, update time), how
late a record can arrive, and what happens to a record that arrives after its
window was processed: is it picked up by a lookback, dropped, or left for the
next full refresh? For updates to the same key, ask which column decides which
version wins; arrival order is not a version. A good answer gives a number for
the lateness it tolerates and a mechanism for what is later than that. The dbt
side is in [dbt-incremental-strategy](../DBT-INCREMENTAL-STRATEGY/SKILL.md);
watermarks in streaming are in
[spark-streaming-query-design](../SPARK-STREAMING-QUERY-DESIGN/SKILL.md#state-and-watermarks).

### Backfill and history

A new pipeline usually needs its past loaded, and a pipeline with a logic fix
usually needs its past re-derived. Both are cheap to plan for and expensive to
retrofit, because they depend on things the design decides early: whether raw
input is kept and for how long, and whether the transformation can be run for an
arbitrary past window.

Ask how history is loaded the first time, whether the source still holds it
(many APIs and CDC logs keep days, not years), and how a past window would be
re-derived after a bug fix. A design that keeps no raw copy and reads a source
with short retention has made history unrecoverable; that is a one-way decision
and should be stated as one. The run itself is planned with
[backfill-planning](../BACKFILL-PLANNING/SKILL.md).

### Schema evolution

Schemas change on both sides of a pipeline. Upstream, a source adds, renames or
retypes a column without warning. Downstream, the table the design creates will
itself need a change one day, and by then other people read it.

For inputs, ask what the pipeline does when the source schema changes: fail,
ignore the new column, or evolve the target automatically. Each is a defensible
choice; not choosing means the engine's default decides, and that default differs
between tools. For outputs, ask who will read the new table and whether its
schema is a contract (enforced types, a published model version) or an
implementation detail that readers should not depend on. Changing a shared
schema later is covered in
[schema-evolution-planning](../SCHEMA-EVOLUTION-PLANNING/SKILL.md).

### Data quality gates

A pipeline that reports success can still publish wrong data, and in data work
that is the common failure, not the exotic one. The design decides whether
anything stands between a bad batch and its readers.

Ask what is checked, where, and what a failed check does: stop the publish,
quarantine the failing records, or only alert. Ask how "correct" is defined for
the output: a reconciliation against the source, a comparison with the previous
publish, agreement with a legacy report. A good answer names the checks that
block and who is told when they fire. Building the controls is
[data-quality-controls](../DATA-QUALITY-CONTROLS/SKILL.md); choosing which checks
a change needs is [pipeline-check-selection](../PIPELINE-CHECK-SELECTION/SKILL.md).

### Consistency for readers

Readers query the output while the pipeline writes it. A design that updates a
fact table and its dimension in two steps lets a dashboard read the new facts
against the old dimension for the minutes in between. One that deletes a window
and then inserts it lets a reader see the window empty.

Ask what a reader sees during a run and after a failed one: the previous
complete state, a partial state, or nothing. Ask which tables must change
together, and whether the design makes that one atomic step (a transaction, a
swap, a single table-format commit) or relies on timing. Also ask whether the
design creates a second definition of something that already exists: a second
"active customer" or "revenue" that will disagree with the first within a month.

### Failure modes

Every input fails eventually: the source is down, a file lands half-written, an
extract returns zero rows, an upstream job finishes late. The design decides
whether each of those is loud or silent.

Ask, for each input, what the pipeline does when it is unavailable, late,
partial or empty. Zero rows deserves its own question, because most pipelines
treat it as a successful run, and for a source that always has data it is almost
always an outage. A good answer says which failures stop the run, which wait and
for how long, and which proceed, and why proceeding is safe for the last group.

### Operability

Someone other than the author will run this at three in the morning. The design
decides whether they can.

Ask who owns the pipeline and who is alerted, how anyone knows it ran correctly
rather than only that it ran (freshness, row counts against expectation), how
one window is re-run by hand, and where the logs of a failed run are. A design
that is correct but cannot be rerun, observed or handed over has moved its risk
from the build to the first incident.

### Migration and rollback

A design that replaces an existing pipeline has to say how the two coexist, how
anyone will know the new one is right, and how to go back.

Ask whether the old and new pipelines run in parallel, for how long, and what
is compared between them; how readers are moved, and whether all at once or one
by one; and at which step the change stops being reversible. That step is
usually the one that drops the old table, deletes history, or lets the new
pipeline write data the old readers cannot read. Each rollout phase should have
its own way back, and the review should name the phase that has none.
Comparing the two outputs row by row is
[migration-data-reconciliation](../MIGRATION-DATA-RECONCILIATION/SKILL.md).

### Warehouse cost

Data designs spend money in ways that do not show until the bill: a full scan of
a table that grows every day, a transformation that rebuilds everything because
it cannot be incremental, a backfill of three years run at the speed of one day,
compute kept running between small batches.

Ask what each run reads and whether that grows with the table or stays with the
window, whether the layout lets the engine skip what a run does not need
(partitioning, clustering), what the first load and a full backfill cost, and
what the steady state costs per month in order of magnitude. The author does not
need a precise number; a design with no estimate at all has not checked whether
the approach is affordable. For finding the spend once it exists, see
[snowflake-cost-hotspots](../SNOWFLAKE-COST-HOTSPOTS/SKILL.md) or
[spark-job-tuning](../SPARK-JOB-TUNING/SKILL.md).

### Access to sensitive data

Personal and sensitive data spreads through copies: a raw layer readable by
everyone, a log line with a payload, a development environment loaded from
production, an export. The design decides how many copies there are and who can
read each.

Ask which inputs carry personal or sensitive fields, whether the design needs
them or only needs to join on them, who can read each layer, and whether any of
it reaches logs, test data or extracts. Ask how a deletion request reaches every
copy, including history tables and backups that were designed to keep
everything. Deciding column by column is
[sensitive-data-handling](../SENSITIVE-DATA-HANDLING/SKILL.md).

### What this review does not cover

If the design also exposes an API or a service, the parts about request handling,
API versioning and service scaling need a review of their own; this skill does
not cover them. Say which sections were left out, so the absence of findings
there is not read as approval.

## Turn silences into questions

Most of what the categories turn up is a silence, and a silence becomes a
question to the author, not a finding against them. The design may have an
answer that is not written down yet; asking costs a sentence, while asserting a
defect that turns out to be handled costs the review its credibility.

A useful question names a concrete scenario and can be answered in a sentence or
a change to the design. It carries the evidence that prompted it, so the author
does not have to reconstruct why it was asked.

```text
Weak:   "Have you considered late-arriving data?"
Better: "Orders can be refunded up to 30 days after they are placed (see the
         refunds section of the source spec). The design selects orders with
         created_at after the last run. How does a refund on a ten-day-old
         order reach fct_orders?"
```

Ask only questions whose answer would change the design or the rank of a risk.
A question the document already answers wastes the author's time and signals that
the document was not read; re-read the relevant section before keeping it.

Mark each question by when it needs an answer: **before building**, because the
answer changes the structure (the unit of work, the key, whether raw data is
kept), or **during implementation**, because it can be settled without
redesigning anything. The first group is short in a good review.

## Rank the risks

A flat list of thirty concerns gets none of them addressed. Ranking is what turns
the review into something the author can act on in the time they have.

Describe each risk as a scenario: what happens, to whom, and how anyone would
find out. Then judge it on four things:

- **Likelihood.** How often the triggering condition occurs. Retries and late
  records are routine; a source changing its primary key is rare.
- **Cost if it happens**, measured where it lands: a rerun, a restated report,
  wrong numbers in a decision already taken, a compliance breach.
- **Detectability.** A pipeline that fails loudly costs a rerun. One that
  publishes wrong numbers costs every decision made from them until someone
  notices, and unless the design added a check for it, nothing makes anyone
  notice. A silent failure ranks
  above a loud one of the same likelihood.
- **Reversibility.** Some decisions are cheap to change later: a schedule, a
  check, a cluster size. Others are one-way: dropping history, choosing the
  partitioning of a large table, publishing a schema other teams build on. The
  review is the last cheap moment for a one-way decision, so it ranks above a
  reversible risk of similar weight.

Rank with **High**, **Medium** and **Low**, and give the reason in a phrase: "High:
silent, routine, and the window is rewritten nightly so the loss is permanent".
A rank without a reason invites an argument about the rank instead of the risk.

For each risk, say what would reduce it, as an option rather than an
instruction. The author may know a constraint that rules it out, and a review
that prescribes the design it would have written is reviewing the wrong design.
Raise an alternative approach only when it removes a ranked risk; preference for
a different tool is not a risk.

## Check the review before sending it

Re-read the design once more with the review beside it, and for each question and
risk confirm two things: that the document does not already answer it, and that
it rests on a concrete scenario rather than a feeling that something looks
fragile. Remove what the document answers. Keep what you are unsure about, and
say what you could not confirm, because a real risk dropped at this stage is
never seen again.

Check the category table too. Every category ends in one of the four states, and
each **not applicable** has its reason.

## The report

```markdown
## Design review: <title of the design>

### What the design decides
<the restatement: inputs, outputs, unit of work, trigger, state, writes>

### Inputs
<what the review read, and what it could not get>

### Coverage by category
| Category | State | Note |
|----------|-------|------|
| Reruns and idempotency | covered / partly / silent / not applicable | |
| Late and out-of-order data | | |
| Backfill and history | | |
| Schema evolution | | |
| Data quality gates | | |
| Consistency for readers | | |
| Failure modes | | |
| Operability | | |
| Migration and rollback | | |
| Warehouse cost | | |
| Access to sensitive data | | |

### Questions for the author
Before building:
1. <question, with the evidence that prompted it>

During implementation:
1. <question>

### Ranked risks
| Rank | Risk (scenario) | Likelihood | Cost and detectability | Reversible later? | What would reduce it |
|------|-----------------|------------|------------------------|-------------------|----------------------|

### Not reviewed
- <sections or concerns outside this review, such as an API the design also exposes>
```

There is no verdict line. The review informs a decision; it does not make one.
If the user asks whether the design is ready, answer from the report: which
questions are still open before building, and which High risks have no
mitigation yet.
