---
name: source-data-profiling
description: Profiling a new source from its files or tables before a data contract or a pipeline is written - delimiters, encodings, null tokens, date and number formats and the day they switch, columns that drift between files, whether the declared key is unique, IDs written several ways, placeholders, orphans, missing days, how deletes show up, and which columns hold personal data. Every number comes from a full scan with DuckDB or Spark, every column is read as text, and no raw row is printed. Use when a new source, extract or feed has arrived and nothing is built on it yet, or when a source starts sending files in a different shape.
---

# Profiling a new source

Somebody always profiles a new source. Either it is done once, on purpose,
before anything is built, or it is done by the pipeline over the following
months: a load fails on a comma, a join loses a tenth of its rows to leading
zeros, a total doubles because the June file repeats May. Each of those is then
fixed inside whichever staging model met it, and nobody can say afterwards what
the source actually sends.

This skill reads what arrived, counts it, and writes a ranked list of findings.
Each finding names the rows it affects and the decision it needs, and is marked
*contract* (the source has to confirm or promise something) or *pipeline* (we
handle it, whatever the source says).

Neighbours:

- [data-quality-controls](../DATA-QUALITY-CONTROLS/SKILL.md) builds the checks
  that run on every delivery. This profile runs before them and finds what they
  must check.
- [sensitive-data-handling](../SENSITIVE-DATA-HANDLING/SKILL.md) decides what to
  do with personal columns. This profile only finds them.
- [schema-evolution-planning](../SCHEMA-EVOLUTION-PLANNING/SKILL.md) changes a
  schema that others read. Drift found here is the source's change, seen from the
  receiving side.
- [medallion-layer-boundaries](../MEDALLION-LAYER-BOUNDARIES/SKILL.md) says which
  layer applies the rules a *pipeline* finding leads to. In short: the raw layer
  keeps what arrived, and trimming, casting and deduplicating come after it.
- [postgres-source-extraction](../POSTGRES-SOURCE-EXTRACTION/SKILL.md) covers
  reading a live PostgreSQL source without hurting it. Profiling scans whole
  tables, so for any production database profile a replica or a landed extract.

## What this skill changes

It reads the landing files or tables and writes two files in the project: the
profiling script and the report. Say where they will go and confirm before
writing them. Nothing in the landing zone is renamed, converted or repaired,
because the files are the evidence.

Two side effects need the user's agreement first. A local Parquet copy, made to
avoid parsing large files repeatedly, is a second copy of the source's data. A
spill directory holds fragments of it while a query runs. Both belong under the
same access rules as the landing files and are deleted at the end.

Questions for the source's owners are drafted in the report. The user sends them.

Run it with an account that can read the landing location and write nowhere in
it.

## Count, and never show a row

**Every number comes from a query over all the rows.** A model that reads the
first hundred lines and describes the file is guessing, and so is a CSV sniffer:
it samples. The defects that hurt are rare or late, such as 12,000 Excel dates
from one manual load, or a format that changed two years into the history. A
sample can show that a format exists. Only a full scan can show that another one
does not.

**Read every column as text first.** Type inference is a set of decisions made
silently: `00012345` becomes `12345`, `1.234` becomes a small number, a column
with three bad dates becomes text and the three are never mentioned. With text,
a type is a conclusion: the column is a date because every value parses as one,
and the ones that do not are counted. Parquet and database tables arrive with
types already chosen, so the question there is what the exporting job lost, for
example zeros from an ID stored as an integer.

**Use an engine that streams the files.** Sources reach tens of gigabytes, and
the checks group by keys that are nearly unique, so a library that loads the file
into memory fails on the sources that need profiling most. DuckDB scans from disk
and spills large aggregations; start with it. Use Spark when the files are
already behind a cluster or one machine is too slow.

**No raw row and no personal value reaches the agent's context.** What a command
prints is sent to a model provider and kept in a transcript. So the script prints
counts, and where a sample is needed it prints the *shape* of a value: digits as
`9`, letters as `A`, spaces as `·`. `99.99.9999` shows a date format as well as
the date does. Real values are printed only for code columns such as a currency,
where the spelling is the finding. Three things leak rows without being asked:
error messages, which quote the line that failed; summary commands, which show
minimum and maximum values; and printing a "header" from a file that has none.
Before a file is confirmed to have a header, look at its first line masked, and
ask the user when the masked line does not settle it.

The queries, in an order that works, are in
[references/duckdb-queries.md](references/duckdb-queries.md), with a section on
starting from tables or Parquet instead of text files. What differs in Spark is in [references/spark.md](references/spark.md).

## What to look for

Start from the list of files or tables with sizes and dates, and ask what each
delivery is supposed to be: a full copy, a period, or changes only. Several
checks below mean the opposite under a different answer.

### The file format, per file

One source is rarely one format. Different jobs, or the system before and after a
replacement, write different files into the same folder, so establish each fact
per file and report the exceptions.

- **Delimiter and quoting.** An unescaped quote or delimiter shifts every later
  value in the line, or swallows the lines after it. Count the lines the parser
  rejects, and check that lines read, lines rejected and the header add up to the
  lines in the file. Three differences are innocent: line breaks inside quoted
  values, blank lines, and a last line without a line break. Anything else is lost
  data, usually an unclosed quote that swallowed the lines after it.
- **Encoding.** A Latin-1 file read as UTF-8 loses its umlauts, visibly. A UTF-8
  file read as Latin-1 usually loads without an error, and turns `ü` into two wrong characters that
  look like data. Test for valid UTF-8 first, because a file with accented
  letters that passes is almost certainly UTF-8. No test on the bytes proves
  which single-byte encoding it is instead: Windows-1252 is often labelled Latin-1,
  and Central European or Cyrillic files load under either name as wrong letters.
  Check that the letters belong to the source's language.
- **Null tokens.** `NULL`, `\N`, `N/A`, `0000-00-00` and the empty field can all
  mean "missing" in one column. Each one missed becomes a value: it passes a
  not-null check, joins to nothing, and counts as a distinct customer.
- **Byte-order mark, line endings, trailer rows.** A byte-order mark becomes part
  of the first column's name in a reader that does not strip it. A trailer is a
  gift, since it states how many rows were sent, but it has to be kept out of the
  data. Compare it with the rows read, and expect it to count the header or
  itself.

### Formats that switch inside a column

A column with two date formats usually has a boundary: the day a new system went
live. Find it by counting formats over time. A clean boundary gives one rule per
side, and other things tend to change on the same day, such as the decimal
separator, the sign position or the time zone, so check them against the same
date. Formats that overlap in time mean two writers, and the rule has to come
from the value or the file instead.

- **Dates.** `03/04/2024` proves nothing. A part above 12 proves the order; when
  no row has one, ask. Five-digit numbers in a date column are Excel serials from
  a manual load.
- **Numbers.** `1.234,56` read with a decimal dot and a thousands comma becomes
  1.23456, a thousand times too small and still a valid number. `1.234` alone is
  ambiguous. Older ERP exports write the minus sign at the end,
  and a parser that rejects it loses exactly the credit notes.
- **Timestamps without a zone.** The file cannot say which zone it is in, so this
  is always a question. Bring evidence: a local time inside the hour skipped by
  daylight saving rules that zone out, and a column where nearly every time is
  midnight is a date.

### Columns, and drift between files

Compare the header of every file with the others: added columns, renamed ones,
changed case or order. A rename is the dangerous case, because a loader that
matches by name sees one column vanish and another appear, and fills both halves
with nulls. A renamed column is a guess until the source confirms it means the
same thing. `NET_AMOUNT` that became `NET_AMOUNT_DOC` may now be in the document
currency.

Header names need the same look: trailing spaces, two names that differ only in
case, a column with no name, characters the warehouse will not accept.

Note the columns that are always empty and the ones that hold one value. An empty
column is a question (retired, or never filled for this extract?) before it is
dropped. A constant one, such as a company code, stays, because it is constant
only until the second company is added.

### Keys, and one ID written several ways

Whether the declared key is unique decides how everything downstream is loaded.
Test it exactly, and test it twice: as written, and after trimming and
normalising. The first can pass while the second fails. An ID stored as
`00012345`, `12345` and `12345` with trailing spaces is three unique keys and one
supplier, and the master table then has more rows than there are suppliers.

Normalising is itself a claim. Stripping zeros is right when the padded and the
bare form are the same supplier, and merges two suppliers when they are not.
Check that the rows it brings together agree on their other columns.

Rows with an empty key part are counted apart. They are neither unique nor copies
of each other, and a deduplication that groups them deletes valid rows.

When the key does repeat, find out why before choosing how to deduplicate. The
columns that differ between two copies say what they are. If nothing differs, the
row was sent twice. If only a load timestamp differs, each delivery repeats the
previous period; the timestamp is an extract time and useless as a change
watermark. If an amount differs, the later row is a correction, and keeping any
other one is wrong. If different entities share the key, the key is missing a
column.

### Placeholders, codes and odd values

`9999-12-31`, `1900-01-01`, `-1` and `UNKNOWN` are missing values in disguise,
and unlike null tokens they have the right type, so they pass every check and
land in averages. Look for one value far more frequent than the next. Zero is the
hard one: a free item and a missing amount look the same, and when nothing in the
row separates them, the finding is that they cannot be separated.

For code columns, list the spellings. One currency written as `EUR`, `eur`,
`EURO`, `€` and `978` splits every group-by five ways. Names that pile up at
exactly 35 characters were cut by an old system's field length, and the lost part
has to come from elsewhere or stay lost.

Report values outside a plausible range as questions. A negative quantity may be
a reversal, which is correct data that a "quantity above zero" rule would throw
away.

### References that point at nothing

Count orphans for every foreign key, after normalising the IDs; before it, the
count measures the formatting problem. Then look at where the orphans are. If
they all fall in the oldest period, the parents were archived before the extract
begins, and the rows are valid. If they cluster in the newest, the parent file was
extracted before the child file. If they are spread evenly, either the key is
wrong or parents are really missing. And if the parent file had rejected lines, the
missing parents may be the ones this profile could not read, which is a finding
about that file. Each needs a different decision, so the share alone is not a
finding.

### Missing days, ended tables and deletes

List the working days with no rows, using the calendar of the country the source
runs in. The same empty week in every table is an extract job that did not run,
which the source can re-send. A table whose last row is months old may belong to a
retired module: loaded once and never monitored for freshness, once the source
confirms it.

Find out how a delete is shown, because a pipeline that does not know keeps
deleted rows forever. It can be a flag, whose codes need explaining (deleted and
blocked are different), or nothing at all: the row is simply absent when the
period is delivered again. The second kind is visible only by comparing two
deliveries over the period both cover. With a single delivery it cannot be
answered, so write it down as an open question.

### Personal data

Search values as well as names, because an e-mail address in a comment field is
as personal as one in `CONTACT_EMAIL`, and names as well as values, because no
pattern recognises a person's name or a birth date. Report the column, the kind of data and the
number of filled rows. Mark every such column before the first load:
once it has been copied into the raw layer, its history and its backups, removing
it is a project.

## The report

Write it in Markdown, next to the script that produced the numbers. The script
matters as much as the report, because the next delivery gets the same questions
and a changed answer is itself a finding.

Rank findings by what goes wrong if they are ignored: first wrong numbers with no
error, then failed loads, then untidiness. A few duplicated amounts outrank a
million cells with trailing spaces.

Give each finding exactly one mark. It is *contract* when the decision rests on
something only the source knows or can promise: what a value means, which format
it will send, whether a gap will be filled. It is *pipeline* when we would do it
whatever the source answered. When a finding needs both, split it. "The June file
repeats May" is a contract finding (will every file repeat the previous month?)
and a pipeline finding (keep the row from the latest file).

```markdown
# Source profile: <source>

Profiled <date> from <location>: <n> files, <size>, deliveries <first> to <last>.
Script: <path>. Full scan: <yes, or what was left out and why>.

## Tables
| Table | Files | Rows | Rejected lines | Key | Unique as written | Unique normalised | Last row |

## Findings
| # | Finding | Affected | Consequence if ignored | Decision needed | Mark |
|---|---|---|---|---|---|
| 1 | Each monthly file repeats the previous month; only UPDATED_AT differs | 1,389,204 rows, 5.6% | Amounts counted twice | Will every file repeat the previous month? | contract |
| 2 | Same rows as finding 1 | 1,389,204 rows | Amounts counted twice | One row per PO_ID, LINE_NO, from the latest file | pipeline |
| 3 | SUPPLIER_ID written three ways | 48,212 IDs, 41,870 suppliers | Joins lose rows, or two suppliers merge | Are the padded and the bare form always the same supplier? | contract |
| 4 | Same IDs as finding 3 | 48,212 IDs | Joins lose rows without an error | Trim and pad to eight digits once confirmed | pipeline |

## Facts for the contract
Format per file, null tokens, date and number formats with the day they switch,
time zone, keys, how a delete is shown, delivery pattern, personal columns.
Each one: observed, or confirmed by <name>.

## Facts for the first cleaned layer
Column names, types with the values that do not parse, trimming, ID format, code
lists, placeholders read as missing, deduplication rule, orphan handling.

## Questions for the source
<numbered, each with the count behind it, ready to send>

## Not checked
<what could not be answered from this delivery, and what would answer it>
```

A fact in the contract section is *observed* until the source confirms it. The
profile shows what was sent, and a contract is about what will be sent; writing
one down as the other is how a coincidence of the first delivery becomes a rule.

Before handing it over, run the script again from the start and check that every
number in the report is in its output, and that the output holds no name, address
or account number.
