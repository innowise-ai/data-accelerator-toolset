---
name: requirements-brainstorming
description: Working out what is actually needed before any code is written - finding the goal behind the request, separating requirements from assumptions, and knowing when enough is known to start. Use when a request is new or vague and nothing has been built yet.
---

# Working out what is needed

The most expensive defect is not a bug. It is a correct, well-tested implementation
of the wrong thing, because no test catches it and it is usually discovered after
everything is built.

This runs before design and before code. It is finished when the goal, the
constraints and the non-goals are written down and agreed — not when everything is
known, which never happens.

## Separate the request from the goal

A request usually arrives as a proposed solution. The solution encodes assumptions
that may not survive contact with the actual problem.

```text
Request: "Add a button to export the report as CSV."
Goal:    Finance needs this data in their spreadsheet every Monday.
```

Once the goal is visible, other solutions appear — a scheduled email, a direct
connection, a different format — and some are much cheaper than the request. Some are
worse. The point is not to override the request; it is to know what it is *for*, so
the trade-offs can be judged.

Ask about the goal once, plainly: *what will this let someone do that they cannot do
now?* If the answer is already clear from the request, do not interrogate further.
Repeatedly asking "but why" is not thoroughness, it is friction.

Sometimes the request really is the requirement — a specified API, a compliance rule,
a decision already taken elsewhere. Accept it and move on.

## Ask the questions that change the work

Not every unknown matters. A question is worth asking when different answers lead to
**materially different implementations**. Everything else is a routine judgement
call you should make yourself and state.

The ones that usually change the work:

| Question | What it changes |
|---|---|
| Who uses this, and how often? | Interface, performance, whether it needs to be self-service |
| What is the input, realistically? | Validation, error handling, scale |
| What should happen when it fails? | Retries, partial results, visibility, whether failure is even acceptable |
| How much data, at what rate? | Architecture — the difference between a loop and a pipeline |
| Who else depends on the current behaviour? | Whether this can change at all |
| What is out of scope? | Where to stop |
| When is it needed, and how long does it live? | Whether a temporary solution is legitimate |

Ask them in rounds, not one at a time. A list of five questions gets answered in
one reply; five separate questions across a day stalls the work and reads as
indecision.

### Each round asks the frontier

Questions depend on each other. How deleted records are handled depends on whether
history is kept. How fresh the data must be depends on who reads it. Ask the
dependent question before its prerequisite is answered, and you get one of two bad
results. The requester answers a hypothetical ("if it's scheduled, then
hourly"), which costs them thought for an answer that may never apply. Or they answer
it as if the premise were settled, and the answer stays in the notes as apparent
agreement after the premise changes. Either way the round is spent, and the question
has to be asked again.

So treat the open decisions as a tree. A question's prerequisites are the answers
that decide whether it is needed at all or what its options are. In each round, ask
every open question whose prerequisites are settled. That set is the frontier. Ask
all of it, because a ready question held back costs a round as surely as an
unready one asked early. The number of rounds then follows the depth of the tree,
not the number of questions.

List the waiting questions under the round, one line each with what they wait on.
That shows the requester the shape of what is still open, and lets them answer early
when they already know. An answer often removes a waiting question altogether, which
is most of what the ordering saves: if the data feeds a monthly close, nobody needs
to discuss streaming.

A question is only dependent if its answer would change with the prerequisite. If
every likely answer upstream leads to the same answer here, it is ready now. Ask it
in this round instead of holding it back for a dependency that changes nothing.

Several rounds are normal here, because the goal itself is open. Where the goal is
already known and the remaining gaps are about where and how, one round is enough,
and [request-refinement](../REQUEST-REFINEMENT/SKILL.md) is the lighter tool.

### Each question carries a recommended answer

Write every question with the answer you would pick and the reason, in a line or
two. Writing an answer from a blank page is the slow part for the requester.
Recognising a good answer is fast. When the recommendation is right, the reply is
"yes to 1 and 3", and the round takes seconds. When it is wrong, the requester sees
exactly what to push against.

The reason matters more than the answer. It states the premise the recommendation
rests on, such as "the request came from the finance team". A wrong
premise is often the most useful thing a round brings out, and a bare answer hides
it. It also tests the question. A question you cannot recommend anything for is
either one that only the requester can decide, so say that and why, or one that is
not yet well formed.

Where nothing points either way, recommend the option that is cheaper to undo. In
data work the two are rarely symmetric. Keeping history that turns out to be
unneeded costs storage. History that was never captured from a source that
overwrites in place cannot be rebuilt.

A recommendation does not decide for the requester. Until they accept it, it is an
assumption and is recorded as one (see below), never as a requirement. A
recommendation left unanswered stays unconfirmed. If being wrong about it is
expensive, the same rule applies as to any assumption: it is confirmed before work
starts, because silence is not agreement. The risk is anchoring: someone accepts a
plausible answer they would not have given from a blank page. The stated reason is
the counter to that, since "yes" then means agreeing with the premise and not only
the conclusion. Where the answer turns on knowledge only the requester has, such as
a business rule or who reads the current output, say that the recommendation is a
guess.

A first round for a request from the finance team, "load the orders from the new CRM
into the warehouse":

```markdown
**Round 1**
1. Who reads this data, and for what?
   Recommended: finance, for the monthly close. The request came from the finance
   team, and the close is what they report on.
2. Keep the history of each order, or only its current state?
   Recommended: keep history with a daily snapshot. The CRM overwrites orders in
   place, so history not captured from the start cannot be rebuilt later.
3. Replace the existing orders feed from the old system, or run beside it?
   Recommended: beside it until the two reconcile. Replacing it switches every
   report on the old feed at once; running both can be undone.

**Waiting**
- How fresh must it be? Waits on 1.
- How are deleted orders handled? Waits on 2.
- Which system wins when the two disagree? Waits on 3.
```

## Write assumptions down, then check them

Everything you believe but were not told is an assumption. Unrecorded, it becomes a
requirement nobody agreed to and nobody can find later.

```markdown
## Assumptions
- Under 10k records per run. Not confirmed - changes the design if wrong.
- Manually triggered, not scheduled. Confirmed by <name>.
- Existing CSV export stays. Assumed - nobody mentioned removing it.
```

Mark each as confirmed or unconfirmed, and flag the ones where being wrong is
expensive. An unconfirmed assumption whose failure costs a rewrite must be checked
before starting. One whose failure costs an hour can ride.

**Never present an assumption as a stated requirement.** When writing back what you
understood, keep the two visibly separate. It is the difference between the person
correcting you now and discovering the mistake at review.

## Make non-goals explicit

The scope boundary is the part most often left implicit and most often disputed
later.

```markdown
## Not doing
- Scheduling. Manual trigger only for now.
- Formats other than CSV.
- Historical backfill - current data only.
```

Each line is a decision someone can object to today, cheaply. Without them, every
omission looks like an oversight rather than a choice, and the work is judged
against a scope that was never agreed.

## Explore alternatives before committing

Once the goal is clear, spend a short time on how else it could be met. Two or three
options, with what each costs and what it gives up. The first idea is not reliably
the best one, and comparing is cheap before any code exists.

Include "do nothing" and "do the smallest possible version" as real options. They win
more often than they get considered.

Keep this proportionate. A small, reversible change does not need an options
analysis; a decision that shapes the next year of work does. Judge by how expensive
the choice is to undo.

Where the decision is significant, record it — see
[project-documentation](../PROJECT-DOCUMENTATION/SKILL.md) for the decision record
format. The alternatives you rejected are the part future readers need most.

## Know when to stop

Discovery has to end, and it does not end by itself. Enough is known when:

- The goal is stated in one sentence that the requester would agree with
- The scope has an explicit boundary
- Every assumption that would change the design is confirmed
- Success is described in observable terms — what will be true afterwards
- The first step is unambiguous

That is enough to start. It is not enough to know everything, and waiting for that
guarantees nothing ships.

Conversely, do not start while a load-bearing unknown is open. If the answer changes
the architecture, building first means building twice. Where one part is blocked and
the rest is not, do the unblocked part and name what is waiting.

## The output

```markdown
## <what is being built>

### Goal
<one sentence: what becomes possible>

### Requirements
- <stated by the requester>

### Assumptions
| Assumption | Status | If wrong |
|------------|--------|----------|
| | confirmed / unconfirmed | cost of being wrong |

### Not doing
- <explicit non-goals>

### Constraints
- <deadlines, dependencies, compatibility, compliance>

### Success looks like
- <observable outcome, not "it works">

### Open questions
- <blocking: must be answered before starting> Recommended: <answer, and why>
- <non-blocking: proceeding on the stated assumption>
- <waiting: asked once <prerequisite> is answered>
```

Separating blocking from non-blocking questions is what makes this usable. It tells
the reader precisely what is needed from them and lets everything else proceed.
Waiting questions are listed so that nothing is forgotten, not so that they get
answered now.

## Guardrails

- Do not invent requirements. If nobody said it, it is an assumption and is labelled
  as one.
- Recommend an answer, but do not record it as agreed. It stays an assumption until
  the requester accepts it.
- Do not expand scope during discovery. Additional ideas are noted, not adopted.
- Do not treat silence as agreement on anything expensive to reverse.
- Do not turn a small request into a project. Match the depth of this work to the
  size and reversibility of the change.
- When the requester reaffirms their original request after you have raised a
  concern, that is their decision. Record the concern and proceed with what they
  asked for.
