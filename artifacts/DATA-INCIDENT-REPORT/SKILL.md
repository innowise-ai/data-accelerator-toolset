---
name: data-incident-report
description: Writing up a data incident once its cause is known - severity, which outputs are stale, incomplete or wrong and which are not, what consumers can use today, earlier incidents of the same kind, a local fix and one that removes the kind of failure, other tables with the same weakness, draft messages to the consumers and to the source owner, and an entry for the incident log. Use when the cause of a failed load or of wrong data has been found and people have to be told, or when asked for an incident report, a stakeholder update, a message to a source team or an incident log entry. Not for finding the cause.
---

# Writing up a data incident

When the cause of an incident is found, the engineer is done with the
interesting part and everybody else is still waiting. The people who read the
data do not know which numbers they can use this morning. The team that sent the
bad file does not know that anything is wrong. Whoever is on call next time will
search for this failure and find a chat thread. This skill produces what those
three readers need: a short record, two messages, and a log entry.

It starts from a finished diagnosis and does not repeat one:

- an Airflow run that failed, hung or never started:
  [airflow-run-failure-diagnosis](../AIRFLOW-RUN-FAILURE-DIAGNOSIS/SKILL.md);
- a dbt build that failed:
  [dbt-build-failure-diagnosis](../DBT-BUILD-FAILURE-DIAGNOSIS/SKILL.md);
- a run that succeeded and produced wrong data:
  [data-incident-tracing](../DATA-INCIDENT-TRACING/SKILL.md);
- any other failure: [error-diagnosis](../ERROR-DIAGNOSIS/SKILL.md).

Take the cause, the evidence, the impact and the "still unproven" list from its
report. If the impact names exposed personal data, start with
[that](#if-personal-data-was-exposed). If the cause is only suspected, go back to
the diagnosis for it, but do not make consumers wait: what is affected can be established without knowing why. Draft
their message from the impact alone and say that the cause is under
investigation. A guessed cause that turns out wrong costs a second message and
some trust.

A complete worked example, from the record to the log entry, is in
[references/example.md](references/example.md). Read it before writing the first
report in a project.

## If personal data was exposed

An exposure means that personal data reached people or places that should not have
it. It comes before everything else in this skill, however small the data problem
behind it is, because legal deadlines may already be running and a well-meant
message can make it worse. Report it to the engineer first, with what was exposed,
where, since when and who could read it, described by column names and counts.
Ask them to bring in the project's privacy or security contact before any message
is drafted. That contact decides who is told, what the messages may say and what
goes into the log. Grade the incident High until they grade it. If the diagnosis
does not say whether personal data was exposed, list that as not checked.

## What this skill changes

By default, nothing. It reads the diagnosis, the code, the run history, the
incident log and, with read-only queries, how fresh the affected tables are. The
result is Markdown in the conversation.

The affected tables are usually in production, and a `SELECT` there can still
cost real money. The rule is the one in
[data-incident-tracing](../DATA-INCIDENT-TRACING/SKILL.md#read-only-until-proven-otherwise):
say which environment you are about to query, get confirmation before the first
query, use a read-only connection, and filter on a time window, on the column the
table is partitioned or clustered by if it has one.

It never sends a message, also when a mail or chat tool is connected. A message
to consumers is a commitment made in the engineer's name, and one to a source
owner may cross a company or contract boundary, so the engineer sends both.

The one write is the log entry, and later its update when the incident closes.
Show the exact text and where it goes, and write it only after the engineer says
yes to that text. Approval of the report is not approval of the entry. Saving
the report itself as a file is a write too, and is asked for in the same way.

Applying a fix, re-running a job and correcting data are separate decisions. The
report proposes them.

## Status first

Open with four facts. Many readers stop there, and those who go on need them to
judge the rest.

**Severity.** Use the project's own scale. If there is none, grade by what
happens to the people who use the data, not by how bad the error looked:

| Severity | When |
|---|---|
| High | Wrong numbers are published, personal data was exposed, or a deadline that depends on the data (a financial close, a regulatory filing, a customer delivery) will be missed |
| Medium | Outputs are stale, or incomplete in a way readers can see, and people can work with the previous state for now |
| Low | It will be fixed before anyone uses the affected output |

Wrong ranks above stale because nobody notices it. A dashboard that stopped on
Tuesday looks stopped. One that shows a tenth of the revenue gets copied into a
slide.

**What is affected, and since when.** Name the outputs people open, meaning
tables, dashboards and extracts, not the task that failed. Give each one a state
and the business dates it applies to:

- **Stale**: nothing new arrived. It is good up to the last complete date.
- **Incomplete**: some rows of a date are missing, because the load stopped
  halfway or one of several sources did not arrive. If nothing on the report
  shows that the day is partial, readers take it for a low number, so grade it
  as wrong.
- **Wrong**: the values themselves are not right.

The newest date in the table does not answer this, because one row is enough to
move it. For stale and incomplete outputs, count the recent dates per source or
partition and compare them with earlier days:

```sql
select
    <business_date>,
    <source>,
    count(*)         as row_count,
    max(<loaded_at>) as last_loaded
from <schema>.<table>
where <business_date> >= <a date well before the incident>
group by <business_date>, <source>
order by <business_date>, <source>;
```

The last good date is the last one on which every source is present with a usual
number of rows. A source that stopped has no row at all for the later dates, so
look for gaps and not only for low counts.

For wrong outputs the counts look normal. Take the range from what the bad runs
wrote, which depends on how the output is built. A load that replaces one date at
a time spoils the dates it was run for. A table rebuilt in full on each run, such
as dbt's `table` materialization, may be wrong for **every** date after a single
bad run, and a merge that restates old keys is wrong wherever it touched them. So
establish how the output is written, and which business dates the bad runs wrote,
before calling any date good.

The schedule and the run status do not answer the question either. A run that
failed halfway may have refreshed some outputs and left others, and a report that
joins the two is inconsistent even though each table is fine by itself. Check
each output, and report such a mix as wrong rather than stale. To find the
readers beyond the project's own code, use the places listed in
[schema-evolution-planning](../SCHEMA-EVOLUTION-PLANNING/SKILL.md#first-find-the-readers).

**What is not affected.** Without this line every reader has to assume the
worst: they stop using data that is fine, or each writes to ask about their own
report. Name the neighbouring outputs people will worry about, and the period up
to which the affected ones are still good. Each needs a reason, such as "does
not read the settlements table" or "the bad runs wrote only 10 and 11 March".
What nobody has checked goes under "not checked yet", here and in the message to
the consumers, because a wrong all-clear does more harm than none.

**The next step, with an owner and a time.** "We are working on it" gives the
reader nothing to plan with. Write times with the time zone. Every time is a
promise in the engineer's name, so it comes from the engineer. Until they have
agreed to a time for the fix, write "not known yet" instead of an estimate.
Propose a time for the next update, mark it as proposed, and ask them to confirm
it.

## Seen before

Search the incident log before proposing anything. An earlier entry may hold a
fix that took someone a day to work out, and a repeat changes what to recommend:
the second time, a local fix alone has already been shown not to be enough.

The log can be anywhere, so find it before asking. Look in the project's agent
instructions, README and runbooks for a pointer, then for files that look like
one:

```bash
git ls-files | grep -iE 'incident|post-?mortem|outage'
git grep -liE 'incident (log|report)|post-?mortem' -- '*.md'
```

It is just as often a wiki page, a tracker label or a channel. If the repository
does not say, ask the engineer. If there is none, say so in the report, skip this
search, and settle the place when you reach [the log entry](#the-log-entry).

Search by the kind of failure and not by the table's name, since the last time
it was probably another table. For a renamed column, look for "rename", "schema",
"column not found" and the name of the source, and read the cause of each hit.
Report each match with its date, the fix that was applied, and whether the
permanent fix proposed then was ever done. "No earlier entry found" is a result
too, with the terms that were searched.

A known fix is a lead and not an instruction. Check that the cause is the same
before proposing it again.

## What consumers can do today

A workaround is something a consumer can do now, before any fix: use the data up
to a date, read the number from the source system's own report, wait with one
page of the deck. Keep it apart from the fixes. When the two are mixed, a
temporary measure passes for a solution and the real one is never scheduled, or
consumers read a plan for the pipeline as something that already helps them.
"Ask the source for a new file and re-run" is a step for the team, not a
workaround.

Say when the workaround stops being valid. Be careful with corrections done by
hand, such as "multiply by 100 until it is fixed": the day the table is
repaired, every sheet with that formula is wrong again. If nothing useful can be
done, say so plainly.

## Two fixes

Offer two, because they answer different questions:

- **The local fix** gets correct data out again: the smallest change that
  handles this case, plus the re-run or correction for the affected dates.
- **The fix for the kind of failure** makes the next occurrence harmless or
  visible at once, whichever table it hits: a structural check before loading, a
  comparison of each delivery with recent ones, an agreement with the source on
  how changes are announced.
  [data-quality-controls](../DATA-QUALITY-CONTROLS/SKILL.md) covers building the
  structural check.

Match the check to the weakness. A structural check sees a renamed or missing
column and not a changed unit. A control total, where the source declares the row
count or sum of a file and the load compares it with what it read, sees lost or
cut-off rows, but when the source changes the unit, the declared sum changes with
the rows and still matches. A changed unit shows only against something outside
the file, such as the totals of recent days. Those have to be in the same unit as
the new delivery, or the check starts by blocking correct files.

For each, state what changes, what consumers will notice, what it does not
solve, and the effort. Mark the effort as an estimate for the engineer to
correct, since it depends on review, release windows and access that the code
does not show.

Then recommend. Usually that is the local fix now and the other one with an owner
and a date. If the log shows that this kind of failure has happened before, say
that the second fix is overdue and that the local one only restores service. When
the class check below finds nothing else exposed, the local fix alone may be
right, and saying so is a valid recommendation.

Before suggesting a re-run, check that it is safe to run twice for the same
dates; [idempotent-write-design](../IDEMPOTENT-WRITE-DESIGN/SKILL.md) explains
how. Correcting more than a run or two of history is
[backfill-planning](../BACKFILL-PLANNING/SKILL.md).

## The class check

The incident showed one table failing. The weakness behind it is usually in
several, and the others have been lucky so far. For the next person on call, this
is the most useful part of the record: it tells them where the same thing will
happen and which alarms they can rule out.

Describe the weakness as a property of the code, without the table's name.
"`status_code` was renamed in orders" matches one table. "The staging step reads
source columns by name and nothing compares the columns with an expected list"
can be searched for. Then go through every table loaded or built in the same way
and give each one a verdict:

| Verdict | What it needs |
|---|---|
| Already hit | The same symptom in its data now. It belongs in this incident, and the status has to be corrected |
| Exposed | Has the weakness, and nothing would stop or report it |
| Safe | The mechanism that protects it, by name, and why it would catch this weakness and not only a similar one |
| Not checked | Why: no access, another team's repository |

Look for "already hit" first. The incident came to light where the failure was
loud, and the same cause elsewhere may have passed silently, for example as a
column full of nulls. "Safe" without a mechanism only means that it has not
happened yet, so it counts as exposed. A search of the code gives the candidates;
read each one before giving a verdict.

## Two message drafts

The two readers need different things, so one text sent to both serves neither.
Mark both as drafts, and name recipients by role unless the project documents who
they are. Match the language and tone of earlier messages if there are any.

**To the consumers.** They want to know whether they can use their report. Put
that in the subject, and leave out task names, stack traces and the name of
whoever made the mistake.

```text
DRAFT - not sent
To: <the consumers of the affected outputs>
Subject: <output>: <stale since / incomplete for / wrong for> <dates>

<What is wrong, in one sentence, in the terms the report uses.>

Affected: <outputs and dates; stale, incomplete or wrong>
Not affected: <outputs and dates they can keep using>
Not checked yet: <outputs they should not rely on until we confirm them>
Until it is fixed: <the workaround, or "there is no workaround">
Fix expected: <time and time zone, or "not known yet">
Next update: <time and time zone>, whether or not it is fixed by then.
```

Leave out the "Not checked yet" line only when nothing is on that list. A reader
who does not find their report in the message assumes that it is fine.

The time of the next update matters even more than the time of the fix, because
it is the one promise the team can always keep, and it stops the questions in
between. If wrong numbers were already published, ask readers to check what they
took from them in that period. A correction in the table does not reach a slide
or an export.

**To the source owner.** They want to know what they have to do. Describe what
arrived and not whose fault it is: the change may have been announced to someone
who did not pass it on, and an accusation gets a slower answer than a question.

```text
DRAFT - not sent
To: <the owner of the source>
Subject: <feed, date>: <what changed>

<What changed, from which delivery on, with one before and one after value.>
<What this stopped or broke on our side, in one sentence.>

We need:
1. <one request>, by <time and time zone>, because <what depends on it>
2. <one request>, by <date>
```

Number the requests and give each a time, because a message with one vague
request at the end gets no answer. Ask only for what the fix needs: a corrected
file, or confirmation that the change is permanent, and then how the next change
will be announced. Do not ask for the old format back if the chosen fix accepts
the new one.

If the cause is inside the team, there is no source owner. Leave the second
message out and say why.

The drafts must be true at the moment they are sent. "We have asked the provider"
belongs in the consumer message only if that message has gone out, so tell the
engineer which one to send first. A fix time is one the engineer agreed to, not
one that follows from the estimate in the report.

## The log entry

The log exists for the next search, so an entry has the same fields every time
and uses the words someone will search for, including the exact error text or
symptom. If the project has a log, follow its format and place, even where the
fields differ. If it has none, offer these fields and agree the place with the
engineer: one file in the repository that owns the pipeline is enough, and it is
versioned with the code it describes. Record the agreed place where the team and
its agents will find it, such as the README or the agent instructions, with the
same approval as any other write.

```yaml
- date: <when it started>
  found: <when it was noticed>
  title: >-
    <what happened, in one line>
  severity: <as reported>
  tables: [<affected outputs>]
  symptom: >-
    <exact error text, or what looked wrong>
  cause: >-
    <the proven cause, or "suspected: ...">
  workaround: >-
    <what consumers were told to use>
  fix: >-
    <"proposed: ..." until it is done, then what was actually done>
  class_check: >-
    <exposed: ...; safe: ... because ...; not checked: ...>
  status: open
  resolved:
```

The free-text fields are block scalars (`>-`) because error messages are full of
colons, and one unquoted `Error: ...` makes the whole log unreadable to a parser.
Parse the file after adding an entry.

If [data-incident-tracing](../DATA-INCIDENT-TRACING/SKILL.md) left an
investigation document, link it from the entry. That document records how the
cause was found; the entry records what to know next time.

An entry that stays "open, fix proposed" misleads whoever finds it later. When
the engineer reports the incident as fixed, check that the affected outputs are
complete and correct again, and go through the "not checked yet" list as well: an
output nobody looked at can still be wrong while the log says resolved. If one
cannot be checked, the entry stays open and names it with an owner. Then propose
the update: what was really done, the date
resolved, and where the fix for the kind of failure is tracked if it is not done
yet. Draft the closing message to the consumers at the same time, including which
published numbers changed.

## What never goes into any of them

The report, the messages and the log are copied and forwarded, and they outlive
the incident. Show the change with column names, formats, counts and invented
values, never with real customer rows, and remove credentials and hosts from
error text. See
[sensitive-data-handling](../SENSITIVE-DATA-HANDLING/SKILL.md#where-it-must-never-arrive).
A message that leaves the company also leaves out internal system names.

## What to report

One Markdown document, in this order: exposed personal data if there is any,
status, cause in two or three sentences with a link to the diagnosis, seen before, what consumers can do today, the two
fixes with the recommendation, the class check, the two drafts, and the proposed
log entry. If the project uses a page or a template for incidents, use that
instead.

End with what the engineer has to decide: the severity, the fix and its time, the
time of the next update, who receives the drafts and in which order, and whether to write the log entry. List
separately what is still unproven or was not checked.
