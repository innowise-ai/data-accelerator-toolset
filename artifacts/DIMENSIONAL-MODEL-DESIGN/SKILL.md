---
name: dimensional-model-design
description: Designing the fact and dimension tables of an analytics mart - one star per business process, the grain declared before the columns, which of the three fact table types fits, surrogate keys, the SCD type chosen per attribute, loading facts with the dimension version current at event time, an unknown member instead of NULL foreign keys, late-arriving dimension rows, measures that cannot be summed, and star versus snowflake in a columnar warehouse. Use when designing or reviewing dim_ and fct_ tables, choosing a table's grain, deciding which attributes keep history, or when totals change depending on which dimensions a report uses.
---

# Designing a dimensional model

A dimensional model is a set of decisions that every report built on it inherits.
Most of them are invisible in the finished tables: nothing in `fct_orders` says
whether a row is an order or an order line, whether a customer's region is the
one they had when they ordered or the one they have now, or whether the facts
with no customer were dropped. Each wrong decision shows up later as a number
that changes depending on how it was queried: a total that doubles when a
dimension is added, a revenue figure that moves after a customer relocates, a
count that falls when the report joins to a product.

This skill makes those decisions in order and writes them down. The SQL is
PostgreSQL-flavoured and the names (`dim_customers`, `fct_orders`,
`customer_id`) are illustrative; map them to the project's engine and schema the
same way [scd2-implementation](../SCD2-IMPLEMENTATION/SKILL.md) describes.

Neighbours:

- Keeping the history of a Type 2 dimension correct (the merge, its intervals,
  idempotency): [scd2-implementation](../SCD2-IMPLEMENTATION/SKILL.md). This
  skill decides which attributes need Type 2 and how facts point at a version.
- Where `dim_` and `fct_` models sit in a dbt project and how they are
  materialised: [dbt-layer-boundaries](../DBT-LAYER-BOUNDARIES/SKILL.md). The
  same for a lakehouse: the gold layer in
  [medallion-layer-boundaries](../MEDALLION-LAYER-BOUNDARIES/SKILL.md#gold-serving-consumers).
- Defining a metric precisely enough that the measure columns can carry it:
  [kpi-definition-building](../KPI-DEFINITION-BUILDING/SKILL.md).
- Tests that assert the grain and the foreign keys:
  [dbt-model-testing](../DBT-MODEL-TESTING/SKILL.md).
- Building a single model to a specification and checking its output:
  [dbt-model-build-verify](../DBT-MODEL-BUILD-VERIFY/SKILL.md).

## What this skill changes

Design is read-only: reading the sources, the existing marts and the reports
that use them. It produces table definitions, a grain statement for each table
and a list of decisions. Building the tables goes through the project's normal
path. Several of the decisions below are business decisions: which attributes
need history, what an unknown customer is called in a report, which grain a
process is reported at. Ask for those rather than choosing; they are cheap to
ask now and expensive to change once reports depend on them.

## One star per business process

Start from a business process, an event the business records, such as an order
placed, a payment received, a shipment delivered, a support ticket closed. Not
from a source table, and not from a report. Each process gets its own fact table,
and the dimensions around it form one star.

Two processes in one fact table do not fit together. Orders and shipments look
alike, and a combined table seems convenient, but an order can ship in three
parcels and three orders can share one, so no single row means one thing. The
dates disagree too: revenue counted by order date and by ship date are different
numbers, and a combined table invites a report to mix them. Keep the processes
separate and let them meet through shared dimensions (below).

## Declare the grain before the columns

Write down, in one sentence, what one row of the fact table is: "one row per
order line", "one row per account per day", "one row per support ticket". Do it
before choosing any column, because the grain decides which columns are allowed.
Every measure must be true at that grain, and every dimension must have exactly
one value per row.

Prefer the most detailed grain the source supports, the atomic grain. A daily
total can be built from order lines; order lines cannot be recovered from a
daily total, and the next question a business asks is usually one level below
the one the model answers.

Mixed grain is where most double counting comes from. The usual case is a value
that belongs to the header sitting on the line rows: the order's shipping cost
copied onto each of its three lines is summed three times. Either allocate it to
the lines by a rule the business agrees to (by amount, by weight), so the lines
add up to the header, or keep it in a separate fact at order grain. Do not leave
it repeated and rely on every report to remember `max()` or `distinct`.

The grain becomes a test: the columns that identify a row are unique together and
never null. A fact table without that test has a grain only in its documentation.

## Choose the fact table type

Three types, and they differ in what a row means and how it is loaded:

| Type | One row per | Loaded by | Example |
|---|---|---|---|
| Transaction | event | insert; rows are not updated | order line, payment, click |
| Periodic snapshot | entity per period | insert one full period at a time | account balance per day, stock per warehouse per week |
| Accumulating snapshot | instance of a process with a known set of steps | insert, then update as the instance moves | order from placement to delivery, a claim from filing to payout |

**Transaction** is the default and the most flexible: anything else can be
derived from it. Use it whenever the question is about events.

**Periodic snapshot** answers "what was the level at the end of each period",
which transactions answer only by replaying every event since the beginning. It
has a row for every entity in every period, including periods with no activity;
a missing row means the entity did not exist, not that its balance was zero.
Its levels are semi-additive (see [Measures](#measures-that-cannot-be-summed)).

**Accumulating snapshot** answers "how long between steps, and how many are stuck
at each step". It has one date column per step (`ordered_at`, `paid_at`,
`shipped_at`, `delivered_at`), null until the step happens, and lag measures
between them. Its rows are updated, so it is loaded with a merge on the process
key rather than an append, and it holds only the current state of each instance.
If the business also asks how the pipeline looked last month, that needs a
periodic snapshot of the accumulating one.

A table that records only that something happened, with no measure (a student
attended a class, a promotion was active for a product on a day), is a
transaction or periodic fact whose only measure is the row count. It is still a
fact table with a grain.

## Dimensions and their keys

A dimension holds the descriptive context that reports filter and group by: who,
what, where, which channel. Keep it wide and denormalised: `dim_products` carries
the category and the brand names, not ids pointing at other tables (more on this
under [Star or snowflake](#star-or-snowflake)).

**Give each dimension a surrogate key**, a key the warehouse owns, and keep the
source's natural key as an ordinary column. The natural key cannot do the job:
in a Type 2 dimension every version of a customer shares it, two source systems
can each have a customer 1042, and sources renumber. The fact table stores the
surrogate key.

Two ways to generate it, with different behaviour on a rebuild:

- **A sequence or identity column.** Compact, and the database guarantees
  uniqueness. A full rebuild of the dimension assigns new numbers, so every fact
  table that stored the old ones has to be re-keyed in the same run.
- **A hash of the natural key and the version start**, or
  `dbt_utils.generate_surrogate_key` in dbt. The same version gets the same key
  on every rebuild, so facts survive a dimension rebuild untouched, but only if
  the input text is the same every time. A plain `||` makes the hash NULL when
  any part is NULL, and a `timestamptz` cast to text follows the session's time
  zone, so write the parts explicitly:

  ```sql
  md5(concat_ws('|',
      coalesce(source_system, '<NULL>'),
      customer_id::text,
      case when isfinite(actual_from)
           then to_char(actual_from at time zone 'UTC', 'YYYY-MM-DD HH24:MI:SS.US')
           else actual_from::text end))
  ```

  `to_char` returns NULL for `'-infinity'`, and `concat_ws` skips NULL parts
  silently, hence the `case`. `generate_surrogate_key` casts a `timestamptz` to
  text in the session's time zone too, so pass it the same UTC expression rather
  than the raw column.

  The key changes if the version start changes, for instance when late data
  splits an interval, and that version's facts then need re-keying.

A dbt snapshot provides `dbt_scd_id`, a hash per version, which can serve as the
key of a dimension built directly on the snapshot.

**Conform the dimensions that several stars share.** One `dim_customers` and one
`dim_date` used by orders, payments and tickets lets a report put the three side
by side by customer and month. Three slightly different customer tables make that
comparison wrong in ways nobody sees.

## Choose the SCD type per attribute, not per table

Whether a change keeps history is a property of the attribute, and one dimension
usually needs more than one answer:

- **Type 1, overwrite.** No history. For corrections (a misspelt name) and for
  attributes nobody analyses over time (a phone number).
- **Type 2, new version.** For attributes whose old value matters to past facts:
  a customer's region or segment, a product's category. Sales booked while the
  customer was in the North stay in the North after they move.
- **Type 3, previous-value column.** Keeps the current and the immediately
  previous value side by side (`region`, `previous_region`). Rare; it fits a
  one-off reorganisation where reports compare the old and the new structure.
  It keeps only one step of history.

Which attributes are Type 2 is a business decision; ask. Then two consequences
follow for a dimension that mixes types:

- **Change detection covers only the Type 2 attributes.** If a Type 1 column is
  part of the comparison, every correction opens a new version, the dimension
  grows for no analytical reason, and the facts loaded in between point at a
  version that differs only in a phone number. In a dbt snapshot this means
  listing only the Type 2 columns in `check_cols`, or using the timestamp
  strategy only when the source's `updated_at` moves for Type 2 changes alone.
- **A Type 1 change overwrites every version of the key, not just the current
  one.** Otherwise the old versions keep the misspelt name, and a report grouped
  by name shows the customer twice. With a snapshot, take the Type 1 columns from
  the current source row, joined on the natural key, when building the dimension
  on top of it.

How to keep Type 2 history correct is
[scd2-implementation](../SCD2-IMPLEMENTATION/SKILL.md). Its merge compares every
attribute it lists and has no Type 1 step, so for a mixed dimension adapt it:
keep only the Type 2 columns in step 1's comparison, and before step 1 overwrite
the Type 1 columns on every version of the changed keys, in the same
transaction:

```sql
-- email is Type 1; full_name and city stay in step 1's comparison
UPDATE dds.dim_customers dst
SET email = i.email
FROM raw.customers i
WHERE i.updated_at >= :start_ts AND i.updated_at < :end_ts
  AND dst.customer_id = i.customer_id
  AND dst.email IS DISTINCT FROM i.email;
```

Steps 2 and 3 still copy every column from the incoming row, so a new version
gets the current Type 1 values too. A re-run finds nothing to update, so the
merge stays idempotent.

## Load facts with the version current at event time

When a fact row is loaded, look up the dimension version that was current when
the event happened, and store its surrogate key:

```sql
select
    o.order_line_id,
    coalesce(c.customer_key, -1) as customer_key,
    o.ordered_at,
    o.quantity,
    o.amount
from stg_order_lines o
left join dim_customers c
  on  c.customer_id = o.customer_id
  and o.ordered_at >= c.actual_from
  and (c.actual_to is null or o.ordered_at < c.actual_to)
```

The interval test must match the dimension's convention: half-open
`[actual_from, actual_to)` with `NULL` for the current version, as
[scd2-implementation](../SCD2-IMPLEMENTATION/SKILL.md#half-open-intervals) sets
up. With a closed interval or a sentinel end date, rewrite the predicate to match,
or events on a boundary match two versions or none.

Check where each key's first version starts. The merge in
[scd2-implementation](../SCD2-IMPLEMENTATION/SKILL.md#the-merge) starts it at
the source's `updated_at`, which is the last change before the first load, not
the day the customer appeared. A customer created on 1 January who ordered on 2
January and edited their profile on 5 January gets a first version starting on 5
January, and the 2 January order matches no version and lands on the unknown
member, although the customer is known. Start each key's first version at its
creation time when the source has one, or at a fixed early date
(`'-infinity'` in PostgreSQL, `1900-01-01` elsewhere), so that events before the
first recorded change belong to the earliest known state.

Joining on the natural key instead looks simpler and is wrong as soon as the
dimension has history. A natural-key join matches every version of the customer
and multiplies the fact rows; filtering it to the current version reports every
past sale under today's region. Resolving the version at query time instead of
at load time is correct but costs a range join in every query and has to be
written identically by every report, which in practice means it is not.

Storing the version key answers "as it was". When a report wants "as it is now",
all history under the current region, go from the fact's version to its natural
key and then to the current version, or keep a `current_customer_key` column that
the dimension load maintains. Decide which one each report needs; both are
legitimate questions with different answers.

A stored key is fixed at load time, so anything that changes the dimension's
versions afterwards (a late change that splits an interval, a rebuild with
sequence keys) has to re-key the affected facts. Plan that path, or check after
each dimension load that every fact key still exists.

## An unknown member instead of NULL

Some facts have no dimension value: an order placed without logging in, a
payment whose customer id is missing. Leaving the foreign key NULL breaks the
model quietly. An inner join to the dimension drops those rows, so the total
revenue in a report depends on whether the report happens to include a customer
column. Where a tool keeps those rows, as Power BI does with a blank member in a
regular one-to-many relationship, they appear under an empty label nobody can
explain; its limited relationships, and DirectQuery with "Assume referential
integrity", drop them like an inner join.

Give each dimension a fixed member for this case, conventionally key `-1`, with
its attributes set to a readable label (`'Unknown'`) rather than NULL, and map
every missing reference to it. Joins stay inner, every fact row survives every
join, and the unknown amount is visible in reports as its own line instead of
disappearing. Some teams add a second member, `-2`, for "not applicable", so that
"we don't know the customer" and "this kind of event has no customer" are not
counted together. With hash keys, use a fixed literal for these members rather
than a hash, so they are recognisable.

Seed these rows when the dimension is created, not on first need, and give them
values for every NOT NULL column: a natural key no source uses, and a validity
interval that covers all time. For the shape in
[scd2-implementation](../SCD2-IMPLEMENTATION/SKILL.md#a-key-for-each-version):

```sql
INSERT INTO dds.dim_customers
       (customer_key, customer_id, full_name, email, city, actual_from, actual_to)
VALUES (-1, -1, 'Unknown', 'Unknown', 'Unknown', '-infinity', NULL),
       (-2, -2, 'Not applicable', 'Not applicable', 'Not applicable', '-infinity', NULL);
```

A merge that loads only keys found in the source never touches them.

The foreign key column is then never null, and the tests are `not_null` on it and
`relationships` to the dimension key.

## Late-arriving dimension rows

A different case: the fact names a natural key the dimension does not have yet,
because the customer feed lands after the orders. Mapping those facts to `-1`
loses the link for good unless something re-keys them later.

The usual answer is an inferred member. When the fact load finds an unknown
natural key, insert a placeholder dimension row with that natural key, a new
surrogate key, attributes set to `'Unknown'` and an `is_inferred` flag
(`boolean NOT NULL DEFAULT false`, so ordinary versions need not set it), and
point the fact at it. When the real customer row arrives, update the placeholder in
place, Type 1 style, and clear the flag. Do not open a new Type 2 version for it:
the facts already loaded point at the placeholder, and a new version would leave
them attached to the empty one.

The [scd2-implementation](../SCD2-IMPLEMENTATION/SKILL.md) merge does exactly
that if left as written: `'Unknown'` differs from the real name, so step 1
closes the placeholder and step 2 opens a new version. Add a step before step 1,
in the same transaction, that fills inferred rows in place:

```sql
UPDATE dds.dim_customers dst
SET full_name = i.full_name, email = i.email, city = i.city,
    is_inferred = false
FROM raw.customers i
WHERE i.updated_at >= :start_ts AND i.updated_at < :end_ts
  AND dst.customer_id = i.customer_id
  AND dst.is_inferred
  AND dst.actual_to IS NULL;
```

Step 1 then finds the open version equal to the incoming row and closes nothing.
Give the placeholder an `actual_from` early enough to cover the facts that
created it, for the reason in the previous section.

Decide which of the two the model uses. Unknown member for references that are
missing; inferred member for references that are known but early.

## Measures that cannot be summed

Measures fall into three kinds, and the kind decides how a report may aggregate
them:

- **Additive**: amounts, quantities, counts of events. Sum over any dimension.
- **Semi-additive**: levels from a periodic snapshot, such as a balance or a
  stock count. Summable across accounts or warehouses, not across time: the
  balance for March is the balance on the last day of March, not the sum of 31
  daily balances. Over time use the last value, or an average.
- **Non-additive**: ratios, percentages, averages, unit prices, distinct counts.
  Summing or averaging them gives a wrong number with no error.

For a ratio, store the numerator and the denominator as additive measures and
compute the ratio after aggregating: `sum(on_time_deliveries)::numeric /
nullif(sum(deliveries), 0)`. Without the cast, integer counts divide as integers
in PostgreSQL and the ratio comes out 0. The average of daily percentages
weights a quiet day the same as a busy one and is a different number. Store a
line's amount and quantity rather than its unit price. Distinct counts cannot be
added across days
or regions at all; keep the detail they are counted from, or precompute them per
reporting grain. The definition of the ratio itself, including which rows are in
the denominator, is [kpi-definition-building](../KPI-DEFINITION-BUILDING/SKILL.md).

## Star or snowflake

A star keeps each dimension as one denormalised table joined directly to the
fact. A snowflake normalises dimensions into chains: product to subcategory to
category.

In a columnar warehouse the star is the default. The repeated category name in a
denormalised product dimension compresses well and costs little, while each extra
join in the chain costs every query and every report author. BI tools are built
around the star as well; Microsoft's Power BI guidance recommends it for
semantic models.

Normalise a level out when it is large and shared by several dimensions, or when
it changes on its own schedule with its own history and would otherwise force new
versions of every row beneath it. Do it for that reason, per level, rather than as
a modelling style.

A single wide table, the fact with its dimension attributes already joined in,
is a reasonable serving shape for one consumer in a columnar warehouse. Build it
from the star rather than instead of it: the star is where the grain, the
history and the keys are kept correct, and a wide table rebuilt from it inherits
them.

## Check the model

Before handing the model over, run the checks that catch each decision going
wrong:

```sql
-- Grain: both must return no rows
select order_line_id from fct_orders group by order_line_id having count(*) > 1;
select * from fct_orders where order_line_id is null;

-- No fact points at a missing dimension row: must return 0
select count(*) from fct_orders f
left join dim_customers c on c.customer_key = f.customer_key
where c.customer_key is null;

-- No fact matches two versions at its event time: must return no rows
select o.order_line_id from stg_order_lines o
join dim_customers c
  on  c.customer_id = o.customer_id
  and o.ordered_at >= c.actual_from
  and (c.actual_to is null or o.ordered_at < c.actual_to)
group by o.order_line_id having count(*) > 1;

-- Stored key still equals the lookup, e.g. after a late change split an
-- interval or a rebuild renumbered keys: must return no rows.
-- stg_order_lines must hold the full history of facts, not one batch;
-- -2 is assigned by rule, not by the lookup, so it is left out
select f.order_line_id, f.customer_key, c.customer_key as current_lookup
from fct_orders f
join stg_order_lines o on o.order_line_id = f.order_line_id
left join dim_customers c
  on  c.customer_id = o.customer_id
  and o.ordered_at >= c.actual_from
  and (c.actual_to is null or o.ordered_at < c.actual_to)
where f.customer_key <> -2
  and f.customer_key is distinct from coalesce(c.customer_key, -1);

-- Share of facts on the unknown member: compare with what the source explains
select avg(case when customer_key = -1 then 1.0 else 0 end) from fct_orders;

-- Totals: the fact must reconcile with its source for the same window
select sum(amount) from fct_orders where ordered_at >= :start and ordered_at < :end;
```

The share on the unknown member has no universal threshold. A sudden rise after a
load usually means the dimension feed is late or a key format changed, and that is
the point to look, not after a quarter of reports.

Hand back the grain sentence for each fact table, the SCD type of each dimension
attribute and who decided it, the key strategy and what happens to facts on a
dimension rebuild, the unknown and inferred member conventions, and the
aggregation rule for every measure that is not additive.
