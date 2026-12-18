# Reading SSIS packages and Informatica mappings

In both tools the SQL is often only the source query. The business rules live in
components configured in a designer and stored as XML: a `.dtsx` file for an
SSIS package, a mapping exported from the repository for Informatica PowerCenter
(Repository Manager, or `pmrep objectexport`). Both are text and can be read
directly. Read every component, not only the SQL, and treat each component's
defaults as logic: they decide which rows are dropped, which match is taken and
which duplicate survives. None of that is visible in the SQL, and all of it is
in the legacy output the port is reconciled against.

When the XML leaves a behaviour unclear, run the legacy job on pinned input and
look at what it produced. That settles it faster than reading the designer's
defaults.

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
a row with no match is a setting: fail the component (the default), redirect the
row to the no-match output, or ignore the failure and pass nulls. Redirect is
often wired to a separate table or to nothing, which makes the Lookup an inner
join; ignore makes it a left join. Port each Lookup as the join its settings
describe.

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
use the last value, use any value, or report an error. First and last depend on
how the lookup query orders its rows. A row with no match gets null in the return
ports, which makes a connected Lookup a left join. A lookup SQL override or a
lookup source filter can carry a business rule of its own.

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
"treat source rows as" setting. Row-level flags are a merge, which becomes an
incremental model or a snapshot. Rejected rows go to a reject file, not to the
target, so the legacy output never had them.

**Mapping variables** such as `$$LastRunDate`, set with `SETMAXVARIABLE`, are an
incremental watermark stored in the repository and saved only when the session
succeeds. The port's incremental logic replaces it. At cutover, read the stored
value, so that the first incremental run of the dbt model starts where the
mapping stopped rather than at a guessed date.
