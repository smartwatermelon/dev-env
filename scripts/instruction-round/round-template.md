<!-- instruction-round:v1 -->
# Instruction round {{MONTH}}

A scheduled workflow opened this issue. A person starts a session to do the round: no Claude runs in CI.
Why: model releases keep changing what the agent stack needs (#279).

## Scope

Everything that tells an agent what to do or stops it.

- `~/.claude/CLAUDE.md` and the `~/.claude/docs/*.md` it points to
- project `CLAUDE.md` files in fleet repos
- hooks: claude-config PreToolUse and SessionStart, git hooks in dotfiles, `.project-hooks/`
- skills, agents, output styles, plugins
- permission rules, auto-mode overlays and the sandbox block (`machine-settings/`)
- memory notes that act as rules (`feedback_*`)
- the Claude desktop instructions (one instruction set with Claude Code, claude-config#518)

## Each round

1. Read the vendor guidance for the current model: release notes and prompting docs.
2. For each item, ask three questions. Is it still needed? Does another layer already do it (a hook, the sandbox, a GitHub ruleset)? Does newer guidance contradict it?
3. Remove or merge what is redundant. Prefer environment-level controls over prose.
4. Record what changed and why in one PR per repo.

## Checklist

- [ ] Vendor guidance for the current model read
- [ ] Every scope item reviewed
- [ ] Redundant items removed or merged
- [ ] One PR per repo opened, each linked here
- [ ] Anything kept on purpose has its reason written down
- [ ] This issue closed

Advances #279
