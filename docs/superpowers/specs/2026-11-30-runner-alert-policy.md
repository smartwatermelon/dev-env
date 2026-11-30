# Runner alert policy (decided)

**Status: decided, 2026-11-30. F1 (C, limit 4 hours) and Q1 to Q9 decided
by Andrew. D1 to D8 of the rollout spec are not reopened.**

## Goal

Andrew's requirement (2026-11-30, verbatim): "The runners' controller should
monitor state and recover when necessary. I don't need to be alerted about
every failure, only if auto-recovery fails."

Scope: the two MIMOLETTE pools (NOS Linux, `scripts/nos-runner/`; smartwatermelon
macOS, `scripts/swm-macos-runner/`), their updaters, and the watchdog Worker
(`workers/nos-runner-watchdog/`). Prior work:
`2026-11-10-nos-self-hosted-runner-design.md`,
`2026-11-17-swm-macos-tart-runner-design.md`,
`2026-11-23-runner-fleet-rollout-design.md`.

## State, read from code 2026-11-30

No sender sets an ntfy `Priority`, `Title` or `Tags` header. The Worker
(`index.js:103-115`) and every shell `notify` (NOS `supervisor.sh:58`,
NOS `update.sh:27`, macOS `lib.sh:17`, macOS `update.sh:33`, NOS
`install.sh:142`) post a plain body. So every push today goes out at ntfy's
default priority (3) and is audible.

Silent today (no push): the macOS lost-runner re-run (`index.js:340` on,
`lost.js` has no send); NOS self-check failures before 3 failed starts; a
failed `NOS_RUNNER` write with a valid token (`supervisor.sh:432`, log only);
any failed ntfy delivery (logged, no second channel).

Corrections to the 2026-11-30 discovery pass:

- "updater plist changed" is sent by NOS `install.sh`, not by `update.sh`.
- The suspected duplicate (W1 plus N3 for one outage) does not happen for
  one write in the normal case. N3 returns silently when it reads
  `ubuntu-latest` (`supervisor.sh:418`). W1 fires only while the variable
  reads self-hosted, and treats a supervisor write as an external change
  (`decide.js:43`, counts reset, no push). A race where both read
  `mimolette` before either writes could send both. Not observed; not proven
  impossible. The real pairs per outage are N3 then W2, or W1 then W2, plus
  one more pair per flap.

## Per-alert classes

Page = ntfy priority 4. Quiet = ntfy priority 2. None = no push, log only.

| # | Send site | Trigger | Class | Priority |
|---|---|---|---|---|
| W1 | `index.js:226` `down` (`decide.js:110`) | var is self-hosted, 2 unhealthy ticks in a row; sets fallback, cancels stuck runs | quiet (F1) | 2 |
| W2 | `index.js:226` `recovered` (`decide.js:115`) | var is fallback, 2 good ticks (doubles per flap, cap 16 ticks, about 160 min) | quiet (F1, Q2) | 2 |
| W3 | `index.js:226` `online` (`decide.js:115`) | as W2, but the var was unset | quiet | 2 |
| W4 | `index.js:226` `held` (`decide.js:76`) | var has a value other than self-hosted or fallback; once per new value | quiet (Q5) | 2 |
| W5 | `index.js:131` `skip` | 3 ticks in a row could not run (token, API, budget) | page (Q4) | 4 |
| W6 | `index.js:229` `ok` | first good tick after a W5 that was sent | quiet (Q2) | 2 |
| W7 | `index.js:233` `drill` | `drill` key in KV | quiet (Q6) | 2 |
| X2 | new, Worker | pool still on the fallback label 4 hours after the failover | page, once per incident (F1) | 4 |
| X3 | new, Worker near `index.js:203` | the Worker's own failover write failed | page at once (F1) | 4 |
| N1 | NOS `supervisor.sh:110` | first failed App token mint of a streak | page | 4 |
| N2 | NOS `supervisor.sh:117` | mint works after N1 | quiet (Q2) | 2 |
| N3 | NOS `supervisor.sh:437` | supervisor wrote `NOS_RUNNER=ubuntu-latest`; callers `:444` (pf), `:452` (other self-check, 3 failed starts), `:632` (SIGTERM) | quiet (F1) | 2 |
| N4 | NOS `supervisor.sh:556` | new subnet marker; blocks all starts until removed by hand | page | 4 |
| N5 | NOS `supervisor.sh:654` | `test-alert` drill | quiet (Q6) | 2 |
| X1 | new, NOS supervisor near `supervisor.sh:432` | `NOS_RUNNER` write failed with a valid token | page (F1) | 4 |
| M1 | macOS `supervisor.sh:423` kind `pf` | first failed pass; "No VM runs until it is" | page at once (Q3) | 4 |
| M2 | macOS `supervisor.sh:423` kind `disk` | 3 failed passes in a row (today: first) | page (Q3) | 4 |
| M3 | macOS `supervisor.sh:423` kind `build` | 3 failed passes in a row (today: first) | page (Q3) | 4 |
| M4 | macOS `supervisor.sh:423` kind `tart-hung` | first failed pass; TCC prompt may need Allow | page at once (Q3) | 4 |
| M5 | macOS `supervisor.sh:423` kind `start` | 3 failed starts in a row | page | 4 |
| M6 | macOS `supervisor.sh:386` | a job ran to the end after a page in M1 to M5 | quiet (Q2) | 2 |
| M7 | macOS `supervisor.sh:489` | `test-alert` drill | quiet (Q6) | 2 |
| U1 | NOS `update.sh:59` | 6 failed passes in a row (1 h) (Q9) | page | 4 |
| U2 | NOS `update.sh:68` | a pass works after U1 | quiet (Q2) | 2 |
| U3 | NOS `install.sh:142` (called `:186`) | updater plist changed; needs a hand run of `install.sh` | page | 4 |
| U4 | macOS `update.sh:65` | 6 failed passes in a row (1 h) (Q9) | page | 4 |
| U5 | macOS `update.sh:74` | a pass works after U4 | quiet (Q2) | 2 |
| U6 | macOS `update.sh:105` | update pending 6 h (21600 s) (Q9) | page | 4 |
| - | lost-run re-run, NOS failures before 3 failed starts, disk/build before 3 passes | retried by the next pass or tick | none | - |

## Definitions

- **Failure**: one pass or tick of one component finds a check false
  (self-check, start, token mint, API call, update pass, health of a pool).
- **Auto-recovery attempt**: an action the code takes without a human to
  restore jobs: the next pass's retry or VM restart, a failover write to the
  fallback label, a failback write, a cancel plus re-run, an updater retry.
- **Recovery failed**: any one of:
  1. the recovery action itself errored (a variable write failed);
  2. one failure kind lasted past its bound (count or time) with no success;
  3. the failure is one the code cannot fix by design (pf guard missing,
     subnet marker, token mint, TCC prompt, plist change).
- **Human action required**: recovery failed, or the message names a manual
  step.

## Policy rules (testable)

- **R1 page**: send at ntfy priority 4 only when recovery failed. Test: for
  each page row above, the ntfy fake receives `Priority: 4`.
- **R2 quiet**: send at priority 2 for a successful variable flip, a
  `held`, a close (R5) or a drill. Test: the fake receives `Priority: 2`.
- **R3 none**: no push for a failure the next pass retries inside its bound,
  for re-runs, and for success with no open alert. The sender still logs.
  Test: zero ntfy calls.
- **R4 one page per incident (Q7)**: an incident opens with its first push
  and ends with its close or the end of the failure. No second page is sent
  while it is open, even when the failure kind changes. For the macOS slot,
  the incident runs from the first page to M6. Test: repeated failing
  passes, and a change of kind (for example `pf` then `disk`), send one
  push.
- **R5 close quietly (Q2)**: a `recovered`, `ok`, "works again" or M6 push
  is sent only when the opening push was accepted by ntfy, and always at
  priority 2. Test: no open, no close; a close after a page has
  `Priority: 2`.
- **R6 say the action**: every page names the manual step, or says "no
  automatic fix known". Test: text assertion.
- **R7 log the class**: every send, and every R3 non-send at a bound, logs
  `ALERT class=<page|quiet|none> pool=<nos|macos> kind=<kind>`. Test: log
  assertion. This feeds the measurement section.
- **R8 failover (F1)**: a failover write that succeeds is quiet (W1, N3).
  A failover write that fails pages (X1, X3). A pool still on the fallback
  label 4 hours after the failover pages once (X2). Tests: a successful
  write sends `Priority: 2`; a failed write sends `Priority: 4`; the X2
  page fires at 4 h and not at 3 h 59 min, and only once.
- **R9 macOS bounds (Q3)**: `pf` and `tart-hung` page on the first failed
  pass. `disk` and `build` page after 3 failed passes in a row. `start`
  keeps its 3. Test: `disk` twice sends nothing; a third sends one page.
- **R10 bounds kept (Q9)**: the updaters keep 6 failed passes and 6 hours
  pending. The Worker keeps 3 skipped ticks for W5 (Q4).

## Decisions

### F1. Is a failover "recovery worked" or "recovery failed"? DECIDED 2026-11-30 (Andrew): option C, limit 4 hours

A failover moves the pool's jobs to GitHub-hosted runners. Jobs still run.
Andrew chose C: quiet at failover; page only when the failover write
itself fails, or when a pool is still on hosted runners after 4 hours. The
limit is longer than the watchdog's longest healthy failback (16 ticks,
about 160 min). The options below are the record of what was considered.

- **A. Quiet.** Failover and failback are quiet. Cost: a pool can sit on
  hosted runners for days with no sound. NOS repos are private, so that
  spends the org's hosted minutes; smartwatermelon repos are public (hosted
  minutes are not billed there, per GitHub's billing rules; not re-checked
  for this spec). Least noise.
- **B. Page.** Every failover pages. Cost: one page per flap, including
  self-healing ones (a SIGTERM, a reboot before login, a 20-minute queue).
  Most noise; matches today's audible behavior. No missed signal.
- **C. Middle (chosen).** Failover is quiet. It pages when the failover
  write fails, or when the pool stays on the fallback longer than a limit
  (4 hours). Cost: one new Worker state field and message; signal delayed
  by up to 4 hours; hosted minutes for up to 4 hours per incident.

Options as considered:

| Message | A | B | C (chosen) |
|---|---|---|---|
| W1 `down` | quiet | page | quiet |
| N3 NOS supervisor failover | quiet | page | quiet |
| W2 `recovered` | quiet | page class | quiet (Q2) |
| X1, X3 failover write failed | page | page | page |
| X2 on fallback past the limit | none | none | page, once per incident |
| New code | priority only | priority only | priority, fallback-since state, new message |

A pool that stays self-hosted while unhealthy needs no separate page under
C: that only happens when the write fails (X1, X3) or the Worker cannot
run (W5).

### Q1 to Q9. DECIDED 2026-11-30 (Andrew)

- **Q1. Priority values.** Page is priority 4. Everything quiet is
  priority 2.
- **Q2. Closing a page.** The message that closes a page is quiet.
- **Q3. macOS kinds.** Split. `pf` (pf guard not confirmed) and
  `tart-hung` page on the first failed pass. `disk` and `build` page only
  after 3 failed passes in a row.
- **Q4. Worker blind (W5).** 3 skipped ticks (30 min for NOS) page at once.
- **Q5. `held` (W4).** Sent, quiet.
- **Q6. Drills.** Quiet. Accepted risk: a drill no longer proves that the
  phone makes a sound. Mitigation: one manual page-priority test per sender
  after each deploy (see live proof).
- **Q7. Kind changes.** One page per incident, not one per new failure kind.
- **Q8. Watching the Worker.** No outside check for now. Accepted gap: if
  the Cloudflare crons stop, nothing pages.
- **Q9. Updater bounds.** Unchanged: 6 failed passes, 6 hours pending.

### Derived rules

Each rule below is derived from Q7 (one page per incident) by the
coordinator, 2026-11-30; Andrew may overrule.

- **G1. Failed write and skipped ticks.** A failed failover write that has
  paged (X3) opens an incident. The skipped-tick page (W5) is suppressed
  while that incident is open, so one outage pages once.
- **G2. macOS disk and build count.** The count is of consecutive failed
  passes of any kind. A change of failure kind does not reset it; a pass
  that succeeds does.
- **G3. Worker page test.** The manual page test reuses the existing drill
  entry point with a mode parameter (page or quiet). No new route or
  secret.

## Deduplication and ownership

| Owner | Owns | Does not send |
|---|---|---|
| Worker | pool-level state: failover, failback, held, the 4-hour fallback timer (X2), its own failed write (X3), its own blindness (W5/W6) | anything with a local cause |
| Supervisor | local causes that need hands: token, pf, subnet, disk, build, TCC, start loop; NOS failover only when it writes the variable | failback (it never writes it) |
| Updater and `install.sh` | update pipeline: failed passes, pending update, plist change | runner health |

Rules: the writer of a variable change sends its push (already true, see
corrections). The Worker cannot see supervisor pushes, so it does not try
to merge them; R4 holds per owner. W2 is always quiet (Q2). The Worker
starts its 4-hour timer when it first sees the fallback label, whether it
or the NOS supervisor wrote it, so X2 covers both. A supervisor's close
(N2, M6) follows only its own open.

## Change list (one PR per component)

1. **Worker.** Priority header per message kind (class table in
   `pools.js`); W1, W2, W3, W4, W6, W7 at 2; W5, X2, X3 at 4. New
   `fallbackSince` state, set when the pool first reads the fallback label
   and cleared on failback; X2 at 4 hours, once per incident. X3 pages at
   once on a failed variable write. A manual page-priority test path.
   Tests: `ntfy.test.js`, `decide.test.js` (timer, once-only),
   `index.test.js` (X3, W5 priority), `pools.test.js` (texts are pinned,
   so the change must say so), `drill.test.js` (drill at 2).
2. **NOS supervisor.** `notify` takes a priority; N1, N4, X1 at 4; N2, N3,
   N5 at 2; R7 log line; `test-alert` gains a page-priority form. Tests:
   `scripts/nos-runner/tests/test-supervisor.sh`.
3. **macOS supervisor.** `lib.sh` `notify` takes a priority. `fail_pass`:
   `pf` and `tart-hung` page on the first pass, `disk` and `build` after
   3 in a row, `start` after 3; one page per incident (R4) until M6; M6
   and M7 at 2; R7; `test-alert` gains a page-priority form. Tests:
   `scripts/swm-macos-runner/tests/test-supervisor.sh`.
4. **Updaters.** Both `update.sh` files and NOS `install.sh:142`: U1, U3,
   U4, U6 at 4; U2, U5 at 2; bounds unchanged; R7. Tests:
   `scripts/swm-macos-runner/tests/test-update.sh`; for NOS only
   `test-install.sh` names `update.sh`, and whether it covers the alert
   paths is not checked; add `test-update.sh` if it does not.

Merge order: these PRs merge only after the part 2 batch drills (F, G) are
done, because supervisor changes deploy to MIMOLETTE through the updater
and would change behaviour during a drill.

## Live proof after deploy

- Each sender (Worker, NOS supervisor, macOS supervisor, each updater):
  one quiet drill, received with no sound, and one manual page-priority
  test, received with a sound on Andrew's phone (Q6 mitigation).
- A planned SIGTERM on NOS proves N3 and W2 quiet.
- The X2 page: hold a pool on the fallback past 4 hours once, or use a
  short test limit in a non-production Worker; the Worker PR proposes which.
- Updaters: one forced failed-pass streak on a test threshold.

Not proven by tests: phone sound per priority, and the end-to-end pair
(failover then failback) in a real outage.

## Measurement

Baseline one week before the change, then one week after each PR, counted
by class and pool from the R7 log lines: supervisor and updater logs on
MIMOLETTE, Worker logs for the Worker (retention not checked; if too short,
the Worker keeps a per-week counter in KV). ntfy.sh is not the source: its
message cache is short (about 12 h, not checked) and the topic is shared
with the site monitor and the Dependabot digest. Target: pages per week
equal the incidents where recovery failed; quiet per week is reported, not
targeted.
