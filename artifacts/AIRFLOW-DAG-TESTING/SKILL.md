---
name: airflow-dag-testing
description: Testing Airflow DAGs for what the scheduler would otherwise find first - an import test that runs with the deployment's versions and cluster policies and fails on parse-time lookups, slow parses and graphs that change between parses; assertions on the dependencies and trigger rules that matter; task callables tested with an explicit data interval; one full run with dag.test(); and what only a deployment can show. Use when adding or reviewing tests in an Airflow repository, when a DAG passed CI and then failed to import or behaved differently once deployed, or when deciding what to test before changing a DAG.
---

# Testing Airflow DAGs

A DAG file is a program whose output is a graph. The scheduler runs the file
to get the graph, and the code inside the tasks runs later, on a worker, with
a context that exists only inside a run: the logical date and data interval,
the connections, the XComs of upstream tasks. So most DAG defects surface in
the scheduler, not in a test: the file does not import in the deployment, the
graph is wired differently from what the author meant, a template fails when
the task renders it, a task works on a laptop and not on a worker. The tests
below are split along those lines, each catching what the scheduler or the
worker would otherwise find first.

The text assumes Airflow 3.x and also holds for 2.x from 2.6 on. Where the two
majors differ, it says so.

[pytest-data-pipelines](../PYTEST-DATA-PIPELINES/SKILL.md) owns the pytest
setup, the unit and integration split, mocking at the I/O boundary and the
basic `DagBag` import test; this artifact assumes them and adds what is
specific to Airflow. Whether a task is safe to run twice for one interval is
proved by the run-twice test in
[idempotent-write-design](../IDEMPOTENT-WRITE-DESIGN/SKILL.md). A run that
already failed in a deployment is
[airflow-run-failure-diagnosis](../AIRFLOW-RUN-FAILURE-DIAGNOSIS/SKILL.md).

## What each layer can catch

| Layer | Catches | Cannot catch | Needs |
|---|---|---|---|
| Import test | Syntax and import errors, a missing provider, a `dag_id` repeated across files, cycles, cluster policy violations, slow or non-deterministic parses | Anything that happens at run time | Airflow installed, seconds |
| Graph assertions | A wrong dependency, the wrong trigger rule on a join or cleanup task, missing timeouts | Whether the tasks work | The import test's `DagBag` |
| Callable tests | Window logic, edge dates, the XCom contract between two tasks | Operator wiring, templates | Airflow installed; no database or scheduler |
| `dag.test()` | Templates, XComs passed between tasks, real operators against real connections | Scheduling, capacity, the worker environment | A metadata database and non-production targets |
| A run in a non-production deployment | The worker image, the executor, pools, the schedule | Nothing above, but it is the slowest | The deployment |

Most Airflow repositories have the first row only. The second and third are
the cheapest additions and catch most of what reaches production.

## Make the import test match the scheduler

An import test proves only that the DAG files import in the test's environment.
It says something about the scheduler only as far as that environment matches
the one that parses the files in the deployment.

- **The same versions.** Install Airflow, the providers and Python at the
  versions the deployment runs: from its image, or from the constraints file
  the image was built with. A DAG that imports an operator added in a newer
  provider passes against the newer provider in CI and fails to import in the
  deployment, where it vanishes from the UI and no run is created. Running the
  import test inside the deployment's image removes the question.
- **The same rules.** `DagBag` applies the deployment's cluster policies
  (`dag_policy` and `task_policy`, usually in `airflow_local_settings.py`) and
  records a violation as an import error. From 2.7 a policy can also skip a
  DAG silently. If the test environment does not load the same policy module, CI
  passes a DAG that the deployment rejects.
- **Import `DagBag` from `airflow.models`.** That path works on 2.x and 3.x.
  From 3.2 the class lives in `airflow.dag_processing.dagbag`, and importing it
  from `airflow.models.dagbag` raises a deprecation warning.

`DagBag` already records a dependency cycle, and a `dag_id` defined in two
different files, as import errors, so the import test covers both. A `dag_id`
repeated within one file is not an error: the later DAG replaces the earlier
one in the bag. That is what a factory produces when it loops over a config
with a repeated name, and one of the two pipelines never runs. Assert that the
names in the factory's config are unique.

An empty `import_errors` does not mean every DAG loaded. A DAG factory whose
config source returned nothing produces no DAGs and no error, and so does a
policy that skips a DAG. Assert the DAG ids you expect as well:

```python
import pytest
from airflow.models import DagBag

EXPECTED_DAG_IDS = {"orders_daily", "customers_daily"}


@pytest.fixture(scope="session")
def dagbag():
    return DagBag(dag_folder="dags", include_examples=False)


def test_no_import_errors(dagbag):
    assert dagbag.import_errors == {}, "\n".join(
        f"{path}: {error}" for path, error in dagbag.import_errors.items()
    )


def test_expected_dags_load(dagbag):
    missing = EXPECTED_DAG_IDS - set(dagbag.dag_ids)
    assert not missing, f"DAGs that did not load: {sorted(missing)}"
```

### Parse-time lookups

[airflow-dag-structure](../AIRFLOW-DAG-STRUCTURE/SKILL.md) explains why
nothing expensive belongs at module level: the scheduler re-runs it on every
parse. A plain import test rarely catches a violation, because CI usually has
what the lookup needs, or the lookup has a default. `Variable.get("x",
default=...)` (`default_var=` on 2.x) at module level passes in CI with the
default and reads the variable on every parse in production. Make such lookups
fail while the test parses the files.

`DagBag` executes only the DAG files themselves. A helper module they import,
such as `dags/common/config.py`, where module-level config reads usually live,
is cached in `sys.modules` after the first parse or import in the test process
and does not run again. A second parse in the same process therefore does not
see what the helpers do at import time. Drop the repository's own modules from
`sys.modules` before such a parse (or run it in a separate process):

```python
import sys
from pathlib import Path

from airflow.sdk import Variable  # 2.x: from airflow.models import Variable

DAGS_FOLDER = Path("dags").resolve()


def fresh_dagbag():
    """Parse the DAG folder with the repository's own modules imported anew."""
    for name, module in list(sys.modules.items()):
        path = getattr(module, "__file__", None)
        if path and DAGS_FOLDER in Path(path).resolve().parents:
            del sys.modules[name]
    return DagBag(dag_folder=str(DAGS_FOLDER), include_examples=False)


@pytest.fixture(scope="session")
def strict_dagbag():
    def refuse(*args, **kwargs):
        raise AssertionError("Variable read while parsing a DAG file")

    with pytest.MonkeyPatch.context() as mp:
        mp.setattr(Variable, "get", refuse)
        bag = fresh_dagbag()
    return bag
```

The bag is built inside the `with` block and returned after it, so the patch
ends with the parse. A fixture that yields inside the block would keep
`Variable.get` refused for every later test in the session, including the
`dag.test()` runs below, whose tasks read variables at run time as they
should.

Patch the `Variable` class the DAG files import; a repository that uses both
import paths needs both patched. A refused lookup appears in
`strict_dagbag.import_errors` with the file that made it. The fix is to read the
value inside the task, or in a template (`{{ var.value.x }}`), which renders at
run time. Most hooks resolve their connection when they connect, not when they
are built, so constructing one at module level is cheap, while a query run at
module level is the same problem as a variable read. Where the CI runner allows
it, running the import test with no outbound network (pytest-socket's
`--disable-socket`, for example) catches HTTP calls and bucket listings at
import time the same way.

### Parse time

`dagbag.dagbag_stats` lists every file with the time its import took. A file
that takes longer than `dagbag_import_timeout` (30 seconds by default) is killed
and recorded as an import error, but the cost starts long before that: the file
is parsed again every 30 seconds by default, so each second of import time is
taken from the parse loop over and over. Fail the build on an order-of-magnitude
regression, not on noise:

```python
def test_dag_files_parse_fast(dagbag):  # the first parse has warmed up the libraries
    slow = {
        stat.file: round(stat.duration.total_seconds(), 1)
        for stat in fresh_dagbag().dagbag_stats
        if stat.duration.total_seconds() > 2
    }
    assert not slow, f"DAG files slow to parse: {slow}"
```

Time a second parse, not the first. In the first parse of a test process, the
first DAG file that imports a heavy library (a provider, pandas, a cloud SDK)
is charged with that library's one-time import, which alone can exceed the
budget, while every later file that imports it is not. The scheduler
pre-imports the `airflow` modules a file uses before parsing it
(`parsing_pre_import_modules`), but not other libraries, so a heavy
third-party import at the top of a DAG file costs time on every parse. The
warm parse above hides that cost; the import-time rule in
[airflow-dag-structure](../AIRFLOW-DAG-STRUCTURE/SKILL.md) applies to it, so
import such a library inside the task.

CI timings vary, so the budget is there to catch a query or a listing added at
import time, which costs seconds, not to track a change of a few percent.

### Parse determinism

Parse the folder twice, each time with the repository's modules imported
anew, and compare. A DAG whose structure differs between two parses of the
same files is computed at import time from the clock or a random value: a
`start_date` from `now()`, a task id with a random suffix. The scheduler sees a
different graph on each parse, and runs that are already in flight may find
their tasks gone.

```python
def test_parse_is_deterministic():
    first = fresh_dagbag()
    second = fresh_dagbag()
    assert set(first.dag_ids) == set(second.dag_ids)
    for dag_id, dag in first.dags.items():
        other = second.dags[dag_id]
        assert dag.start_date == other.start_date, dag_id
        assert set(dag.task_ids) == set(other.task_ids), dag_id
```

Without `fresh_dagbag()`, a `now()` in a helper module would run once and give
both parses the same value. The two parses are moments apart, so the test also
cannot see a value that changes more slowly: a structure read from a bucket
listing or a table changes only when the source does, which the parse-time
lookup test above catches instead, and `days_ago(1)` returns midnight, so two
parses on the same day agree. `days_ago` is removed in 3.x, and its
replacement must be a fixed date anyway.

## Assert the graph that matters, not the whole graph

A test that pins the whole graph (the task count, every edge, the schedule
string) fails on every legitimate change, and gets updated without being read.
Assert the properties someone would be hurt by losing, each with the reason in
the test name:

```python
def test_publish_waits_for_the_quality_check(dagbag):
    publish = dagbag.dags["orders_daily"].get_task("publish_orders")
    assert "check_orders" in publish.upstream_task_ids


def test_join_runs_after_whichever_branch_ran(dagbag):
    join = dagbag.dags["orders_daily"].get_task("join")
    assert join.trigger_rule == "none_failed_min_one_success"
```

Use `dagbag.dags[dag_id]` rather than `dagbag.get_dag(dag_id)`; on both 2.x
and 3.x `get_dag` also queries the metadata database.

The properties worth asserting are the ones whose loss is silent:

- **A check before a publish.** If the edge is lost in a refactor, the check
  and the publish run in parallel, and bad data is published while the check
  fails beside it.
- **Trigger rules on joins and cleanup tasks.** Under the default
  `all_success`, a task after a branch that was not taken is skipped, so a join
  needs `none_failed_min_one_success` and a cleanup task that must always run
  needs `all_done`. Nothing fails when they are wrong; the task just never runs.
- **Rules that hold for every task**, as one test over the whole bag: an
  `execution_timeout` on every task that does work (a hung task without one
  keeps its slot until someone notices), retries on tasks that touch a network,
  `mode="reschedule"` or a deferrable sensor wherever a sensor waits long. The
  failure message lists the offenders, so the test also serves as the
  inventory:

```python
def test_every_working_task_has_a_timeout(dagbag):
    missing = [
        f"{dag.dag_id}.{task.task_id}"
        for dag in dagbag.dags.values()
        for task in dag.tasks
        if task.execution_timeout is None
        and type(task).__name__ != "EmptyOperator"
    ]
    assert not missing, f"Tasks without execution_timeout: {missing}"
```

A mapped task appears in the graph once, unexpanded. How many instances it gets
is decided at run time from its input, and a run fails when the input is longer
than `max_map_length` (1024 by default). Test the function that produces the
list, and decide what happens when the data makes it grow.

## Test the callable with the window passed in

The logic of a task belongs in plain functions (see
[etl-decomposition](../ETL-DECOMPOSITION/SKILL.md)), tested as in
pytest-data-pipelines. Two things are specific to Airflow.

**Take the data interval as an argument; do not read it.** A callable that
calls `get_current_context()` cannot run outside a task, because the context
exists only while a task executes. A callable that computes its window from the
clock gets a different window on a retry, a clear or a backfill than the run it
belongs to. A TaskFlow task, and the callable of a `PythonOperator`, receives
context values for parameters named after them, so `data_interval_start` and
`data_interval_end` arrive as datetimes with no template. Passing
`"{{ data_interval_start }}"` in `op_kwargs` instead gives the callable an ISO
string, because templates render as strings unless the DAG sets
`render_template_as_native_obj=True`; a test that passes datetimes to such a
callable checks a type production never sends. On 3.x a run with no logical
date, such as a manual trigger without one or a run triggered by an asset
event, has no data interval: the context has no `data_interval_*` keys, and a
TaskFlow task gets `None` for both. The test passes the values itself and can
try the cases that break window logic: the last day of a month, a
daylight-saving change in a local timezone, a window with no rows, and on 3.x
an interval of `None`.

**Call the function under the TaskFlow decorator, not the task.** Calling a
`@task` function creates a task in a DAG; `.function` is the undecorated
function. Testing the producer and the consumer of an XCom together checks the
contract between them:

```python
import pendulum

from orders_daily import extract_orders, load_orders


def test_window_is_half_open():
    rows = extract_orders.function(
        data_interval_start=pendulum.datetime(2024, 3, 31, tz="UTC"),
        data_interval_end=pendulum.datetime(2024, 4, 1, tz="UTC"),
    )
    assert all(r["created_at"] < pendulum.datetime(2024, 4, 1, tz="UTC") for r in rows)


def test_load_accepts_what_extract_returns():
    rows = extract_orders.function(
        data_interval_start=pendulum.datetime(2024, 3, 31, tz="UTC"),
        data_interval_end=pendulum.datetime(2024, 4, 1, tz="UTC"),
    )
    assert load_orders.function(rows) == len(rows)
```

The source call inside `extract_orders` is mocked at the I/O boundary, as in
pytest-data-pipelines.

## Run the DAG once, without the scheduler

`dag.test()` runs one DAG run in the test process: tasks execute in dependency
order with their real operators, templates are rendered, and XComs pass from
task to task. No scheduler is involved, and by default no executor. It needs a
metadata database (SQLite after `airflow db migrate` is enough; `db init`
before 2.7), and it takes connections and variables from local files, which is
how it is pointed at non-production targets:

```python
@pytest.mark.integration
def test_orders_daily_runs_end_to_end(dagbag):
    run = dagbag.dags["orders_daily"].test(
        logical_date=pendulum.datetime(2024, 3, 31, tz="UTC"),  # 2.x: execution_date=
        conn_file_path="tests/fixtures/connections.yaml",
        variable_file_path="tests/fixtures/variables.yaml",
        mark_success_pattern=r"notify_partner|publish_.*",
    )
    assert run.state == "success"
```

`mark_success_pattern` (2.10 and later) marks the matching tasks successful
without running them.
Use it for tasks whose effect cannot be undone or reaches outside the test
targets (a partner notification, a publish to a production share), so the rest
of the run can still be proved. From 3.2, when the DAG has no version in the
test database yet, `dag.test()` also syncs the configured DAG bundles into it,
so point the default bundle, or `[core] dags_folder`, at the repository's DAG
folder.

The command-line equivalents are useful while writing the DAG:
`airflow dags test <dag_id> <date>` runs the whole DAG the same way;
`airflow tasks test <dag_id> <task_id> <date>` runs one task without checking
its dependencies or recording its state; `airflow tasks render <dag_id>
<task_id> <date>` prints the task's rendered templates, the quickest way to see
the SQL a templated task would run for a given interval.

## What still needs a deployment

None of the layers above exercises:

- **The schedule.** `dag.test()` runs the date you give it. When runs are
  created (the timetable, `catchup`, a `start_date`) is the scheduler's
  decision. A custom timetable can be tested directly, since its
  `next_dagrun_info` is a function of the last interval and the restriction
  passed in; a cron schedule is best checked by reading the timetable, and by
  the determinism test above for `start_date`.
- **Capacity.** Pools, `max_active_tasks`, `parallelism` and sensors holding
  slots only appear with a real scheduler and executor.
- **The worker.** Its image, memory, system libraries and network routes, and
  for `KubernetesPodOperator` the task's own image.
- **Repeating a task.** A retry or a clear runs the task again for the same
  interval. That it leaves the same result is what the run-twice test in
  idempotent-write-design proves.

So the last layer is a run in a non-production deployment that uses the
production image, triggered for a known interval and read by its task states.
If it fails, airflow-run-failure-diagnosis sorts the failure into the task or
the platform.

## Where to start in a repository with no DAG tests

In order of value for the effort:

1. The import test, in the deployment's image, with its cluster policies and
   the expected DAG ids.
2. The parse-time lookup, parse time and determinism tests.
3. Graph assertions for checks before publishes, joins after branches, cleanup
   tasks, and timeouts across the bag.
4. Callable tests for every task with window logic.
5. `dag.test()` for DAGs with templates or chains of XComs, under the
   `integration` marker in CI jobs that have a database.

## Checklist

- [ ] Import test runs with the deployment's Airflow, provider and Python versions
- [ ] The deployment's cluster policy module is loaded in the test environment
- [ ] Expected DAG ids asserted, not only an empty `import_errors`
- [ ] Variable reads at parse time fail the test; parse time has a budget
- [ ] Two parses of the DAG folder produce the same DAGs, tasks and start dates
- [ ] Graph tests assert specific edges and trigger rules, not the whole graph
- [ ] Every task that does work has an `execution_timeout`
- [ ] Callables take the data interval as arguments; TaskFlow tasks tested via `.function`
- [ ] `dag.test()` uses non-production connections and marks irreversible tasks successful
- [ ] What still needs a deployment is stated, not assumed covered
