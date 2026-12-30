# claude-home

The `/team` set: files that live in the user's Claude Code folder (`~/.claude`), kept here so they
are under version control. The folders mirror `~/.claude`.

| Path | What it is |
|---|---|
| `commands/team.md` | `/team`: convenes an agent team (teammates, not subagents) |
| `agents/team-*.md` | the teammates: advocate, architect, security, skeptic and verifier (read-only), and builder, the only one that edits files |
| `skills/team-live/` | the team-live mod: writes what each teammate is doing to `~/.claude/team-live/` for the Huddle office view |
| `scripts/team-vault.ps1` | writes one `/team` discussion into the Obsidian vault (note and canvas) |

Change the files here, then copy them into place:

```powershell
pwsh -NoProfile -File scripts/install-claude-home.ps1 -DryRun   # what would change
pwsh -NoProfile -File scripts/install-claude-home.ps1
```

The install script only adds or overwrites these files. It deletes nothing and does not touch
`~/.claude/settings.json`. Agent teams also need two settings there, under `env`:
`CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1` and `CLAUDE_CODE_ENABLE_TODO_TOOLS=1`.
