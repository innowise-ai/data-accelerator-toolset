# Skill catalog

Human-readable index of every artifact in this catalog, generated from
[`index.json`](../index.json) (`toolset_ref: refs/tags/v1.7.0`, schema version 2).
Regenerate this file whenever artifacts are added, removed or re-described in
the index — it is a rendering of `index.json`, not a second source of truth.

96 artifacts today: 50 data-engineering specific (dbt, Snowflake, Spark, Databricks, Airflow, connectors that feed pipelines,
profiling of new sources, incremental extraction from any source, PostgreSQL extraction, change data capture, idempotent writes, backfills, schema changes, incident reports, data contracts, unused table retirement, Cortex agent regression checks, Python pipeline code, sensitive data handling, stack-agnostic pipeline quality and monitoring, lakehouse
layering, job orchestration, streaming queries and metric definitions), 8 for Power BI, 8 for Tableau,
5 for containers, local environments and Kubernetes, 2 for infrastructure as code, 1 for database administration, and 22
general skills, three of them for Go modules and the rest for any stack. All are `on-demand` except
`DOCKER-DATA-LOSS-CONFIRMATION`, which is `always`: it installs into every
project that uses Docker, because losing a data volume is not something a team
should have to remember to ask protection against.
An `on-demand` artifact is used when the task calls for it, rather than always
loading it. `Applies to` shows the `applies_to` restriction from the index; "any"
means the artifact carries no language/framework restriction. `Scope` is `project`
unless noted — a `project`-scope artifact is selected by what the project is;
`user`-scope reflects a personal preference instead.

An artifact is only installed into a project if `accelerator-setup`'s
questionnaire and scan match it — this list is the full menu, not what any
one project gets.

## Data engineering (50)

| Skill | Applies to | Topic(s) | What it does |
|---|---|---|---|
| **Structure Airflow DAGs for safe, cheap imports** (`AIRFLOW-DAG-STRUCTURE`) | airflow | orchestration | Structures Airflow DAGs so nothing expensive or fragile runs at import time. |
| **Test Airflow DAGs before they reach the scheduler** (`AIRFLOW-DAG-TESTING`) | airflow | testing | Tests Airflow DAGs in layers the scheduler would otherwise test first: an import test that matches production, assertions on the dependencies and trigger rules that matter, callables tested without an Airflow context, and one full run with dag.test(). |
| **Diagnose a failed or stuck Airflow run before changing the DAG** (`AIRFLOW-RUN-FAILURE-DIAGNOSIS`) | airflow | debugging | Sorts a failed, stuck or missing Airflow run into a bug in the task or a scheduler, worker or capacity problem, from task states and logs, and says how to re-run it safely. |
| **Plan and run a backfill that changes only what it should** (`BACKFILL-PLANNING`) | sql, python | orchestration, data-quality | Plans a backfill or replay of historical data so it rewrites only the intended window, can be paused, resumed and rolled back, and ends with a reconciliation of what changed and a notice to the people who read the numbers. |
| **Keep a configuration form in step with the code that reads it** (`CONFIG-FORM-SCHEMA-ALIGNMENT`) | any | code-review | Checks that a component's config type, its JSON Schema and its UI schema describe the same fields, so a setting saved in the form is the setting that runs. |
| **Harden a scheduled connector against silently dropped connections** (`CONNECTOR-CONNECTION-HARDENING`) | any | ingestion, code-review | Makes a connector that runs on a schedule survive connections that die while it is idle, and fail fast instead of hanging when they do. |
| **Write a data contract with a source or with a table's consumers** (`DATA-CONTRACT-WRITING`) | any | data-quality, ingestion | Drafts the agreement with a source system, or the promise to the consumers of a served table, as a validated Open Data Contract Standard file, with a list of open points for the owner. |
| **Write up a data incident once its cause is known** (`DATA-INCIDENT-REPORT`) | any | debugging, writing | Turns a finished diagnosis into an incident record, draft messages to the data's consumers and to the source owner, and an incident log entry. |
| **Trace wrong data when the pipeline succeeded** (`DATA-INCIDENT-TRACING`) | any | debugging, data-quality | Traces wrong data back to the code that produced it when the pipeline reported success. |
| **Build data quality controls: table checks, quarantine, release diff, scorecards** (`DATA-QUALITY-CONTROLS`) | any | data-quality, ingestion | Builds the controls that check each table's freshness, volume and integrity, keep invalid records out of published data, show what each publish changes, and score data quality per source and stage. |
| **Design Databricks declarative pipelines: table types, expectations, CDC** (`DATABRICKS-DECLARATIVE-PIPELINE-DESIGN`) | databricks | ingestion, data-modeling, data-quality | Designs Lakeflow pipelines (formerly DLT): a streaming table or materialized view per dataset, expectations, AUTO CDC and Auto Loader ingestion, without a full refresh losing history. |
| **Design Databricks jobs that retry and repair without duplicating data** (`DATABRICKS-JOB-DESIGN`) | databricks | orchestration | Designs Lakeflow Jobs so that retries, repairs, queued runs and triggers never write the same data twice, with the right compute for each task. |
| **Change Unity Catalog access without over-granting** (`DATABRICKS-UNITY-CATALOG-ACCESS-CHANGE`) | databricks | security, database-administration | Grants, revokes and restricts access in Databricks Unity Catalog with the smallest change that does the job, after tracing every path through which access is inherited. |
| **Diagnose a failing dbt build from compiled SQL** (`DBT-BUILD-FAILURE-DIAGNOSIS`) | dbt | debugging | Diagnoses a failing dbt build from the compiled SQL rather than the error text. |
| **Trace a dbt column upstream and downstream** (`DBT-COLUMN-LINEAGE`) | dbt | data-modeling | Traces where a dbt model's column came from and what depends on it, without reading SQL by hand across the model chain. Requires dbt Cloud + MCP server. |
| **Choose a dbt incremental strategy and unique key** (`DBT-INCREMENTAL-STRATEGY`) | dbt | data-modeling, performance | Chooses an incremental strategy and unique key that survive late data and schema drift. |
| **Define what belongs in each dbt layer** (`DBT-LAYER-BOUNDARIES`) | dbt | data-modeling, data-quality | Establishes what belongs in each dbt layer and why the boundaries hold. |
| **Migrate legacy SQL and ETL jobs into dbt, from triage to decommission** (`DBT-LEGACY-SQL-MIGRATION`) | dbt | refactoring, data-modeling | Triages legacy jobs by consumer, moves them into dbt one domain at a time, reconciles each port with the original once and over a parallel run, and retires the legacy path. |
| **Build and verify a new dbt model** (`DBT-MODEL-BUILD-VERIFY`) | dbt | data-modeling | Runs the build-and-verify loop for a new dbt model instead of stopping at compile. |
| **Write dbt model and column descriptions** (`DBT-MODEL-DESCRIPTIONS`) | dbt | documentation | Writes model and column descriptions that state what the SQL cannot. |
| **Refactor a dbt model and prove output is unchanged** (`DBT-MODEL-REFACTORING`) | dbt | refactoring | Restructures a dbt model while proving its output did not change. |
| **Pick dbt data tests for each column role, and whether they warn or block** (`DBT-MODEL-TESTING`) | dbt | testing, data-quality | Picks dbt data tests that catch real defects for each column role, adds the freshness and volume checks column tests miss, and decides which failures block. |
| **Set up dbt CI that builds only what a pull request changed** (`DBT-SLIM-CI-SETUP`) | dbt | testing, development-process | Sets up Slim CI for a dbt project: cheap checks first, then state:modified+ deferred to production in a schema per pull request. |
| **Apply a Debezium change stream so replays and deletes converge** (`DEBEZIUM-CDC-PIPELINE-DESIGN`) | sql, python | ingestion, database-administration | Sets up Debezium change data capture on PostgreSQL, MySQL or SQL Server without harming the source, then applies the events with a merge guarded by log position so duplicates, replays, out-of-order events and deletes leave the target equal to the source. |
| **Maintain Delta tables without losing the versions readers still need** (`DELTA-TABLE-MAINTENANCE`) | spark, databricks | performance, database-administration | Keeps Delta Lake tables fast to read with compaction and the right layout, and sets VACUUM retention from who still reads old versions. |
| **Split a monolithic ETL function into testable units** (`ETL-DECOMPOSITION`) | python | refactoring, orchestration | Splits a monolithic extract-transform-load function into testable units with I/O at the edges. |
| **Make a pipeline write safe to re-run, and prove it** (`IDEMPOTENT-WRITE-DESIGN`) | sql, python | ingestion, orchestration, data-quality | Designs loads and transformations so that a retry, repair or backfill of the same window leaves the same result, and proves it by running the window twice. |
| **Extract incrementally from any source without missing late or deleted rows** (`INCREMENTAL-EXTRACTION-DESIGN`) | any | ingestion, data-quality | Designs or reviews the extract step of an ingestion pipeline from a database, an API, files or a SaaS tool: the extraction mode, a watermark proven trustworthy, an overlap for late changes, delete handling, immutable raw landing, and API paging, retries and completeness checks. |
| **Turn a requested metric into a definition that can be implemented twice** (`KPI-DEFINITION-BUILDING`) | any | data-modeling | Turns a metric requested in words into a specification precise enough that two independent implementations produce the same number. |
| **Define what belongs in each medallion layer, on any platform** (`MEDALLION-LAYER-BOUNDARIES`) | any | data-modeling, ingestion | Sets what bronze, silver and gold each hold and must not hold, how data moves between them safely, and where quality checks sit, for Fabric, Databricks, plain Spark or dbt. |
| **Reconcile migrated data with the legacy warehouse, column by column** (`MIGRATION-DATA-RECONCILIATION`) | any | data-quality | Compares data moved from a legacy warehouse (SAP BW, Teradata, Oracle) with its lakehouse copy, separates format differences from real ones, and reports only the real ones. |
| **Generate SQL from natural language, validated before it runs** (`NL2SQL-QUERY-VALIDATION`) | sql | data-quality | Generates SQL from natural language without letting an unvalidated query reach the database. |
| **Pick the cheapest checks a pipeline change needs** (`PIPELINE-CHECK-SELECTION`) | any | testing, data-quality | Selects the cheapest checks that would actually catch the regression a change can cause. |
| **Set up pipeline monitoring that catches stale or wrong data first** (`PIPELINE-OBSERVABILITY-DESIGN`) | any | data-quality, orchestration | Designs the standing monitoring of data pipelines: an SLA for each dataset people act on, freshness, volume, quality and run-health signals, stored run metrics, thresholds from trailing baselines, and alerts an on-call engineer can act on, so the dataset's owner learns of a problem before its readers do. |
| **Review the data a pipeline run actually produced** (`PIPELINE-OUTPUT-REVIEW`) | any | code-review, data-quality | Reviews the data a pipeline run actually produced, not just whether tests passed. |
| **Extract from PostgreSQL incrementally without straining the production database** (`POSTGRES-SOURCE-EXTRACTION`) | postgres | ingestion, performance | Reads a PostgreSQL source in batches by (updated_at, id) that neither skip nor repeat rows, keeps each batch on an index, and keeps the job's transactions, timeouts and connections from hurting the application that owns the database. |
| **Test pipeline code with pytest, mocking I/O** (`PYTEST-DATA-PIPELINES`) | python | testing | Tests data pipeline code with pytest, mocking at the I/O boundary. |
| **Implement SCD Type 2 with correct validity intervals** (`SCD2-IMPLEMENTATION`) | sql | data-modeling | Implements Slowly Changing Dimension Type 2 in SQL with correct validity intervals. |
| **Change a shared schema without breaking its readers** (`SCHEMA-EVOLUTION-PLANNING`) | sql, python | data-modeling, data-quality | Plans a column add, rename, drop or type change on a table or event schema that others read: finds the readers, classifies the change, and rolls a breaking one out in steps so every reader keeps working, with the specifics of Avro, Delta Lake, Iceberg, Parquet and the main warehouses. |
| **Decide what personal data a model may carry** (`SENSITIVE-DATA-HANDLING`) | any | security | Decides what personal data a model may carry, and keeps deletion possible later. |
| **Check a Cortex agent for regressions before a change ships** (`SNOWFLAKE-CORTEX-AGENT-REGRESSION-CHECK`) | snowflake | testing, data-quality | Runs a fixed question set against a Cortex agent before and after a change and reports, per question, what got worse, what got better and what cannot be judged. |
| **Find Snowflake queries worth optimising** (`SNOWFLAKE-COST-HOTSPOTS`) | snowflake | performance, database-administration | Finds the Snowflake queries actually worth optimising and reads the metrics that point at a fix. |
| **Restore grants after Snowflake objects are recreated** (`SNOWFLAKE-GRANT-RESTORE`) | snowflake | data-quality | Restores access after Snowflake objects are recreated, without guessing at roles. |
| **Diagnose one Snowflake query from its profile** (`SNOWFLAKE-QUERY-PROFILE-DIAGNOSIS`) | snowflake | performance, debugging, database-administration | Diagnoses one Snowflake query from its profile and operator statistics. |
| **Rewrite Snowflake SQL without changing results** (`SNOWFLAKE-QUERY-REWRITE`) | snowflake | performance, refactoring | Rewrites a Snowflake query for performance without changing its results. |
| **Repair Snowflake semantic view drift** (`SNOWFLAKE-SEMANTIC-VIEW-DRIFT`) | snowflake | data-modeling, data-quality | Finds where a semantic view no longer matches its tables and repairs it without losing hand-written descriptions. |
| **Profile a new source before writing its contract or pipeline** (`SOURCE-DATA-PROFILING`) | any | ingestion, data-quality | Counts what a new source actually sends, from file formats and keys to orphans, missing days and personal data, and marks each finding as a question for the data contract or a rule for the pipeline. |
| **Tune a slow Spark job from its Spark UI evidence** (`SPARK-JOB-TUNING`) | spark, databricks | performance, debugging | Finds the stage and the cause that dominate a slow or memory-failing Spark job, fixes that cause and measures the result. |
| **Design Spark streaming queries that restart without loss or duplicates** (`SPARK-STREAMING-QUERY-DESIGN`) | spark, databricks | ingestion | Designs Structured Streaming queries outside declarative pipelines so that restarts, code changes and failures neither skip nor repeat data, and state stays bounded. |
| **Find tables nobody reads and retire them without breaking a reader** (`UNUSED-TABLE-RETIREMENT`) | any | database-administration, performance | Finds warehouse tables, views and columns that nobody reads, from query history that covers the business calendar, and prepares their retirement: owner, deprecation, archive, then drop. |

## Power BI (8)

Read a Power BI Project (PBIP): the semantic model as TMDL or `model.bim`, and the report definition.

| Skill | Applies to | Topic(s) | What it does |
|---|---|---|---|
| **Prepare a semantic model so Copilot answers from the measures you defined** (`POWER-BI-COPILOT-READINESS`) | power-bi | data-modeling, analytics | Decides what Power BI Copilot can bind a question to, and checks that an answer or a drafted measure used the measure that was meant. |
| **See what a connection swap breaks, and prove the numbers** (`POWER-BI-DATASOURCE-MIGRATION`) | power-bi | refactoring | Works out what in a Power BI model will not survive a warehouse connection swap, and proves the report still returns the same numbers afterwards. |
| **Judge a DAX function by the measures that call it** (`POWER-BI-FUNCTION-IMPACT`) | power-bi | refactoring | Judges a user-defined function before it is introduced or changed, by proving each caller still matches the calculation it replaced. |
| **Translate a metric between SQL and DAX without changing the number** (`POWER-BI-MEASURE-TRANSLATION`) | power-bi | data-modeling, analytics | Rewrites an existing metric from SQL into DAX or from DAX into SQL, and treats the result as unchecked until the same grain and filters return the same number. |
| **Assess an inherited semantic model before changing it** (`POWER-BI-MODEL-AUDIT`) | power-bi | debugging | Assesses a semantic model and the report on it from the project folder: what is in it, which dependencies make a change risky, and what this folder cannot call unused. |
| **Review what changed between two Power BI project versions** (`POWER-BI-MODEL-DIFF`) | power-bi | code-review | Compares two versions of a Power BI Project by what changed in the model and the report, and separates changes that can move a number from format strings, descriptions, and cosmetic edits. |
| **Find out why a Power BI report is slow before rewriting it** (`POWER-BI-PERFORMANCE-DIAGNOSIS`) | power-bi | performance | Establishes which of three problems is slow — refresh, an interaction's query, or rendering — and requires a measurement before anything is rewritten. |
| **Write a report FAQ from the model, not from memory** (`POWER-BI-REPORT-FAQ`) | power-bi | documentation | Writes a report FAQ from the Power BI Project and a screenshot of the landing page, taking each metric definition from the measure description rather than from the formula. |

## Tableau (8)

Read a workbook's XML (`.twb`, or the one inside a `.twbx`) and its data sources.

| Skill | Applies to | Topic(s) | What it does |
|---|---|---|---|
| **Build cohort, trend and ranking calculations that survive filters** (`TABLEAU-ANALYTICAL-CALCS`) | tableau | data-modeling | Implements known metric shapes in Tableau by choosing between a row-level expression, a level-of-detail expression and a table calculation, and knowing which filters change the answer. |
| **Write a dashboard FAQ from the workbook, not from memory** (`TABLEAU-DASHBOARD-FAQ`) | tableau | documentation | Documents an existing Tableau dashboard from its workbook file and a screenshot of the landing view, taking each metric definition from the workbook rather than inferring one. |
| **Repoint a Tableau workbook at a new warehouse safely** (`TABLEAU-DATASOURCE-MIGRATION`) | tableau | refactoring | Works out what in a workbook will not survive a connection swap, and proves the dashboard still produces the same numbers afterwards. |
| **Translate a metric between SQL and a level-of-detail expression without changing the number** (`TABLEAU-MEASURE-TRANSLATION`) | tableau | data-modeling, analytics | Rewrites an existing metric in either direction between SQL and a FIXED, INCLUDE or EXCLUDE expression, stating the grains and filter positions the number depends on. |
| **Find out why a Tableau dashboard is slow before rewriting it** (`TABLEAU-PERFORMANCE-DIAGNOSIS`) | tableau | performance | Establishes which interaction is slow and where the time actually goes — the queries, Tableau's own compute, or rendering — before anything is rewritten. |
| **Define Pulse metrics so the insight matches the warehouse number** (`TABLEAU-PULSE-READINESS`) | tableau | data-modeling, analytics | Defines a Pulse metric from a published data source so the generated insight is about the intended number, and checks an existing insight by recomputing the comparison. |
| **Assess an inherited Tableau workbook before changing it** (`TABLEAU-WORKBOOK-AUDIT`) | tableau | debugging | Assesses a workbook nobody on the team built: what is in it, which dependencies make a change risky, and what the file cannot tell you. |
| **Review what changed between two Tableau workbook versions** (`TABLEAU-WORKBOOK-DIFF`) | tableau | code-review | Compares two versions of a workbook by inventory rather than by text, and separates the differences that can move a number from the ones that cannot. |

The metric definition both platforms implement is a separate, stack-agnostic artifact,
`KPI-DEFINITION-BUILDING`, listed under Data engineering.

## Containers and local environment (5)

| Skill | Applies to | Topic(s) | What it does |
|---|---|---|---|
| **Wire a local data stack in Compose with real readiness checks** (`DOCKER-COMPOSE-LOCAL-STACK`) | docker | containerization | Wires local data stacks in Compose so services wait for a database to be ready, not merely started. |
| **Confirm data loss before Docker cleanup commands run** (`DOCKER-DATA-LOSS-CONFIRMATION`) | docker | — (`always`) | Stops Docker cleanup commands from deleting data until the loss has been stated and confirmed. |
| **Build Python data images that cache well and keep secrets out** (`DOCKER-IMAGE-BUILD`) | docker | containerization | Builds Python data images that keep credentials out of layers, cache well and run as non-root. |
| **Add a first Docker setup to a Python data project** (`DOCKER-PROJECT-SETUP`) | python | containerization | Adds a first working Docker setup to a Python data project, with its dependencies as Compose services. |
| **Summarise Kubernetes pod logs as distinct errors, read-only** (`KUBERNETES-POD-LOG-TRIAGE`) | kubernetes | debugging | Reads the logs of Kubernetes pods with read-only kubectl and reports each distinct error once, with its count, time span, pods and root cause. |

## Infrastructure as code (2)

| Skill | Applies to | Topic(s) | What it does |
|---|---|---|---|
| **Review a Terraform plan in plain language before apply** (`TERRAFORM-PLAN-REVIEW`) | terraform | code-review, security, infrastructure | Reads a Terraform plan before it is applied and restates each change in plain language, so a reviewer without deep Terraform knowledge can approve or stop it. |
| **Replicate Terragrunt units across tenants without drift** (`TERRAGRUNT-UNIT-REPLICATION`) | terragrunt | infrastructure, refactoring | Adds or moves Terragrunt units in bulk and verifies every tenant and environment got the intended copy. |

## Database administration (1)

| Skill | Applies to | Topic(s) | What it does |
|---|---|---|---|
| **Write a database audit report from collected metrics** (`DATABASE-AUDIT-REPORT`) | any | database-administration, performance | Turns one PostgreSQL or MySQL audit folder into a report graded by per-metric thresholds and reviewable fix scripts, working from the files only and never connecting to the database. |

## General skills (22)

| Skill | Applies to | Topic(s) | What it does |
|---|---|---|---|
| **Review a code change for correctness and risk** (`CODE-CHANGE-REVIEW`) | any | code-review | Reviews a code change for correctness, risk, test coverage and backward compatibility, and a data change for re-run safety, grain and cost. |
| **Write code comments in the right place and keep them true** (`CODE-COMMENT-WRITING`) | any | documentation | Decides what a code comment says and where it goes, and keeps comments true as the code changes. |
| **Check work does what was asked before reporting done** (`COMPLETION-VERIFICATION`) | any | development-process | Checks that work actually does what was asked before it is reported as finished. |
| **Write a daily standup update from your actual activity** (`DAILY-STANDUP-UPDATE`) | any | writing, development-process | Drafts a daily standup or status update from commits, pull requests and reviews since the last working day. Scope: `user`. |
| **Write a DevOps ticket that can be acted on without a call** (`DEVOPS-TICKET-DRAFTING`) | any | writing, development-process | Drafts a change, access or fault ticket for the DevOps team with the exact workload, environment and target, the evidence, the ask and how the result is verified. |
| **Prove the cause of a code failure before fixing it** (`ERROR-DIAGNOSIS`) | any | debugging | Finds the cause of a failure by narrowing it down and proving it before changing code. |
| **Catch Go hot-path regressions with benchmarks and benchstat** (`GO-BENCHMARK-REGRESSION-CHECK`) | go | performance | Benchmarks the code a component runs once per record on a realistic input, and compares before and after a change so slowdowns and extra allocations are caught. |
| **Gate one Go module for release in a multi-module repository** (`GO-MODULE-RELEASE-GATES`) | go | testing, development-process | Runs the release gates for one Go module that versions and ships on its own: race-enabled tests, overall and new-code coverage, lint scoped to the change, and a version bump that matches the changelog. |
| **Fix Go vulnerabilities with the smallest upgrade that resolves them** (`GO-VULNERABILITY-REMEDIATION`) | go | security | Finds known vulnerabilities in a Go module with govulncheck, fixes them with the smallest dependency or toolchain upgrade, verifies, and releases the fix as a patch. |
| **Turn agreed requirements into a step-by-step plan** (`IMPLEMENTATION-PLANNING`) | any | development-process | Turns agreed requirements into an ordered plan with verifiable steps. |
| **Update a Jira ticket from the real state of the work** (`JIRA-TICKET-STATUS-UPDATE`) | any | writing, development-process | Moves a Jira ticket to the status that commits, pull requests and deployments support, and writes the comment that says what changed, where it is and what is left. Scope: `user`. |
| **Prepare an onboarding guide from what the project actually contains** (`ONBOARDING-GUIDE-PREPARATION`) | any | documentation, development-process | Asks a newcomer a few questions, then, reading only the sources they confirm, builds a guide to one project in two parts: a project knowledge base that is the same for everyone (what the project is for, how its modules connect, who to ask about each, the decisions and where they landed, documented business rules, how it got here, the shared code and the commands) and a start fitted to the reader's first task, with what is happening now, which skills fit and a first-week checklist. |
| **Execute a plan step by step and handle divergence** (`PLAN-EXECUTION`) | any | development-process | Works through an agreed plan one step at a time and handles it when reality diverges. |
| **Adapt installed skills to this repository** (`PROJECT-ADAPTATION`) | any | development-process, documentation | Adapts installed toolset skills by adding repository paths, commands, conventions and examples inside each installed SKILL.md. |
| **Document decisions and boundaries code can't show** (`PROJECT-DOCUMENTATION`) | any | documentation | Documents architecture decisions, component boundaries and constraints a reader cannot infer from the code. |
| **Plan a refactor in behaviour-preserving steps** (`REFACTOR-STEP-PLANNING`) | any | refactoring | Plans and sequences a refactor so behaviour is provably unchanged at every step. |
| **Research what people said about a topic in the last 30 days** (`RECENT-DISCUSSION-RESEARCH`) | any | research | Collects recent posts and engagement about a topic from Reddit, X, YouTube, TikTok, Hacker News, Polymarket, GitHub and the web, and summarises them with sources. Scope: `user`. Upstream: the author's `last30days` skill, pinned to a commit. |
| **Prepare release notes from what actually shipped** (`RELEASE-NOTES-PREPARATION`) | any | writing, documentation | Builds release notes from the commits, pull requests and tickets in the release range, rewritten for the people who use the product. |
| **Sharpen a request before the agent starts work** (`REQUEST-REFINEMENT`) | any | development-process | On your command, rewrites a request with what the project already answers, asks only what it cannot infer, and starts once you confirm. Scope: `user`. Runs only when called as `/request-refinement`. |
| **Work out what is needed before writing code** (`REQUIREMENTS-BRAINSTORMING`) | any | development-process | Works out what is actually needed before any code is written. |
| **Edit technical prose without changing meaning** (`TECHNICAL-PROSE-EDITING`) | any | writing | Improves technical prose without changing its meaning or terminology. Scope: `user` (personal preference, not project-selected). |
| **Decide what to test and whether tests catch defects** (`TEST-DESIGN-REVIEW`) | any | testing | Decides what is worth testing and judges whether existing tests would catch a defect. |

## How a project gets a subset of these

See the [installer README](https://github.com/innowise-ai/data-accelerator-installation#how-it-works):
`accelerator-setup` scans the project, asks what the scan can't detect, and
writes a profile; `accelerator install` reads that profile and installs only
the artifacts that match — nothing here is installed wholesale.
