# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Purpose

This repo is the **dev-env infrastructure repository** — it contains documentation, design plans, templates, and hook extensions for Andrew's Claude Code development environment. It is not an application codebase and there is no build step, but it is not command-free either:

- **Tests**: `bash scripts/org-migration/tests/run-tests.sh` runs the hermetic stub-`gh` suite for the org-migration tooling. Run it after any change under `scripts/org-migration/`. `bash scripts/dependabot-digest/tests/run-tests.sh` covers the Dependabot digest classifier and renderer; run it after any change under `scripts/dependabot-digest/`. `bash scripts/site-monitor/tests/run-tests.sh` covers the production-site monitor's alert transitions; run it after any change under `scripts/site-monitor/`. `bash scripts/nos-runner/tests/run-tests.sh` covers the NOS self-hosted runner supervisor, installer and pf guard; run it after any change under `scripts/nos-runner/`. `bash scripts/agent-ro/tests/run-tests.sh` covers the agent read-only ssh account (gate, sweep, installer); run it after any change under `scripts/agent-ro/`. `bash scripts/mac-audit/tests/run-tests.sh` covers the read-only Mac settings audit collector (stub PATH, section headers, NOT READABLE behaviour, forbidden-verb grep); run it after any change under `scripts/mac-audit/`. `bash scripts/swm-macos-runner/tests/run-tests.sh` covers the smartwatermelon macOS runner's fork-guard hook; run it after any change under `scripts/swm-macos-runner/`. `bash scripts/ntfy-desktop/tests/run-tests.sh` covers the desktop ntfy subscriber and its installer (stub curl, osascript and launchctl; message parsing, dedupe, quoting, topic secrecy); run it after any change under `scripts/ntfy-desktop/`. `npm --prefix workers/nos-runner-watchdog test` covers the runner watchdog Worker; run it after any change under `workers/nos-runner-watchdog/`.
- **Instruction round test**: `bash scripts/instruction-round/tests/run-tests.sh` runs the stub-`gh` suite for the monthly round issue. Run it after any change under `scripts/instruction-round/`.
- **Lint**: `shellcheck -S info <script>` applies to every shell script in the repo, and must be clean with no `# shellcheck disable` directives.

## Repository Structure

- `docs/` — Design documents, workflow deep dives, and research notes
  - `docs/STATUS.md` — Point-in-time project status: what's done, what's next, what's deferred by decision. Start here.
  - `docs/plans/` — Implementation plans (e.g., infrastructure consolidation)
  - `docs/WORKFLOW-DEEP-DIVE.md` — Comprehensive reference for all enforcement layers (hooks, wrappers, CI/CD)
  - `docs/local-code-review-options.md` — Research on local review tooling (Semgrep, Sentry/Seer, adversarial reviewer enhancements)
  - `docs/runbooks/` — Step-by-step manual procedures (UI actions the agent cannot perform)
  - `docs/token-rotation.md` — Retired 2026-10-12: no repo runs Claude in CI and `CLAUDE_CODE_OAUTH_TOKEN` is deleted; never contains a token
  - `docs/runbooks/dependabot-merge-app.md` — The write App (`dependabot-merge-swm`) the github-workflows Dependabot gate merges with from v3.1, so `main` CI runs after a gate merge; its permissions, org secrets, and why it is separate from the read-only Apps
  - `docs/runbooks/mac-audit.md` — How to run the settings audit collector, the bundle format, what each probe reads and which are unverified
  - `docs/runbooks/agent-ro.md` — The read-only ssh account for agents: key per source machine, install on the target, the `*-ro` ssh alias, known gaps, undo
  - `docs/runbooks/ntfy-desktop.md` — Install, test and remove the desktop ntfy subscriber on ASIAGO and MIMOLETTE; where the topic file lives and the System Settings step for alerts
  - `docs/runbooks/new-repo.md` — Start a new repo: create it on GitHub with `new-repo.sh`, clone, branch, first PR; why `git init` then "link to GitHub" fails under the global hooks
  - `docs/runbooks/fleet-probe-token-scopes.md` — The two fine-grained-PAT properties a fleet probe needs (`Administration: Read-only` + All-repositories), and why an under-scoped token returns wrong numbers instead of errors
- `scripts/org-migration/` — Snapshot/transfer/verify tooling for the 2026-09 org migration; tests in `scripts/org-migration/tests/run-tests.sh`
- `scripts/dependabot-digest/` — Collects open Dependabot PRs across all three owners and upserts one digest issue describing the queue, plus each repo's standards-check warnings, default-branch protection, CodeQL default setup, Dependabot security alerts and security updates (`standards.sh`); leads with the PRs the auto-merge gate did not merge and pushes them to ntfy (`NTFY_TOPIC`, shared with the site monitor); run by `.github/workflows/dependabot-digest.yml`. Credentials (a GitHub App) are installed by hand: see `docs/runbooks/dependabot-digest-credentials.md`. Its "Workflow standard" section flags every live repo that lacks the standard caller workflows or `dependabot.yml` (`workflow-standard.json`) and is not listed in `workflow-exceptions.tsv`; how to add an exception: the runbook's "Workflow standard" section. For a repository in `release-freeze.tsv`, a green PR held by a release freeze marker is reported as paused, not as a broken caller: the runbook's "Release freeze" section
- `scripts/site-monitor/` — Every 15 minutes, checks each production Netlify site in `sites.json` and its latest `site-check` run; keeps one `site-down` issue and pushes ntfy.sh alerts. Run by `.github/workflows/site-monitor.yml`, which a launchd job on MIMOLETTE starts through `dispatch-monitor.sh` because GitHub's cron never fired. The `NTFY_TOPIC` secret and the dispatch token are installed by hand: see `docs/runbooks/site-monitor-ntfy.md`
- `scripts/nos-runner/` — Supervisor, installer, updater and pf guard for the self-hosted runner on MIMOLETTE: one Apple container VM per private nightowlstudiollc CI job, selected by the `NOS_RUNNER` org variable. Tests in `scripts/nos-runner/tests/run-tests.sh`. Credentials and the first install are by hand: see `docs/runbooks/nos-runner.md`
- `scripts/agent-ro/` — Installer, root gate and ACL sweep for `agentro`, a separate ssh account agents use instead of Andrew's admin login: it reads his home and queries his services but cannot change anything. Run by hand with sudo on each target: see `docs/runbooks/agent-ro.md`
- `scripts/mac-audit/` — Read-only settings collector run by hand with sudo on each Mac (ASIAGO, MIMOLETTE, TILSIT): one plain-text bundle per machine for agents to compare. Changes nothing. See `docs/runbooks/mac-audit.md`
- `scripts/swm-macos-runner/` — Tooling for the smartwatermelon macOS CI runner on MIMOLETTE (one Tart VM per job); the supervisor, image build, guest scripts (fork-guard hook), installer and LaunchAgent, with tests in `scripts/swm-macos-runner/tests/run-tests.sh`. Credentials and the first install are by hand: see `docs/runbooks/swm-macos-runner.md`
- `scripts/ntfy-desktop/` — A LaunchAgent that keeps one stream open to the ntfy topic and shows each push on the Mac's screen: pages (priority 4 and up) as a sound plus an alert that stays until dismissed, quiet notices as a silent banner. For ASIAGO and MIMOLETTE only, not TILSIT (owner's decision, dev-env#352). Installer and tests in the directory; install by hand: see `docs/runbooks/ntfy-desktop.md`
- `scripts/instruction-round/`: Opens one issue a month for the instruction round, which re-evaluates agent instructions, hooks, skills and rules (dev-env#279). If a round is still open, it comments there instead. Run by `.github/workflows/instruction-round.yml` with the default `GITHUB_TOKEN`. Start an extra round with the dispatch button. A person runs the round, and no Claude runs in CI. Tests in `scripts/instruction-round/tests/run-tests.sh`
- `workers/nos-runner-watchdog/` — Cloudflare Worker that watches two runner pools, each on its own cron: NOS (every 10 minutes) moves `NOS_RUNNER` to `ubuntu-latest` when the runner is down, and the smartwatermelon macOS pool moves `SWM_MACOS_RUNNER` to `macos-latest` the same way. It re-runs stuck runs (and, for macOS, a job a runner restart stopped) and sends ntfy alerts; tests via `npm --prefix workers/nos-runner-watchdog test`. Deploy by hand through the Cloudflare API: see `docs/runbooks/nos-runner.md`
- `.project-hooks/pre-commit` and `.project-hooks/pre-push` — Project-specific git hook extensions, run by the global hooks at `~/.config/git/hooks/` when executable
- `.claude/` is ignored, as in every fleet repo (dev-env#178). The scaffold the post-checkout hook drops there (`config.sh.template`, `README.md`) comes from `smartwatermelon/dotfiles` `git/template/.claude-template/`; edit it there.

## Key Concepts

**Global infrastructure lives at `~/.claude/` and `~/.config/git/hooks/`** — this repo documents and plans changes to that infrastructure, but the live infrastructure is installed globally, not here. Changes here are design docs and templates meant to be copied/symlinked into the global locations.

**`docs/STATUS.md` is the active roadmap** — it records where the infrastructure backlog stands and what to pick up next. The design docs under `docs/superpowers/specs/` are authoritative on *what* each item is and why; `STATUS.md` is authoritative on *where things stand*.

**The March 2026 infrastructure consolidation plan** (`docs/plans/2026-03-25-infrastructure-consolidation-design.md`) is **superseded — Phases 3–5 are abandoned.** Do not resurrect its repo layout, its `ci-gate.yml`, or its step archiving `smartwatermelon/github-workflows` (now the load-bearing home of `standards-check.yml`). Its `install.sh`/`uninstall.sh` target state also contradicts `README.md:7`, which says this repo is "not a tool, framework, or installable package."

## Working in This Repo

- Documents are Markdown — no build step required
- When editing design plans, preserve the existing structure and status markers
- Hook extensions follow the contract: exit 0 = pass, exit 1 = block. They live in `.project-hooks/`, named for the hook they extend, and must be executable to run
- `config.sh.template` is a reference template — don't add project-specific values to it
