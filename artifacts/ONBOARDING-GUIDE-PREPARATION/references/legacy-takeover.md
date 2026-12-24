# Taking over a legacy system

Read this when the questionnaire says the reader is taking over a system rather
than joining a team that runs it: the people who built it have left, are leaving,
or were another vendor. The rest of the skill still applies. What changes is the
order of the survey, how "who to ask" is read, and four additions to the
knowledge base, gathered in its first section, "Taking over" (see [the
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
`schedule` (`schedule_interval` or `timetable` before Airflow 2.4), Kubernetes `CronJob` manifests, systemd timers, scheduler exports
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
first: they are hard to read and they keep needing changes. Count how often each
file changed in a window, here twelve months because legacy systems change slowly
(who to ask uses the same window in a takeover), and rank by that count times the file's length in lines:

```bash
cd "$(git rev-parse --show-toplevel)"   # log prints paths from the root
ref=origin/main                          # origin/<default>, see the survey
skip=$(git show "$ref:./.git-blame-ignore-revs" 2>/dev/null | grep -oE '^[0-9a-f]{40}' | tr '\n' ' ')
git -c core.quotePath=false log "$ref" --no-merges --since='12 months ago' --name-status -M --format='@%H' \
    -- . ':!*.lock' ':!*package-lock.json' ':!*pnpm-lock.yaml' ':!*go.sum' ':!*CHANGELOG*' \
  | awk -F'\t' -v skip="$skip" '
      FILENAME != "-" { text[$0] = 1; next }        # text files at $ref
      BEGIN { n = split(skip, s, " "); for (i = 1; i <= n; i++) ig[s[i]] = 1 }
      /^@/ { c = substr($0, 2); next }
      NF < 2 { next }
      { p = $NF; if (p in now) p = now[p]           # newest first: the path as it is now
        if ($1 ~ /^R/) now[$2] = p                  # older changes count under the new path
        if (!(c in ig)) cnt[p]++ }
      END { for (p in cnt) if (p in text) print cnt[p] "\t" p }' \
      <(git -c core.quotePath=false grep -I --name-only -e '' "$ref" | sed "s|^$ref:||") - \
  | sort -rn | head -200 \
  | while IFS="$(printf '\t')" read -r n f; do
      l=$(git show "$ref:./$f" | wc -l)
      printf '%s\t%s\t%s\t%s\n' "$((n * l))" "$n" "$l" "$f"
    done \
  | sort -rn | head -20
```

The columns are the score, the change count, the lines and the path. Only text
files that exist at `$ref` are ranked: `git grep -I` leaves out binaries, whose
newline bytes would otherwise count as lines, and files deleted since drop out.
A moved or renamed file keeps its history (`-M`), its earlier changes counted
under its current path. Only the 200 most-changed files are sized, which keeps the
command fast on a large repository: a file that rarely changes is not a hotspot
however long it is. Lockfiles and changelogs are left out by the pathspecs at the
end; add the project's generated paths the same way (`':!dist/*'`). Commits listed
in `.git-blame-ignore-revs` at `$ref` are not counted; add the full 40-character
hashes of other mass changes, such as a reformat or a move found while building
[who to ask](who-to-ask.md), to `skip`, and name them in the guide. A short hash
matches nothing and leaves the commit counted; a skipped move still carries the
history over. `core.quotePath=false` keeps non-ASCII file names unquoted, so they
are sized rather than dropped, and the `./` in `"$ref:./<path>"` keeps Git Bash on
Windows from rewriting a path that starts with a dot.

`git grep -I` also treats UTF-16 files as binary, and SQL Server scripts are often
saved that way. List the source files the filter left out, and name them in the
guide as not ranked, with their change count from `git log "$ref" --oneline
--since='12 months ago' -- <path> | wc -l`:

```bash
git -c core.quotePath=false ls-tree -r --name-only "$ref" \
  | grep -iE '\.(sql|ps1|psm1|rc|cs|vb|bat|cmd|xml|txt|csv)$' \
  | grep -vxF -f <(git -c core.quotePath=false grep -I --name-only -e '' "$ref" | sed "s|^$ref:||")
```

Report the top ten or so as hotspots, with the score, both numbers and the window.
A hotspot is a place to read first and to ask about, not a verdict on the code.
With no history in the window, say so; a quiet legacy system has no hotspots to
rank, and the traced path is then the only guide to where the first change lands.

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

Build [who to ask about what](who-to-ask.md) as usual, but over the same twelve
months as the hotspots (`--since='12 months ago'` in its commands) and say so above
its table: with the six-month default, a module last changed eight months ago by
someone still on the project would read as unheld while ranking as a hotspot.
Then mark the modules no one holds: no author in the window, or every recent author someone the lead says has
left; and no specific `CODEOWNERS` entry naming someone still on the project. A
module whose only owner in `CODEOWNERS` has left is unheld too, and its row in who
to ask says so rather than putting that owner first. For each, give the last change and
who made it, and write "no current owner known". These go to the lead as open
questions ("who takes `<module>`?"), ordered by how close each is to the reader's
first task and to the hotspots.

Ask the lead also for handover contacts: the previous vendor's engineer, the client
person who ran the system, whoever answers when a job fails. They go into this
reader's start, with their role and what they can answer, not into the knowledge
base: they are usually not in the repository's history, and the knowledge base
names only people the history already shows (see [Where the guide
goes](../SKILL.md#where-the-guide-goes)). One who does appear in the history goes
into the table like anyone else.

## Rules found only in code

The ordinary guide labels a rule found only in code and stops there. In a
takeover that is not enough, because the code is often the only record left and
the reader will be asked about it in the first week. So list them: hardcoded
dates, ids, account or status filters, thresholds and special cases. Write each
as "inferred from code: `<path>:<line>` — <what it does>; intended rule not
documented", the label the knowledge base uses for any rule found only in code. Those in the hotspots are the same for every newcomer and go into the
knowledge base, in its gaps and its "Taking over" section. Those on this reader's
first-task path, outside the hotspots, go into the reader's start: the knowledge
base does not change with the reader, and the next newcomer would read one
person's selection as the system's full list. Both go into the questions for the
handover sessions.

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
