---
name: database-audit-report
description: Writing a database audit report from metrics a collector already gathered - an audit folder with run.json and raw-metrics/*.json for PostgreSQL, MySQL or another engine - into a summary graded by per-metric thresholds and reviewable fix scripts that prefer non-blocking DDL. Works from the files only and never connects to the database. Covers picking the right audit folder, run health, findings with evidence, what is fine and what the data cannot tell, comparison with the previous audit of the same server, and fix scripts with risk, preconditions and rollback. Use when asked to analyse, summarise or report on a database audit run or its raw metrics, or to propose fixes from one.
---

# Database audit report

An audit is two steps. A collector connects to the database with a read-only
account, runs one statement per metric and writes the results to an audit
folder. This skill is the second step: it reads that folder and writes a report,
`reports/summary.md`, and one reviewable SQL file per finding that has a SQL fix,
`reports/fixes/NN-<slug>.sql`.

The split is the point. The report is written without a connection to the
database, so a wrong conclusion stays a wrong sentence in a file that a person
reviews. It cannot become a dropped index or a killed session in production.
For the same reason the report never runs a fix script and never writes to the
audited database, even when a fix looks obviously safe: the person who runs it
needs to have read it, chosen a time and used an account that may change the
schema. The collector's read-only account is not that account, and the agent
writing the report is not that person.

Everything in the report traces to a value in the audit folder. Each number
cites the metric id it came from, so a reviewer can check the report line by
line instead of trusting it. Anything the data does not show (the disk size,
the `pg_hba.conf` rules, what the application does) is written as an inference
and says so: "probably", "not verified", "inference". The audit folder is
evidence; the report leaves `run.json` and `raw-metrics/` exactly as the
collector wrote them.

## The input

The folder is `audits/<profile>-<timestamp>/`, with `run.json` describing the
run and `raw-metrics/<metric-id>.json` holding each metric's rows. Read
[references/input-format.md](references/input-format.md) before the first
audit: it has every field, the four metric statuses and the metric ids with the
columns the thresholds read. Any collector can produce the folder: the team's
runner, an MCP database connection, or a person pasting query results into
files. If `format_version` in `run.json` is not one the reference describes,
say so and stop rather than guess what the fields mean.

### Which audit

When the user names a folder, use it. Otherwise take the newest audit for the
profile the user named. A folder belongs to profile `prod` only when its name is
exactly `prod-` followed by a timestamp in the form `yyyymmddThhmmssZ`, and
nothing else: `prod-eu-20261201T020000Z` belongs to profile `prod-eu`, not to
`prod`. Matching by prefix would pick the wrong server's audit and then compare
it with the wrong previous one. Check `profile` in `run.json` too; it must equal
the name the user gave. Among the matching folders, the newest is the one with
the latest timestamp, and because the timestamp is fixed-width UTC, sorting the
names as text sorts them by time. List the directory with whatever the shell
offers (`Get-ChildItem` in PowerShell, `ls` in a POSIX shell) and apply the rule
to the names; the rule is the same in both.

If no folder matches, say which profiles exist instead of picking a close one.

### Which thresholds

`engine` in `run.json` decides the thresholds file:
[thresholds-postgresql.md](references/thresholds-postgresql.md) for
`postgresql`, [thresholds-mysql.md](references/thresholds-mysql.md) for
`mysql`. Read the one that matches and grade every finding by it, so two runs
over the same data give the same severities. The thresholds marked as defaults
in those files are the catalog's starting values; a team that has agreed other
values says so, and theirs win. Name in the report which values you used when
they are not the file's.

For an engine with no thresholds file (SQLite, SQL Server, anything else), grade
with the general severity guide below only, and mark every severity in that
report as an inference: no agreed threshold stands behind it.

## Severity

- **critical**: exposure or data-loss risk now (an account anyone can log in
  with, a server close to transaction ID wraparound).
- **high**: serious, but needs a trigger to hurt (an inactive replication slot
  holding WAL, an hour-old idle transaction).
- **medium**: degrading, or an operational risk (dead rows piling up, connection
  usage climbing).
- **low**: hygiene.
- **info**: context, no action.

The thresholds files map each metric's values to one of these. Where a
threshold depends on a fact outside the data, such as the free disk space, grade
with what is in the data and write the missing fact under "Cannot tell from the
data".

## Reading the metrics

### A failed metric proves nothing

A metric has one of four statuses in `run.json`: `ok`, `failed`, `rejected`,
`skipped`. Only `ok` means the statement ran and its rows are in the file. An
`ok` metric with zero rows is a real result: no unused indexes, no long
transactions. A `failed`, `rejected` or `skipped` metric says nothing about the
area it covers, however healthy the rest of the run looks. The report therefore
never lists such an area as fine; it goes under "Cannot tell from the data" with
the error or reason from `run.json`.

Some `ok` results are empty for a reason other than health, and the report says
so instead of counting them as fine:

- **MySQL 5.7 metadata locks.** The `wait/lock/metadata/sql/mdl` instrument is
  off by default in 5.7, so `my-metadata-lock-waits` returns no rows even while
  a session waits on a metadata lock. On 5.7, zero rows here proves nothing
  unless the collector notes that the instrument was enabled.
- **Every MySQL metric failed with error 1045.** When the whole run failed with
  `Access denied for user '<audit user>'@'<client host>'`, a wrong password is
  one explanation; another is an anonymous account such as `''@'localhost'`,
  which MySQL matches before `'<audit user>'@'%'` because it sorts more specific
  host values first. Report both as possibilities (inference); the data cannot
  tell them apart. If a later run succeeds and `my-security-accounts` lists an
  anonymous account, that finding is more than hygiene: it breaks real logins.

### Fresh counters

Index usage, cache hit ratio and statement statistics are counters since the
last statistics reset (PostgreSQL, `stats_reset`) or since the server started
(MySQL, `uptime_s`). On a server restarted yesterday, an index used once a week
looks unused and the cache looks cold. The thresholds files say how old the
counters must be before an unused-index or hit-ratio finding keeps its severity;
below that age, downgrade it to `info` and say why. When the age is not in the
data at all, keep the finding at `info` and put the missing age under "Cannot
tell from the data". The counters also belong to one server: a PostgreSQL
replica keeps its own, so an index unused on the primary may serve reads on a
replica (inference unless the audit covers the replicas).

### One finding per object

Two metrics can point at the same object and disagree about it. Duplicate
indexes are the case that matters: `customers_email_idx` and
`customers_email_idx2` on the same column are a duplicate pair, and the
unused-index metric lists whichever copy the planner happened not to use. Drop
both and every query that used either loses its index. So when an
unused-index row names one of the indexes in a duplicate group, merge the two
into one finding: keep the copy that is used (or, when neither is, the one that
backs a constraint or has the plainer name) and propose dropping only the
other. Cite both metric ids in the evidence. An unused index on the same table
that is not part of the duplicate group stays its own finding. The same applies to a missing-index finding and the top-queries row
that shows its cost: one finding, two citations.

## The summary

`<audit>/reports/summary.md`, in this order.

1. **Header.** Engine, server version, audit id and `collected_at`, all from
   `run.json`. Host, port, database name and user stay out: the report is
   shared more widely than the database credentials, and the audit id already
   identifies the run. Add them only when the user asks.
2. **Run health.** How many metrics are `ok`, `failed`, `rejected` and
   `skipped`, and each non-`ok` metric with its error or reason. A reader
   judges every later section by this one.
3. **Findings**, most severe first (critical, high, medium, low, info), as a
   table: `id | severity | finding | evidence (metric id: values) | impact | fix`.
   The fix column names the fix script, or says "text, see below" for a
   configuration change.
4. **What is fine.** Areas whose metrics returned `ok` and crossed no
   threshold, each with its metric id. Only `ok` metrics qualify.
5. **Changes since the previous audit**, or why there is no comparison (see
   below).
6. **Cannot tell from the data.** Every area whose metric failed, was rejected
   or was skipped; every fact a threshold needed and the data lacked; every
   assumption. Each line is marked as an inference or as missing data.

Fixes that are not SQL, such as a configuration line, a restart or a change to
`pg_hba.conf`, go in the summary as text under the finding, with the same
risk and rollback notes a script would carry. A `.sql` file is for statements a
person can run in a SQL session.

The report holds no passwords and no password hashes. The PostgreSQL and MySQL
account metrics carry flags (empty password, superuser), never the hash, and the
report quotes only the flags.

[references/example-report.md](references/example-report.md) shows a short
summary and one fix script.

## Comparison with the previous audit

The previous audit is the newest folder of the same profile, by the same exact
name rule, that is older than the current one. Compare only when both
`run.json` files have the same `engine`, the same `target` (host, port,
database) and the same server major version: the first number on PostgreSQL
(`16` in `16.16`), the first two on MySQL (`8.0`, `8.4`). A profile that was
pointed at a new server would otherwise report every table and index as new and
every old one as removed. When they differ, write one line saying the
comparison was skipped and which field differed, without printing the target
values. A change within the major version on the same target (PostgreSQL
`16.15` to `16.16`, MySQL `8.0.45` to `8.0.46`) is itself a change worth
listing.

When they match, report what moved: objects that appeared or went away (indexes,
tables without a key, accounts), counters that crossed a threshold in either
direction, and changed settings. A metric that was `ok` in only one of the two
runs cannot be compared; say so instead of reporting its rows as new.

## Fix scripts

One file per finding with a SQL fix: `reports/fixes/NN-<slug>.sql`, numbered in
the order of the findings table. Each opens with this header:

```sql
-- finding:       F1 <short title>
-- audit:         <audit id>
-- evidence:      <metric id>: <values>
-- risk:          <what can break; which lock, for how long, what waits behind it>
-- preconditions: <checks to run first, as queries the person can paste>
-- rollback:      <how to undo, or "none">
-- run as:        a role allowed to change the schema, not the audit account
```

Then the statements in the engine's dialect. A statement that destroys data or
cannot be undone (`DROP`, `TRUNCATE`, `DELETE`, `ALTER ... DROP COLUMN`) is
written commented out, so running the file by accident changes nothing that
matters and enabling it is a deliberate edit. Where the data does not decide a
choice, such as which column becomes the primary key, write a `-- TODO:` line
that names the choice and stops the script there, never a guess that happens to
run.

### Prefer the form that does not block writes

Most fixes are DDL on a table the application is writing to. The plain form of
the statement often takes a lock that stops every write for the whole run, and
on a large table that is an outage. Each engine has a form that avoids most of
it, and each of those forms has its own way of still blocking or failing. The
script uses the non-blocking form where the server version has it, and its
`risk` and `preconditions` lines say what can still go wrong. The thresholds
files list the version where each form arrived.

**PostgreSQL.**

- Build an index with `CREATE INDEX CONCURRENTLY`. It cannot run inside a
  transaction block, so the file must not wrap it in `BEGIN`, and neither may
  the tool that runs it. It waits, at fixed points of the build, for
  transactions that have written to the table and for transactions holding a
  snapshot older than its second scan: a REPEATABLE READ or SERIALIZABLE
  transaction, or one long-running statement. Either kind can hold the build
  for as long as that session stays open. An idle READ COMMITTED transaction
  that never touched the table did not block it in testing. Precede the build
  with `SET lock_timeout = '5s'` (or the team's value) and add a precondition
  that lists sessions with an old `backend_xmin` or `xact_start` in
  `pg_stat_activity`, not only those whose `state` is idle in transaction. If
  it is cancelled or fails, it leaves an index marked INVALID
  that is never used for reads but is still updated on every write. The
  rollback line says to drop that leftover with `DROP INDEX CONCURRENTLY` and
  run the build again.
- Drop an index with `DROP INDEX CONCURRENTLY`, and rebuild one with
  `REINDEX INDEX CONCURRENTLY` (PostgreSQL 12 and later).
- Add a primary key in two steps: `CREATE UNIQUE INDEX CONCURRENTLY` on the
  key columns, then `ALTER TABLE ... ADD CONSTRAINT ... PRIMARY KEY USING INDEX`.
  The second step takes an ACCESS EXCLUSIVE lock, and if a key column is
  nullable it also sets it NOT NULL, which scans the whole table under that
  lock. Note that in `risk`; on a large table it is the long part.
- Add a check or foreign key as `NOT VALID`, then `VALIDATE CONSTRAINT` in a
  separate statement. Validation takes only a SHARE UPDATE EXCLUSIVE lock, so
  writes continue.
- `ADD COLUMN` with a constant default changes only the catalog. With a
  volatile default such as `random()` or `clock_timestamp()` it rewrites the
  table and its indexes under ACCESS EXCLUSIVE, and writes wait for the whole
  rewrite. Add the column without a default, set the default, and backfill in
  batches instead.

**MySQL (InnoDB).**

- Add or drop a secondary index with `ALGORITHM=INPLACE, LOCK=NONE`. Writes
  continue during the build, but the statement still takes an exclusive
  metadata lock briefly, at least at commit, and it has to wait for every open
  transaction that touched the table to get it. While it waits, every new
  write to the table queues behind it. Precede the statement with
  `SET SESSION lock_wait_timeout = 5` (or the team's value) so it gives up
  instead of stalling the application, and add a precondition that checks
  `information_schema.INNODB_TRX` for long transactions.
- Writing the `ALGORITHM` and `LOCK` clauses is also a guard: if the operation
  cannot be done that way, MySQL refuses it up front with error 1845 or 1846
  rather than silently falling back to a copy that locks the table. Leave them
  in so a wrong assumption fails before it blocks anything.
- `ALGORITHM=INSTANT` adds a column without rebuilding the table, from 8.0.12
  as the last column only and from 8.0.29 at any position. MySQL 5.7 has no
  `INSTANT` and rejects it; use `INPLACE` there.
- `ADD PRIMARY KEY` with `ALGORITHM=INPLACE, LOCK=NONE` is allowed but rebuilds
  the table, so it is by far the longest of these. A nullable key column
  becomes NOT NULL; with NULLs present the statement fails, so the
  preconditions count them first. The MySQL manual also lists conditions under
  which `INPLACE` is refused when a column has to become NOT NULL; the explicit
  clauses turn that into an up-front error.

## Neighbours

- The collector itself, which connects and runs the read-only statements, is
  outside this skill. This skill starts from its folder.
- Diagnosing one slow Snowflake query rather than a server:
  [snowflake-query-profile-diagnosis](../SNOWFLAKE-QUERY-PROFILE-DIAGNOSIS/SKILL.md).
- Rolling out a schema change that other systems read, once a fix changes more
  than an index: [schema-evolution-planning](../SCHEMA-EVOLUTION-PLANNING/SKILL.md).
