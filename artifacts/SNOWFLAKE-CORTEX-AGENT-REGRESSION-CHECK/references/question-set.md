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
      abs_tolerance: 50000  # the answer states millions to one decimal ("$12.3M"): half of the 0.1M step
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
      match: phrases         # phrases | judge
      must_state:            # every fact, each in any one of its phrasings
        - ["90 days", "ninety days", "three months"]
        - ["no completed order", "no completed orders", "without a completed order"]
      must_not_state:        # the wrong claim, not the bare figure, so "not 30 days" does not match
        - ["after 30 days of inactivity", "30 days without an order", "inactive for 30 days"]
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
  `number` (one value, within the tolerance), `first_value` (the top row of a
  ranking), `set` (the same members, order ignored) or `ordered` (the same rows
  in the same order). Pick the loosest comparison the question allows. A ranking
  question compared as `ordered` over ten rows fails on a tie broken differently,
  which is noise, not a regression.
- **`abs_tolerance` or `rel_tolerance`**, at most one per question, is zero
  unless there is a reason, and the reason is written next to it. Rounding in the
  answer text is absolute: an answer of "$12.3M" is rounded to a step of 0.1M,
  so half a step, `abs_tolerance: 50000`, covers it and nothing more. The same
  allowance as a relative tolerance is half the step divided by the expected
  value, 0.05M / 12.3M, about `rel_tolerance: 0.004`, and it is only right while
  the figure stays near 12.3M. Do not write half the step as a fraction on its
  own: `rel_tolerance: 0.05` is 5%, and an agent that drops a filter and
  over-reports revenue by 4% passes as `CORRECT`. Use `rel_tolerance` only for a
  figure whose size varies widely between runs of the check, and derive it from
  the smallest value the question is expected to return. A tolerance widened
  until a failing question passes hides the regression it was failing on.
- **`must_state` / `must_not_state`** are lists of facts, and each fact is a list
  of the phrasings that count for it; a fact is stated when any one of them
  appears. Matching lowers the case and collapses whitespace first. Write a
  contradicting claim as the claim the wrong answer makes, not as the bare
  figure, because "90 days, not 30 days" contains "30 days" and is correct.
  `match: judge` hands the answer and the facts to an LLM judge instead, for
  answers whose wording cannot be listed; the skill says how to keep that
  repeatable.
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
periods. Bracketing each agent run with its reference query, as the skill says,
catches this: the results taken before and after the run differ, and the run is
`DATA MOVED`, not `WRONG`.

The agent may also resolve a relative date against a timezone or fiscal
calendar its instructions define. Write the reference query with the same rule,
or the question fails for a correct agent.

## Feeding the platform's evaluation feature

Snowflake's batch evaluation reads a table with an input query column and a
ground-truth `VARIANT` column (see
[snowflake-cortex.md](snowflake-cortex.md#the-platforms-own-evaluation)). The
same file can populate it: `question` becomes the input query, the first
phrasing of each `must_state` fact becomes the ground-truth answer text, and `covers` entries of the
form `tool:<name>` become the expected tool calls. Reference-query expectations
do not carry over as they are, because the ground truth there is a stored answer
and goes stale as the data loads; regenerate those rows from the reference
queries before each evaluation run.
