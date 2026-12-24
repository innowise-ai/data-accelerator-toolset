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
repeated within one file is not an error: only one of the two DAGs stays in
the bag, and not necessarily the later one, because `DagBag` collects a file's
DAGs in a set. That is what a factory produces when it loops over a config
with a repeated name, and one of the two pipelines never runs. Assert that the
names in the factory's config are unique.

An empty `import_errors` does not mean every DAG loaded. A DAG factory whose
config source returned nothing produces no DAGs and no error, and so does a
policy that skips a DAG. Assert the DAG ids you expect as well:

```python
# tests/conftest.py
import os

import pytest

# DagBag takes no include_examples from 3.3 on; the setting works on every version.
os.environ["AIRFLOW__CORE__LOAD_EXAMPLES"] = "False"

from airflow.models import DagBag  # noqa: E402


@pytest.fixture(scope="session")
def dagbag():
    return DagBag(dag_folder="dags")
```

```python
# tests/test_dags.py
import pytest

pytestmark = pytest.mark.unit  # every test in this module runs in the `-m unit` job

EXPECTED_DAG_IDS = {"orders_daily", "customers_daily"}


def test_no_import_errors(dagbag):
    assert dagbag.import_errors == {}, "\n".join(
        f"{path}: {error}" for path, error in dagbag.import_errors.items()
    )


def test_expected_dags_load(dagbag):
    missing = EXPECTED_DAG_IDS - set(dagbag.dag_ids)
    assert not missing, f"DAGs that did not load: {sorted(missing)}"
```

The CI setup in pytest-data-pipelines runs `-m unit` on every push and
`-m "integration or db"` only where a database exists, so an unmarked test is
deselected by both and never runs. The import, parse, graph and callable tests
in this artifact need Airflow installed but no database, so they belong to the
`unit` job: put them in modules marked as above. The `dag.test()` test further
down is `integration` and needs its own module, since `pytestmark` marks every
test in the module it is in.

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
see what the helpers do at import time. Deleting the repository's modules from
`sys.modules` in the test process is not a fix: a test module that imported a
task callable at collection keeps the old module while `mock.patch` patches a
re-imported copy, so the callable reaches the real source depending on test
order. Parse in a separate Python process instead. Every helper runs again,
including one in a package without an `__init__.py` or outside `dags/`, and a
patch made for the parse ends with that process:

```python
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

DAGS_FOLDER = Path("dags").resolve()
# The repository's own code: the DAG files and the helpers they import.
OWN_CODE = [p.resolve() for p in map(Path, ("dags", "plugins", "include")) if p.is_dir()]

PARSE = r'''
import importlib, json, sys
from pathlib import Path
from airflow.models import DagBag

dags_folder, out, own_code, refuse, warm = sys.argv[1:]
roots = [Path(p) for p in json.loads(own_code)]


def is_own(module):
    # `or []`: some modules answer every attribute, `__path__` included, with None.
    paths = [getattr(module, "__file__", None), *(getattr(module, "__path__", None) or [])]
    return any(p and any(r == Path(p).resolve() or r in Path(p).resolve().parents
                         for r in roots) for p in paths)


def schedule_of(dag):
    timetable = dag.timetable
    # Older timetables have serialize(). The task-SDK ones (3.2 and later) do not, but most
    # have a repr with their arguments; object's own repr is only a memory address.
    if hasattr(timetable, "serialize"):
        detail = timetable.serialize()
    elif type(timetable).__repr__ is not object.__repr__:
        detail = repr(timetable)
    else:
        detail = None
    return [type(timetable).__name__, detail]


def refuse_read(*args, **kwargs):
    raise AssertionError("Variable read while parsing a DAG file")


if refuse == "1":
    for path in ("airflow.sdk", "airflow.models"):  # each import path a DAG file may use
        try:
            importlib.import_module(path).Variable.get = refuse_read
        except (ImportError, AttributeError):
            pass

if warm == "1":  # pay the libraries' one-time import cost, then run the repository's code again
    DagBag(dag_folder=dags_folder)
    for name in [n for n, m in list(sys.modules.items()) if is_own(m)]:
        del sys.modules[name]

bag = DagBag(dag_folder=dags_folder)
with open(out, "w") as f:
    json.dump({
        "import_errors": bag.import_errors,
        "dags": {
            dag_id: {
                "start_date": str(dag.start_date),
                "schedule": schedule_of(dag),
                "tasks": {
                    t.task_id: [str(t.start_date), sorted(t.upstream_task_ids),
                                str(t.trigger_rule)]
                    for t in dag.tasks
                },
            }
            for dag_id, dag in bag.dags.items()
        },
        "parse_seconds": {s.file: s.duration.total_seconds() for s in bag.dagbag_stats},
    }, f)
'''


def parse_dags(*, refuse_variables=False, warm=False, hash_seed=None):
    """Parse the DAG folder in a fresh Python process; return what the tests compare."""
    env = {**os.environ,
           # The test process's import path, including what pytest's `pythonpath` added.
           "PYTHONPATH": os.pathsep.join(p for p in sys.path if p)}
    if hash_seed is not None:
        env["PYTHONHASHSEED"] = str(hash_seed)  # decides the iteration order of sets
    with tempfile.TemporaryDirectory() as tmp:
        out = Path(tmp) / "bag.json"
        subprocess.run(
            [sys.executable, "-c", PARSE, str(DAGS_FOLDER), str(out),
             json.dumps([str(p) for p in OWN_CODE]),
             str(int(refuse_variables)), str(int(warm))],
            env=env,
            check=True,
        )
        return json.loads(out.read_text())


def test_no_variable_reads_at_parse_time():
    errors = parse_dags(refuse_variables=True)["import_errors"]
    assert errors == {}, "\n".join(f"{path}: {error}" for path, error in errors.items())
```

Extend `OWN_CODE` to wherever the repository keeps code its DAG files import.
The patch exists only in the parsing process, so the `dag.test()` runs below,
whose tasks read variables at run time as they should, are not affected. It
covers both `Variable` import paths, because on 3.x `airflow.sdk` and
`airflow.models` hold different classes.

A refused lookup appears in `import_errors` with the file that made it. The fix
is to read the value inside the task, or in a template (`{{ var.value.x }}`),
which renders at run time. Most hooks resolve their connection when they
connect, not when they are built, so constructing one at module level is cheap.
A query or a bucket listing at module level is the same problem as a variable
read, but this test refuses only `Variable.get` and does not see it. Run the
import tests a second time with the network cut off at the operating system or
container level, for example in the deployment's image with
`docker run --network none`, so that HTTP calls, queries and bucket listings at
import time fail. A pytest plugin such as pytest-socket is not enough: it
replaces `socket.socket` in the pytest process only, so it does not reach the
parsing subprocess, and database drivers written in C, such as libpq, open
their own sockets. Without the cut-off run, those lookups are not covered.
The cut-off run is the same `-m unit` selection, run a second time in that
container.

One import-time read is deliberate: a DAG factory that builds its DAGs from a
config table, the exception
[airflow-dag-structure](../AIRFLOW-DAG-STRUCTURE/SKILL.md) allows. With the
network cut off, that factory fails to import or builds no DAGs, and the
expected DAG ids go missing. Give its config read a switch for tests, such as an
environment variable naming a fixture file with the same rows, and set it for
both runs, so the import, determinism and graph tests see the generated DAGs
and the cut-off run still catches every other lookup. The real config read is
then tested on its own, in the `integration` job, together with what the
factory does when the source returns nothing.

### Parse time

`dagbag.dagbag_stats` lists every file with the time its import took. A file
that takes longer than `dagbag_import_timeout` (30 seconds by default) is killed
and recorded as an import error, but the cost starts long before that: the file
is parsed again every 30 seconds by default, so each second of import time is
taken from the parse loop over and over. Fail the build on an order-of-magnitude
regression, not on noise:

```python
def test_dag_files_parse_fast():
    seconds = parse_dags(warm=True)["parse_seconds"]
    slow = {path: round(s, 1) for path, s in seconds.items() if s > 2}
    assert not slow, f"DAG files slow to parse: {slow}"
```

Time a second parse, not the first; `warm=True` parses once, drops the
repository's own modules and times the second parse. In the first parse of a test process, the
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

Parse the folder twice, each time in a fresh process, and compare. A DAG whose
structure differs between two parses of the same files is computed at import
time from the clock or a random value: a `start_date` from `now()`, a task id
with a random suffix. The scheduler sees a different graph on each parse, and
runs that are already in flight may find their tasks gone.

```python
def test_parse_is_deterministic():
    first, *others = [parse_dags(hash_seed=seed)["dags"] for seed in (1, 2, 3, 4)]
    for other in others:
        assert first.keys() == other.keys()
        for dag_id, dag in first.items():
            assert dag == other[dag_id], dag_id
```

For each DAG the parse records its `start_date` and schedule, and for each task
its `start_date`, upstream tasks and trigger rule. A factory that chains tasks
in the iteration order of a set builds a different graph when the hash seed
changes, which happens between scheduler processes, so each parse gets a
different `PYTHONHASHSEED`. Without that, every parse inherits the test job's
setting, and a job that pins the seed gives them all the same order. Four seeds
still let a small set slip through now and then (two elements keep their order
across all four about one time in eight), so the test is a safety net, not a
proof: a factory should iterate over a sorted list, never over a set. The
task's `start_date` is there because on 2.x a
datetime given as `start_date` in `default_args`, where
[airflow-dag-structure](../AIRFLOW-DAG-STRUCTURE/SKILL.md) puts it, only sets
the DAG's timezone; `dag.start_date` stays `None` on both parses, and only the
tasks carry the date.

In one process, a `now()` in a helper module would run once and give both
parses the same value. The two parses are moments apart, so the test also
cannot see a value that changes more slowly. A structure read from a bucket
listing or a table changes only when the source does; neither this test nor
the parse-time lookup test catches it, only the run with the network cut off
described above. `days_ago(1)` returns midnight, so two parses on the same day
agree. `days_ago` is removed in 3.x, and its replacement must be a fixed date
anyway.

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
event, has no data interval: the context has no `data_interval_*` keys. Airflow
passes a callable only the context keys that exist, so a TaskFlow task or a
`PythonOperator` callable declared as `def f(data_interval_start,
data_interval_end)` raises `TypeError` on such a run, while a test that passes
`None` stays green. Declare both with a default,
`data_interval_start=None, data_interval_end=None`, and handle the case where
they are missing.

An interval can also be empty. On 3.x a cron `schedule` uses
`CronTriggerTimetable` by default (`[scheduler] create_cron_data_intervals =
False`; 2.x defaults to `True`), and its runs have `data_interval_start ==
data_interval_end`. A `start <= created_at < end` filter then returns no rows on
every scheduled run, while a test with a one-day window stays green. A DAG that
selects its data by the interval needs `CronDataIntervalTimetable`, either set
on the DAG or through that setting. The test passes the values itself and can
try the cases that break window logic: the last day of a month, a
daylight-saving change in a local timezone, a window with no rows, and on 3.x a
zero-length interval and an interval of `None`.

**Call the function under the TaskFlow decorator, not the task.** Calling a
`@task` function creates a task in a DAG; `.function` is the undecorated
function. Testing the producer and the consumer of an XCom together checks the
contract between them:

```python
from unittest import mock

import pendulum

from orders_daily import extract_orders, load_orders

START = pendulum.datetime(2024, 3, 31, tz="UTC")
END = pendulum.datetime(2024, 4, 1, tz="UTC")
TICK = pendulum.duration(microseconds=1)
# Just before the start, at the start, just before the end, at the end.
SOURCE_ROWS = [
    {"id": i, "created_at": t} for i, t in enumerate([START - TICK, START, END - TICK, END])
]


def test_window_is_half_open():
    with mock.patch("orders_daily.fetch_rows", return_value=SOURCE_ROWS):
        rows = extract_orders.function(data_interval_start=START, data_interval_end=END)
    assert [r["id"] for r in rows] == [1, 2]


def test_load_accepts_what_extract_returns():
    with mock.patch("orders_daily.fetch_rows", return_value=SOURCE_ROWS):
        rows = extract_orders.function(data_interval_start=START, data_interval_end=END)
    with mock.patch("orders_daily.write_rows") as write:
        assert load_orders.function(rows) == len(rows)
    write.assert_called_once()
```

`fetch_rows` and `write_rows` stand for the source and target calls, mocked
at the I/O boundary as in pytest-data-pipelines. The window test asserts
exactly which rows come back: a check that only the upper bound holds passes
on an empty result and on a callable that ignores `data_interval_start`. When
the window is applied in the query rather than in Python, assert the bounds
and the comparison operators the query receives instead.

## Run the DAG once, without the scheduler

`dag.test()` runs one DAG run in the test process: tasks execute in dependency
order with their real operators, templates are rendered, and XComs pass from
task to task. No scheduler is involved, and by default no executor. It needs a
metadata database of its own: a throwaway SQLite file after `airflow db migrate`
is enough (`db init` before 2.7; on 3.1.0 see below), pointed to by
`AIRFLOW__DATABASE__SQL_ALCHEMY_CONN` in the test job. Never a shared one:
`dag.test()` and `airflow dags test` delete a run that already exists for the
same date, with its task instances, and create a new one in its place, so a
failed run's history is gone and a `success` stands where it was. It takes
connections and variables
from local files, which is how it is pointed at non-production targets:

```python
# tests/test_dags_integration.py
import os
import re

import pendulum
import pytest

# A task in a TaskGroup has the group's id as a prefix: "notify.notify_partner".
NOT_RUN = r"(.*\.)?(notify_partner|publish_.*)"


@pytest.mark.integration
def test_orders_daily_runs_end_to_end(dagbag):
    from airflow.configuration import conf

    leaked = [k for k in os.environ if k.startswith(("AIRFLOW_CONN_", "AIRFLOW_VAR_"))]
    assert not leaked, f"environment values could override the fixture files: {leaked}"
    backends = [conf.get("secrets", "backend", fallback=""),
                conf.get("workers", "secrets_backend", fallback="")]
    assert not any(backends), f"a secrets backend is configured: {backends}"
    dag = dagbag.dags["orders_daily"]
    assert {t for t in dag.task_ids if re.fullmatch(NOT_RUN, t)} == {
        "notify.notify_partner", "publish_orders",
    }
    run = dag.test(
        logical_date=pendulum.datetime(2024, 3, 31, tz="UTC"),  # 2.x: execution_date=
        conn_file_path="tests/fixtures/connections.yaml",
        variable_file_path="tests/fixtures/variables.yaml",
        mark_success_pattern=NOT_RUN,
    )
    # A list, not a dict: the instances of a mapped task share one task_id.
    states = [(ti.task_id, ti.map_index, ti.state) for ti in run.get_task_instances()]
    assert run.state == "success"
    assert all(state in ("success", "skipped") for _, _, state in states), states
```

The example needs 2.10 or later, for `mark_success_pattern`, and on 3.x,
3.0.2 or later: in 3.0.0 and 3.0.1 the `airflow.sdk` `DAG` class has no
`test()` method. On 2.7 to 2.9, `dag.test()` has no such argument, so tasks
that must not run have to be kept out some other way, for example by testing a
copy of the DAG with those tasks removed (`dag.partial_subset`). Dropping the
argument to make the call work runs them for real.

`run.state == "success"` alone is not enough: the run's state follows its leaf
tasks, so with `load >> cleanup` and `cleanup` on `all_done`, a failed `load`
still gives a successful run. Hence the check over every task instance, kept
as a list because the instances of a mapped task share one `task_id`; a dict
keyed by it would keep only the last one and could hide a failed instance.

`mark_success_pattern` marks the tasks whose whole `task_id` matches it
successful without running them. Use it for tasks whose effect cannot be undone
or reaches outside the test targets (a partner notification, a publish to a
production share), so the rest of the run can still be proved. The match is
against the full id, including any `TaskGroup` prefix, so a pattern written for
`notify_partner` lets `notify.notify_partner` run for real. The test above
therefore asserts which task ids the pattern matches before the run.

The fixture files do not always win. On 3.0 and 3.1 (seen on 3.0.6 to
3.1.8), an `AIRFLOW_CONN_<ID>` or `AIRFLOW_VAR_<KEY>` in the environment takes
precedence over `conn_file_path` and `variable_file_path`, so a test process
that carries production values runs against production. A configured secrets
backend (`[secrets] backend`, or `[workers] secrets_backend` on 3.x) is a
second way out: on 3.x it is asked before the environment and the files, and on
2.10 a connection id missing from the fixture file falls through to it. The
deployment's image, which the import test should run in, often carries that
configuration. The test refuses to start when such variables or such a backend
are set; unset them for the test job.

From 3.1.1, when the DAG has no version in the
test database yet, `dag.test()` also syncs the configured DAG bundles into it,
so point the default bundle, or `[core] dags_folder`, at the repository's DAG
folder. On 3.1.0 it does not, and creating the run fails with "the dag is not
serialized" until the DAG is serialized into the test database first, for
example with `airflow dags reserialize`.

The command-line equivalents are useful while writing the DAG:
`airflow dags test <dag_id> <date>` runs the whole DAG the same way, and
replaces an existing run for that date the same way;
`airflow tasks test <dag_id> <task_id> <date>` runs one task without checking
its dependencies. Up to 3.0.1 it does not record the task's state. From 3.0.2,
when a run already exists for that date, it reuses the run and writes the
task's state to it. All three commands therefore belong on the throwaway
metadata database, never on one a deployment uses.
`airflow tasks render <dag_id> <task_id> <date>` prints the task's rendered
templates, the quickest way to see the SQL a templated task would run for a
given interval.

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
   `integration` marker in CI jobs that have a throwaway metadata database.

## Checklist

- [ ] Import test runs with the deployment's Airflow, provider and Python versions
- [ ] The import, parse, graph and callable tests are marked `unit`, so the CI job that runs on every push selects them
- [ ] The deployment's cluster policy module is loaded in the test environment
- [ ] Expected DAG ids asserted, not only an empty `import_errors`
- [ ] Variable reads at parse time fail the test, in a separate process; parse time has a budget
- [ ] Queries and listings at import time are caught by a run with the network cut off at OS or container level, or stated as not covered; a config-table DAG factory reads a fixture in both runs
- [ ] Parses under different hash seeds produce the same DAGs, schedules, start dates, edges and trigger rules
- [ ] Graph tests assert specific edges and trigger rules, not the whole graph
- [ ] Every task that does work has an `execution_timeout`
- [ ] Callables take the data interval as arguments, with `None` defaults; TaskFlow tasks tested via `.function`
- [ ] DAGs that select by the interval do not use a zero-length `CronTriggerTimetable` interval
- [ ] `dag.test()` runs on a throwaway metadata database, with no `AIRFLOW_CONN_*` or `AIRFLOW_VAR_*` in the environment and no secrets backend configured
- [ ] The `mark_success_pattern` is checked against the full task ids, and every task instance ends `success` or `skipped`
- [ ] What still needs a deployment is stated, not assumed covered
