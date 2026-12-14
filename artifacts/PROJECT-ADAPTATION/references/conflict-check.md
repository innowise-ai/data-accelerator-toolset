# Checking installed skills for conflicts

The optional step in SKILL.md, in detail. The boundaries stated there hold
throughout: run only on request, never edit text outside the project context
section, and treat a catalog conflict as a report, not a fix.

## Find the candidate pairs

Comparing skills that share a topic is not enough. The instruction to keep
personal rows out of an agent's context lives in a security skill, and the
instruction to sample ten rows after a build lives in a dbt skill; the two share
no topic, and they still conflict on every customer model.

Index the instructions by the action they govern instead. For each installed
skill, note the actions it directs, with file and line: committing, querying real
data, rebuilding or rerunning, adding or naming a test, naming a result, choosing
a threshold, writing a file, asking the user before acting. Then compare the
instructions that govern the same action. Also read these pairs in full, since
they are where conflicts cluster:

- skills that link to each other, or share a topic;
- skills whose descriptions claim the same situation. Two skills that both claim
  "the build is green but the data is wrong" may permit two different actions,
  such as investigate read-only or rebuild now.

Read the project's agent rules files (`CLAUDE.md`, `AGENTS.md` and the like) as
input too. A skill that disagrees with one of them is a project conflict, and the
existing project rule wins, as it does for every binding.

## What is not a conflict

Read both passages in context before listing anything. Most apparent conflicts
are not real, and a list padded with them hides the real ones:

- **Scoped rules.** One applies in development and the other in production, or one
  to a failed build and the other to wrong output. Each holds in its own scope.
- **Specific over silent.** One skill says more where the other says nothing.
- **Overlap.** Two skills repeat the same advice, or cover one topic at different
  depth. List overlaps separately, one line each, and change nothing.

The test: name a concrete situation in this repository in which an agent that
follows both skills cannot satisfy both. If you cannot name one, drop the item.

## Classify

Ask whether a careful reader of both texts, knowing every fact about this
repository, could tell which instruction applies.

- **Yes: project conflict.** The texts state or imply the condition, and the
  missing piece is a fact. A build-verification skill samples rows, a security
  skill keeps personal rows out of agent context, and which models hold personal
  data is known only here. Record the fact.
- **No: catalog conflict.** The texts give two answers whatever the facts are: two
  words for the same result, two thresholds for one decision, an unconditional
  commit after each step against an unconditional "leave uncommitted". Every
  project that installs both has it, so only a change to the catalog fixes it.
- **Both.** The texts lack a precedence rule, and this repository also holds the
  fact that settles its own case. A testing skill requires `not_null` on every
  foreign key while a descriptions skill documents what a null means, and here
  `orders.customer_id` is null for guest checkouts by a documented business rule.
  Report the missing precedence as a catalog conflict, and record the nullable key
  as a project fact.

Before calling anything a catalog conflict, check that both lines came from the
install. Lines inside the project adaptation markers are the project's own. For
the rest, compare the installed file with the catalog: if its hash matches the
one `.accelerator/registry.json` recorded, every line came from the install;
otherwise read the artifact's catalog text at the installed `toolset_ref` and
compare line by line. A line the catalog text lacks was added by hand; it is the
project's own, and a project conflict at most. Version control history does not
settle this: an install and a hand edit committed together look alike, and an
untracked copy has no history. If the catalog text cannot be read, say in the
report that the line's origin is unconfirmed.

## Record a project resolution

Write the entry in the project context section of the skill whose instruction
changes here, usually the one whose generic rule gives the wrong answer in this
repository. Write it in both skills when the agent may load either one alone and
act on it. Write only to selected targets, never to this adaptation skill: the
check reads earlier installs too, and writing an entry would turn one of them into
a locally edited copy that no longer receives catalog updates, which the user did
not choose. When the skill that should hold the entry is not selected, ask the
user in the preview to add it to the scope. In automatic mode, do not widen the
scope: list the conflict under **Open** with the skill that needs adding.

Each entry states the fact, its consequence for the skill's instruction, the
other skill's name and the source, as in the example in SKILL.md.

Write the fact, not an override such as "ignore the not_null rule". A fact stays
true when the catalog wording changes; a bare override outlives the reason for it
and contradicts the next version of the skill.

## Report a catalog conflict

```text
Catalog conflict: <short name>
- <skill-a> <installed version>, SKILL.md:<line>: "<quoted instruction>"
- <skill-b> <installed version>, SKILL.md:<line>: "<quoted instruction>"
Situation: <when both apply>
Effect: <what the agent does wrong whichever it follows>
Suggested owner: <the skill that should own the rule, if the texts suggest one>
```

Take the versions from `.accelerator/registry.json`; the maintainers need them to
tell whether a newer version already fixed the conflict. Then offer to send each
report through the installer's `accelerator-feedback` skill, which prepares a
pre-filled issue and sends nothing itself. If that skill is not installed, give
the user the report text to file. File nothing without the user, and leave both
skill files unchanged whatever they decide.

In interactive mode, show catalog conflicts in the preview as report-only items,
so the user sees them beside the proposed edits and can tell the two apart.

## Summary in automatic mode

```text
Resolved
- <conflict>: <skill-a>:<line> vs <skill-b>:<line>
  Chose: <the resulting behaviour>. Why: <the repository fact and its source>.
  Written to: <installed SKILL.md path>, project context section.

Open (no evidence in the repository either way, or the skill that should hold
the entry is not selected)
- <conflict>: <both lines>, <what would decide it, or the skill to add to the scope>

Catalog conflicts (reported, not edited)
- <conflict>: <both lines>; feedback offered
```

Every written resolution appears under **Resolved** with its location, so a
reviewer can find it in the diff and undo a choice they disagree with.
