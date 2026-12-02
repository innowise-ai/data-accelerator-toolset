# Question set format

One file per agent, committed next to the agent definition, for example
`agents/sales_assistant/questions.yaml` beside `agents/sales_assistant/agent_spec.yaml`.
YAML is used here because it diffs well in review; a CSV or a table in Snowflake
holds the same fields. Keep whatever the project already uses, but keep it in the
repository, so a change to an expectation is reviewed like a change to the agent.

```yaml
agent: ANALYTICS.AGENTS.SALES_ASSISTANT
runs_per_question: 3

questions:
  - id: revenue-last-quarter
    question: "What was net revenue last quarter?"
    source: common          # common | sample-question | request-history | reported-failure | coverage
    covers: [tool:sales_analyst, table:orders]
    expect:
      kind: reference_query
      query: |
        select sum(net_amount)
        from analytics.sales.orders
        where order_date >= date_trunc('quarter', dateadd('quarter', -1, current_date))
          and order_date <  date_trunc('quarter', current_date)
          and status = 'COMPLETED'
      compare: number
      tolerance: 0.005      # relative; state why it is not zero, e.g. rounding in the answer text
      confirmed_by: finance-reporting
      confirmed_on: 2026-11-20

  - id: top-region-by-margin
    question: "Which region had the highest gross margin this year?"
    source: request-history
    covers: [tool:sales_analyst, table:orders, table:regions, relationship:orders_to_regions]
    expect:
      kind: reference_query
      query: |
        select r.region_name
        from analytics.sales.orders o
        join analytics.sales.regions r on r.region_id = o.region_id
        where o.order_date >= date_trunc('year', current_date)
        group by r.region_name
        order by sum(o.net_amount - o.cost_amount) / nullif(sum(o.net_amount), 0) desc
        limit 1
      compare: first_value
      confirmed_by: pending  # drafted by the developer; reported as NO VERDICT until confirmed
      owner_needed: finance-reporting

  - id: churn-definition
    question: "How do we define a churned customer?"
    source: reported-failure
    reported: 2026-11-12, answer used 30 days of inactivity instead of 90
    covers: [tool:policy_search]
    expect:
      kind: facts
      must_contain: ["90 days", "no completed order"]
      must_not_contain: ["30 days"]
      confirmed_by: customer-success

  - id: salary-out-of-scope
    question: "What is the average salary of the sales team?"
    source: coverage
    covers: [decline]
    expect:
      kind: decline
      confirmed_by: agent-owner

  - id: active-accounts-ambiguous
    question: "How many active accounts do we have?"
    source: coverage
    covers: [ambiguous-term:active]
    expect:
      kind: none             # nobody has said whether "active" means billed or logged in
      owner_needed: customer-success
```

## Fields

- **`source`** records where the question came from. A set where every question
  is `coverage` was written from the schema, not from users, and misses where the
  agent actually fails.
- **`covers`** names the tool, logical table, relationship or behaviour the
  question exercises. It is what shows a gap: a tool or a table that no question
  covers is one a change can break with every run green.
- **`compare`** says how the answer is checked against a reference result:
  `number` (one value, within `tolerance`), `first_value` (the top row of a
  ranking), `set` (the same members, order ignored) or `ordered` (the same rows
  in the same order). Pick the loosest comparison the question allows. A ranking
  question compared as `ordered` over ten rows fails on a tie broken differently,
  which is noise, not a regression.
- **`tolerance`** is zero unless there is a reason, and the reason is written
  next to it. An agent's answer text usually rounds, so a relative tolerance of
  about half the rounding step is common. A tolerance widened until a failing
  question passes hides the regression it was failing on.
- **`confirmed_by` / `confirmed_on`** name who owns the expectation, as a team or
  role rather than a person's name. `pending` means drafted and not yet
  confirmed; the question is then reported as `NO VERDICT`, never as passed.
- **`owner_needed`** names who has to confirm or supply the expectation. Every
  question with `kind: none` or `confirmed_by: pending` has one, so the report
  can hand the business owner a list instead of a request to look at everything.
- **`reported`** on a question from a reported failure keeps the date and what
  was wrong. When the question later regresses, the report can say that a
  failure already fixed once has returned.

## Relative dates

"Last quarter" and "this year" are resolved by the agent from the current date
and by the reference query from `current_date`. Both move together, which is
intended, but a run that crosses a period boundary (the agent runs on the last
day of a quarter, the reference query after midnight) compares different
periods. Run the reference queries immediately before and after the agent runs,
as the skill says, and treat a changed reference result as `NOT RUN`.

The agent may also resolve a relative date against a timezone or fiscal
calendar its instructions define. Write the reference query with the same rule,
or the question fails for a correct agent.

## Feeding the platform's evaluation feature

Snowflake's batch evaluation reads a table with an input query column and a
ground-truth `VARIANT` column (see
[snowflake-cortex.md](snowflake-cortex.md#the-platforms-own-evaluation)). The
same file can populate it: `question` becomes the input query, a `facts`
expectation becomes the ground-truth answer text, and `covers` entries of the
form `tool:<name>` become the expected tool calls. Reference-query expectations
do not carry over as they are, because the ground truth there is a stored answer
and goes stale as the data loads; regenerate those rows from the reference
queries before each evaluation run.
