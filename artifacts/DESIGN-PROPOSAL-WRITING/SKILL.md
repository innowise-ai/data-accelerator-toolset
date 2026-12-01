---
name: design-proposal-writing
description: Writing a design proposal (an RFC) before a technical decision is made - the problem stated with evidence, goals and non-goals as separate sections, options that always include doing nothing, each with its cost, risk and reversibility, a recommendation tied to the goals, a rollout with a rollback for every phase and the point after which there is no going back, and the open questions that block the decision. Use when a change has more than one reasonable approach, is expensive to reverse or reaches people outside the team, and needs agreement before work starts, such as choosing an incremental strategy, moving an ingestion to CDC or replacing an orchestrator.
---

# Writing a design proposal

A design proposal exists to get a decision made by people who were not inside
the author's head. Decisions taken in a call or a chat thread work until someone
asks, six months later, why the pipeline is built this way and what else was
considered; nobody remembers, the rejected option is proposed again, and the
argument runs a second time. A proposal makes the options comparable on paper,
makes the author look honestly at the cost of doing nothing, and puts the design
in front of reviewers while changing it costs an edit rather than a rewrite.

A good proposal is one a reviewer can disagree with sentence by sentence. "We
should modernise ingestion" cannot be disagreed with; "moving `orders` to
log-based CDC removes the deletes the nightly batch misses, at the cost of a
replication slot on the production database and a Kafka cluster to run" can.

## Where it sits

- **Before it**: [requirements-brainstorming](../REQUIREMENTS-BRAINSTORMING/SKILL.md).
  A proposal compares ways of solving an agreed problem. When the goal, the
  constraints or the scope are still open, the options get argued against
  different unstated problems and the review never converges. Settle those
  first; the proposal can then state them in its own sections.
- **After it, the plan**: [implementation-planning](../IMPLEMENTATION-PLANNING/SKILL.md).
  The proposal decides *which* approach and how it is phased and rolled back;
  the plan turns the accepted approach into ordered steps with done criteria.
  Rollout phases in a proposal are deliberately coarser than plan steps.
- **After it, the record**: [project-documentation](../PROJECT-DOCUMENTATION/SKILL.md).
  A decision record states what was decided, after the fact, and stays true
  as the code changes. The proposal argues for a decision before it is made
  and is frozen once it is decided. The accepted proposal is the raw material
  for the record, not a substitute for it.
- **Reviewing it**: [design-review](../DESIGN-REVIEW/SKILL.md). Reviewing a
  proposal someone else wrote is a different job, and its output is questions
  and ranked risks, not a rewrite. This skill is for the author; that one
  reviews what this one writes.

When an option needs depth that a neighbour already has, link to it instead of
re-deriving it in the proposal: the incremental strategies and their failure
modes in [dbt-incremental-strategy](../DBT-INCREMENTAL-STRATEGY/SKILL.md),
writes that survive a rerun in
[idempotent-write-design](../IDEMPOTENT-WRITE-DESIGN/SKILL.md), a schema change
to a shared table in
[schema-evolution-planning](../SCHEMA-EVOLUTION-PLANNING/SKILL.md), rewriting
history in [backfill-planning](../BACKFILL-PLANNING/SKILL.md), and proving that
a migrated table matches the old one in
[migration-data-reconciliation](../MIGRATION-DATA-RECONCILIATION/SKILL.md).

## Is a proposal worth writing

A proposal costs the author a day and each reviewer an hour. It pays for itself
when getting the decision wrong costs more than that:

- **The change is expensive to reverse.** A storage format, an orchestrator, an
  ingestion method, a key or partitioning scheme that every downstream model
  depends on. Once data has been written the new way and readers depend on it,
  undoing the choice is a migration of its own.
- **It reaches people outside the team.** Readers of a shared table, the team
  that owns the source database, the platform team that will run the new
  service. They need to agree before the work starts, not discover it after.
- **There is more than one reasonable approach**, and the trade-offs between
  them are real enough that two competent engineers would choose differently.

A change with one obvious approach that can be undone in a day does not need a
proposal: do it, and explain the choice in the pull request. Switching one dbt
model from a full refresh to an incremental merge is usually that, because a
`--full-refresh` puts it back. The same switch for forty models read by finance
reports, with a backfill and a change to what late-arriving rows do, is a
proposal.

Before drafting, find out who decides and by when. A proposal with no named
decider collects comments indefinitely; ask the user if it is not known.

## Gather the evidence first

The problem section is only as strong as its numbers, and most of them are a
query away: run durations from the orchestrator's history, rows and bytes per
run, warehouse credits or slot hours spent on the job, how often it failed and
why, how late the data was against what its readers expect. Read the code the
proposal would change, and find who reads its output, because the readers decide
what a rollout can break.

Mark every figure you could not measure as an estimate and give its basis
("about 2 TB, from the partition sizes of the last 30 days, extrapolated").
Never invent a number to make a section look complete. An honest "unknown,
measured during phase 1" is useful; a plausible guess written as fact is cited
in the decision and becomes the premise nobody checks.

## The sections, and why each one is there

The order below is the order a reader needs, not the order the author thinks
of things. Use the project's existing proposal or RFC format when it has one;
the reasons below apply to any of them.

### Summary

Three to five sentences: the decision being asked for, the recommended option,
the main cost, who decides and by when. Most readers read only this, and the
decider needs to know what they are being asked before reading why. Write it
last.

### Problem

What is wrong now, for whom, and with what evidence, written without mentioning
the recommended solution. If the reviewers do not agree on the problem they will
argue about options forever, each judging them against a different problem.
Keeping the solution out of this section is also a test of the author: a
problem that can only be described in terms of its fix ("we lack CDC") is
usually a solution looking for a problem.

```text
Weak:   The orders pipeline needs to move to CDC.
Better: The nightly extract of orders from the PostgreSQL source selects
        rows by updated_at, so a row deleted in the source never reaches the
        warehouse. Last month's reconciliation found 1,840 deleted orders
        still counted in revenue. The extract also reads 30 days of rows each
        night to catch late updates, and the source team has asked us to stop
        running a 25-minute query against the primary.
```

### Goals

The outcomes the decision must achieve, each one specific enough to check
afterwards: deleted orders reach the warehouse within an hour; the nightly
model finishes before 06:00 at three times today's volume; no job reads from
the source primary. The goals are the criteria the options are compared on, so
a goal that cannot be checked cannot decide between options either.

### Non-goals

What a reader could reasonably expect this to address and it deliberately does
not: "other source tables stay on the batch extract", "sub-minute freshness is
not a goal", "the reporting models are not remodelled". Keep this a separate
section from the goals, not a line at the end of them. A non-goal is a decision
in its own right, and stating it does two jobs: it stops reviewers from widening
the scope in comments, and it stops an option being rejected for not doing
something it was never meant to do. List only plausible expectations; a
non-goal nobody would have assumed is padding.

### Options

At least two real options, and always **doing nothing** as well. Doing nothing
is the baseline every other option's cost is measured against: the proposal has
to say what happens if the problem is left alone for six months (the run time
crosses the SLA in March, the deleted orders keep inflating revenue), because
that consequence is what justifies spending anything. Sometimes it wins, when
the problem is real but smaller than any fix. Doing nothing can include the
cheap mitigation that buys time, such as a weekly full comparison that removes
deleted rows; say so, since it is often the honest competitor to a large
change.

For each option, say:

- how it works, in a paragraph a reviewer outside the team can follow;
- what it costs to build, to run (compute, licences, storage) and to operate
  (who is paged, what new system somebody has to understand);
- which goals it meets and which it misses;
- what could go wrong, and how likely that is;
- how reversible it is, and at what point it stops being reversible.

Describe each option as its best advocate would. A straw-man alternative is easy
to spot, and once a reviewer spots one they stop trusting the comparison,
including the parts that were fair. A table against the goals helps the reader
see the trade-off at once, but it does not replace the paragraphs: the cells
need the reasons behind them.

For the orders example:

| | Do nothing, plus a weekly delete sweep | Soft deletes in the source | Log-based CDC (Debezium, Kafka) |
|---|---|---|---|
| Deletes within an hour | No, within a week | Only if the extract runs hourly | Yes |
| No query on the source primary | No | No | Yes, reads the WAL |
| Build | Days | Depends on the source team's roadmap | Weeks |
| New things to run | None | None | A replication slot, a Kafka cluster and connectors |
| Reversible | Yes | Hard: the application now depends on the column | Yes, until the batch extract is removed |

### Recommendation

Which option, and why, argued from the goals rather than from preference. Say
what is being traded away (the CDC option adds a system to run and an on-call
duty) and what new evidence would change the recommendation ("if the source
team ships soft deletes this quarter, extending the batch extract is
cheaper"). Keep the recommendation separate from the decision: the author
recommends, and the named decider decides. Give the proposal a status, such as `Proposed`, `Accepted` or
`Rejected`, with the decider and the date, so a reader months later knows
whether they are reading an argument or an outcome.

### Rollout and rollback

The recommended option as phases, and for **each phase**: what changes, the
check that says it worked, how to roll it back, and how long a rollback takes.
One rollback plan for the whole change is not enough, because how hard it is to
undo changes as the rollout proceeds, and in data work it changes in one
direction. Before readers see the new data, rolling back is switching something
off. After readers have consumed it, or after the old path is gone and the data
it would need has aged out of the source, rolling back is a migration in the
other direction.

So name the **point of no return** explicitly: the phase after which a rollback
is no longer quick. Reviewers should spend their attention there, and the phase
before it should carry the strongest check.

For the CDC recommendation:

1. **CDC writes to a shadow table**; the batch extract still feeds readers.
   Rollback: stop the connector, and drop the replication slot as well. An
   unused logical replication slot keeps the source holding write-ahead log
   indefinitely and can fill the database's disk, unless
   `max_slot_wal_keep_size` caps it (PostgreSQL 13 and later), so the rollback
   is not finished until the slot is gone.
2. **Reconcile the shadow table with the batch table** for two weeks, including
   a month-end. Rollback: as phase 1.
3. **Move readers to the CDC table**; the batch extract keeps running.
   Rollback: point readers back, the same day.
4. **Remove the batch extract and its tables.** This is the point of no return:
   going back means rebuilding the batch pipeline and running a full extract
   against the primary, the load the source team asked to remove. That is why
   the reconciliation in phase 2 is the check that has to convince.

The same shape applies elsewhere. Replacing an orchestrator moves one group of
jobs at a time, and the rule is that a job is scheduled in exactly one
orchestrator at any moment; running it in both doubles every write that is not
idempotent. The point of no return is the old scheduler being switched off with
its metadata. Switching models to incremental keeps the full-refresh path
working until the incremental results have been compared over a period that
includes late-arriving data; the point of no return is when the full history
can no longer be rebuilt cheaply, because the source has been purged or a full
rebuild no longer fits the window.

### Open questions

Split them into **questions that block the decision**, which must be answered
before anyone decides, and **questions the decision can proceed on**, each with
the assumption being made and the phase that will answer it. Unsplit, a
proposal either stalls on questions that do not matter yet or gets decided on a
premise nobody checked. Give each blocking question an owner.

## Before sending it

Read it as the decider would, and check what usually goes wrong. The summary
should state the ask without the rest of the document. The problem section
should still read correctly with the recommended option deleted from the
proposal. Each goal should be checkable. Doing nothing should be there with its
consequence, and each other option should be one its advocate would recognise.
Every rollout phase should have its own rollback, and the point of no return
should be named. Each figure should be either measured or marked as an
estimate with its basis.

Keep it as short as the decision allows. A proposal of two or three pages gets
read; a long one gets skimmed, and the reviewer misses the sentence that
mattered. Detail that only matters to whoever builds it belongs in the plan.

## After the decision

Freeze the proposal: set its status and the decision, and stop editing the
argument. When the project keeps decision records, write one from it (problem
as context, the decision, its consequences, and the options as alternatives
considered) and link the two. When execution later shows the decision was
wrong, write a new proposal or record that supersedes it. Rewriting the old one
to match the new outcome destroys the reason it was kept.

The agent drafts; the user circulates the proposal and records the decision.
Do not mark a proposal `Accepted` on anyone's behalf.
