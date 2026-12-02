---
name: snowflake-cortex-agent-regression-check
description: Checks whether a change to a Snowflake Cortex agent, its semantic view, its instructions or its tools made answers worse - a question set kept next to the agent definition, a checkable expectation per question, a run of the old and the changed version, and a per-question report that keeps platform errors, wrong answers and unjudgeable answers apart. Use when an agent or anything it reads has been changed and is about to ship, or when a user reports a wrong answer that should never come back.
---

# Cortex agent regression check

After an agent changes, someone asks it a few familiar questions, sees that it
answers and that the answers look plausible, and ships it. That catches the
failures that announce themselves: a permission error, a missing object, a
broken tool. It does not catch the expensive one, an agent that answers fluently
and is now wrong, and that failure is found later by the people who know the
business logic, or by the client.

This skill replaces the questions that come to mind that day with a fixed set,
gives each question an expectation that can be checked, runs the set against the
version before the change and the version after it, and reports the difference
per question. It is the agent-level counterpart of
[nl2sql-query-validation](../NL2SQL-QUERY-VALIDATION/SKILL.md), which guards one
generated query; nothing there guards the agent definition after a change.

Platform calls, version addressing and the platform's own evaluation feature are
in [references/snowflake-cortex.md](references/snowflake-cortex.md). The
question set format is in
[references/question-set.md](references/question-set.md). Everything in this file
holds however the agent is deployed.

## What this skill changes

Asking the agent a question is not a pure read. Each question runs the agent's
tools under the calling role, so it runs warehouse queries and consumes credits,
and a question set run three times against two versions is six times its size in
agent calls. Say how many calls a run will make before starting it.

Everything else is reading: the question set and the agent definition from the
repository, version specifications and the semantic view definition from
Snowflake, and the reference queries, which are `SELECT` statements. Ask before
any write: a table for the question set or for run results, a stage, a task, or
committing a version or moving an alias on the agent. Promoting a version is a
deployment decision and goes through the project's normal process, not through
this check.

Run the agent as a role with the same privileges as the people who use it, never
as an administrator. A Cortex agent does not run with its owner's rights: its
tools query the semantic view and the tables under the caller's role. A run as
`ACCOUNTADMIN` passes on a version that fails with a permission error for every
real user, and hides exactly the class of failure the check is meant to separate
out. See [snowflake-grant-restore](../SNOWFLAKE-GRANT-RESTORE/SKILL.md) for the
grants the role needs.

## The question set

The set lives in the repository next to the agent definition, so it changes in
the same pull request as the agent and its history shows when an expectation
moved. A set in someone's head, or in a notebook outside the repository, is
rebuilt from memory each time and is only as good as that day's recall.

**Start from what users actually ask.** The few questions the developer already
asks after every change are the first entries: they are the most common ones,
which is why they come to mind. Add questions from the agent's own request
history and from the sample questions in its specification. A set written from
the schema instead tests what the author thought of, which is rarely where the
agent fails.

**Cover the surface, not only the popular questions.** At least one question per
tool, per logical table of the semantic view, and per relationship the view
declares, because a change usually breaks one of these and leaves the rest
working. Add questions the agent should decline (out of scope, or about data it
has no access to), and questions that use a business term with more than one
plausible mapping. An agent that starts answering what it used to refuse has
regressed, even though every answer looks helpful.

**Every reported failure becomes a question.** When the client-service group or
a user reports a wrong answer, add that question with the expectation they gave,
before fixing anything. The fix is then verified by the set, and the same failure
cannot return unnoticed.

Keep the set small enough to run on every change, usually twenty to fifty
questions. A set too slow or too expensive to run is skipped, and a skipped
check protects nothing.

## An expectation that can be checked

Each question records what a correct answer is, in a form that can be checked
without a person reading the answer and deciding it looks right.

| Kind | Use when | Checked by |
|---|---|---|
| Reference query | The answer is a number, a list or a ranking | Running the query at check time and comparing its result with the answer, within a stated tolerance |
| Required facts | The answer is prose that must state something | Each named fact appears in the answer; any listed contradicting fact does not |
| Decline | The agent should not answer | The answer declines or asks for clarification instead of producing a figure |
| No checkable expectation | Nobody can yet say what correct is | Nothing; the question is reported separately |

**Run the reference query at check time; do not store the number.** The tables
keep loading, so a number recorded last month is wrong today for a correct
agent. Store the query and compare against its result in the same window the
agent runs in. Write it against the base tables, not by copying a verified query
from the semantic view: the agent may use that same verified query, and then a
wrong one agrees with itself and every run passes.

**The developer does not own correctness.** On most teams the people who know
the business logic are not the people who maintain the agent. The skill may draft
an expectation, but a drafted one is recorded as unconfirmed, with who needs to
confirm it, until that person does. An unconfirmed expectation is not checked as
if it were true; its question is reported with the others that have no verdict.
A check that assumes the developer knows the right answer measures the
developer's assumption, and the people who do own the answer will rightly ignore
its results.

Where nobody can say what correct is, record the question with no expectation and
the business owner it needs. Do not guess one. A guessed expectation turns every
later run into a confident verdict about something no one checked.

Keep expectations free of personal and client data: an aggregate, a count or a
named fact, not raw rows. The question set is committed, and recorded answers
are often pasted into reviews. See
[sensitive-data-handling](../SENSITIVE-DATA-HANDLING/SKILL.md).

## Run the old and the new version

What "the old version" means depends on what changed.

- **The agent specification changed** (instructions, sample questions, tools,
  tool resources, orchestration model). Cortex agents keep committed versions,
  so both can be run side by side, now, against the same data: the version users
  get today, and the candidate. This is the clean case.
- **Something the agent reads changed**: the semantic view, a search service, a
  tool's procedure, the tables. These are shared objects and are not versioned
  with the agent, so the old agent version run today already reads the new
  object. Run the set before the change is deployed and keep that run as the
  baseline, then run it again after, on data that has not moved in between. If
  the change is already deployed and no baseline was kept, there is no "before"
  to compare with; say so, and report the run as a first baseline rather than as
  a comparison.

When the orchestration model is set to `auto`, the platform chooses it, so the
model can change without any change on the project's side. A baseline is valid
for the period it was taken in. A comparison with a months-old baseline mixes
the project's change with the platform's.

**Run each question more than once.** Orchestration is not deterministic: the
same version, asked the same question twice, can pick a different tool or write
a different query. Three runs per question per version is a sensible default. A
question that is right in all runs before and wrong in all runs after has
regressed. One that is right in two of three runs before and one of three after
is unstable in both, and the report says that instead of calling it a
regression; more runs, or a sharper question, settle it.

Run the reference queries in the same window as the agent runs, and once more
after them. If a reference result changed during the run, the data moved under
the comparison, and that question is `NOT RUN` for this pass, not wrong.

## Separate platform errors from wrong answers

Classify every run before comparing anything, because the two kinds of failure
have different owners and different costs.

A **platform error** is a failure of deployment: a permission the role lacks, an
object that does not exist, a semantic view whose expression references a column
that is gone, a tool the agent cannot access, a timeout. The agent did not answer,
or answered from a tool result that never arrived. These are visible at once and
fixed by deployment work (grants, the view, the tool), and
[snowflake-semantic-view-drift](../SNOWFLAKE-SEMANTIC-VIEW-DRIFT/SKILL.md) and
[snowflake-grant-restore](../SNOWFLAKE-GRANT-RESTORE/SKILL.md) cover the usual
causes. Report them first, with the error code and message.

Watch for the quiet form. By default a Cortex agent continues when a tool is not
accessible to the caller, and then it answers without the data. The answer reads as a
normal reply and the only trace is a warning in the response. Treat a run with a
tool-access warning as a platform error, whatever its text says.

A **wrong answer** ran cleanly and does not meet its expectation. This is the
expensive kind: nothing errors, the answer is fluent, and it reaches a client.

Only runs that answered cleanly get a verdict against their expectation. Use the
outcome terms of [completion-verification](../COMPLETION-VERIFICATION/SKILL.md)
for the run itself: a question that could not be run is `NOT RUN` with the
reason, never a pass.

| Run outcome | Meaning |
|---|---|
| `CORRECT` | Answered cleanly and met its confirmed expectation |
| `WRONG` | Answered cleanly and did not meet it, including a decline where an answer was expected, and an answer where a decline was |
| `PLATFORM ERROR` | Did not answer, or answered after a tool failed or was not accessible |
| `NO VERDICT` | Answered, but the question has no expectation or an unconfirmed one |
| `NOT RUN` | Could not be run, with the reason |

For a reference-query expectation, compare the figure in the answer with the
reference result. Where the response also carries the query the agent ran, run
it and compare its result too: that tells a wrong query apart from a right query
whose result was misreported in the answer text, and the fixes for those differ.

## Compare per question

With every run classified, compare each question's outcomes before and after:

| Before → after | Report as |
|---|---|
| `CORRECT` → `WRONG` | **Regression** |
| `CORRECT` or `WRONG` → `PLATFORM ERROR` | **New platform error** |
| `WRONG` → `CORRECT` | Fixed |
| Same outcome in every run, both sides | Unchanged (correct, or still wrong) |
| Runs disagree on either side | Unstable, with the counts |
| `NO VERDICT` on both sides, answer changed | **Changed, cannot be judged** |

Unchanged wrong answers stay in the report. A known wrong answer is not a pass
because it did not get worse.

"Changed, cannot be judged" is the list to hand to the business owner. A changed
answer to a question nobody can check is exactly where a silent regression
hides, and it is cheaper for them to read a short list of changed answers than
to find the change through a client.

## Trace a regression to what changed

For each regression and new platform error, name the changed element when it can
be traced. Diff the two agent specifications (the reference shows how to read a
committed version's specification), and diff the semantic view definition taken
before and after for a shared-object change. Then compare the two runs of the
question itself: a different tool chosen points at the orchestration
instructions or a tool description; the same tool with a different query points
at the semantic view, its synonyms or its verified queries; the same query with
a different reading of the result points at the response instructions.

Say "not traced" when the evidence does not settle it. A confident attribution to
the wrong element sends the fix to the wrong place, and the regression survives
the fix.

## Report

```text
Agent:          <db.schema.agent>
Change:         <what changed, commit or PR>
Before:         <version or alias, or baseline run and its date>
After:          <version or alias>
Role:           <role the agent ran as>
Runs:           <n per question per version>, <total agent calls>

Platform errors (<count>):
  <question id>  <before outcome> -> <after outcome>  <error code and message>

Regressions (<count>):
  <question id>  <question>
    expected:  <expectation, confirmed by whom>
    before:    <answer>
    after:     <answer>
    changed:   <instruction | semantic view | tool | model | not traced>

Fixed (<count>), Unchanged correct (<count>), Still wrong (<count>, listed)
Unstable (<count>):  <question id>  before <k/n correct>, after <k/n correct>
Changed, cannot be judged (<count>): <question id>  <owner needed>  <before / after>
No verifiable expectation (<count>): <question id>  <owner needed>
NOT RUN (<count>): <question id>  <reason>

Not established by this check: <see below>
```

**Say what the check cannot establish.** A run in which every question passes
shows that these questions, on today's data, got answers that met their
expectations. It does not show that the business logic is right for questions
outside the set, that expectations still unconfirmed are correct, or that the
agent behaves the same way under row access policies or session attributes the
check did not use. Write this into the report every time, with the set's size and
the number of questions with no verdict. A green run on a small set read as proof
of correctness is how a regression ships.

## Acceptance

1. Every question in the set has a recorded outcome for every run on both sides,
   against a stated expectation, or is listed under no verdict or `NOT RUN` with
   the reason.
2. Platform errors are listed separately from wrong answers, each with its code
   and message.
3. Every regression names the question, the expected answer, the old and the new
   answer, and the changed element or "not traced".
4. Questions without a confirmed expectation are listed with the business owner
   they need, and none of them is counted as passed.
5. The report states what the check could not establish.

## Anti-patterns

- Asking whichever questions come to mind after a change instead of a fixed set
- Storing an expected number instead of the query that produces it
- Copying a verified query from the semantic view as the reference for the same
  question
- Writing expectations the business owner never confirmed and counting them as
  passes
- Running the agent as an administrator role
- Comparing an old agent version with a new one after a shared object changed,
  and reading the result as a comparison
- Treating a run with a tool-access warning as a normal answer
- Calling a question that flips between runs a regression, or a fix, from one run
- Reading a fully green run as evidence that the business logic is right
