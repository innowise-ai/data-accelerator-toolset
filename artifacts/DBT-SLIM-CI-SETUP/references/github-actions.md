# A complete Slim CI workflow for GitHub Actions

The workflow below puts the stages of [SKILL.md](../SKILL.md) together for a
Snowflake project. Adapt three things to the project: the warehouse
environment variables, the step that fetches the production manifest, and the
model paths. Pin the versions in `requirements-ci.txt` to the ones production
runs.

```text
# requirements-ci.txt
dbt-core==1.12.8
dbt-snowflake==<the version production runs>
sqlfluff==<pinned>
sqlfluff-templater-dbt==<same as sqlfluff>
```

```yaml
# .github/workflows/dbt-ci.yml
name: dbt CI

on:
  pull_request:
    types: [opened, synchronize, reopened, closed]

# A new push cancels the running job for the same pull request, and closing the
# pull request cancels it before the teardown runs.
concurrency:
  group: dbt-ci-${{ github.event.pull_request.number }}
  cancel-in-progress: true

env:
  DBT_PR_NUMBER: ${{ github.event.pull_request.number }}
  DBT_PROFILES_DIR: ${{ github.workspace }}/ci
  SNOWFLAKE_ACCOUNT: ${{ secrets.SNOWFLAKE_ACCOUNT }}
  SNOWFLAKE_CI_USER: ${{ secrets.SNOWFLAKE_CI_USER }}
  SNOWFLAKE_CI_PRIVATE_KEY: ${{ secrets.SNOWFLAKE_CI_PRIVATE_KEY }}

jobs:
  build:
    if: github.event.action != 'closed'
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0          # the manifest age check reads history

      - uses: actions/setup-python@v5
        with:
          python-version: "3.12"
          cache: pip
          cache-dependency-path: requirements-ci.txt

      - run: pip install -r requirements-ci.txt

      - uses: actions/cache@v4
        with:
          path: dbt_packages
          key: dbt-packages-${{ hashFiles('package-lock.yml') }}

      - run: dbt deps

      - name: Fetch the production manifest
        # Replace with the copy from wherever the production job publishes
        # target/manifest.json after each successful run. No fallback: a
        # missing manifest fails the job.
        run: |
          mkdir -p prod-artifacts
          <copy manifest.json from the production location> prod-artifacts/manifest.json

      - name: Check the manifest's age
        run: |
          prod_sha=$(jq -r '.metadata.env.GIT_SHA // empty' prod-artifacts/manifest.json)
          jq -r '.metadata | "manifest \(.generated_at), dbt \(.dbt_version)"' prod-artifacts/manifest.json
          if [ -z "$prod_sha" ]; then
            echo "::error::manifest has no GIT_SHA; cannot tell what production ran"
            exit 1
          fi
          behind=$(git log --oneline "$prod_sha..origin/${{ github.base_ref }}" -- \
            models macros snapshots seeds dbt_project.yml packages.yml)
          if [ -n "$behind" ]; then
            echo "::warning::production has not run these commits; their models will appear in this selection"
            echo "$behind"
          fi

      - name: Lint changed models
        run: |
          files=$(git diff --name-only --diff-filter=d \
            "origin/${{ github.base_ref }}...HEAD" -- 'models/*.sql')
          if [ -n "$files" ]; then
            sqlfluff lint $files
          else
            echo "no changed models to lint"
          fi

      - run: dbt parse --target ci

      - name: Show the selection
        run: dbt ls --select state:modified+ --state prod-artifacts --resource-type model --target ci

      - name: Clone production incremental models into the PR schema
        run: |
          dbt clone --select "state:modified+,config.materialized:incremental" \
            --state prod-artifacts --target ci --full-refresh

      - name: Build and test what changed
        run: |
          dbt build --select state:modified+ --defer --favor-state \
            --state prod-artifacts --target ci

  teardown:
    if: github.event.action == 'closed'
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-python@v5
        with:
          python-version: "3.12"
          cache: pip
          cache-dependency-path: requirements-ci.txt
      - run: pip install -r requirements-ci.txt
      - run: dbt deps
      - run: dbt run-operation drop_pr_schemas --target ci
```

`ci/profiles.yml` holds the `ci` target with `schema: "ci_pr_{{
env_var('DBT_PR_NUMBER') }}"` and reads every credential through `env_var`, so
no secret is committed. The `Lint changed models` step quotes `models/*.sql`
for git, not for the shell: a git pathspec `*` also matches `/`, so it covers
every subdirectory.

The checkout on a `pull_request` event is the merge of the branch into the base
branch, which is what makes the comparison with a current manifest exactly the
pull request's change.

## The production side

The production job stamps the commit it runs and publishes the manifest only
after a successful run:

```bash
export DBT_ENV_CUSTOM_ENV_GIT_SHA="$(git rev-parse HEAD)"
dbt build --target prod
# then copy target/manifest.json to the location CI fetches from
```

Publishing after a failed run would describe models that production did not
build.

## The sweep

Close events are missed when a teardown job fails or is cancelled. A scheduled
workflow catches what they leave:

1. List the open pull requests:
   `gh pr list --state open --limit 1000 --json number --jq '.[].number'`.
   Without `--limit`, `gh` returns at most 30, and every open pull request
   past the thirtieth looks closed. If the list comes back with as many numbers
   as the limit, stop the sweep: it may be cut short.
2. List the `ci_pr_` schemas in the CI database. This query is warehouse
   specific; on Snowflake, `show terse schemas in database <ci database>`.
3. For each pull request number found in a schema name and not in the open
   list, run `dbt run-operation drop_pr_schemas --target ci` with
   `DBT_PR_NUMBER` set to that number.

Step 3 reuses the teardown macro. It lists the schemas from the warehouse, not
from main's models, so it also drops a schema that only the closed pull
request's branch created. It has the same guard against touching anything
outside `ci_pr_<n>`.

## GitLab CI

The stages and commands are the same. What changes:

- The pull request number is `CI_MERGE_REQUEST_IID`, in pipelines that run for
  merge requests. Set `DBT_PR_NUMBER` from it.
- Use merged results pipelines where they are available, so the pipeline runs on
  the merge with the target branch. A merge request pipeline on the source
  branch alone compares an old branch with a newer manifest, and main's recent
  changes appear as this merge request reverting them. The lint diff base is
  `CI_MERGE_REQUEST_DIFF_BASE_SHA`.
- Mark the jobs `interruptible: true` and turn on auto-cancel of redundant
  pipelines, the equivalent of `cancel-in-progress`.
- For teardown, give the build job a per-merge-request environment whose
  `on_stop` job runs `drop_pr_schemas`, and keep the scheduled sweep as the
  backstop.
