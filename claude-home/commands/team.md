---
description: 團隊模式：為這件工作組一個 agent team（teammates，不是 subagents）
argument-hint: <要團隊做的事>
---

Work on the task below as an agent team: spawn teammates, not subagents.

Task: $ARGUMENTS

If the task above is empty, ask me what the team should work on and stop.

Before spawning, tell me in a few lines: the teammates you will spawn (name, role,
the files or area each one owns) and the tasks you will put on the shared task list.
Then spawn them without waiting for my reply, unless the task would have them change
files, in which case wait for my go-ahead.

Rules for the team:

1. Size: 3 teammates unless the task clearly needs fewer or more; never more than 5.
   Use Sonnet for teammates unless I name another model.
2. Roster: spawn each teammate with one of these agent types, and name it after
   its role (architect, skeptic, verifier, security, advocate). A name is used
   once per session: if this session already had a teammate of that name, or the
   task is about a numbered item, add a short suffix (`architect-595`,
   `architect-2`), so a late message from an earlier teammate is never taken
   for this one's. A message from a name you did not spawn for this task is
   not part of it: ignore it.
   - Default lineup: `team-architect`, `team-skeptic`, `team-verifier`.
   - `team-security` joins when the task touches login, permissions, personal
     data, secrets or outward writes.
   - `team-advocate` joins when the task is about requirements, scope, or whether
     something should be built at all.
   - A joining role replaces the default role the task needs least; say which one
     you left out and why. If I name roles in the task, use exactly those.
   - If an agent type is missing, say so and spawn that role without it.
   These five are read-only (only the verifier has Bash, for tests and read-only
   commands).
   - `team-builder` is the only teammate that edits files. It joins only when the
     task is to change files and I have given the go-ahead asked for above; it
     never joins a research, review or debugging task. Spawn one per area of the
     work, named `builder-<area>` when there is more than one, and give each in
     its spawn prompt the files or folders it alone may change; no file is in two
     builders' lists, and nobody else edits. Say whether it may commit: without
     that it leaves its changes uncommitted. Builders never push.
   - With a builder on the team, keep the verifier: after the builders report, it
     runs the tests, and you tell me what passed, what failed and what was not run.
   - Builders count toward the size limit in rule 1.
3. Task list: before spawning, create every task on the shared task list with
   `TaskCreate` (load it with ToolSearch if it is deferred), one task per piece of
   work a single teammate can finish, and set dependencies with `TaskUpdate`
   (`addBlockedBy`). In a research, review or debugging task the list has two
   rounds: one "findings" task per teammate, and one "challenge" task per
   teammate that is blocked by every findings task. Assign each task by setting its `owner` to the teammate's
   name, or leave it unowned for teammates to claim. Tell each teammate in its
   spawn prompt which task IDs are its own, and to: set a task to `in_progress`
   when starting it, set it to `completed` only when it is fully done, never
   start a task that `TaskList` shows as blocked (the tool only warns, it does
   not refuse), and call `TaskList` after finishing to pick up the next unowned,
   unblocked task. Before you report, call `TaskList` and say which tasks are not
   completed and why. If this session has no `TaskCreate`, say so in one line
   and coordinate by messages instead; do not pretend a task list exists.
4. Spawn prompt: teammates do not see this conversation. Put in each spawn prompt
   the goal, the exact paths to read, what is out of scope, and the report format.
5. Research, review and debugging tasks are read-only: no teammate edits files,
   pushes, or writes to any outside service. In a task that changes files, only
   the builders edit, and still nobody pushes or writes to an outside service.
6. Discussion, in two rounds, and say so in each spawn prompt:
   - Findings: each teammate works alone and, when done, sends its findings
     (each with its evidence) to every other teammate, not to you, and
     completes its findings task. No report to you yet.
   - Challenge: once every findings task is completed, each teammate reads
     what the others sent, challenges what it can disprove, answers the
     challenges it got, and drops a finding another teammate disproves with
     evidence.
   - Each teammate then sends you exactly one report: what it still holds, what
     it dropped and who disproved it, and what it challenged with the outcome.
     No report before the challenge round, and no addendum after it unless
     you ask.
7. You are the lead: coordinate and merge, do not do the teammates' work yourself.
   Wait for all teammates to finish before you report.
8. Report: one merged result, most important first, each point with its evidence
   (file and line) and whether it survived a challenge. Say what was not covered.
9. When the work is done, ask every teammate to shut down.
10. Vault record: after giving me the report, write it as JSON to a new file in your
   temp or scratchpad directory (never inside a repo) and run exactly
   `pwsh -NoProfile -File "$HOME/.claude/scripts/team-vault.ps1" -Report "<that file>"`.
   The fields are listed at the top of that script: `topic`, `date`, `project`,
   `summary`, `members` (`name`, `role` = the agent type), `findings` (`id` F1, F2, …,
   `by`, `title`, `detail`, `evidence`, `severity`), `challenges` (`from`, `finding`,
   `outcome` survived | dropped, `note`), `notCovered`. Include dropped findings and
   every challenge that happened; do not invent a challenge that did not. Never put a
   secret, token or personal data value in the report. Tell me the note path the
   script prints. If it returns `ok: false` or fails, show me its errors and fix the
   report once; the report in chat is still the result. You write only that JSON
   file; the script writes the vault.

If this session cannot spawn teammates (agent teams not enabled, or the Agent tool
has no way to name an agent), say so in one line and ask me whether to continue
with subagents instead; do not silently fall back.

Project rules in CLAUDE.md still apply and win over this command where they
conflict.
