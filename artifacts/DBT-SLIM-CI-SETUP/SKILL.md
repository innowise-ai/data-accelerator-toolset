---
name: dbt-slim-ci-setup
description: Setting up CI for a dbt Core project that checks every pull request without rebuilding the whole project - checks ordered by cost (SQLFluff, dbt parse, then build and test), Slim CI with state:modified+ and --defer against the production manifest, where that manifest comes from and how to tell when it is stale, a schema per pull request that is dropped afterwards, incremental models in CI, and promotion that changes targets rather than code. Ends with what a green run does not prove and hands the data check to pipeline-output-review. Use when adding or fixing CI for a dbt project, when CI rebuilds too much or selects the wrong models, or when pull requests interfere with each other in a CI schema.
---

# CI for a dbt project (Slim CI)

CI for a dbt project has two jobs: stop a pull request that breaks the project,
and cost little enough to run on every push. Building the whole project on every
push does the first and fails the second. Once a run takes forty minutes and a
warehouse's worth of credits, people push less often, batch unrelated changes
and start merging on red.

Slim CI builds only what the pull request changed, plus everything downstream of
it, and reads the unchanged parents from production. It is only as correct as
its comparison with production. Most of what goes wrong with it goes wrong
there, silently: the run is green and fast, and it checked the wrong models.

This skill assumes dbt Core; the commands were checked on dbt Core 1.12. The
examples use GitHub Actions. The steps are the same in any CI system, and
[references/github-actions.md](references/github-actions.md) has a complete
workflow with notes for GitLab.

Neighbours:

- Which checks a pipeline change needs at all, from unit tests to a canary:
  [pipeline-check-selection](../PIPELINE-CHECK-SELECTION/SKILL.md). This skill
  runs the dbt part of them on every pull request.
- Whether the data a passing run produced is right:
  [pipeline-output-review](../PIPELINE-OUTPUT-REVIEW/SKILL.md). See [What a
  green run does not prove](#what-a-green-run-does-not-prove).
- The build-and-verify loop while writing a model locally:
  [dbt-model-build-verify](../DBT-MODEL-BUILD-VERIFY/SKILL.md).
- A build that fails in CI:
  [dbt-build-failure-diagnosis](../DBT-BUILD-FAILURE-DIAGNOSIS/SKILL.md).
- Which tests to declare: [dbt-model-testing](../DBT-MODEL-TESTING/SKILL.md).

## Read what exists before proposing anything

CI touches credentials, shared schemas and the production job, so the first
step is reading, not writing:

- the current CI workflow, and the command it really runs;
- how CI gets a `profiles.yml`, and which target it uses;
- the project's `generate_schema_name` macro, if it overrides dbt's default
  (see [The schema macro decides where CI writes](#the-schema-macro-decides-where-ci-writes));
- how production runs: which orchestrator, which command, which commit, and
  what happens to `target/manifest.json` afterwards;
- `packages.yml` and whether `package-lock.yml` is committed;
- snapshots, and whether they use `target_schema`.

Then propose the change as a plan the team approves. The agent writes workflow
files, macros and profile templates. It does not create warehouse roles, does
not run anything against the production target, and runs the schema teardown
macro only after the user confirms which schemas it will drop.

## Order the checks by cost

| Stage | Needs the warehouse | Catches |
|---|---|---|
| `dbt deps` | No (network only) | Missing or unresolvable packages |
| SQLFluff on changed files | No warehouse queries; the dbt templater compiles the project through dbt | Style, and some correctness: ambiguous columns, implicit joins |
| `dbt parse` | No | A `ref` to a model that does not exist, YAML errors, Jinja syntax, duplicate names |
| `dbt build` on the selection | Yes | SQL that fails, unit tests, data tests, contracts |

A typo in a `ref` should cost ten seconds, not a warehouse start-up and ten
minutes of building its parents. Each stage runs only if the cheaper one before
it passed. `dbt parse` was checked with an unreachable database: it ran and
still caught the broken `ref`. `dbt compile` does connect, because macros such
as `run_query` and `dbt_utils.get_column_values` query the warehouse while
rendering. Slim CI's build compiles the selected models anyway, so a separate
compile stage adds a connection and no new check.

**`dbt deps` runs in every CI job.** `dbt_packages/` is not committed, so without
it the first macro from a package fails as "not found", which reads like a code
error. Commit `package-lock.yml` (dbt 1.7 and later) so CI installs exactly the
package versions production does. A version range that resolves differently in
CI and production lets a pull request pass against a package production does not
run. Cache `dbt_packages/` keyed on the lock file's hash.

**SQLFluff:** pin the dialect and use the dbt templater.

```ini
[sqlfluff]
dialect = snowflake
templater = dbt

[sqlfluff:templater:dbt]
project_dir = .
target = ci
```

The dbt templater renders the SQL that dbt would run, with the project's
macros and packages, so lint reports refer to real SQL. The plain `jinja`
templater is faster but has to guess what `ref` and package macros produce. The
dbt templater needs the `sqlfluff-templater-dbt` package, the adapter, `dbt
deps` already run, and a profile. The config leaves out `profiles_dir` on
purpose: a value there takes precedence over `DBT_PROFILES_DIR`, so lint would
look for the profile somewhere other than where CI keeps it and fail on every
pull request that changes a model. Pin the SQLFluff version alongside dbt: a new
release can add or change rules and turn CI red with no change to the code.

On an existing project, lint the files the pull request changed, not the whole
project. A first run over hundreds of legacy files fails on every one of them,
and a check that always fails teaches the team to ignore it. Fix the backlog in
its own pull request, or not at all.

## Build what changed, defer the rest

```bash
dbt build --select state:modified+ --defer --favor-state \
  --state prod-artifacts --target ci
```

**`--state prod-artifacts`** is a directory holding production's
`manifest.json`. `state:modified` compares the pull request's parsed project
with it, node by node: the SQL body, configs, the macros a node calls,
contracts, persisted descriptions.

**The `+`** adds every node downstream of a change. A change is checked where it
can break something, and that is in its children. A change to a staging model
that half the project reads selects half the project. That is the right
selection, not a Slim CI failure: the change really can break all of it.

**`--defer`** resolves every `ref` to a node outside the selection to the
relation the manifest names, which is production. The changed models build in
the CI schema on top of production parents, read-only, so nothing upstream is
rebuilt.

**`--favor-state`** matters for a CI schema reused across pushes. Without it,
dbt prefers a relation of the same name in the CI schema over the production
one. A model changed in the first push and reverted in the second is no longer
selected, but its first-push version is still in the CI schema, and the
children build on that. Verified on dbt 1.12: the deferred `ref` resolved to the
CI schema until `--favor-state` was added. A fresh schema per run avoids it as
well, at the cost of rebuilding everything the pull request touched on every
push.

`dbt build` runs a model's unit tests before building it and its data tests
after, and skips the children of anything that failed. That is the order a
reviewer wants.

**Print the selection before building it.**

```bash
dbt ls --select state:modified+ --state prod-artifacts --resource-type model
```

Read it into the job log. Zero models on a pull request that changed files
under `models/` means the comparison is broken. Hundreds of models on a one-line
change means either a widely used model changed, which is fine, or the manifest
is stale (next section). Both are visible in the list and invisible in a green
tick.

### What state:modified does not see

It compares files and parsed configs, so a change that lives elsewhere selects
nothing. Checked on dbt 1.12:

- **A project variable.** Changing a value under `vars:` in `dbt_project.yml`
  (or passing `--vars`) changes what a model's `var()` returns, and selects
  nothing. dbt 1.12 has a `state_modified_compare_vars` flag, but setting it
  did not change the selection. An environment variable read in SQL is the
  same. Add those models to the selection by hand:
  `--select "state:modified+ fct_orders+"`.
- **A deleted model.** There is nothing to build. A child still referring to it
  fails at `dbt parse`, which is the useful part. The production relation is
  not removed by CI.
- **Target-dependent config, the other way round.** Config that depends on
  `target.name` or an environment variable renders differently in CI than in
  production. dbt compares the unrendered config by default on 1.12. With the
  behaviour flag `state_modified_compare_more_unrendered_values` set to `false`,
  every such model was selected in every pull request. If the selection always
  contains the same unrelated models, check that flag.

## The production manifest decides what CI checks

Everything above depends on `prod-artifacts/manifest.json` describing
production. dbt writes `target/manifest.json` on every invocation; the
production job has to publish its copy after each successful run, to a fixed
place CI can read, such as an object storage path or an artifact of the
production workflow. Three properties make it correct:

- **Written with the production target.** Deferral uses the database and schema
  recorded in the manifest. A manifest parsed with the CI or a dev target sends
  every deferred `ref` to that environment's schemas.
- **Written from what production built, not only from what was merged.** If main
  has a model that the production job has not built yet, a pull request that
  defers to it reads a relation that does not exist.
- **Written by the same dbt version, with the same behaviour flags.** Flag
  defaults change between versions, and they change what counts as modified
  (the previous section shows one). Upgrade dbt in production and CI together.

The alternative is to build the manifest in CI: check out the base commit and
run `dbt parse --target prod` there, which needs no warehouse connection. It is
never missing, but it describes main rather than what production built, so it is
only right where production deploys every merge promptly.

**A missing manifest should fail the job.** dbt stops by itself with `Got a
state selector method, but no comparison manifest`. Do not write a fallback
around it. Falling back to a cached old copy gives a wrong selection with no
warning. Falling back to a full build is correct but costs what Slim CI exists to
save, and nobody notices that publishing broke.

### How a stale manifest makes CI lie

On a pull request, GitHub Actions checks out the merge of the branch into main.
Compared with a manifest from the current main, the difference is exactly the
pull request. Compared with a manifest from last Tuesday, every change merged
since then looks like part of this pull request: CI builds those models too, and
when one of them fails, it fails here, on a change that did not touch it. The
opposite also happens: a CI system that checks out the branch alone, with no
merge, compares an old branch with a newer manifest, and main's recent changes
appear as this pull request reverting them.

Make the manifest's age visible. Environment variables prefixed
`DBT_ENV_CUSTOM_ENV_` are recorded in the manifest's `metadata.env`, so the
production job can stamp the commit it ran:

```bash
# production job
DBT_ENV_CUSTOM_ENV_GIT_SHA="$(git rev-parse HEAD)" dbt build --target prod
```

```bash
# CI, after fetching the manifest (needs full history: fetch-depth: 0)
prod_sha=$(jq -r '.metadata.env.GIT_SHA // empty' prod-artifacts/manifest.json)
jq -r '.metadata | "manifest \(.generated_at), dbt \(.dbt_version)"' prod-artifacts/manifest.json
if [ -z "$prod_sha" ]; then
  echo "::error::manifest has no GIT_SHA; cannot tell what production ran"; exit 1
fi
git log --oneline "$prod_sha..origin/main" -- models macros snapshots seeds dbt_project.yml packages.yml
```

An empty list means production has run everything on main that dbt reads. A
non-empty list names the commits whose models will appear in this pull request's
selection. Whether that warns or fails is a team decision; either way it is in
the log, next to the selection.

## One schema per pull request

```yaml
# profiles.yml (the ci target; credentials come from CI secrets)
ci:
  type: snowflake
  schema: "ci_pr_{{ env_var('DBT_PR_NUMBER') }}"
  # account, user, role, database, warehouse from env_var(...)
```

A CI schema shared by all pull requests lets two runs build `fct_orders` into
the same place at once. One pull request's tests then read the other's table,
and the pass or fail lands on the wrong change. A schema per pull request ends
that. Two pushes to the same pull request can still overlap, so let a new push
cancel the running job (`concurrency` with `cancel-in-progress` on GitHub
Actions).

### The schema macro decides where CI writes

Models with a custom schema (`+schema: marts`) go through `generate_schema_name`.
dbt's default prefixes the target schema, so CI writes `ci_pr_42_marts`. Many
projects override it so production gets clean names, and an override that
returns the custom schema as is for every target makes CI write into the
production `marts` schema. Before the first CI run, read the macro and make sure
the plain name is used on the production target only:

```sql
{% macro generate_schema_name(custom_schema_name, node) -%}
    {%- if custom_schema_name is none -%}
        {{ target.schema }}
    {%- elif target.name == 'prod' -%}
        {{ custom_schema_name | trim }}
    {%- else -%}
        {{ target.schema }}_{{ custom_schema_name | trim }}
    {%- endif -%}
{%- endmacro %}
```

Snapshots configured with the legacy `target_schema` do not go through this
macro: from CI they write to the production snapshot schema. Checked on dbt
1.12, a snapshot with `target_schema='snapshots'` built into `snapshots`, and
one with `schema: snapshots` (dbt 1.9 and later) into `ci_pr_44_snapshots`.
Move them to `schema`, or keep snapshots out of CI with
`--exclude "resource_type:snapshot"`.

The CI role is the net under both mistakes. Give it rights to create schemas in
the CI database and to read the production relations it defers to, and no write
access to production. Then a wrong schema macro fails the run instead of
overwriting a production table.

The CI schemas hold models built from production data, so they need the same
access rules as production. If the project carries personal data, see
[sensitive-data-handling](../SENSITIVE-DATA-HANDLING/SKILL.md).

### Drop it afterwards

A schema per pull request is also a schema per pull request left behind. Drop
them when the pull request closes. The macro below asks the warehouse for the
schemas named `ci_pr_<n>` or `ci_pr_<n>_*` and drops those, and refuses to run
on any target but CI. It reads the warehouse, not the project's models, because
the models describe one commit: a pull request that renamed a custom schema
between pushes left the old schema behind, and no later commit's models name
it.

```sql
{% macro drop_pr_schemas() %}
  {% set base = target.schema | lower %}
  {% if target.name != 'ci' or not base.startswith('ci_pr_') %}
    {{ exceptions.raise_compiler_error(
        "drop_pr_schemas runs only on the ci target with a ci_pr_ schema, not "
        ~ target.name ~ "/" ~ target.schema) }}
  {% endif %}
  {% set found = run_query(
      "select schema_name from information_schema.schemata"
      ~ " where lower(catalog_name) = '" ~ target.database | lower ~ "'") %}
  {% for schema in found.columns[0].values() %}
    {% if schema | lower == base or (schema | lower).startswith(base ~ '_') %}
      {% do log("dropping schema " ~ schema, info=true) %}
      {% do adapter.drop_schema(api.Relation.create(database=target.database, schema=schema)) %}
    {% endif %}
  {% endfor %}
{% endmacro %}
```

```bash
DBT_PR_NUMBER=42 dbt run-operation drop_pr_schemas --target ci
```

The prefix check uses `ci_pr_42` and `ci_pr_42_`, so pull request 4 never drops
schemas of pull request 42. Checked on dbt 1.12 with DuckDB: for pull request
79 it dropped `ci_pr_79_marts` and `ci_pr_79_finance_v1`, a schema no model
named any more. It left `ci_pr_790` and production's `marts` alone, and it
refused the production target. The query works where
`information_schema.schemata` is scoped to the connection's database or
catalog: Snowflake, Databricks, Postgres, DuckDB. On BigQuery, read
`` `region-<location>`.INFORMATION_SCHEMA.SCHEMATA `` instead. A model that sets
its own `database` writes outside `target.database`, so run the macro once per
such database.

The close event alone is not enough. A teardown job that failed, was cancelled
or never started leaves its schemas, and nobody looks at them until the storage
bill does. Add a scheduled sweep: list the schemas starting with `ci_pr_`, ask
the CI system which of those pull requests are still open, and drop the rest.
The macro reads the warehouse, so the sweep can run it from main for a pull
request whose branch main never saw.

## Incremental models in CI run as full builds

A CI schema starts empty, so an incremental model's first build there has no
existing table, `is_incremental()` is false, and the model builds in full.
Checked on dbt 1.12: the CI build of a changed incremental model ran its
full-build branch. The incremental branch, which holds the filter and the
merge key where most incremental bugs are, never ran.

Clone the production tables of the selected incremental models into the CI
schema first, then build:

```bash
dbt clone --select "state:modified+,config.materialized:incremental" \
  --state prod-artifacts --target ci --full-refresh
dbt build --select state:modified+ --defer --favor-state \
  --state prod-artifacts --target ci
```

On a warehouse with zero-copy cloning (Snowflake, Databricks, BigQuery),
`dbt clone` (dbt 1.6 and later) creates a clone of the production table, and the
following build runs the incremental branch against production history.
Where the adapter cannot clone, dbt creates a view pointing at production
instead, and the model is rebuilt in full; DuckDB does this. One incremental run
over one day of new data is still not a test of late data or reruns; see
[dbt-incremental-strategy](../DBT-INCREMENTAL-STRATEGY/SKILL.md) and the
incremental row of [pipeline-check-selection](../PIPELINE-CHECK-SELECTION/SKILL.md#pick-by-what-changed).

`--full-refresh` matters from the second push on. The pull request keeps its
schema between pushes, and by default `dbt clone` leaves an existing relation
in place. Without the flag, the second push's build runs the incremental branch
on the table the first push's CI build wrote, not on production's. Checked on
dbt 1.12: a second clone into a reused schema reported `No-op` and kept the CI
table, and with `--full-refresh` it replaced it.

## Optional: build empty first

`dbt build --empty` (dbt 1.8 and later) builds the selected models with every
`ref` and source limited to zero rows. It proves the SQL runs against real
column names and types without scanning data. Tests pass on empty tables
(checked on dbt 1.12), so it proves nothing about results. Use it as a stage
before the real build when the selection is expensive, never instead of it.

## Promotion: same code, different targets

A dbt project usually runs in three places: developers' own schemas, CI's
schema per pull request, and production on a schedule, sometimes with a
staging environment that builds the whole project after each merge. What
differs between them is the target: credentials, database and schema, threads,
warehouse size. All of that lives in `profiles.yml` and in target-aware config
in `dbt_project.yml`. The model SQL does not differ.

Logic like `{% if target.name == 'prod' %}` inside a model's SQL means CI tested
code that production does not run. The one common exception is limiting how much
data dev and CI read, for example a date filter on non-production targets. It
changes how much is read, not what a row means, and it belongs in one macro so
it is visible. It also means CI says nothing about results over the full
history.

Production runs a commit that passed CI, with the same pinned dbt, adapter and
package versions, and publishes its manifest afterwards. That closes the loop:
the next pull request is compared with what production actually built.

## What a green run does not prove

A passing Slim CI run proves that the changed models and their children build
against production parents and pass the tests the project declares. It does not
prove:

- **That the output is right.** Tests check only what someone declared. A join
  that fans out a small share of rows, a filter that drops one source, a metric
  that shifts by a few percent, all pass unless a test was written for exactly
  that. Compare the CI schema's output with production's before merging a change
  meant to keep the numbers, or with the stated expected change otherwise: row
  accounting, key uniqueness and drift, as in
  [pipeline-output-review](../PIPELINE-OUTPUT-REVIEW/SKILL.md). The CI schema
  next to production is exactly the setup that review needs.
- **Results at production volume**, if dev and CI limit the data they read.
- **The incremental path over time**: late data, reruns, a backfill overlapping
  a scheduled run.
- **The production run itself**: its run time and cost over the whole DAG, the
  orchestrator, grants, source freshness, and consumers outside dbt such as
  dashboards and exports.
- **Anything `state:modified` did not select**: variables, environment
  variables.

Say in the pull request which of these the change needs and how they were
covered, or that they were not.

## What to report

When proposing or changing a CI setup, report:

- the stages, in order, with the exact command for each;
- where the production manifest comes from, how CI fetches it, and how its age
  is checked;
- the CI schema naming, the `generate_schema_name` result for the CI target, and
  any node that writes outside the PR schema (legacy snapshots);
- the CI role's rights, as requested from whoever owns the warehouse;
- how schemas are dropped, and the sweep that catches what the close event
  missed;
- what the setup does not check, from the previous section.
