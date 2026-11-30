# Three streams: runners, Claude Code doctor, macOS audit

Date: 2026-11-30. Status: DRAFT for Andrew's approval. Nothing here has changed a
machine or a repo. Sources: three read-only discovery agents run today, plus the
specs, plans and ledger they cite. A claim marked (unverified) was not checked live.

## Team rules (all streams)

| Model | Used for |
| --- | --- |
| Fable (this session) | Coordination, briefs, checking agent claims against live state, CI polling, talking to Andrew |
| Opus | Design specs, supervisor and watchdog logic, safety review, cross-machine synthesis |
| Sonnet | Implementation from a written plan, workflow edits, tests, runbooks, collectors |
| Haiku | Fixed-schema extraction and fleet sweeps, with the exact files named and tests/fixtures forbidden |

- One bounded task per agent, one worktree and one PR each, about 40 tool calls.
- Agents stop when the PR is open. The main thread polls CI.
- Every read-only brief carries the explicit "do not Edit/Write/commit/push" wording.
- An agent that meets a denial stops and reports it. Nobody routes around a block.
- No brief settles an open policy question. Open questions come to Andrew, one at a time.
- Every Haiku result is diff-checked or spot-checked against the raw input before it is used.

---

## Stream 1: runners on MIMOLETTE

### Where it stands

- Two pools exist and run: NOS Linux (Apple `container` VMs) and smartwatermelon
  macOS (Tart VMs). One Cloudflare Worker watches both.
- Rollout part 2, Tasks 1-6, merged 2026-11-23. Work stopped at "ANDREW'S BATCH"
  (create the `swm-runner-watchdog` App, Worker secrets, deploy, drills F and G).
  The drill PR dotfiles#517 has not changed since 2026-11-24, so the batch looks
  not run (unverified: the org variable returns 403 to the agent token).
- "All" is not reachable under settled decisions: fork PRs (D1), Dependabot runs
  (D2), deploys/releases/monitors (D3) and client sites (D8) stay hosted. The plan
  delivers "most". These decisions are not reopened here.

### Gaps against today's three requirements

| Requirement | Gap |
| --- | --- |
| Most jobs on MIMOLETTE | Tasks 7-10 (three macOS pilots), then parts 3-6 (semgrep `runner` input, NOS class-1 jobs, new `SWM_RUNNER` Linux pool, templates). All sequential behind the batch. |
| Linux pool can move to another machine | No design exists. Six host seams in `scripts/nos-runner`: VM driver (`container`), service manager (launchd), firewall (pf), secret store (Keychain), CPU architecture (image downloads arm64 only), subnet constants and bash 3.2 paths. |
| Alert only when auto-recovery fails | The macOS supervisor alerts on the FIRST failed pass (`pf`, `disk`, `build`, `tart-hung`). Informational pushes (`online`, `recovered`, `held`, `ok`) go out at normal priority. One outage can push twice (watchdog `down` plus supervisor failover). |
| Controller recovers by itself | Open holes: dev-env#314 part 2 (idle rotation can stop the only ready NOS peer), #312 (macOS shutdown 330 s > 300 s), #297 (stuck slot, cause unknown), stuck update plus idle-max (15-minute gap, untested). Host down: failover to hosted only. |

### Flow

```
1A drill isolation (#314 part 1) ──> ANDREW'S BATCH ──> Task 7 ──> Tasks 8, 9, 10 ──> parts 3 ─> 4 ─> 5 ─> 6
1B alert policy ────────────────────────────────────────────┐ (independent; merges any time)
1C recovery holes (#314 part 2, #312) ──────────────────────┤
1D portability spec ────────────────────────────> feeds part 5 (the second Linux pool)
```

| Step | What | Who | Needs Andrew |
| --- | --- | --- | --- |
| 1A | Give the drill PR a mode selector so F and G run one job each (#314 part 1). Update the batch steps to match. | Sonnet | No |
| Batch | The existing batch, about 90 minutes, mostly waiting. | Andrew | Yes |
| Task 7 | Read batch evidence; fix the lost-run predicate if the fixture guess was wrong. | Opus | Maybe one redeploy |
| Tasks 8-10 | Switch dotfiles `bash-tests`, homebrew-tap `test-casks`, mac-server-setup `bats`. Measure `test-casks` duration against `HUNG_TICKS` first. | Sonnet, one each | No |
| 1B | One-page alert policy, then three PRs (Worker, NOS supervisor, macOS supervisor). | Opus spec, Sonnet builds | Decision Q1 |
| 1C | #314 part 2 (confirm the replacement online before rotating). #312 (shutdown window). | Opus; Sonnet | No |
| 1D | Spec: host-neutral Linux pool. Driver interface for the six seams, amd64 image variant, what the NUC must have. No code. | Opus | NUC RAM and disk type |
| Parts 3-6 | As in the part 1 plan table. Opus writes each part plan when its turn comes; Sonnet implements; Haiku does caller-file sweeps. | mixed | Per part |

Proposal for 1D: build the seams when part 5 adds the `SWM_RUNNER` Linux pool. A
second Linux pool already forces the supervisor to take its pool from config, so
that is the cheapest moment to also take its host from config. The NUC move then
becomes a config change plus an install, not a rewrite.

### Open decision

Q1. Is a failover to GitHub-hosted runners "recovery worked" or "recovery failed"?
Jobs keep running, but on hosted minutes. Recommended: a failover is silent
(logged, low-priority ntfy with no sound). Andrew is alerted when the failover
itself fails, or when a pool has stayed on hosted for more than a set time (say
2 hours). `recovered` is sent only after an alert he received.

---

## Stream 2: Claude Code doctor and one permission picture

### What exists today (ASIAGO, measured 2026-11-30)

| Layer | Where | Size |
| --- | --- | --- |
| Instructions | `~/.claude/CLAUDE.md`, 11 docs, project CLAUDE.md | 17 KB + 118 KB + 7.7 KB |
| Machine settings | built from claude-config `machine-settings/` | 15 deny, 12 ask, sandbox block, 11 hooks, 15 denied connectors |
| User settings | built from claude-config `user-settings/` | 1 allow; autoMode: 14 allow, 2 soft_deny, 26 environment lines |
| Project local settings | `.claude/settings.local.json`, by hand | dev-env 97 allow, claude-config 7, claude-wrapper 4, github-workflows 2 |
| Managed settings | `/Library/Application Support/ClaudeCode/` | absent |
| Hooks | `hook-block-all.sh` and 10 more; 5 git hooks | 42 scripts behind them |
| Plugins, MCP | 6 plugins, claude.ai connectors, context7 | homekit server fails to start |
| Wrappers | claude-wrapper, `gh` and `git` shell functions | not inspected yet |

- No tool prints the merged effective state. The docs confirm Claude Code has no
  such command; `/permissions` shows rules by file and `/status` lists files.
- No doctor exists in any repo.
- Churn: 31 commits to the settings sources in 17 days, most of them widening.
  Five clear reversals (EnterWorktree three times, arich-mac `defaultMode`, where
  shared rules live).
- The classifier is a small part: 45 denials in six weeks. The 10-27 inventory
  found hooks (220) and sandbox network (307) were the bulk.
- Seven follow-up items of the 10-27 permission policy have unknown state.

Documented facts that shape the design: deny beats ask beats allow across ALL
scopes (a local allow never outranks an ask elsewhere). In auto mode an allow rule
skips the classifier, with listed exceptions. A PreToolUse hook that blocks runs
before any rule. Only managed settings can stop repo and user files from loosening
the sandbox, and `/permissions` cannot write to them.

### Flow

```
2A collector ──> 2B run on each machine ──> 2C capability map ──┐
2D friction ledger (logs since 11-01) ──────────────────────────┼──> 2E policy page (Andrew decides) ──> 2F doctor ──> 2G cleanup PRs
2H Linux container feasibility report (independent)
```

| Step | What | Who | Needs Andrew |
| --- | --- | --- | --- |
| 2A | Read-only collector script in claude-config: every settings file at every scope, hooks (plugin hooks included), plugins, MCP servers at every scope, wrappers, git hooks, instruction files, versions. Output: one JSON file per machine. Tests with stubs. | Sonnet | No |
| 2B | Run it on ASIAGO, MIMOLETTE, TILSIT. | Haiku, or Andrew where access is missing | TILSIT access |
| 2C | Capability map. Rows: read files, write files, network, git push, merge, ssh, sudo, secrets, destructive commands, connectors. Columns: which layer decides, on each machine, and where that is configured. Flags: two layers deciding the same thing, rules shadowed by another scope, machine differences. | Opus | No |
| 2D | Friction ledger: join `blocked-commands.log`, `auto-denials.jsonl` and sandbox violations since 2026-11-01. Each block: layer, intended or not. Also settle the seven unknown follow-ups. | Sonnet | No |
| 2E | One policy page: each capability has exactly ONE deciding layer; the others say nothing about it. Each current block is kept (with its layer) or removed. | Opus drafts | Yes, the decisions |
| 2F | `cc-doctor`: prints effective state from the collector, compares it with the policy page and with the built files, lists conflicts and hand edits. One line at session start, full report on demand. | Opus design, Sonnet build | No |
| 2G | Cleanup PRs that make each machine match the policy: remove duplicate rules, fold the 97 hand-grown allows into built files or delete them. | Sonnet, one PR per repo | Merge gate |
| 2H | Feasibility report: Claude Code in a container on a separate Linux box. | Opus | Which box |

2H must answer: sign-in (Remote Control and claude.ai connectors need a claude.ai
login; a `setup-token` token cannot do either); where credentials sit and who can
read them; reaching the LAN and the Macs (through the `agentro` account); GitHub
App keys without a Keychain; what Mac-only work cannot move (Keychain, Tart,
Homebrew casks, iOS builds); the Linux sandbox inside a container (bubblewrap,
`enableWeakerNestedSandbox`); and whether the box can also host runners under the
"no one else's code" rule. Output: feasible or not, and a one-day spike plan.

### Open decision (asked at 2E, not now)

Q2. Should the locked rules move to managed settings? It is the one tier that
`/permissions` and repo files cannot loosen or dirty. It needs sudo to install.

---

## Stream 3: macOS settings audit (ASIAGO, MIMOLETTE, TILSIT)

### Constraint that shapes the plan

The useful reads need root or Full Disk Access: the privacy (TCC) databases, the
background-items dump, system Touch ID state. Agents have neither, `agentro` on
MIMOLETTE exposes only five gate verbs, and TILSIT has no `agentro` at all. So
agents do not collect. Andrew runs one read-only script per machine, once, and
agents read the output. Same commands everywhere, so the three results compare.

### Flow

```
3A collector script ──> 3B safety review ──> 3C Andrew runs it x3 ──> 3D extract x3 ──> 3E synthesis ──> 3F Andrew's review ──> 3G changes
```

| Step | What | Who | Needs Andrew |
| --- | --- | --- | --- |
| 3A | `mac-audit-collect.sh`: read-only, bash 3.2 clean, shellcheck clean, every command proven on ASIAGO without sudo where possible. Writes one text bundle. Each section says "not readable" instead of going empty. | Sonnet | No |
| 3B | Review that the script cannot change anything (no writes outside its output file, no `defaults write`, no `launchctl` state verbs). | Opus adversarial reviewer | No |
| 3C | Run with sudo on each machine; copy the bundle back. One command block for all three. About 10 minutes. | Andrew | Yes |
| 3D | Turn each bundle into the fixed table (item, value, source line). | Haiku x3 | No |
| 3E | Cross-machine report: each item marked expected, unknown or unwanted, with the exact change command. Per-machine roles respected (MIMOLETTE is a server). | Opus | No |
| 3F | Andrew rules on the unknown items, five at a time. | Andrew | Yes |
| 3G | Changes, as one command block per machine. Most need sudo or System Settings. | Andrew, agent-prepared | Yes |

### What the collector reads

1. Permissions: user and system TCC databases (Full Disk Access, Accessibility,
   Screen Recording, Automation, Input Monitoring, Developer Tools, Local Network,
   removable volumes), `sudoers` and `sudoers.d`, admin group members, ssh
   `authorized_keys`, sshd drop-ins.
2. Launch at login or boot: `sfltool dumpbtm`, the three LaunchAgents/LaunchDaemons
   directories with each program path and code signature, `launchctl
   print-disabled`, login items, cron, system extensions, configuration profiles.
3. Security settings: SIP, Gatekeeper, FileVault, firewall and stealth mode,
   automatic updates, screen-lock delay, automatic login, guest account, sharing
   services (ssh, Screen Sharing, File Sharing, Remote Management, AirPlay
   Receiver), listening ports, Touch ID (enrolled, unlock, `pam_tid` for sudo in
   `/etc/pam.d/sudo_local`), Apple Watch unlock. The exact key for Watch unlock is
   not yet verified; 3A must prove it on ASIAGO or mark it "check in System
   Settings".

Standing limit: the `/bin/bash` Full Disk Access grant on MIMOLETTE is listed, never
proposed for removal.

---

## Order and cost

Start now, in parallel, with no input from Andrew: 1A, 1B spec, 1D spec, 2A, 2D, 3A.
Six agents (2 Opus, 4 Sonnet). First results in about 30 minutes; six PRs or
reports by early afternoon.

Andrew's hands today, in one sitting when the first wave lands: the runner batch
(90 minutes, mostly waiting) and the audit script on three machines (10 minutes).
