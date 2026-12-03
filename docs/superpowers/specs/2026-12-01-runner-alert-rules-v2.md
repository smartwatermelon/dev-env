# Runner alert rules, version 2

Status: rules and texts approved by Andrew on 2026-12-01, group by group
in chat. Amends `2026-11-30-runner-alert-policy.md`; where the two differ,
this file wins. The three alert PRs (#320 Worker, #321 NOS, #322 macOS)
are reworked to this table before they merge. Items under "Open
questions" and "Unverified" are not approved.

## The owner's three rules (Andrew, 2026-12-01)

1. Rare. If something alerts often, that is a sign it can be fixed.
2. Actionable. An alert says what he can do right now to fix the condition.
   An alert that only informs is not useful. The only exception is a
   "recovered" notice.
3. Understandable. No shorthand, no long strings of numbers or
   abbreviations. Shape: "X is broken; go here to investigate."

## Decisions (Andrew, 2026-12-01, one question each)

- A1. No alert at failover. A page comes only if the pool is still on the
  hosted runner after 4 hours, or if the automatic switch fails.
- A2. A supervisor pages only after 1 hour of continuous failure. The page
  names the cause in plain words and one step.
- A3. The only immediate page is "jobs are blocked": the switch to the
  hosted runner failed. It carries the fix. Every other fault, the pf guard
  and a hung VM tool included, waits the 1 hour.
- A4. The watchdog pages after 1 hour of not running (was 30 minutes).
- A5. One updater page after 24 hours without a successful update. It
  replaces the 1-hour "failed" page and the 6-hour "pending" page.
- A6. Every page carries a tap-through link (ntfy `Click`) to the runbook
  section for that fault. A test checks that each anchor exists.
- A7. Flapping: page on the third failover of one pool inside 24 hours
  ("the pool went down 3 times today; here is where to look").
- A8. The "updater settings changed; run install.sh by hand" notice goes
  away on both pools. The updater leaves a marker and the supervisor, a
  separate launchd job, reloads the updater's job. A reload that keeps
  failing falls under the supervisor's 1-hour page.
- A9. Pool names in every text: "NOS Linux runners", "SWM macOS runners",
  later "SWM Linux runners". A pool is one org plus one OS.

Applied from rule 2 and told to Andrew (he did not object; not a separate
question):

- Remove "online" (W3), "held" (W4) and the NOS supervisor's own
  "NOS_RUNNER set to ubuntu-latest" notice (N3).
- Send "recovered" only when a page was sent for that incident.

## Open questions

- One outage can send two pages: the supervisor at 1 hour and the watchdog
  at 4 hours. It follows from A1 and A2. Not yet shown to Andrew as its
  own point.
- Auto-recovery of the Apple container service (see evidence). Andrew's
  first request was auto-recovery with an alert only when recovery fails.
  Raise as its own question; do not build silently.
- A permanent fix for M-HUNG, so the SWM macOS runners never wait for a
  click on MIMOLETTE's screen (Andrew, 2026-12-01).
- L-GATEWAY (proposed 2026-12-03, not approved): the NOS Linux runners'
  VMs have no gateway and the automatic ordered rebuild gave up
  (`nos-runner.md` section 13). Proposed text: "NOS Linux runners: the job
  VMs have no network gateway on MIMOLETTE, and the automatic rebuild did
  not fix it. Jobs move to GitHub-hosted runners. Follow the runbook to
  restart both runners, Linux first." Built to page under A2 (after 1 hour
  of failure, and only after the give-up); paging at the give-up instead
  would change A2 and A3.

## Acceptance tests (replay of 2026-12-01)

- The macOS faults from 10:53 to 11:14 PST send zero pages.
- A NOS container service that does not answer sends one page at 1 hour
  that names `container system start`. The 1-hour clock must cover
  self-check failures, not only failed starts.
- Old Worker KV state (no page-sent flag) loads with defaults.

## Evidence: batch drills, 2026-12-01 (all times PST)

Worker deployed by Andrew, version d97b1d5e-27ef-4a63-b428-1a20cb853bb2,
both crons. Drill PR: smartwatermelon/dotfiles#517 (never merge).

Step E: the alert "macOS runner: drill of the watchdog alert path" arrived.
The `swm-macos:drill-result` value was never captured.

Drill F, run 46719248619:

- 10:49:45 `restart-drill` attempt 1 starts on mimolette-macos-1796149354
  (runner 227).
- 10:53:17 `launchctl kickstart -k`. Runner delete fails with HTTP 422
  (GitHub still shows the runner busy).
- 10:53 page: "3 starts failed in a row; last: runner 227 from the last
  slot is still registered". NOT EXPECTED by the plan. Backoff 600 s.
- 11:02:46 GitHub marks attempt 1 failed.
- 11:03:46 new VM gets 192.168.64.3; guard refuses it; page "pf LAN block
  not confirmed ...". NOT EXPECTED. Cause found: the Apple container
  service had not answered since 2026-11-30 10:39, so no NOS VM held
  192.168.64.0/24 and Tart got it. (Link not proven, but the fault cleared
  after the service start.) NOS_RUNNER had been on ubuntu-latest since
  then. The same service fault is in the log on 2026-11-16.
- 11:05 Andrew runs `container system start`; NOS slot 1 starts 11:05:50.
- 11:06 alert "macOS runner: down. SWM_MACOS_RUNNER set to macos-latest".
  A side effect of the long F outage, not part of drill F.
- 11:14:24 runner 229 (mimolette-macos-1796152427) registers.
- 11:16:11 attempt 2 created by `swm-runner-watchdog[bot]`; job ran on
  mimolette-macos-1796152427 (the job hard-codes `mimolette-macos`);
  success 11:41:21. Which Worker path started attempt 2 (lost-run re-run
  or the down sweep) is NOT PROVEN; Task 7 must read it.
- 11:41 alert "macOS runner recovered" from the supervisor (ran a job
  again after an alert).

Drill G:

- 11:45:15 `launchctl bootout`. No new "down" alert: the variable was
  already `macos-latest` since 11:06. So drill G did not itself exercise
  the down transition.
- 12:17 PR reopened, run 46736108433: `route-probe` requested
  `macos-latest`; GitHub never assigned a hosted runner and cancelled it
  at 12:33 ("not acquired by Runner of type hosted ... capacity
  constraints ... macOS arm64").
- 12:33 PR reopened again: `route-probe` ran on hosted runner
  "GitHub Actions 1000014357", success 12:38:56 (job 142970991807).
- 12:45 `launchctl bootstrap`; runner 231 registers 12:45:40.
- 12:56 alert "macOS runner: recovered. SWM_MACOS_RUNNER set to
  mimolette-macos." KV state just before: goods 1, misses 0, flaps 1.

Faults found by the drills:

1. A runner the supervisor cannot delete because GitHub shows it busy
   counts as a failed start and pages inside 1 minute.
2. The Tart subnet depends on which VM system starts first. When the
   Apple container service is down, Tart takes 192.168.64.0/24 and the
   macOS guard blocks every start.
3. The Apple container service stopped answering for 25 hours with no
   recovery and no page that reached a fix.
4. A hosted macOS job can wait 15 minutes and be cancelled by GitHub for
   lack of capacity. The fallback is not guaranteed.

Fix requested by Andrew during the text review (2026-12-01):

- M-HUNG (Tart waits for a permission click on MIMOLETTE's screen) needs
  a permanent fix: he is not always in front of that screen. The page
  stays until the fix exists. Approved text groups so far: watchdog
  pages, NOS supervisor pages, SWM supervisor pages. Pool names in texts:
  "NOS Linux runners", "SWM macOS runners" (his choice of short names).

## Alert inventory before this change

31 alert kinds (Worker 10, NOS supervisor 7, NOS updater 3, macOS
supervisor 8, macOS updater 3). Audit of 2026-12-01: 19 fail rule 3,
4 only inform, 8 can fire during normal self-healing. The audit's log
paths, runbook section numbers and commands are unverified.

## Final alert table

Andrew approves this table before any code changes.

**Pool names.** Every text uses two names only:

- **NOS Linux runners**: the nightowlstudiollc pool (variable `NOS_RUNNER`,
  fallback `ubuntu-latest`).
- **SWM macOS runners**: the smartwatermelon pool (variable
  `SWM_MACOS_RUNNER`, fallback `macos-latest`).

**Links.** Runbook links are
`https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/<file>#<anchor>`.
"nos" is `nos-runner.md`, "swm" is `swm-macos-runner.md`. "(new)" marks a
section listed under "Runbook sections to add".

**Counting.** One item is one alert kind. A watchdog kind sends one text
per pool: the Linux text is shown; the macOS text is the same with
"SWM macOS runners", unless both are shown.

**Two pages per outage.** One long outage can send two pages: the
supervisor's cause page at 1 hour (A2) and the watchdog's 4-hour page
(A1).

### Pages (ntfy priority 4)

Watchdog:

1. **W-BLOCKED.** At once (A3): the pool is unhealthy and the watchdog's
   own switch to the hosted runner failed.
   Link: the org's Actions variables page,
   `https://github.com/organizations/nightowlstudiollc/settings/variables/actions`
   or `.../smartwatermelon/settings/variables/actions`.
   - "NOS Linux runners are down and the switch to GitHub-hosted runners
     failed, so jobs are stuck. On the page this opens, set NOS_RUNNER to
     ubuntu-latest."
   - "SWM macOS runners are down and the switch to GitHub-hosted runners
     failed, so jobs are stuck. On the page this opens, set
     SWM_MACOS_RUNNER to macos-latest."
2. **W-LONG.** The pool is still on the hosted runner 4 hours after it
   first read it (A1). Once per incident.
   Link: nos "## 9. Logs" `#9-logs`; swm "## 7. Alerts and logs"
   `#7-alerts-and-logs`.
   "NOS Linux runners have been off for 4 hours; jobs run on GitHub-hosted
   runners. Open the runner log on MIMOLETTE to find the cause."
3. **W-FLAP.** The third switch of one pool to the hosted runner inside
   24 hours (A7). Links as W-LONG.
   "NOS Linux runners went down 3 times in 24 hours; jobs moved to
   GitHub-hosted runners each time. Open the runner log on MIMOLETTE to
   find the repeating cause."
4. **W-BLIND-KEY.** 6 skipped checks in a row, about 1 hour (A4), and the
   last one failed because GitHub refused the watchdog's sign-in (HTTP 401
   or 403). Link: nos "## 1. The two GitHub Apps"
   `#1-the-two-github-apps`; swm "## 10. The watchdog App"
   `#10-the-watchdog-app`.
   "The NOS Linux runners' watchdog has not worked for 1 hour: GitHub refused
   its key. It cannot move jobs if the runners fail. Check its GitHub App
   and key."
5. **W-BLIND-OTHER.** As W-BLIND-KEY, any other cause (GitHub 5xx or 429,
   network, internal error). Link: nos "## 8. Alerts" `#8-alerts`; swm
   "## 7. Alerts and logs" `#7-alerts-and-logs`.
   "The NOS Linux runners' watchdog has not worked for 1 hour: GitHub or the
   network did not answer. It cannot move jobs if the runners fail. Check
   githubstatus.com."

Supervisors. Each page goes out after 1 hour of continuous failure (A2);
the clock is defined below the lists.

NOS supervisor (NOS Linux runners):

6. **L-FIREWALL.** The firewall guard's ok file is missing or stale
   (`supervisor.sh:198`). Link: nos "## 9. Logs" `#9-logs`.
   "NOS Linux runners: the firewall guard that keeps job VMs off the home
   network is not confirmed, so no runner starts. Jobs move to
   GitHub-hosted runners. Read the guard log."
7. **L-CONTAINER.** The Apple container service does not answer
   (`supervisor.sh:201`). Link (new): nos "## 10. The container service
   does not answer".
   "NOS Linux runners: Apple's container service does not answer, so no
   runner starts. Jobs move to GitHub-hosted runners. On MIMOLETTE run:
   container system start"
8. **L-NETWORK.** A job VM is outside the guarded network, or the VM list
   has no address column. Sticky until cleared by hand
   (`supervisor.sh:204-220`). Link (new): nos "## 11. A job VM is on the
   wrong network".
   "NOS Linux runners: a job VM got an address outside the guarded network,
   so starts are blocked until you clear it. Jobs move to GitHub-hosted
   runners. Follow the runbook."
9. **L-IMAGE.** The runner image is missing (`supervisor.sh:223`).
   `install.sh` builds a missing image (`install.sh:117-122`); the
   command is `nos-runner.md:90`. Link: nos "## 5. Updates" `#5-updates`.
   "NOS Linux runners: the runner image is missing, so no runner starts. Jobs
   move to GitHub-hosted runners. On MIMOLETTE run: /bin/bash
   ~/.local/share/dev-env/scripts/nos-runner/install.sh"
10. **L-DISK.** Free space on the home disk is under 20 GB, or the disk
    check did not answer (`supervisor.sh:227-231`, `config.sh:10,30`).
    Link (new): nos "## 12. Disk low".
    "NOS Linux runners: MIMOLETTE's disk is below 20 GB free or did not
    answer, so no runner starts. Jobs move to GitHub-hosted runners. Free
    disk space."
11. **L-KEY.** The supervisor cannot mint a GitHub App token
    (`supervisor.sh:111`). Link: nos "## 2. Store the supervisor key in
    the Keychain" `#2-store-the-supervisor-key-in-the-keychain`.
    "NOS Linux runners: the supervisor cannot sign in to GitHub, so no runner
    starts. Jobs move to GitHub-hosted runners. Check its key in the
    Keychain."
12. **L-START.** Any other failure: starts keep failing
    (`supervisor.sh:601-612`). The log command is `nos-runner.md:289`.
    Link: nos "## 9. Logs" `#9-logs`.
    "NOS Linux runners: new runners keep failing to start. Jobs move to
    GitHub-hosted runners. Read the log: tail -n 100
    ~/Library/Logs/nos-runner.log"

macOS supervisor (SWM macOS runners):

13. **M-FIREWALL.** The guard's ok file is missing or stale, or the IPv6
    ok file was not renewed (`supervisor.sh:218,288`). Link: swm "## 7.
    Alerts and logs" `#7-alerts-and-logs`.
    "SWM macOS runners: the firewall guard that keeps job VMs off the home
    network is not confirmed, so no runner starts. Jobs move to
    GitHub-hosted runners. Read the guard log."
14. **M-NETWORK.** A new VM got an address outside the guarded network
    (`supervisor.sh:281-283`). Link (new): swm "## 11. A job VM is on the
    wrong network".
    "SWM macOS runners: a job VM got an address outside the guarded network,
    so no runner starts. Jobs move to GitHub-hosted runners. On MIMOLETTE
    run: container system start"
15. **M-DISK.** Free space on the macOS VM disk is under 60 GB, or the
    disk check did not answer (`supervisor.sh:220-226`,
    `config.sh:13,54`). Link (new): swm "## 12. Disk low on the macOS VM
    disk".
    "SWM macOS runners: the macOS VM disk is below 60 GB free or did not
    answer, so no runner starts. Jobs move to GitHub-hosted runners. Free
    disk space."
16. **M-HUNG.** Tart timed out, which is how the wait for the
    removable-volume permission shows (`supervisor.sh:427`). Link: swm
    "## 5. The TCC Allow, and how a hang shows up"
    `#5-the-tcc-allow-and-how-a-hang-shows-up`.
    "SWM macOS runners: Tart is stuck waiting for a permission click, so no
    runner starts. Jobs move to GitHub-hosted runners. On MIMOLETTE's
    screen, click Allow."
17. **M-KEY.** The supervisor cannot mint a GitHub App token
    (`supervisor.sh:332`). Link: swm "## 1. Credentials"
    `#1-credentials`.
    "SWM macOS runners: the supervisor cannot sign in to GitHub, so no runner
    starts. Jobs move to GitHub-hosted runners. Check its key in the
    Keychain."
18. **M-START.** Any other failure, including a failed image build (same
    first step: read the log). Log path: `swm-macos-runner.md:134`.
    Link: swm "## 7. Alerts and logs" `#7-alerts-and-logs`.
    "SWM macOS runners: runners keep failing to start. Jobs move to
    GitHub-hosted runners. Read the log: tail -f
    ~/Library/Logs/swm-macos-runner.log"

Updaters (A5):

19. **LU-STALE.** NOS updater: every pass failed for 24 hours. Log
    command: `nos-runner.md:290`. Link: nos "## 5. Updates" `#5-updates`.
    "NOS Linux runners: the updater has failed for 24 hours, so the runners
    keep old code. Read the log: tail -n 50
    ~/Library/Logs/nos-runner-update.log"
20. **MU-STALE.** macOS updater: no good pass for 24 hours, whether
    passes fail or an update waits (`update.sh:55-110`). Log path:
    `swm-macos-runner.md:116`. Link: swm "## 3a. The updater"
    `#3a-the-updater`.
    "SWM macOS runners: no update has installed for 24 hours, so the runner
    keeps old code. Read the log:
    ~/Library/Logs/swm-macos-runner-update.log"

### Quiet (ntfy priority 2)

"Recovered" notices go out only when that sender paged for the incident.

21. **W-OK.** Watchdog: the condition of a W-BLOCKED, W-LONG or W-BLIND
    page has cleared. No close for W-FLAP. Link: none.
    "NOS Linux runners: fixed. The problem in the last page has cleared."
22. **L-OK.** NOS supervisor: the first good pass after a page.
    "NOS Linux runners: fixed. Runners start again."
23. **M-OK.** macOS supervisor: the first runner up and waiting for a job
    after a page.
    "SWM macOS runners: fixed. A runner is up again."
24. **LU-OK.** NOS updater: the first good pass after LU-STALE.
    "NOS Linux runners: fixed. The updater works again."
25. **MU-OK.** macOS updater: the first good pass after MU-STALE.
    "SWM macOS runners: fixed. Updates install again."
No notice asks for a hand-run of `install.sh` after the updater's own
launchd file changes (A8): the supervisor reloads the updater's job.

Drills stay, renamed to the pool names: each sender keeps its quiet drill
and its page-priority test (watchdog per pool, both supervisors).

- "NOS Linux runners drill: watchdog alert path. No action needed." Page
  form: "NOS Linux runners drill: watchdog page path. No action needed."
- "NOS Linux runners drill: supervisor alert path (HH:MM). No action
  needed." Page form: "NOS Linux runners drill (page): supervisor alert path
  (HH:MM). Test of a page; no action needed."
- "SWM macOS runners drill: supervisor alert path (HH:MM). No action
  needed." Page form: "... (HH:MM). Page-priority test: this one should
  make a sound."

### Rules derived for this table (derived, not decided)

- **The 1-hour clock.** It starts at the first failed pass or self-check
  of any cause. A change of cause does not reset it (as Q7 and G2). Only a
  good pass resets it: on NOS, a pass with every check true; on macOS, a
  runner up and waiting for a job (a finished job is too rare in a quiet
  hour, and an idle runner ends after 1 hour by design). The page names
  the cause of the latest failed pass. One page per incident.
- **The supervisor's failed variable write** has no text of its own. It
  happens only during a self-check failure, so the 1-hour page names that
  cause. Blocked jobs are W-BLOCKED's job.
- **W-FLAP counts every switch to the hosted runner**, by any writer. On
  macOS an image rebuild causes one routine switch
  (`swm-macos-runner.md:224-229`), so 3 rebuilds in a day would page.
- **Code splits needed.** The macOS supervisor files a token failure
  under `start` (`supervisor.sh:332`) and a wrong address under `pf`
  (`:283`); the NOS supervisor has no kind for a token failure
  (`ensure_token`, `:107`). The Worker groups 403 with 429
  (`index.js:449`). Each must be split to pick these texts.

### Removed

1. W1 "down" (failover): A1.
2. W3 "online": rule 2, it only informs.
3. W4 "held": rule 2, it only informs.
4. N3 NOS supervisor "NOS_RUNNER set to ubuntu-latest": A1 and rule 2.
5. X1 NOS supervisor "cannot set NOS_RUNNER": A3. It is not "jobs are
   blocked" while the watchdog works; it waits the 1 hour, and that page
   names the self-check cause (see derived rules).
6. U6 macOS "update pending 6 h": A5, merged into MU-STALE.

Changed, not removed: W5 30 minutes to 1 hour and split in two (A4); X2
becomes W-LONG, X3 becomes W-BLOCKED; N1, N4, M1, M4 lose their
immediate page and wait 1 hour (A3); M2, M3, M5 move from 3 passes to
1 hour (A2), and M3 (build) merges into M-START; U1 and U4 move from 6
failed passes to 24 hours (A5); U3 is replaced by a supervisor reload
(A8); W2, W6,
N2, M6, U2, U5 become the "fixed" notices; drills W7, N5, M7 renamed.
New: W-FLAP (A7), and L-FIREWALL, L-CONTAINER, L-IMAGE, L-DISK, L-START,
which today send only the N3 failover notice.

## Runbook sections to add

- nos-runner.md "## 10. The container service does not answer"
  (`#10-the-container-service-does-not-answer`). Step: `container system
  start`, used on 2026-12-01 (this spec, evidence at 11:05) and in the
  drill plan (`docs/superpowers/plans/2026-11-10-nos-self-hosted-runner.md:288`).
  Also say that while it is down, Tart can take the Linux subnet.
- nos-runner.md "## 11. A job VM is on the wrong network"
  (`#11-a-job-vm-is-on-the-wrong-network`). Carry the hand step from
  `nos-runner.md:257-258`: fix the container network, then delete
  `~/.local/state/nos-runner/subnet-bad`.
- nos-runner.md "## 12. Disk low" (`#12-disk-low`). 20 GB limit on the
  home disk; old image tags are never removed (`nos-runner.md:113`).
- swm-macos-runner.md "## 11. A job VM is on the wrong network"
  (`#11-a-job-vm-is-on-the-wrong-network`). Tart took 192.168.64.0/24
  while the container service was down (evidence, 11:03:46).
- swm-macos-runner.md "## 12. Disk low on the macOS VM disk"
  (`#12-disk-low-on-the-macos-vm-disk`). 60 GB limit on
  `/Volumes/extra-vieille/Caches/tart` (`swm-macos-runner.md:64`).
- Rewrite to match this table: nos "## 8. Alerts", the updater bullets in
  nos "## 5. Updates", swm "## 3a. The updater" and swm "## 7. Alerts and
  logs".

## Unverified

- The org variables page URL form
  (`https://github.com/organizations/<org>/settings/variables/actions`).
  Not opened.
- M-NETWORK's step `container system start`. The evidence says the link
  between the container service and the Tart subnet is not proven.
- That `container system start` alone restores the NOS Linux runners. Seen
  once (2026-12-01); in no runbook or script.
- A command to free space on either disk. None is in a runbook.
- The heading anchors. Computed by GitHub's rule, not checked on a
  rendered page. A6's test must confirm them.
- That a phone cuts a push near 200 characters.
- "Jobs move to GitHub-hosted runners" holds only while the watchdog
  works, and hosted macOS capacity is not guaranteed (fault 4).
- That an ntfy `Click` link opens a GitHub anchor at its section. Not
  tested.
