# Reading SSIS packages and Informatica mappings

In both tools the SQL is often only the source query. The business rules live in
components configured in a designer and stored as XML: a `.dtsx` file for an
SSIS package, a mapping exported from the repository for Informatica PowerCenter
(Repository Manager, or `pmrep objectexport`). Both are text and can be read
directly. Read every component, not only the SQL, and treat each component's
defaults as logic: they decide which rows are dropped, which match is taken and
which duplicate survives. None of that is visible in the SQL, and all of it is
in the legacy output the port is reconciled against.

**The file alone does not show the values production uses.** Values set at run
time override what the designer stored:

- SSIS: parameter values and environment references in the SSIS catalog
  (`SSISDB`), and the SQL Server Agent job step, which can set parameters,
  connection strings and property values. A server value overrides the design
  default.
- PowerCenter: the parameter file, whose values override mapping variables saved
  in the repository, and the session and workflow, which hold settings that are
  not part of the mapping (the source and target connections, "treat source rows
  as", pre- and post-session commands). Export the session and workflow with the
  mapping.

A date filter read from the design-time default may be one that production
never used. A package saved with an `EncryptAllWithPassword` or
`EncryptAllWithUserKey` protection level cannot be read at all without the
password or the user who saved it. Ask its owner for an unencrypted copy.

When the XML leaves a behaviour unclear, look at what the job produced. The
agent does not start the job: a package often truncates its target before the
load (see below), so a run in production on a one-day pinned input leaves
current consumers with one day of data. The job's owner can run it against a
copy of its sources and targets, and the output of that run settles the question
faster than reading the designer's defaults.

## SSIS

**Where the rules are.** In the control flow, Execute SQL Tasks often truncate a
table before the load or call a procedure, which has to be read like any other
legacy SQL. In the data flow, rules sit in Derived Column, Conditional Split,
Lookup, Aggregate, Sort, Merge Join and Script Components. Variables, package and
project parameters, and property expressions set values at run time. A date
filter is often a variable filled by an expression, not a literal in the source
query.

**Lookup.** In full cache mode, the default, SSIS matches rows in memory rather
than in the database. The match is case-sensitive and sensitive to trailing
spaces even when the database collation is neither. A port that joins in the
warehouse can therefore match rows the package never matched. With several
matching reference rows, the Lookup returns the first one the reference query
returned, which is arbitrary unless that query orders its rows. What happens to
a row with no match is a setting with four values: fail the component (the
default), ignore the failure and pass nulls, redirect the row to the error
output, or redirect it to the no-match output. With the error-output setting,
the no-match rows are handled as errors, so check the disposition on the Error
Output page and where that output is wired. Either redirect is often wired to a
separate table or to nothing, which makes the Lookup an inner join; ignore makes
it a left join.

Port each Lookup as the join its settings describe, and reduce the reference
side to one row per lookup key first, with a stated tie-break. A SQL join returns
every matching row where the Lookup returned one, so two reference rows for
customer 42 would double that customer's orders and revenue.

**Conditional Split** sends each row to the first output whose condition is
true, in the order the conditions are listed, and the rest to the default output.
An output that is not connected to anything discards its rows, so an unconnected
default output is a filter nobody wrote down.

**Sort** has an option to remove rows with duplicate sort values. It is a
deduplication that keeps one row per sort key, with no rule for which one. The
port has to choose and state the tie-break.

**Error and truncation handling** is set per component and per column. "Ignore
failure" on a Data Conversion or Derived Column turns a failed conversion into a
null and lets the row through. "Redirect row" sends it to an error output, which
may be connected to nothing. Either way, the legacy output lacks values or rows
for reasons that appear nowhere in the SQL.

## Informatica PowerCenter

**Source Qualifier.** A SQL override replaces the generated query entirely. The
"source filter" and "user defined join" properties add to the generated query
without overriding it, and are the most common place for an undocumented filter.
Pre-SQL and post-SQL on sources and targets run around the session, for example a
delete before the load.

**Expression transformation.** Variable ports are evaluated row by row in port
order and keep their values from one row to the next. This is how mappings
compute running totals and compare a row with the previous one. The port becomes
a window function, with the order that the mapping took from its input stated
explicitly, as for a cursor.

**Lookup.** The lookup policy on multiple match is a setting: use the first value,
use the last value, use any value, use all values, or report an error. First,
last and any return one row, so port them like an SSIS Lookup: reduce the
reference side to one row per key with a stated tie-break, then join. First and
last depend on how the lookup query orders its rows, which is the tie-break to
state. Use all values returns every matching row and ports as an ordinary
one-to-many left join. A connected Lookup gives a row with no match the default
value of each return port, which is null unless the port sets one. Port a set
default by testing for the match, as in
`case when ref.customer_id is null then 'UNKNOWN' else ref.tier end`, not with a
`coalesce`. The default applies only when nothing matched, and a `coalesce` would
also replace a null in a row that did match: a customer that matched with a null
tier stays null in the legacy output. A lookup SQL override or a lookup source
filter can carry a business rule of its own.

**Aggregator.** A port that is neither grouped by nor aggregated returns the value
from the last row of each group. That value depends on the order the rows arrived
in, so the port needs an explicit choice, such as `max_by` or a `row_number`
filter, rather than an arbitrary `any_value`.

**Router** sends a row to every group whose condition is true, not only the first,
so one input row can produce several output rows. That is the opposite of an
SSIS Conditional Split. Rows that match no group go to the default group, and an
unconnected default group drops them.

**Update Strategy** flags each row as insert, update, delete or reject
(`DD_INSERT`, `DD_UPDATE`, `DD_DELETE`, `DD_REJECT`), together with the session's
"treat source rows as" setting. Inserts and updates become an incremental model
or a snapshot. `DD_DELETE` needs its own handling, because dbt's default merge
only updates matched rows and inserts new ones. An order the mapping deleted on
cancellation would stay in the mart and inflate revenue. Carry the deletion as a
soft-delete flag that downstream models filter on, as an explicit delete step,
or rebuild the model in full. Rejected rows go to a reject file, not to the
target, so the legacy output never had them.

**Mapping variables** such as `$$LastRunDate`, set with `SETMAXVARIABLE`, are an
incremental watermark saved in the repository only when the session succeeds.
The value a session uses can come from the parameter file instead, which takes
precedence over the repository, so read the parameter file first and the
repository value second. The port's incremental logic replaces the watermark.
Set the dbt model's starting point when its history is loaded, at the point the
loaded history ends, before the parallel run and not at cutover: by cutover the
model has been running incrementally for the whole parallel run.
