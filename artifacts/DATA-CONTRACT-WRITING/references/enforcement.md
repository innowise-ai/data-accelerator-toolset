# Which check enforces which clause

A clause is worth as much as the check behind it. The tables name the usual
mechanism for each clause and what that mechanism does not see, since the gap is
where a broken promise goes unnoticed. Fill in the project's own version: the
clause, the check by name, and "none" where there is none.

"The CLI" below is the open-source `datacontract` CLI, whose `test` command
runs a contract against the data. Its behaviour was checked with version 1.3.1.

## The source side

| Clause | What checks it | What that misses |
|---|---|---|
| Delimiter, encoding, decimal separator, null token | The structural check at ingestion ([data-quality-controls](../../DATA-QUALITY-CONTROLS/SKILL.md#two-kinds-of-failure-kept-apart)), with the values from the contract set explicitly in the reader | A reader that detects the format by itself accepts a changed one. The CLI passes a comma-separated file against a contract that says semicolon, because it does not read custom properties |
| Columns and types | The same structural check. In dbt nothing checks a source's column list; a staging model fails only when a column it names is gone | An added column, and a column that became empty but is still there |
| Required columns | `not_null` on the source ([dbt-layer-boundaries](../../DBT-LAYER-BOUNDARIES/SKILL.md#sources)) | A placeholder such as `N/A` or `1900-01-01` |
| Unique key | `unique` on the source, or a test on the combination for a composite key ([dbt-model-testing](../../DBT-MODEL-TESTING/SKILL.md)) | Scope: see below |
| Allowed values | `accepted_values` on the source, with the list from the contract and not from today's rows | A new meaning for an existing value |
| Relationship | `relationships` | It fails on correct data when the parent may arrive later |
| Ranges | A singular test, or a package test if the project already has the package | Values that are wrong but in range |
| Ready-by time | A deadline in the orchestrator, or a check that the file has arrived | dbt source freshness measures the age of the newest row, not whether today's delivery came on time |
| Frequency | Source freshness (`warn_after`, `error_after`) | A quiet day looks the same as a stopped feed. Where an empty file is a valid delivery, check the arrival of the file instead |
| Redelivery | A load that replaces a delivery by its id instead of appending it ([idempotent-write-design](../../IDEMPOTENT-WRITE-DESIGN/SKILL.md)). Test it by loading the same delivery twice | A resent file with a new name, which looks like a new delivery |
| Delete marking | Nothing automatic. Compare the count of open rows with the source from time to time | Everything between two comparisons |
| Notice period, meaning of a column | Nothing automatic. A person, on a date | |

**A key that is unique per delivery is not unique in the table.** When a source
sends changes and the platform appends them, the same key arrives again with
every change, and a plain `unique` test on the source table fails from the second
delivery on. Test the key together with the delivery's id, or test it after the
step that keeps the latest version. The CLI has the same limit: pointed at a
folder with several deliveries it reports the repeats as duplicates, so its
server location has to name one delivery.

**An empty delivery passes every row check.** A file with only a header has no
duplicates, no nulls and no bad values, and the CLI passes it. That is right when
the contract allows a quiet day and wrong when it does not. If it does not, add a
minimum `rowCount` to the contract.

## The consumer side

| Clause | What checks it | What that misses |
|---|---|---|
| Column names and types | A dbt model contract ([dbt-layer-boundaries](../../DBT-LAYER-BOUNDARIES/SKILL.md#contracts)), before the table is built | The content. The build succeeds with a duplicated key |
| Required columns | A `not_null` constraint in the dbt contract where the platform enforces it, otherwise a `not_null` test | A test runs after the table is built, so consumers may already have read the bad rows |
| Grain | `unique` and `not_null` on the key, or a test on the combination of columns | |
| Freshness | A check on the served table itself: the CLI's `freshness` with an `element`, or the project's monitoring. Measure the last completed refresh, or size the limit for the longest quiet period | dbt source freshness looks at the input. It stays green when the source arrived and the model did not run |
| Ready-by time | A deadline in the orchestrator | A run that finished on time with yesterday's input |
| Retention | The CLI's `retention` checks that the oldest row is not older than the limit | It cannot show that rows were kept long enough. Compare the oldest date with the start of the history |
| What may be summed, what is left out, meaning | Nothing on the table. Copy the text into the column descriptions ([dbt-model-descriptions](../../DBT-MODEL-DESCRIPTIONS/SKILL.md)) and define the measure once in the semantic layer, if there is one | Any query that ignores it |
| Everything, once, after a change | A review of the output ([pipeline-output-review](../../PIPELINE-OUTPUT-REVIEW/SKILL.md)), which takes the contract as one of its inputs | It is done once, not on every run |

A dbt model contract and this contract are different things that share a word.
The dbt one is a build-time check on names and types, written for the project.
This one is an agreement with people outside it, and the dbt contract enforces
two of its clauses.

## Generating the checks

The CLI can derive dbt YAML from a contract. The two `export` commands print it,
and `datacontract dbt sync` writes tests into the project's files:

```bash
datacontract export dbt-sources purchasing.odcs.yaml
datacontract export dbt-models purchase_order_lines.odcs.yaml --server warehouse
datacontract dbt sync purchase_order_lines.odcs.yaml --server warehouse --dry-run
```

This saves typing and keeps the two in step, with these cautions:

- `--server` selects the SQL dialect of the types. Without it the `export`
  commands print Snowflake types: `NUMBER(18,2)` under an enforced contract, which
  does not build on PostgreSQL. Name the server the dbt project runs on. A source
  contract usually names only the place where files land, which gives file types,
  so replace the types in the `dbt-sources` output with those of the raw tables.

- `dbt sync` edits existing YAML files. Run it with `--dry-run`, show the user
  which files it names, and run it for real only after a yes.
- The generated file is a start, not full coverage. For the source example here
  the `dbt-sources` output has no test for the composite key and no freshness
  block, and it puts a plain `unique` on a key that repeats across deliveries.
- The `export` commands use tests from `dbt_utils` and `dbt_expectations`, which
  break the build in a project without those packages. `dbt sync` writes singular
  SQL tests instead and needs neither.
