# Taking over a legacy system

Read this when the questionnaire says the reader is taking over a system rather
than joining a team that runs it: the people who built it have left, are leaving,
or were another vendor. The rest of the skill still applies. What changes is the
order of the survey, how "who to ask" is read, and four additions to the
knowledge base, gathered in one section of it, "Taking over" (see [the
template](knowledge-base.md#the-template)).

The ordinary guide assumes someone can answer the open questions. In a takeover
that is the assumption that fails. History names people who cannot be asked, the
schedule that runs the system may live in no repository, and the business rules
may exist only in code. So the guide answers a different first question: what will
break tonight, and who knows anything about it, before how it is built.

Everything below reads only the sources in the agreed plan, and runs nothing. A
takeover is when running a job "to see what it does" is most tempting and most
dangerous, because nobody left can say what it writes to.

## What runs, and when

List every job and schedule the repositories declare, before anything else in the
knowledge base. A newcomer who does not know that a script runs at 02:00 every
night learns it from the incident.

Look for them in configuration, not by asking the scheduler: crontab files and
`cron` lines in deployment scripts, scheduled CI workflows (`on: schedule` and its
equivalents), orchestrator definitions such as Airflow DAGs and their
`schedule`, Kubernetes `CronJob` manifests, systemd timers, scheduler exports
checked into the repository (SQL Server Agent jobs, Windows Task Scheduler XML),
and job definitions for dbt or a data platform. For each, give its name, its
schedule as written, the entry point it runs with its path, and the file that
declares it.

A scheduler that holds its jobs outside the repositories, in a database agent, a
cloud console or an orchestrator UI, is read only if it is in the plan. Otherwise
it is a gap: "schedules held in <system>, not in the repositories; ask for an
export". A job found there that no repository declares is worth the gap on its
own, because it is code nobody can find by searching.

## Where change concentrates

The areas that changed most and are largest are where the takeover will hurt
first: they are hard to read and they keep needing changes. Rank files by how often
they changed in a window, here twelve months because legacy systems change slowly,
and show their size beside it:

```bash
git log --no-merges --since='12 months ago' --name-only --format= \
  | sort | uniq -c | sort -rn | head -40 \
  | while read -r n f; do [ -f "$f" ] && printf '%s\t%s\t%s\n' "$n" "$(wc -l < "$f")" "$f"; done
```

Report the top ten or so as hotspots, with both numbers and the window. A hotspot
is a place to read first and to ask about, not a verdict on the code. Correct the
count the same way as for [who to ask](who-to-ask.md): leave out the commits that
only reformatted or moved files, and name them. With no history in the window,
say so; a quiet legacy system has no hotspots to rank, and the traced path is then
the only guide to where the first change lands.

## Code nothing seems to use

Legacy code collects modules, scripts and procedures that nothing calls any more.
A newcomer cannot tell them from the ones that run, and reads both with the same
care. List the candidates: a unit that has no reference found in the repositories
surveyed, is not an entry point or a declared job, and has not changed in the
window.

Write each as "no reference found in <repositories>, last changed <date>", never
as dead. Code is called in ways a search cannot see: by name from configuration
or a scheduler outside the plan, through reflection or dynamic SQL, from another
repository, or once a year at close. If a code index is connected (see [A code
index](mcp-connections.md#a-code-index)), use its references, which catch more of
these than a text search; still word the result as a candidate. Whether anything
is removed or left out of a migration is the team's decision, made with evidence
of what runs in production, which this guide does not have.

## Modules nobody holds

Build [who to ask about what](who-to-ask.md) as usual, then mark the modules no one
holds: no author in the window, every recent author someone the lead says has left,
and no `CODEOWNERS` entry other than a catch-all. For each, give the last change and
who made it, and write "no current owner known". These go to the lead as open
questions ("who takes `<module>`?"), ordered by how close each is to the reader's
first task and to the hotspots.

Ask the lead also for handover contacts: the previous vendor's engineer, the client
person who ran the system, whoever answers when a job fails. They go into the
table with what they can answer, under the same rule as everyone else in it: names
and roles, nothing more.

## Rules found only in code

The ordinary guide states that a rule exists only in code and stops there. In a
takeover that is not enough, because the code is often the only record left and
the reader will be asked about it in the first week. So list them: hardcoded
dates, ids, account or status filters, thresholds and special cases, on the first
task's path and in the hotspots. Write each as "inferred from code: `<path>:<line>`
— <what it does>; intended rule not documented", and put it both in the gaps and
in the questions for the handover sessions.

The label carries the whole point. A rule marked inferred is a question; the same
sentence without the label is a business rule the reader will defend in review.
Never present one as what the business intended, and never fix one in the guide.

## The questions to take to the handover

Everything the survey could not settle becomes one list for the sessions with
whoever is left, ordered by what the first task needs and then by risk: jobs with
no declared owner, schedules outside the repositories, hotspots with no current
owner, rules inferred from code, and the "no reference found" candidates nearest
the first task. A handover session is short, and the list decides what gets asked
before the people who could answer are gone.
