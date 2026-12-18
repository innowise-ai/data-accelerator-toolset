# Snowflake Cortex specifics

Cortex Agents change quickly. The statements below were checked against the
Snowflake documentation in December 2026. Before relying on a statement here,
check it against the current documentation, and run any command against a
development agent first.

## Versions and what a version pins

Creating an agent gives it a committed `VERSION$1` and a mutable `LIVE` version.
`ALTER AGENT <agent> COMMIT` turns the current live specification into the next
committed `VERSION$N`. Committed versions are immutable, and an alias points at
one of them:

```sql
alter agent analytics.agents.sales_assistant commit comment = 'tighten revenue instructions';
alter agent analytics.agents.sales_assistant modify version VERSION$4 set alias = candidate;
show versions in agent analytics.agents.sales_assistant;
```

Unquoted aliases are stored in upper case, so an alias set as `candidate` is
addressed as `CANDIDATE`; a lower-case alias in a quoted name fails with
"Version not found". Committing, moving an alias and changing the default
version are changes to the agent; ask before running any of them, and leave
promotion to the project's deployment.

A version pins the agent's specification: instructions, sample questions, tools,
tool resources and the orchestration model setting. It does not pin the semantic
view, the Cortex Search service, a custom tool's procedure or the tables. Those
are separate objects that every version reads as they are now, which is why the
skill handles a change to them with a baseline run taken before the change.

## Asking one version a question

`SNOWFLAKE.CORTEX.DATA_AGENT_RUN` runs an agent from SQL and returns the final
response as a JSON string. The agent name takes a version suffix after `!`:
`VERSION$N`, an alias, `LIVE`, `DEFAULT`, `FIRST` or `LAST`. The request body is
a JSON string:

```sql
select try_parse_json(
  snowflake.cortex.data_agent_run(
    'ANALYTICS.AGENTS.SALES_ASSISTANT!VERSION$3',
    $${
      "messages": [
        {"role": "user",
         "content": [{"type": "text", "text": "What was net revenue last quarter?"}]}
      ]
    }$$
  )
) as response;
```

Run the same call with `!CANDIDATE` (or `!LIVE`) for the changed version. Send
each question as a new conversation, with no thread, so an earlier answer does
not shape a later one. Without a suffix the call goes to the default version
once a committed version after `VERSION$1` exists, and to `LIVE` before that;
always name the version, so the report says exactly what was compared. The
`agent` argument must be a constant, so the question loop belongs in a script or
a procedure that builds one call per question, not in a single `SELECT` over the
question table.

The REST endpoint does the same per version:
`POST /api/v2/databases/{database}/schemas/{schema}/agents/{name}/versions/{version}:run`,
with `"stream": false` and `Accept: application/json` for one JSON response.
Snowflake recommends the streaming REST API for applications; for a regression
check either form works, and the SQL function keeps the whole check inside a
Snowflake session.

## Reading the response

The returned object has `role`, a `content` array, `warnings` and `metadata`.
Items in `content` are typed: `text` items carry the answer, `tool_use` items name
the tool the agent called and its input, and `thinking` items carry the
orchestration's reasoning. For the answer, join the `text` items in order. For
tracing, keep the `tool_use` items of both versions: a different tool, or the
same tool with a different input, is the first evidence of what changed. When
the response carries the SQL a Cortex Analyst tool generated or its query id,
keep that too; the streaming API documents it, the non-streaming documentation
does not promise it.

Keep the whole response for every run, not only the answer text. The trace is
what lets a regression be attributed after the fact.

## Classifying platform errors

- **A failed call.** The REST API returns an HTTP error status with a `code`, a
  `message` and a `request_id`; after a stream has started, an `error` event
  carries the same fields. Classify by status and `code`, not by the message
  text. The documentation does not say how `DATA_AGENT_RUN` reports a failed
  run; Snowflake's own versioning example reads a `message` and a code from the
  parsed result, so check for those before reading `content`, and treat a
  response with neither `content` nor a known error shape as `NOT RUN`.
- **A tool the role cannot reach.** Warning code `399569`, `TOOL_NOT_ACCESSIBLE`,
  in the response's `warnings`. The specification's top-level
  `orchestration.tool_not_accessible` decides what happens: `accept`, the
  default, continues the run with the remaining tools and only emits the
  warning; `reject` and `legacy` fail the run with an HTTP 4XX error. Under
  `accept` the answer reads normally and only the warning shows that it was
  produced without the data. Count it as a platform error. This pre-check covers
  Cortex Search, Cortex Analyst, MCP and skill tools; a custom tool, SQL
  execution or code execution fails later, while the run executes, and shows as
  a failed tool result instead.
- **A semantic view that no longer matches its tables.** The tool fails on the
  missing or retyped column, and the error names it. Hand it to
  [snowflake-semantic-view-drift](../../SNOWFLAKE-SEMANTIC-VIEW-DRIFT/SKILL.md).
- **A missing grant.** The agent's tools run under the caller's role, which needs
  `SELECT` on the semantic view and on the tables beneath it, `USAGE` on search
  services and custom tools, and `USAGE` on the agent. See
  [snowflake-grant-restore](../../SNOWFLAKE-GRANT-RESTORE/SKILL.md).
- **A timeout.** A synchronous run stops after 15 minutes, and a budget in the
  specification's orchestration settings can stop it earlier. A question that
  times out on one version only is a regression in its own right: report it as a
  new platform error, with both durations.

Results that depend on row access policies or session attributes differ by
caller. Run as a role and with the session settings the real users have, or say
in the report that the check did not cover them.

## Diffing two versions

Each version's files are readable on an internal stage path, which is read-only:

```sql
list 'snow://agent/sales_assistant/versions/VERSION$3/';
get 'snow://agent/sales_assistant/versions/VERSION$3/agent_spec.yaml' file:///tmp/agent_v3/;
get 'snow://agent/sales_assistant/versions/CANDIDATE/agent_spec.yaml' file:///tmp/agent_candidate/;
```

Diff the two `agent_spec.yaml` files. When the agent is deployed from the
repository, diff the source files at the two commits instead; the result should
be the same, and a difference means the live agent was edited outside the
deployment. A secure agent hides these paths, and `DESCRIBE AGENT`, from roles
that do not own it.

For a semantic view change, keep the `GET_DDL('semantic_view', ...)` output from
before the change with the baseline run, and diff it with the output after.

On a project that ships agents to clients, "skills" may mean the Markdown files
inside a Cortex agent's version, not agent tooling in the sense of this catalog.
They are part of the version's files and belong in the diff like any other.

## The platform's own evaluation

Cortex Agent evaluations are generally available: a batch run of an agent version
over a dataset, started from the Snowsight Evaluations tab or with
`EXECUTE_AI_EVALUATION`, configured in a YAML file on a stage, with results read
through `SNOWFLAKE.LOCAL.GET_AI_EVALUATION_DATA`. The dataset is a table with an
input query (`VARCHAR`) and a ground truth (`VARIANT`). The configuration names
one agent version per run (`agent_version`: `VERSION$N`, an alias, or `LIVE`),
so a before and after comparison is two runs.

Its metrics and what each needs:

| Metric | Needs | Scored by |
|---|---|---|
| `answer_correctness` | `ground_truth_output` | An LLM judge, 0 to 1 |
| `logical_consistency` | Nothing | An LLM judge, 0 to 1 |
| `tool_selection_accuracy` (preview) | `ground_truth_invocations` | Deterministic |
| `tool_execution_accuracy` (preview) | `ground_truth_invocations` | An LLM judge |
| Custom metric | Whatever its prompt reads | An LLM judge with your prompt |

Where it fits, and where it does not:

- **It does not replace the per-question verdict.** An LLM judge's score is a
  similarity judgement, not a check against a stated expectation, and a mean
  score across the set can stay flat while one important question goes wrong.
  Read results per record, not only the averages.
- **Its ground truth is stored.** That goes stale for any question whose answer
  depends on data that keeps loading, which is most numeric ones. Rebuild those
  rows from the reference queries before each evaluation run.
- **Tool selection accuracy is the useful part for tracing.** It is deterministic
  for a given set of tool calls, so a change in it means the agent called
  different tools.
- **Pin the metric versions** in the configuration. An unpinned system metric
  uses the current default judge, which changes when Snowflake moves it, and the
  scores of two runs are then not comparable.
- **Scores vary between runs of the same version**, because each run calls the
  agent again. Run the baseline more than once to learn its normal range before
  reading a difference as a regression.
- **Missing access to the judge model gives scores of 0 with no actionable
  error.** A set of zeros is a platform problem until shown otherwise.
- **It needs more than running the agent**: `EXECUTE TASK ON ACCOUNT`,
  `CREATE TASK` and `CREATE FILE FORMAT` on the current schema, `MONITOR` on the
  agent, a stage for the configuration, and a Cortex database role. Creating
  these is a write; ask first.
- **It does not exercise MCP tools**, and an agent that depends on session
  attributes, or on row access policies keyed on them, may not return what its
  users see.

Use it as a complement when the project already runs it, for example as a
scheduled trend or for tool routing. The check in the skill does not depend on
it, and works the same in a repository with no evaluation set up.
