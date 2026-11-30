# Runner alert policy (decision F1 recorded)

**Status: decision F1 recorded, 2026-11-30. F1 (C, limit 4 hours) decided.
Open questions Q1 to Q9 are still open. D1 to D8 of the rollout spec are not
reopened.**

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
default priority (3) and is audible. Current class for every row: **audible**.

| # | Send site | Trigger | Class |
|---|---|---|---|
| W1 | `index.js:226` `down` (`decide.js:110`) | var is self-hosted, 2 unhealthy ticks in a row; sets fallback, cancels stuck runs | quiet (F1) |
| W2 | `index.js:226` `recovered` (`decide.js:115`) | var is fallback, 2 good ticks (doubles per flap, cap 16 ticks, about 160 min) | quiet; page class (Q2) if the 4-hour page was sent (F1, R5) |
| W3 | `index.js:226` `online` (`decide.js:115`) | as W2, but the var was unset | quiet |
| W4 | `index.js:226` `held` (`decide.js:76`) | var has a value other than self-hosted or fallback; once per new value | Q5 |
| W5 | `index.js:131` `skip` | 3 ticks in a row could not run (token, API, budget) | Q4 |
| W6 | `index.js:229` `ok` | first good tick after a W5 that was sent | follows W5 (R5) |
| W7 | `index.js:233` `drill` | `drill` key in KV | Q6 |
| N1 | NOS `supervisor.sh:110` | first failed App token mint of a streak | page |
| N2 | NOS `supervisor.sh:117` | mint works after N1 | follows N1 (R5) |
| N3 | NOS `supervisor.sh:437` | supervisor wrote `NOS_RUNNER=ubuntu-latest`; callers `:444` (pf), `:452` (other self-check, 3 failed starts), `:632` (SIGTERM) | quiet (F1) |
| N4 | NOS `supervisor.sh:556` | new subnet marker; blocks all starts until removed by hand | page |
| N5 | NOS `supervisor.sh:654` | `test-alert` drill | Q6 |
| U1 | NOS `update.sh:59` | 6 failed passes in a row (1 h) | page |
| U2 | NOS `update.sh:68` | a pass works after U1 | follows U1 (R5) |
| U3 | NOS `install.sh:142` (called `:186`) | updater plist changed; needs a hand run of `install.sh` | page |
| M1 | macOS `supervisor.sh:423` kind `pf` | first failed pass; "No VM runs until it is" | Q3 |
| M2 | macOS `supervisor.sh:423` kind `disk` | first failed pass | Q3 |
| M3 | macOS `supervisor.sh:423` kind `build` | first failed pass | Q3 |
| M4 | macOS `supervisor.sh:423` kind `tart-hung` | first failed pass; TCC prompt may need Allow | Q3 |
| M5 | macOS `supervisor.sh:423` kind `start` | 3 failed starts in a row | page |
| M6 | macOS `supervisor.sh:386` | a job ran to the end after any M1 to M5 | follows (R5) |
| M7 | macOS `supervisor.sh:489` | `test-alert` drill | Q6 |
| U4 | macOS `update.sh:65` | 6 failed passes in a row (1 h) | page |
| U5 | macOS `update.sh:74` | a pass works after U4 | follows U4 (R5) |
| U6 | macOS `update.sh:105` | update pending 6 h (21600 s) | page |
| X1 | new, NOS supervisor near `supervisor.sh:432` | `NOS_RUNNER` write failed with a valid token | page (F1) |
| X2 | new, Worker | pool still on the fallback label 4 hours after the failover | page, once per incident (F1) |
| X3 | new, Worker near `index.js:203` | the Worker's own failover write failed | page at once (F1) |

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

- **R1 page**: send at ntfy priority `high` (4) only when recovery failed.
  Test: for each page scenario the ntfy fake receives `Priority: 4`.
- **R2 quiet**: send at priority `low` (2) when an auto-recovery attempt
  changed shared state (a variable flip) and R1 does not apply. Test: fake
  receives `Priority: 2`.
- **R3 none**: no push for a failure the next pass retries inside its bound,
  for re-runs, and for success with no open alert. The sender still logs.
  Test: zero ntfy calls.
- **R4 one page per incident**: an incident is one owner (below) plus one
  failure kind, open from its first push to its closing push. A second
  page for an open incident is not sent. Test: repeated failing passes send
  one push.
- **R5 close at the open's class**: a `recovered`, `ok` or "works again"
  push is sent only when the opening push was accepted by ntfy, and at the
  same class (Q2 may change this for pages). Test: no open, no close.
- **R6 say the action**: every page names the manual step, or says "no
  automatic fix known". Test: text assertion.
- **R7 log the class**: every send, including R3 non-sends at a bound, logs
  `ALERT class=<page|quiet|none> pool=<nos|macos> kind=<kind>`. Test: log
  assertion. This feeds the measurement section.
- **R8 failover (F1)**: a failover write that succeeds is quiet (W1, N3).
  A failover write that fails pages (X1, X3). A pool still on the fallback
  label 4 hours after the failover pages once (X2). Its failback (W2) closes
  at the class of the last push of that incident (R5). Tests: a successful
  write sends `Priority: 2`; a failed write sends `Priority: 4`; the X2
  page fires at 4 h and not at 3 h 59 min, and only once.

## F1. Is a failover "recovery worked" or "recovery failed"? DECIDED 2026-11-30 (Andrew): option C, limit 4 hours

A failover moves the pool's jobs to GitHub-hosted runners. Jobs still run.
Andrew chose C: quiet at failover; page only when the failover write
itself fails, or when a pool is still on hosted runners after 4 hours. The
limit is longer than the watchdog's longest healthy failback (16 ticks,
about 160 min). The options below are the record of what was considered.

- **A. Quiet.** Failover and failback are quiet (R2). Cost: a pool can sit
  on hosted runners for days with no sound. NOS repos are private, so that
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
| W2 `recovered` | quiet | page class (Q2) | quiet, or page class if X2 was sent |
| X1, X3 failover write failed | page | page | page |
| X2 on fallback past the limit | none | none | page, once per incident |
| New code | priority only | priority only | priority, fallback-since state, new message |

A pool that stays self-hosted while unhealthy needs no separate page under
C: that only happens when the write fails (X1, X3) or the Worker cannot
run (W5).

## Deduplication and ownership

| Owner | Owns | Does not send |
|---|---|---|
| Worker | pool-level state: failover, failback, held, the 4-hour fallback timer (X2), its own failed write (X3), its own blindness (W5/W6) | anything with a local cause |
| Supervisor | local causes that need hands: token, pf, subnet, disk, build, TCC, start loop; NOS failover only when it writes the variable | failback (it never writes it) |
| Updater and `install.sh` | update pipeline: failed passes, pending update, plist change | runner health |

Rules: the writer of a variable change sends its push (already true, see
corrections). The Worker cannot see supervisor pushes, so it does not try
to merge them; R4 holds per owner. A `recovered` relates to a push Andrew
got only through R5: the Worker sends W2 for any failback today; under this
policy W2 is quiet, unless the Worker sent X2 for that incident, then it is
page class (Q2). The Worker starts its 4-hour timer when it first sees the
fallback label, whether it or the NOS supervisor wrote it, so X2 covers
both. A supervisor's close (N2, M6) follows only its own open.

## Open questions (not decided here)

- **Q1. Priority values.** Quiet = 2 (low) or 1 (min, hidden)? Page = 4
  (high) or 5 (max, may bypass Do Not Disturb)? ntfy docs say 1 and 2 make
  no sound; behavior on Andrew's phone is not checked.
- **Q2. Closing a page.** Is the close of a page quiet (no second sound) or
  page-class?
- **Q3. macOS first-pass kinds (M1 to M4).** (a) page on first pass, as now;
  (b) none until a bound (for example 3 passes), then page; (c) page now for
  `pf` and `tart-hung` (need hands), bound for `disk` and `build`.
- **Q4. Worker blind (W5).** (a) page at 3 skipped ticks (30 min); (b) quiet
  at 3, page at a longer bound.
- **Q5. `held` (W4).** Andrew sets the hold himself. none or quiet?
- **Q6. Drills.** Send at page priority (proves the sound) or quiet?
- **Q7. Kind changes.** macOS alerts once per change of kind. One page per
  incident regardless of kind, or one per kind?
- **Q8. Watching the Worker.** Nothing pages if the Cloudflare crons stop.
  Add an outside dead-man check, or accept the gap?
- **Q9. Updater bounds.** Keep 6 passes and 6 h, or change them?

## Change list (one PR per component)

1. **Worker.** Priority header per message kind; class table in `pools.js`;
   W1 quiet; a `fallbackSince` state field set when the pool first reads
   the fallback label and cleared on failback; X2 at 4 hours, once per
   incident; X3 pages at once instead of waiting for W5; W2 class from
   whether X2 was sent. Tests: `ntfy.test.js`, `decide.test.js` (timer and
   once-only), `index.test.js` (X3), `pools.test.js` (texts are pinned, so
   the change must say so), `drill.test.js`. Live proof: a drill at each
   class, received on Andrew's phone with the expected sound or no sound.
2. **NOS supervisor.** `notify` takes a class; N3 quiet; X1 page; R7 log
   line. Tests: `scripts/nos-runner/tests/test-supervisor.sh` (successful
   write quiet, failed write page). Live proof: `test-alert` at each class.
3. **macOS supervisor.** `lib.sh` `notify` takes a class; Q3 and Q7 rules
   in `fail_pass`; R7. Tests: `scripts/swm-macos-runner/tests/test-supervisor.sh`.
   Live proof: `test-alert` at each class.
4. **Updaters.** Both `update.sh` files and NOS `install.sh:142`. Tests:
   `scripts/swm-macos-runner/tests/test-update.sh`; for NOS only
   `test-install.sh` names `update.sh`, and whether it covers the alert
   paths is not checked; add `test-update.sh` if it does not. Live proof:
   one forced failed-pass streak on a test threshold.

Not proven by tests: phone sound behavior per priority, and the end-to-end
pair (failover then failback) in a real outage. A planned SIGTERM drill on
NOS proves N3 and W2 quiet live. The X2 page is proven live by holding a
pool on the fallback past 4 hours once, or with a short test limit in a
non-production Worker; which one is for the Worker PR to propose.

## Measurement

Baseline one week before the change, then one week after each PR, counted
by class and pool from the R7 log lines: supervisor and updater logs on
MIMOLETTE, Worker logs for the Worker (retention not checked; if too short,
the Worker keeps a per-week counter in KV). ntfy.sh is not the source: its
message cache is short (about 12 h, not checked) and the topic is shared
with the site monitor and the Dependabot digest. Target: pages per week
equal the incidents where recovery failed; quiet per week is reported, not
targeted.
