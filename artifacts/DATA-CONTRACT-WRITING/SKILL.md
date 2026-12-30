---
name: data-contract-writing
description: Writing a data contract in the Open Data Contract Standard (ODCS) - the agreement with a source system on file format, schema, keys, quality rules, delivery, delete marking, owner and change notice, or the promise to the consumers of a served table on grain, types, freshness and which measures may be summed. Drafts the YAML from profile findings and the owner's documents, validates it against the published schema, maps each clause to the check that enforces it, and lists the open points for the meeting. Use when a new source is being connected, a source keeps changing without warning, a table is about to be served to other teams, or an existing contract needs a new version. Not for rolling out a schema change or building the checks.
---

# Writing a data contract

Every pipeline already runs on a contract. When nobody wrote it down, it is the
set of assumptions in the staging code: the file is semicolon-separated, the key
is unique, a missing row means nothing changed. The source owner has never seen
those assumptions, so they break them without knowing, and the platform learns
what it had assumed from the incident. The same happens on the other side, where
a consumer sums a column that was never meant to be summed.

A contract makes the assumptions visible to the party who can keep or break
them. It holds **facts about the data and agreements between people**. It does
not hold steps, SQL transformations or load logic. The other side cannot agree
to those, and they change for reasons that have nothing to do with the promise.
How the platform handles what the contract describes is a separate change in the
pipeline.

One skill covers two contracts, because they have the same shape and opposite
directions:

| | With a source system | With the consumers of a table |
|---|---|---|
| Who promises | The source owner | The team that builds the table |
| What it is written from | Profile findings, the owner's documents | The model, its tests, how consumers query it |
| What it prevents | Learning the source's behaviour from failures | Consumers relying on something nobody promised |
| Example | [references/source-contract.odcs.yaml](references/source-contract.odcs.yaml) | [references/consumer-contract.odcs.yaml](references/consumer-contract.odcs.yaml) |

Write one file per source system, and one per served table or small group of
tables that is released together. Do not merge the two sides into one file: they
have different owners and different versions, and a consumer should not have to
read about CSV delimiters.

Neighbours:

- Changing a schema that others already read, step by step, is
  [schema-evolution-planning](../SCHEMA-EVOLUTION-PLANNING/SKILL.md). This skill
  writes down what each side promised; that one carries out a change to it.
- Building the structural check, record validation and quarantine that act on a
  broken promise is [data-quality-controls](../DATA-QUALITY-CONTROLS/SKILL.md).
- dbt's own `contract: enforced`, which covers one part of the consumer side, is
  in [dbt-layer-boundaries](../DBT-LAYER-BOUNDARIES/SKILL.md#contracts).
- Defining what a measure means before it is promised to anyone is
  [kpi-definition-building](../KPI-DEFINITION-BUILDING/SKILL.md).
- Deciding which personal data may be delivered or served at all is
  [sensitive-data-handling](../SENSITIVE-DATA-HANDLING/SKILL.md).

## What this skill changes

It reads by default: the profile, the documents the user points at, existing
contracts, the code of a served table, and file or table metadata. A role that
can only read is enough. It writes two things, the contract file and the
open-points list, and shows each one before saving it. It changes no data, table
or pipeline.

It never sends the contract or marks it agreed. A new contract has
`status: draft`, and a person changes that to `active` once the other side has
said yes. An agent that sets `active` has invented an agreement. The same goes
for the tooling: `datacontract publish` and the `--publish` option upload to an
external service, so leave them alone unless the user asks for that.

## Start from evidence

For a source, the input is a profile of what really arrived: format, null
tokens, key uniqueness, gaps, how deletes show up. Take the findings that need a
decision from the source owner. The ones the platform will handle by itself
belong to the pipeline and stay out. If there is no profile, say so and measure
the few facts the contract needs (below) before writing them down. A contract
written from memory records the same assumptions as the staging code and only
makes them look agreed.

For a served table, read the model's code and tests, and query history if there
is access to it. The queries show what consumers already rely on, which is often
more than the team thinks it offers.

Keep three kinds of statement apart while drafting, because they end in
different places:

- **Observed**: true in the data profiled so far. "`po_id` had no duplicates in
  90 days of files."
- **Documented**: stated in a document the owner pointed at.
- **Agreed**: the owner has said they will keep it true.

Only the last is a contract clause. The first two are proposals. They go into
the draft, and each one goes on the open-points list until the owner confirms it.

## The source contract, clause by clause

### Format

State one delimiter, quoting rule, encoding, date and timestamp format, decimal
separator and null token for the whole source. Where the source cannot give one
answer, write the exception with its scope ("files before 2024-03 are
ISO-8859-1") rather than leaving it out. These errors are dangerous because many
of them load without failing: a Latin-1 file read as UTF-8 may only damage the
names, a comma read as a thousands separator multiplies an amount by a hundred,
and an unlisted null token arrives as a real string that passes every not-null
check.

### Schema

List the tables, columns, types, keys and required columns.

**Names and types come from a script over the data, not from reading a sample.**
Have it read every column as text first and then test which type all the values
fit. An identifier stays a string even when every value is numeric, because
`00012345` read as a number loses its zeros and no longer joins.

**Descriptions come only from documents the owner pointed at.** Where the
documents are silent, leave the description out and add the column to the open
points. A plausible guess from the column name is worse than a gap: a gap gets
asked about, while a guess in an agreed document becomes the official meaning.

**Say what time a timestamp means.** Give the time zone, and whether it is when
the business event happened, when the row changed or when the row was exported.
An extraction built on an export time that everyone took for a change time either
reads everything or misses changes.

Do not copy real values into `examples` when the column could hold personal
data. A contract is circulated far more widely than the data is.

### Quality rules

Include only rules the source owner agrees to, and only rules that a query can
answer with a number: the key is unique, a required column is never empty, a
value is in a list or a range. "Data is accurate and complete" cannot be broken,
so it cannot be enforced either.

**Give every rule its scope.** "Unique on `po_id, line_no`" is true within one
file of changes and false across two of them, since a line that changed twice is
delivered twice. A rule without a scope gets tested on the wrong one, and either
raises false alarms or is switched off.

A rule the owner refuses is useful too. Leave it out of the contract, and the
pipeline knows it has to handle the case.

### Delivery

- **How often, and by what time**, with a time zone. The ready-by time is what
  the pipeline's schedule depends on. Without it, "late" has no meaning and
  nobody can be called.
- **What a quiet period looks like.** Agree on a file with a header and no rows
  when nothing changed. Otherwise a missing file means either a quiet day or a
  broken export, and the platform cannot tell which.
- **Everything, or only the changes.** This decides what a missing row means. In
  a full delivery it may be a delete; in a delivery of changes it means nothing.
- **How a delete is marked.** This is the clause most often forgotten, and its
  absence shows up last: deleted rows stay in the tables and totals drift slowly
  upwards, with every check passing.
- **Which tables arrive together.** If a line can arrive without its order, a
  relationship check on the delivery fails on correct data.
- **What happens after a bad delivery**: whether the source sends the file
  again, and whether it replaces the earlier one or adds to it.

### Owner and support

Name a role or a team mailbox that is accountable for the source, and a channel
for problems. Avoid a personal name, which goes stale when the person changes
jobs. Keep announcements of changes apart from daily support, so that a notice
of a renamed column does not drown in tickets. A contract whose owner has not
agreed to own it is a description of the source, and the open points should say
that first.

### Change process

Three things make a change survivable: a version on the contract, a notice
period in days, and a list of what counts as breaking. Without the list, each
side uses its own, and the source owner sincerely believes that renaming a
column is minor. Take the classification from
[schema-evolution-planning](../SCHEMA-EVOLUTION-PLANNING/SKILL.md#classify-the-change)
and add what is specific to a delivery: a change of delimiter, encoding, delivery
type or delete marking, and a new value in a fixed list. Set the notice period
from how long the platform needs to change, test and release, not from a round
number.

## The consumer contract

The team now stands on the other side and should promise only what it checks. A
promise that nobody tests is broken without anyone noticing, usually by the team
that made it.

- **Grain**, in one sentence: "one row per `po_id` and `line_no`". It decides
  whether a join multiplies rows and whether a count means anything.
- **Columns and types**, as served. Leave out helper columns that consumers
  should not build on. Everything listed is hard to remove later, and everything
  readable but not listed should be named as unsupported or hidden behind a view.
- **Freshness and ready-by time**, set looser than what the sources promise plus
  the pipeline's own run time. A table cannot be fresher than its inputs, so a
  tighter promise is already broken on the day it is made. Say what the age is
  measured on. The age of the newest row grows on every quiet day, so its limit
  has to cover the longest one, holidays included, and then hides a feed that
  stopped yesterday. The age of the last completed refresh does not have that
  problem, provided that a refresh completes only when the day's input arrived.
- **What may be summed.** Mark each measure as *additive* (sum over anything),
  *semi-additive* (sum over some dimensions only, such as a stock level across
  warehouses but not across days) or *non-additive* (ratios, unit prices,
  distinct counts). For the last two say what to do instead, such as dividing the
  sum of amounts by the sum of quantities, and within what limits: quantities in
  different units have no meaningful sum. The wrong total looks as plausible as
  the right one, and no test on the table can catch a consumer's `SUM`.
- **What is left out**: cancelled rows, tax, the date history starts. Consumers
  find exclusions by reconciling against another report, which is expensive.
- **What counts as breaking, the notice period, and how long the old form stays
  readable** afterwards. The list is as necessary here as on the source side, and
  longer: a different grain, other rows included, or a later ready-by time breaks
  a consumer while every column stays the same.

Promise to consumers no more than the source contract supports. If the source
agreed to 14 days' notice, promising consumers 30 days works only when the
platform can hide a source change behind the table for the difference. Check
each such pair and list the ones that do not add up.

## Write it in ODCS

The [Open Data Contract Standard](https://github.com/bitol-io/open-data-contract-standard)
is an open YAML format from Bitol, a Linux Foundation project. Several tools
read it, so the contract is not tied to a vendor. The examples here use
**v3.2.0**, released in September 2026. Check the repository's releases before
starting, and use an older version when the project's tools need it. `enum` on a
property, `encoding` on a file server and `deprecated` came with 3.2.0, and a
3.1.0 validator rejects them.

Four places where the standard is easy to misread:

- **It has no field for several clauses above**: CSV delimiter, decimal
  separator, null token, delivery type, delete marking, notice period,
  additivity. They go into `customProperties`, with names the project picks once
  and reuses in every contract. `delimiter` on a file server looks like the
  right field and is not: the standard defines it for JSON only.
- **`required: true` means not null.** It says nothing about whether the column
  may be missing. Checkers expect every listed column to be present, so a column
  that only some deliveries have needs a word in the open points.
- **`semanticType: measure` is for a defined aggregate** such as `SUM(amount)`,
  not for a column that may be summed. Additivity of a column stays a custom
  property.
- **`latency` is the name the standard recommends for data age, but the
  `datacontract` CLI checks only `freshness` and `retention`.** Pick the name the
  project's checker reads. An unknown name is valid and simply never checked.

Name the file `<name>.odcs.yaml`, which editors and tools recognise, and keep it
in version control. Next to the pipeline that depends on it is a good place,
since a pull request then shows a change to the promise and a change to the code
together.

## Validate it

A contract with a misspelled key can look right and say nothing: `requird: true`
on a column promises nothing at all. So validate before showing it to anyone,
with a JSON Schema validator and the schema published in the standard's
repository, which rejects unknown keys on columns:

```bash
check-jsonschema --schemafile odcs-json-schema-v3.2.0-20261029.json purchasing.odcs.yaml
```

This is also the check to put in CI. Take a dated schema file like this one: the
undated file receives fixes in place, so a contract that passed yesterday can
fail today unchanged.

The open-source `datacontract` CLI (`datacontract-cli` on PyPI) has a lint of its
own, which is handy while drafting but is not a replacement:

```bash
datacontract lint purchasing.odcs.yaml --all-errors
```

It reports a misspelled key only as a warning, "unknown fields are ignored", and
exits with 0 (version 1.3.1). Read its warnings as errors.

Passing says that the file is well formed. It does not say that the data matches
it. For that, run the contract against one real delivery, which also tests the
clauses themselves:

```bash
datacontract test purchasing.odcs.yaml --server landing
```

This reads the data and needs the credentials for that server. **The server's
location has to name one delivery.** With a pattern such as `*.csv` the CLI reads
every file in the folder as one table, and a key that is unique per file fails on
correct data. The source example takes the date from a variable:

```yaml
servers:
  - server: landing
    type: s3
    location: s3://example-landing/purchasing/{model}/${DELIVERY_DATE}.csv
    format: csv
```

When a clause fails on data everyone considers good, check first that the test
read what the clause is about. Only then is the clause wrong, or its scope. Find
that out before the meeting.

## Say what enforces each clause

A contract that nobody checks turns back into an assumption within a few months.
For every clause, name the check that fails when the clause is broken, or write
that there is none. [references/enforcement.md](references/enforcement.md) maps
the clauses of both sides to dbt tests, dbt contracts, source freshness, the
structural check at ingestion and the orchestrator, with what each one misses.
Read it when filling in this part.

The clauses that no tool checks (delete marking, meaning, additivity, notice
period) need a person and a date instead, such as a yearly review with the owner
or a count compared with the source each quarter.

## Change a contract

Raise the version for every change: a major version for a breaking one, a minor
one for an addition, a patch for wording. `datacontract breaking old.yaml
new.yaml` compares two versions. Read its informational lines as well as its
errors. It reports a removed column or looser freshness as an error, but a later
ready-by time or a changed meaning in a description only as information, and
those break consumers just as well.

The contract changes before the data does. When the data has already changed, do
not edit the contract to match and call it fixed: that removes the only record
that a promise was broken. Report the breach to the owner first, then agree on a
new version or a corrected delivery.

## What to hand over

1. **The contract file**, `status: draft`, validated. Say with which tool and
   against which version of the standard.
2. **The open points**, in Markdown, written for the meeting. Put first whatever
   blocks the pipeline. For each point:

   ```markdown
   ### 1. How is a deleted order line marked?
   - Now: 212 lines in our table no longer exist in the source. No file said so.
   - Proposed clause: a deleted line is delivered once more with deletion_flag L.
   - If left open: deleted lines stay in the spend totals.
   - Who decides: the source owner
   ```

   Include every clause that is only observed or documented, every column
   without a description, and every clause where the two sides do not add up.
3. **The enforcement table**: clause, check, and whether that check exists today.
   Missing checks are proposals for the pipeline, not something to add here.

If the user wants a message to the owner, draft it and leave the sending to them.
