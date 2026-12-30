---
name: unused-table-retirement
description: Finding the tables, views and columns on a live warehouse or database that nobody reads, and retiring them without breaking a reader that only appears at quarter-end - what each engine's read history records and misses (Snowflake, BigQuery, Databricks, PostgreSQL), telling a use from a job's read, classifying backups, copies, samples and old versions, ranking by the storage a drop frees, and deprecating before dropping. Prepares the statements and leaves running them to the owner. Use when asked which tables are unused or safe to drop, to clean up backup, copy, temp or _old tables, or to cut the storage spent on data nobody reads.
---

# Retiring tables nobody reads

A warehouse collects objects that were useful once: a backup taken before a risky
fix, a `_v1` kept until the new version proved itself, a sample for one analysis,
a report whose reader changed teams. Each costs a little storage. The larger cost
is that everyone who has to understand the platform meets three tables that all
look like orders, and some of them pick the wrong one.

Nobody cleans them up, for a good reason. Dropping a table that something still
reads is worse than keeping a hundred that nothing does. The two classic failures
are a quarter-end job that was not in the last month's query history, and a drop
that was the first anyone heard of the plan. This skill is built around those
two: the evidence has to cover the business calendar, and every table goes
through a period in which reading it fails loudly but can be undone.

Neighbours:

- Finding the queries that cost money, rather than the objects nobody queries:
  [snowflake-cost-hotspots](../SNOWFLAKE-COST-HOTSPOTS/SKILL.md).
- Unused indexes on PostgreSQL and MySQL:
  [database-audit-report](../DATABASE-AUDIT-REPORT/SKILL.md).
- Dropping a column from a table that stays:
  [schema-evolution-planning](../SCHEMA-EVOLUTION-PLANNING/SKILL.md#roll-out-a-breaking-change-in-steps).
- Deciding which jobs of a legacy system are worth porting:
  [dbt-legacy-sql-migration](../DBT-LEGACY-SQL-MIGRATION/SKILL.md).
- What is unused inside a BI file: [power-bi-model-audit](../POWER-BI-MODEL-AUDIT/SKILL.md)
  and [tableau-workbook-audit](../TABLEAU-WORKBOOK-AUDIT/SKILL.md).

## What this skill changes

Nothing in the database. The agent reads metadata, query history and the
project's code, and writes a report and a file of statements. It does not rename,
revoke, tag, export or drop anything, even when a table is obviously a leftover.
The table's owner runs the statements, because the owner is the one who can know
about a reader that no history shows.

Messages to owners are drafts for the user to send. If the user asks the agent to
run one of the prepared statements, name the object and what the statement does
to its readers, and confirm that statement on its own: a yes to the deprecation
is not a yes to the drop.

A role that can read metadata and history and cannot alter anything is enough,
and it is the real boundary. The history sits behind grants of its own, listed
per engine in [references/usage-evidence.md](references/usage-evidence.md). Check
them first. A role without them often gets fewer rows rather than an error, and a
table whose readers are hidden looks exactly like a table without readers.

## Settle the window first

"Unused" means nothing without the period it was measured over. Ninety days is
the least that is worth looking at, and it is not enough to act on: it
contains at most one quarter-end and usually no year-end. The tables read only on
those days are the ones an auditor or the finance team asks for by name.

So collect two dates per engine before any list of tables:

- **How far back the history really goes.** Take the earliest record in it,
  not the documented retention. Counters get reset, logging gets switched on
  late, and a project moved between organisations starts from the day it moved.
- **Which business dates that covers**: the last month-end, quarter-end, fiscal
  year-end, and any yearly run the company has (an audit extract, a budget, a
  regulatory return). Ask for the fiscal calendar; year-end is not always
  December. The runs happen in the days or weeks after the date, so a window that
  opens in mid-January may have missed the close.

A date the history does not cover is a gap, and there are only two ways to fill
it: ask the owner, or keep the table deprecated until that date has passed. If
retention is shorter than a year, propose a scheduled copy of the history into a
table of its own now, so that the next review has the evidence this one lacks.

Write "no read recorded since 3 March" and never "never read". The second is a
claim about time before the history began.

## List what was read, and what the history misses

[references/usage-evidence.md](references/usage-evidence.md) has one query per
engine that lists every table with its last recorded read, together with what
that engine does not record. The size and the owner come with it where the engine
has them. BigQuery has no owner for a table, and the Databricks query returns no
size; the section for each says where to get the missing one. Read the section
before running the query. The gaps differ, and each one makes a table in use look
dead:

- readers that go around the engine: files read by path, bulk-read APIs,
  replication and change data capture, data shared with another account, a read
  replica with its own statistics;
- results served from a cache or an extract, where people use the data every day
  and the table is read once a week or not at all;
- views in the middle of a chain, which some engines do not log.

For every gap that applies, say in the report how it was closed (which other log
was checked, who was asked) or that it is still open.

History is not the only evidence. Search the project's repositories, the
orchestrator and the BI tool's data sources for the table's name, and list the
views and foreign keys that depend on it. Code that names a table proves that a
reader exists even when it has not run inside the window. A name absent from the
code proves little, since names are also built at run time.

## A read by a job is not a use

The opposite mistake is just as common: the history shows reads every night, so
the table looks busy. Sort the readers before believing them.

- **The table's own upkeep.** A `MERGE` reads its target, and a deduplication
  step reads the table it writes. Data tests, freshness checks, profilers, catalog
  crawlers and backups read everything on a schedule. In a well-tested dbt
  project every table is read daily, by its own tests.
- **Another job.** Follow what that job writes, and who reads that, until the
  chain reaches a person or an external system. A table read only by a job
  whose output nobody reads is unused too, and so is the job. This is
  usually the better find: it saves the compute of every run as well as the
  storage.
- **A BI extract or a scheduled report.** The refresh is a read; whether anyone
  opens the result is in the BI tool's own usage log. A report that refreshes
  daily and was last opened in spring is a stale report.
- **A person, or a system outside the platform.** This is a use. One is enough.

Retire a dead chain from its end backwards. Stop the last job and deprecate the
table it writes in the same change, then move to that job's input, which has now
lost its reader. From the other end, each step breaks a job that is still running.

## Unread on purpose

Some tables are right to have no readers. Take these off the list before anyone
sees it, or the list loses the owners' trust on the first line:

- audit logs, legal holds and records kept for a retention period;
- a backup that a recovery plan names, and the raw landing data from which
  everything else can be rebuilt;
- a table created recently, whose readers are not live yet;
- the empty branch of something that does run, such as an error or quarantine
  table that is empty because nothing has failed.

## Classify each candidate

The purpose of a table decides what has to be checked before it goes. Names are
where the guess starts (`_bak`, `_copy`, `_v1`, `_old`, `tmp_`, a date suffix),
but a name records what someone intended on the day. The table called
`orders_old` may be the one the invoicing job still reads. Confirm the purpose
from who created it and when, whether it is still written to, and how its rows
compare with the table it resembles.

| Purpose | Usual action | Check before proposing it |
|---|---|---|
| Backup | Drop | The change it protected against was accepted. Whether it holds rows the original has since lost |
| Copy | Drop | It is still a copy. Compare keys and totals both ways; a copy someone corrected by hand is now a source |
| Sample, test table | Drop | It can be made again, and no test suite or notebook names it |
| Temporary fix | Drop | The fix reached the real table, and no job still joins to this one |
| Old version | Deprecate, then drop | Who still reads it, and what stops them moving to the new version |
| Stale report | Deprecate, then drop | Whether its job still runs. Stopping the job is part of the retirement |
| Snapshot of a date | Archive | Whether it can be reproduced from history. If not, it may be the only record of what was reported that day |
| Closed period, retired source | Archive | How long it has to be kept, and who decides that |

The action says where the table ends up. Every row, "drop" included, goes through
the deprecation below. The difference is how long the deprecation lasts and
whether an archive comes before the end.

A backup or a copy of a table with personal data deserves to move up the list
whatever its size. An erasure request that was carried out on the original was
probably not carried out there. An archive inherits the same duty, so agree how
rows will be erased from it, or leave those columns out;
[sensitive-data-handling](../SENSITIVE-DATA-HANDLING/SKILL.md) covers how to
classify them.

## Rank by what dropping it frees

Put the storage beside each candidate, so the owner's time goes to the few tables
that matter. The size a catalog shows is often not what a drop gives back:

- a clone shares its storage with the original, so dropping either one may free
  almost nothing;
- time-travel and fail-safe copies are part of the bill, and can outweigh the
  current data of a table that is rewritten daily. They also go on being billed
  for some days after the drop;
- dropping an external table removes the definition and leaves the files, so the
  storage has to be cleaned up separately.

Give sizes, and a price only if the user supplies the rate. If the job that
fills the table can stop too, say so next to the size, since its compute often
costs more than the storage. A small table is still worth retiring when it is one
of three with nearly the same name. Say that the reason is clarity, not
savings.

## Unused columns in the tables that stay

A served table can be busy and still carry columns nobody selects. Snowflake and
Databricks record reads by column, so there the question has an answer.
BigQuery's job history and PostgreSQL's statistics stop at the table. There, a
search of the query text gives leads and nothing stronger: `SELECT *` names no
column, and neither does a view.

Where the history is by column, the list can still be wrong in both directions. A
`SELECT *` counts as a read of every column, and so do the upkeep jobs above, so
unused columns are missing from the list. On Databricks used columns can be on
it: a lineage record is written only when the lineage can be inferred, so a
column that serves only in a join or a filter may have none. There, search the
query text and the code for each candidate before listing it. Some columns that nobody selects
are needed all the same: keys, partitioning and clustering columns, a column that
a row policy filters on, the load timestamp that an incremental job compares.
Leave them out of the list.

Dropping a column from a table in use is a schema change for everyone who reads
the table. Hand the list to
[schema-evolution-planning](../SCHEMA-EVOLUTION-PLANNING/SKILL.md#roll-out-a-breaking-change-in-steps),
which has the steps, rather than adding the drops to this plan.

## Retire in steps

[references/retirement-statements.md](references/retirement-statements.md) has
the statements for each engine, and what each engine does to views, grants and
recovery along the way.

1. **Name an owner.** A person who can say yes, not the service account in the
   catalog's owner field. Start from who created the table, who last changed the
   code that writes it, and the team of its last reader. For a table that nobody
   claims, agree with whoever runs the platform who decides, and record it: "no
   one answered" is not an approval.
2. **Announce it** where readers will see it: a comment or tag on the table, and
   a message with the reason, the date reading will start to fail, the
   replacement, and whom to tell if the table is needed.
3. **Stop the writer and make reading fail, together.** If the job keeps running,
   it may recreate the table under its old name on the next run, and the
   deprecation ends without anyone noticing. If only the job stops, the table
   answers every query with data that gets older each day, which is worse than an
   error. In dbt, disable or remove the model in the same change; dbt does not
   drop the table of a model that was removed, which is one way these tables
   arise.
4. **Wait out the window, and watch.** The history and the wait together have to
   cover every business date from [the first step](#settle-the-window-first). A
   table with no reads recorded across a full year needs only a short wait, as a
   check on what the history misses. A table with 90 days of history has to wait
   for the year-end, unless its owner agrees in writing to a shorter period.
   Watch for failed queries that name the table, since some engines log
   failures in a different place from reads. A failure is the step working: undo
   it, and add the reader to the report.
5. **Archive what has to be kept**, outside the storage the drop is meant to
   free. Read the archive back and compare the row count and a total before going
   on. An export nobody has read is not an archive. Record with it the
   schema, where it came from, how long to keep it and who may delete it.
6. **Drop, one named object at a time.** No wildcard, no generated loop, and no
   `CASCADE`: if the engine refuses because something depends on the table, that
   is a reader the review missed. Write down until when the drop can be undone,
   which ranges from 90 days to not at all depending on the engine and its
   settings.

Two shortcuts look like these steps and are not. An expiry date set on the table
drops it on schedule, with nobody checking that the wait was quiet. Moving a
table to a "trash" schema in which everyone can still read changes nothing
for a reader that follows it there.

## What to report

Write Markdown, unless the user asks for another format:

- the engine and scope reviewed, the first and last date of the history, the
  business dates it covers and does not cover, and the gaps left open;
- the totals: objects reviewed, candidates, and the storage a drop would free;
- the candidates, ranked, in one table:

  | Object | Purpose | Last use | Other reads | Frees | Owner | Action | Earliest drop |
  |---|---|---|---|---|---|---|---|
  | `mart.orders_copy_0714` | Copy | None since 2025-06-02 | Nightly tests | 120 GB | Unknown | Drop | After the owner is found and 14 quiet days |
  | `mart.rpt_sales_wide` | Stale report | Opened 2026-03-04 | Daily refresh | 85 GB and a daily job | Sales analytics | Deprecate | After the December close |

- the tables that looked unused and are not, with the reason, so the next review
  does not start from zero;
- unused columns per table, as a list to discuss;
- the statements in a separate file, in the order of the steps, each with the
  statement that undoes it, and with every drop commented out;
- the draft message to each owner.

If the evidence does not support a list, say that. "The history starts 40 days
ago, so nothing here can be called unused yet; this is what to switch on" is a
useful result.
