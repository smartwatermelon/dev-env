# smartwatermelon macOS runner: install, operate, undo

smartwatermelon macOS CI jobs run on MIMOLETTE, in one Tart VM per job, one job at a time.
A workflow opts in with the routing `runs-on` expression (section 9). It sends fork and Dependabot runs to GitHub-hosted runners.
The `SWM_MACOS_RUNNER` org variable picks the runner label:

| Value | Where jobs run |
|---|---|
| unset | GitHub-hosted `macos-latest`. The watchdog sets it to `mimolette-macos` when the runner is healthy, so unset is not a hold |
| `macos-latest` | GitHub-hosted. This is the watchdog's failover value. The watchdog moves it back to `mimolette-macos` when the runner is healthy, so it is not a hold |
| `mimolette-macos` | This runner |
| `macos-26` | GitHub-hosted `macos-26`. This is the hold value (section 6) |

The watchdog Worker writes `SWM_MACOS_RUNNER`. The supervisor never does. Any value other than the three above, `macos-latest` or unset counts as a hold.
The watchdog is the same Worker as the NOS one: `docs/runbooks/nos-runner.md`, section 7. It checks every 10 minutes
(cron `5,15,25,35,45,55 * * * *`), moves the variable to `macos-latest` after two checks with no healthy runner,
and back to `mimolette-macos` after healthy checks. You can still set the variable by hand (section 6).
Design: `docs/superpowers/specs/2026-11-17-swm-macos-tart-runner-design.md`.

Run every step in a terminal on MIMOLETTE, in a GUI login session.
launchd starts the supervisor in `gui/<uid>`, so Tart runs there too, never through ssh.

## 1. Credentials

- The GitHub App is `swm-runner`: App ID 5807971, installation 183107042.
  It is already installed on smartwatermelon.
- Its key is in the MIMOLETTE login Keychain: service `swm-runner-app-key`, account `smartwatermelon`.
  The item holds the PEM as base64 text on one line.
- The watchdog has its own App, `swm-runner-watchdog` (section 10). It is not the App above.
- Check the key. This prints nothing when it is a valid private key:

  ```bash
  security find-generic-password -s swm-runner-app-key -a smartwatermelon -w | base64 -d | openssl pkey -noout
  ```

- Alerts reuse the NOS ntfy topic from `~/.config/nos-runner/env` (`NTFY_TOPIC=...`, mode 0600).
  Every message for this pool starts with `SWM macOS runners`. The topic is a secret. Never commit it.
- A page `the supervisor cannot sign in to GitHub` links here: the supervisor could not mint a token with this key for 1 hour.
  Check the key with the command below.

## 2. Install the pf guard (sudo)

The pf guard blocks job VMs from the LAN. The supervisor starts no VM until it sees the guard's ok files.
The NOS installer also loads the Tart anchors, and the guard checks them every 60 s:

```bash
sudo /bin/bash ~/.local/share/dev-env/scripts/nos-runner/net/install-pf.sh
```

Run it again after any change to a `.pf` file or the guard.
See `docs/runbooks/nos-runner.md` for the guard.

## 3. Install

Clone dev-env to `~/.local/share/dev-env` if it is not there yet (section 4 of the NOS runbook). Then, as the login user, not root:

```bash
/bin/bash ~/.local/share/dev-env/scripts/swm-macos-runner/install.sh
```

`install.sh` copies the supervisor, `config.sh`, `lib.sh`, `image/`, `guest/` and `github-app.sh`
to `~/.local/libexec/swm-macos-runner` on the internal disk. `guest/` must be there: `config.sh` hashes it into the image name,
and the name is empty without it. Nothing the supervisor runs lives under `/Volumes`.
It then renders `~/Library/LaunchAgents/com.smartwatermelon.swm-macos-runner.plist`, runs `launchctl bootout`, waits, and runs `bootstrap gui/<uid>`.

- The plist sets `TART_HOME=/Volumes/extra-vieille/Caches/tart`, `RunAtLoad`, `KeepAlive` and `ExitTimeOut` 360.
  A stop takes at most about 330 s: a check in flight (token 30, runner DELETE 30), then teardown (stop 60, wait for `tart run` 60, delete 120, runner DELETE 30). So 360 leaves margin.
- `install.sh` refuses a topic with characters outside `A-Za-z0-9_.-`. It warns, and sends no alerts, when there is no topic.
- The updater (section 3a) installs a change under `scripts/swm-macos-runner/` by itself. When the change touches the updater's own plist,
  the supervisor reloads the updater's job (section 3a). No hand run is needed.
  The log is `~/Library/Logs/swm-macos-runner.log`.
- Optional env-file lines `SWM_<NAME>_S=<seconds>` (for example `SWM_CLONE_LIMIT_S=1` for the hang drill) go into the supervisor plist on the next `install.sh` run.
  `install.sh` refuses any other `SWM_` line, and a knob set twice, before it installs anything.

`install.sh` also installs `update.sh` and loads a second job, `com.smartwatermelon.swm-macos-runner-update` (section 3a).

Drill the alert path (touches no VM):

```bash
/bin/bash ~/.local/libexec/swm-macos-runner/supervisor.sh test-alert
```

That sends a quiet drill (ntfy priority 2): `SWM macOS runners drill: supervisor alert path (HH:MM). No action needed.`
Add `page` to send it at ntfy priority 4 (page) instead: `... (HH:MM). Page-priority test: this one should make a sound.`
Whether the phone makes a sound depends on the ntfy app settings. The drills carry no tap-through link.

## 3a. The updater

The updater job runs `update.sh` at load and every 600 s. It always exits 0.

- It runs `git fetch --no-write-fetch-head origin` and `git merge --ff-only origin/main` in `~/.local/share/dev-env`. The step runs under the lock file `~/.local/state/dev-env-clone.lock`, shared with the NOS updater: the later job waits up to 60 s, and a lock over 300 s old is broken. A failure (network down, or the lock still busy after 60 s) is logged as `git update failed; will retry` and tried again on the next run.
- Not `git pull`: launchd starts this job and the NOS updater in the same second. Two pulls then both fail with `Cannot rebase onto multiple branches`, because each fetch appends to the shared `FETCH_HEAD`. That stalled both updaters on every pass on 2026-11-18.
- The version is the last commit that touched `scripts/swm-macos-runner/` or `scripts/nos-runner/github-app.sh`.
  The installed version is in `~/.local/state/swm-macos-runner/installed`.
- A hand run of `install.sh` records the version it installs, so the updater's first run does not restart the supervisor a second time.
- On a new version it runs `install.sh`, which restarts the supervisor. It waits while the slot file `~/.local/state/swm-macos-runner/slot` says `job=1`, so a running job is never cut short.
  `job=1` means the JIT config was handed over: the runner may be idle or busy. An idle JIT runner holds `job=1` for up to `SWM_JOB_MAX_S` (6 h).
  The updater logs `a job is running; waiting`, writes `~/.local/state/swm-macos-runner/update-pending` and tries again in 600 s.
- The supervisor looks for `update-pending` at the start of each pass, before it clones a VM. While the file exists it waits (at most `SWM_UPDATE_WAIT_S`, 900 s) for the updater to install.
  The updater removes the file after a good install, or when there is no new version.
  So an update normally installs within `SWM_JOB_MAX_S` + 600 s of the merge, and sooner when a job ends. That is not a hard limit: each pass that fails (a failed fetch or merge, or a failed `install.sh`) adds another 600 s cycle. After `SWM_UPDATE_STALE_S` (default 24 hours) of passes that are not good, the updater pages.
- **An idle runner gives way to an update.** While the supervisor waits on a runner, it looks for `update-pending` every `SWM_UPDATE_IDLE_CHECK_S` (300 s).
  When it finds the file, it deletes the runner registration through the API. GitHub refuses (HTTP 422) to delete a runner that runs a job.
  On a 2xx it logs `update pending and runner N idle ...`, ends the VM, and the next pass waits for the install.
  On a refusal it logs `update pending but runner N not deleted (HTTP 422 ...); waiting for the job` and tries again later.
  A 404 also keeps the wait: GitHub answers 404 for a missing permission too, so it does not prove the runner is idle.
  `SWM_UPDATE_IDLE_CHECK_S=0` turns the check off.
  It does not end runners in a pass whose `update_wait` gave up, so an update that keeps failing to install does not end every runner.
- If `install.sh` fails, the version stays unmarked and the next run tries again.
- **The supervisor reloads the updater.** The updater cannot boot out its own job: that would kill the `install.sh` it runs.
  So when `install.sh`, run by the updater, finds that the updater's plist changed, it writes `~/.local/state/swm-macos-runner/updater-reload`.
  The supervisor (a separate launchd job) looks for that file at the start of each pass, when no job VM runs.
  It boots the updater's job out, waits until it is gone, bootstraps it again, and then deletes the file.
  It never touches its own job. While the updater job is running (`state = running`), it waits up to 30 s and then leaves the reload to a later pass, so it never cuts an install short.
  A later pass can be up to an hour away when a runner is up, so the reload can come that late.
  A reload that fails keeps the file, is logged as `could not bootstrap ...`, and fails the pass: no runner starts until it works.
  After 1 hour of that, the supervisor pages `runners keep failing to start` (section 7).
  A hand run of `install.sh` still reloads the updater itself and deletes the file.
- **One page after 24 hours without a good update.** A good pass is one that ends up to date or installs the new version.
  A pass that fails (git fetch or fast-forward, unreadable revision, `install.sh`) is not good. A pass that waits for a running job is not good either.
  The first pass that is not good writes its epoch to `~/.local/state/swm-macos-runner/update-bad-since`.
  When that is 24 hours old (`SWM_UPDATE_STALE_S`, 86400 s), the updater pages once and writes `update-alerted`:

  > SWM macOS runners: no update has installed for 24 hours, so the runner keeps old code. Read the log: ~/Library/Logs/swm-macos-runner-update.log

  The page links to this section. The first good pass after the page sends a quiet `SWM macOS runners: fixed. Updates install again.` and clears both files.
  A good pass with no page sends nothing. A failed ntfy delivery is retried on the next pass.
  An env-file line `SWM_UPDATE_STALE_S=<seconds>` is the one knob `install.sh` writes into the updater plist (for a drill).
  The updater needs `NTFY_TOPIC` in its plist, which `install.sh` writes from the env file.
  Until then the updater logs `NTFY_TOPIC is unset` and sends nothing.
  Files from the older updater: `update-fails` is deleted on the next good pass; an `update-alerted` or `update-pending-alerted` left by an older page gets the "fixed" notice.
- The log is `~/Library/Logs/swm-macos-runner-update.log`.

Stop the updater (the supervisor keeps running):

```bash
launchctl bootout gui/$(id -u)/com.smartwatermelon.swm-macos-runner-update
```

With the updater stopped, delete `~/.local/state/swm-macos-runner/update-pending` if it exists, or each supervisor pass waits 900 s.

`install.sh` loads it again. To remove it for good, delete `~/Library/LaunchAgents/com.smartwatermelon.swm-macos-runner-update.plist` after the bootout.

## 4. First build (about 15 min)

The first start builds a local runner image from the pinned base image, so jobs have no image to pull.
It needs 60 GB free on the Tart volume. Watch it:

```bash
tail -f ~/Library/Logs/swm-macos-runner.log
```

`image ... is missing; building it` starts the build. The limit is 2700 s.
A build that fails is a failed pass (`pass failed (start, ...): image ... could not be built`). Fix the cause and wait: the next pass tries again.
If it keeps failing for 1 hour, the supervisor pages `runners keep failing to start` (section 7).

## 5. The TCC Allow, and how a hang shows up

Tart reads and writes `/Volumes/extra-vieille/Caches/tart`. macOS asks once whether `tart` may use that removable volume.
Until someone clicks **Allow**, a launchd job hangs with no log line. The prompt shows on the GUI session only.

- Click **Allow** on the prompt when it shows.
  The grant is keyed to tart's code signature, so it should survive upgrades (not proven until a real upgrade).
- A hang shows up as a Tart call that does not finish in its time limit (`pass failed (hung, ...)` in the log).
  After 1 hour of failed passes the supervisor pages, with a link to this section:
  `SWM macOS runners: Tart is stuck waiting for a permission click, so no runner starts. Jobs move to GitHub-hosted runners. On MIMOLETTE's screen, click Allow.`
- If the prompt is gone: System Settings, Privacy and Security, Files and Folders (or Full Disk Access), and turn `tart` on. Then restart the job:

  ```bash
  launchctl kickstart -k gui/$(id -u)/com.smartwatermelon.swm-macos-runner
  ```

## 6. Hold, release and full stop

**Hold.** Send new jobs to GitHub-hosted runners without touching the supervisor:

```bash
gh variable set SWM_MACOS_RUNNER --org smartwatermelon --visibility all --body macos-26
```

The watchdog sends no alert for a hold and leaves the variable alone. A hold is the only value it never changes.

**Release.** Send jobs to this runner:

```bash
gh variable set SWM_MACOS_RUNNER --org smartwatermelon --visibility all --body mimolette-macos
```

Or set it to `macos-latest`, and the watchdog moves it to `mimolette-macos` after healthy checks.
Unsetting the variable no longer sends jobs to `macos-latest` for long: the watchdog creates it again as `mimolette-macos`
about 20 minutes later, with no alert. To keep jobs hosted, hold.

**After a manual fix.** After you repair the runner by hand, do not wait for the watchdog to recover. Do this:

1. Confirm the runner is up. The supervisor log shows `runner ... handed its JIT config`,
   or the org runners page lists an idle `mimolette-macos` runner.
2. Run this in your own terminal. Agents cannot write org variables:

   ```bash
   gh variable set SWM_MACOS_RUNNER --org smartwatermelon --visibility all --body mimolette-macos
   ```

3. The watchdog sees a change it did not make and resets its miss and good counts.
   If the runner is unhealthy, the watchdog fails over again after 2 bad checks (about 20 minutes).

**Full stop.** Hold first, so no job waits for a runner that is gone, and so the watchdog does not start a failover or move it back.
Set `SWM_MACOS_RUNNER=macos-26` (the Hold command above). Then stop the job:

```bash
launchctl bootout gui/$(id -u)/com.smartwatermelon.swm-macos-runner
```

A running job finishes its teardown first (up to about 330 s; the plist's `ExitTimeOut` is 360 s). The plist stays, so a login or `install.sh` starts it again.
To remove it for good, delete `~/Library/LaunchAgents/com.smartwatermelon.swm-macos-runner.plist` after the bootout.
Stop the updater too (section 3a): the next time it installs new code, `install.sh` loads the supervisor again.

If the supervisor is down while the variable says `mimolette-macos`, jobs wait until the watchdog sees two checks with no runner
(about 20 to 30 minutes) and sets `macos-latest`. A hold avoids that wait. The watchdog also moves the variable back to
`mimolette-macos` once the runner is healthy again, so a hold is the only lasting way to keep jobs hosted. To stop the watchdog
for this pool, see "To stop one pool" in `docs/runbooks/nos-runner.md`, section 7.

## 7. Alerts and logs

All alerts go to the NOS ntfy topic. Every text for this pool starts with `SWM macOS runners`.
A page is ntfy priority 4 and carries a tap-through link (ntfy `Click`) to the runbook section for its fault.
A "fixed" notice is quiet (priority 2) and goes out only when the same sender paged for that incident. Each send logs a line
that starts `ALERT class=`; a send held back because the incident already paged logs `ALERT class=none`.

**The supervisor's 1-hour clock.** The supervisor sends no page at once, for any cause. The clock starts at the first failed pass, of any cause.
A change of cause does not reset it. Only a runner that is up resets it: its job command has run for `SWM_UPDATE_IDLE_CHECK_S` (300 s)
after the JIT handoff, or ended on its own (a job ran, or an idle or `SWM_JOB_MAX_S` end). A runner that exits at once does not count.
When the failure has lasted 1 hour (`SWM_PAGE_AFTER_S`, 3600 s), it sends one page that names the cause of the latest failed pass.
The clock is `since=` in `~/.local/state/swm-macos-runner/slot`, so a restart of the supervisor does not reset it.
After three failed passes in a row the supervisor waits `SWM_BACKOFF_S` (600 s) between passes, but it wakes at the 1-hour mark to send the page.
The first runner up after a page sends `SWM macOS runners: fixed. A runner is up again.`

Supervisor pages (cause in the log, then text and link):

- `firewall`: `SWM macOS runners: the firewall guard that keeps job VMs off the home network is not confirmed, so no runner starts. Jobs move to GitHub-hosted runners. Read the guard log.`
  The guard's ok file is missing or older than 10 minutes, or the IPv6 ok file was not renewed after the VM started.
  The guard log is `/var/log/nos-runner-pf.log` (section 2). Links here.
- `network`: `SWM macOS runners: a job VM got an address outside the guarded network, so no runner starts. Jobs move to GitHub-hosted runners. On MIMOLETTE run: container system start`
  Links to section 11.
- `disk`: `SWM macOS runners: the macOS VM disk is below 60 GB free or did not answer, so no runner starts. Jobs move to GitHub-hosted runners. Free disk space.`
  Links to section 12.
- `hung`: `SWM macOS runners: Tart is stuck waiting for a permission click, so no runner starts. Jobs move to GitHub-hosted runners. On MIMOLETTE's screen, click Allow.`
  Links to section 5.
- `key`: `SWM macOS runners: the supervisor cannot sign in to GitHub, so no runner starts. Jobs move to GitHub-hosted runners. Check its key in the Keychain.`
  The supervisor could not mint a `swm-runner` token. Links to section 1.
- `start`: `SWM macOS runners: runners keep failing to start. Jobs move to GitHub-hosted runners. Read the log: tail -f ~/Library/Logs/swm-macos-runner.log`
  Any other cause: a failed image build (section 4), a runner from the last slot that GitHub will not delete (HTTP 422 while it shows busy),
  no IP, a guest that is not ready, a runner that exits at once, or a failed reload of the updater (section 3a). Links here.

The updater's page and its "fixed" notice are in section 3a.

The watchdog Worker sends these for this pool, from the same ntfy topic. It sends no alert when it moves jobs to GitHub-hosted runners, or back.

- `SWM macOS runners are down and the switch to GitHub-hosted runners failed, so jobs are stuck. On the page this opens, set SWM_MACOS_RUNNER to macos-latest.`
  A page at once. It links to the smartwatermelon org's Actions variables page.
- `SWM macOS runners have been off for 4 hours; jobs run on GitHub-hosted runners. Open the runner log on MIMOLETTE to find the cause.`
  A page, once per incident. Links here. One long outage can send two pages: the supervisor's cause page at 1 hour and this one at 4 hours.
- `SWM macOS runners went down 3 times in 24 hours; jobs moved to GitHub-hosted runners each time. Open the runner log on MIMOLETTE to find the repeating cause.`
  A page on the third switch to GitHub-hosted runners inside 24 hours. Links here.
- `The SWM macOS runners' watchdog has not worked for 1 hour: GitHub refused its key. It cannot move jobs if the runners fail. Check its GitHub App and key.`
  A page. Links to section 10.
- `The SWM macOS runners' watchdog has not worked for 1 hour: GitHub or the network did not answer. It cannot move jobs if the runners fail. Check githubstatus.com.`
  A page. Links here.
- `SWM macOS runners: fixed. The problem in the last page has cleared.` Quiet, after one of the pages above except the 3-times page.
- `SWM macOS runners drill: watchdog alert path. No action needed.` and, as a page, `SWM macOS runners drill: watchdog page path. No action needed.`
  Drills (`docs/runbooks/nos-runner.md`, section 8).

**An image rebuild moves jobs to GitHub-hosted runners for a while.** This is expected. The runner has one slot, and it is offline
while the image builds (about 15 minutes) or while an update waits (up to 900 s). Two checks 10 minutes apart can both find
no runner, so the watchdog fails over to `macos-latest`, then moves back after the runner returns. It sends no alert for either move.
Between the two, new jobs run on GitHub-hosted runners, and a queued job is cancelled and re-run there. A gap between jobs
(teardown, clone, boot) is shorter than 10 minutes and does not trigger it. Each rebuild counts as one switch,
so three rebuilds in 24 hours send the "went down 3 times" page.

**Lost-run re-runs.** A restart of the supervisor (an update, `kickstart`, a logout) stops the job on the runner.
The watchdog finds such a run and re-runs its failed jobs once. It sends no alert: a re-run after a restart is routine
and the restart is already visible. The Worker logs `lost runner re-run: <repo>#<run id>` (and `... re-run failed: ...`).
A run counts as lost when all of these hold:

- It is attempt 1, ended in `failure`, ran in the same repo as its head (not a fork), and its actor is not `dependabot[bot]`.
- A job on the `mimolette-macos` label failed with no failed step. A real test failure has a failed step and is not re-run.
  A cancelled run, and a job that the fork guard denied, are not re-run either.

At most one re-run per run: attempt 2 is never re-run. The watchdog looks 6 hours back, a few repos per tick.
It keeps its checked runs in the KV key `swm-macos:lostChecked`, with a `_cursor` field (the rotation base: which repo a given tick starts at).
The key is written only when its runs change or a tick lists fewer repos than planned, not on every tick.
Entries are dropped after 6 hours. To see a re-run, read the Worker's logs, or look for attempt 2 on the run.
This rule was written from a guess about how GitHub marks a stopped job, and the restart drill is its first proof.

The log is `~/Library/Logs/swm-macos-runner.log`. Key lines:

- `runner ... handed its JIT config`: the runner may be idle or busy; it is waiting for a job or running one (`job=1`).
- `update pending; waiting ...` / `update installed or withdrawn` / `update still pending after ...`: the supervisor held a pass for the updater.
- `update pending and runner N idle ...` / `runner ... ended idle for the pending update`: an idle runner made way for an update.
- `runner N idle for S s (limit L s); ending VM ...` / `runner ... ended idle after SWM_IDLE_MAX_S`: a runner waited `SWM_IDLE_MAX_S` (default 3600, `0` disables) after its JIT handoff with no job, so the supervisor deregistered it and starts a fresh VM. Not a failure. `idle past SWM_IDLE_MAX_S but runner N not deleted (HTTP 422 ...)` means it was running a job and keeps it; that line shows once per runner. The limit is checked every `SWM_UPDATE_IDLE_CHECK_S`, so `SWM_UPDATE_IDLE_CHECK_S=0` turns it off too.
- `runner ... finished its job`: a job ended.
- `pass failed (<cause>, try N, failing for S s): ...`: a failed pass, its cause (`firewall`, `network`, `disk`, `hung`, `key`, `start`), and how long the incident has lasted.
- `fails in a row; next pass in N s`: the supervisor is backing off. `page due in N s; next check then`: it wakes early to send the page.
- `runner ... is up; failing since N min, clock reset`: a runner came up and ended the incident.
- `reloaded com.smartwatermelon.swm-macos-runner-update because its plist changed` / `updater plist changed but ... is running; reload waits for a later pass`: section 3a.
- `sweep: removing leftover VM ...`: it deleted a VM an earlier run left. Normal after a stop.
- `the Linux runners' gateway 192.168.64.1 is on no host interface; waiting up to 600 s ...`, `... did not come within 600 s; starting the macOS VM anyway`,
  `the Linux runners asked for an ordered network rebuild (request N)`, `network rebuild requested and runner N idle ...`: the start order rule and the rebuild hand-off (section 13).
- `stopping on SIGTERM`: someone stopped the job.

## 8. Cleanup of the spike files and the internal image copy

Andrew's OK is needed first. The spike left two things on MIMOLETTE's internal disk:

- A copy of the base image in `~/.tart` (about 33 GB). `TART_HOME` is now on the external disk, so the copy is not used.
- Test files in `~/.local/state/tart-spike/`.

List both before you remove anything:

```bash
TART_HOME="$HOME/.tart" tart list
du -sh "$HOME/.tart"
ls -la "$HOME/.local/state/tart-spike/"
```

Check that the list shows only spike images and nothing the supervisor uses. Then delete each VM or image by the name `tart list` printed:

```bash
TART_HOME="$HOME/.tart" tart delete <name>
```

Delete the spike files with `rm` on the names `ls` printed, then remove the empty folder with `rmdir`.
The supervisor's own images are in `/Volumes/extra-vieille/Caches/tart`. Do not touch them.

## 9. Routing

A workflow that runs on this pool uses this `runs-on`, word for word. Forks and Dependabot go to GitHub-hosted runners.
Everything else uses the pool variable, then GitHub-hosted:

```yaml
runs-on: ${{ (((github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != github.repository) || github.actor == 'dependabot[bot]' || github.event.pull_request.user.login == 'dependabot[bot]') && 'macos-latest') || vars.SWM_MACOS_RUNNER || 'macos-latest' }}
```

Why each part is there:

- **`github.event_name == 'pull_request' && head.repo.full_name != github.repository`.** A pull request from a fork must not run
  code on MIMOLETTE. The event-name test keeps a `push` (which has no PR head) from reading as a fork.
- **A deleted fork.** When the fork is gone, `head.repo` is null. It compares unequal, so the run goes hosted. That is the safe side.
- **`github.actor == 'dependabot[bot]'`.** Dependabot runs go hosted. `github.actor` stays the same on a re-run,
  so a re-run of a Dependabot run stays hosted too.
- **`github.event.pull_request.user.login == 'dependabot[bot]'`.** This catches the case that `actor` misses:
  Andrew pushing to a Dependabot branch. Each of the two tests catches a case the other misses.
  The same pair is in `github-workflows/.github/workflows/dependabot-auto-merge.yml`.
- **`&& 'macos-latest'`.** When any of the above holds, the run is hosted, whatever the variable says.
- **`|| vars.SWM_MACOS_RUNNER`.** Otherwise the variable picks the runner, so a failover or a hold works with no workflow change.
- **`|| 'macos-latest'`.** The variable is unset: hosted. This is the fail-safe.

Do not use this expression in a workflow that triggers on `pull_request_target` or `workflow_run`. In those events
`github.event.pull_request` is not the fork's head, so the test is not a safe guard. The fork-guard hook on the VM
(`scripts/swm-macos-runner/guest/`) is a second layer and does not replace it.

## 10. The watchdog App

The Worker uses its own GitHub App for this pool, `swm-runner-watchdog`, so a leaked key reaches only its permissions.
Andrew creates it in the GitHub UI (smartwatermelon org, Settings, Developer settings, GitHub Apps):

1. Name `swm-runner-watchdog`. Webhook off. "Only on this account".
2. Permissions, and nothing else: Organization **Self-hosted runners: Read**, Organization **Variables: Read and write**,
   Repository **Actions: Read and write** (Metadata read is automatic).
   There is no Checks read: the lost-run test uses the jobs API only.
3. Install it on smartwatermelon, **All repositories**. A smaller selection gives fewer repos and no error.
4. Note the App ID and the installation ID (from the installation URL), generate a private key, then follow
   `docs/runbooks/nos-runner.md` section 3 (convert the key) and section 7 (the three `SWM_*` secrets).

Check the key by minting a token only through the Worker. Never read `swm-macos:token`: it holds a live installation token.

## 11. A job VM is on the wrong network

The pf rules that keep job VMs off the home network cover only `192.168.65.0/24`. When a new VM gets any other address,
the supervisor deletes it before it hands over a runner, and the pass fails with the cause `network`. The log shows
`VM mimolette-macos-... has IP '...', outside 192.168.65.0/24`. Every pass tries again, so the fault clears by itself once VMs get the right address.
After 1 hour the supervisor pages, with a link to this section.

Seen on 2026-12-01 at 11:03 PST: the VM got `192.168.64.3`. The Apple container service (the NOS Linux runners' VM system)
had not answered since 2026-11-30, so no NOS VM held `192.168.64.0/24`, and Tart took that subnet.
The fault cleared after `container system start`. That link is not proven: the cause is a guess from one event.

The first thing to try, in a terminal on MIMOLETTE:

```bash
container system start
```

It cleared the fault once, on 2026-12-01. Then watch the log for `runner ... handed its JIT config`:

```bash
tail -f ~/Library/Logs/swm-macos-runner.log
```

If the VMs still get the wrong address, no other fix is known yet. Do not widen the pf rules to the other subnet: they exist to keep job VMs off the LAN.
The NOS runbook (`docs/runbooks/nos-runner.md`) covers the container service.

## 12. Disk low on the macOS VM disk

Before each VM, the supervisor checks free space on the Tart volume, `/Volumes/extra-vieille/Caches/tart` (`TART_HOME`).
It starts no VM when less than 60 GB is free (`SWM_MIN_FREE_GB`), or when `df` does not answer in 20 s (`SWM_DF_LIMIT_S`).
The pass fails with the cause `disk`, and after 1 hour the supervisor pages, with a link to this section.

See how much is free, and whether the volume answers:

```bash
df -h /Volumes/extra-vieille/Caches/tart
```

If `df` hangs or the path is missing, the volume is not mounted or not answering. Fix that first.

To see the images and VMs on the volume:

```bash
TART_HOME=/Volumes/extra-vieille/Caches/tart tart list
```

The scripts have no cleanup command. They already remove what is theirs to remove: each pass deletes leftover `mimolette-macos-*` VMs,
and a good image build deletes the older `swm-macos-runner-*` images. What is left is the current runner image, the base image Tart pulled,
and anything else on the volume. Free space by hand. If you delete the current runner image, the next pass builds it again (about 15 minutes, section 4).

## 13. Start order: the Linux runners' network first

The NOS Linux runners and this runner share MIMOLETTE. When this runner's VM network is built while the Linux network
has no VM, the two networks share one host bridge. Then whichever side starts a VM last holds the gateway, the other
side's VM runs on with no network, and any VM stop on either side can remove the bridge for both. The fault is
symmetric: on 2026-12-02 the Linux runners lost their gateway (192.168.64.1); in the 2026-12-03 drill this runner lost
its own (192.168.65.1) and went offline for an hour. The only repair that works: both sides at zero VMs at once, the
Linux runners first, then this runner. Restarting only this supervisor does NOT repair it: on 2026-12-03 that removed
the shared bridge, and the Linux gateway with it. Details, the holder VM and the manual steps:
`docs/runbooks/nos-runner.md`, section 13.

Re-test the whole workaround when MIMOLETTE gets macOS 27.3 (upstream apple/container issue 2051), as section 13 of
`docs/runbooks/nos-runner.md` says. Other Tart network modes (for example bridged or softnet) are deferred until then.

**Off by default since 2026-12-15.** The start-order wait below does not run unless `SWM_LINUX_GW_WAIT_S` is above 0. The
default is now 0. macOS 27.3 kept two separate bridges in two tests (2026-12-14, and 2026-12-15 from a fresh boot with the
macOS network first). The wait stays in the code for a soak of about 2 weeks. The holder VM, the canary and the automatic
ordered rebuild stay on during the soak.

**Turn it back on:** put `SWM_LINUX_GW_WAIT_S=600` in `~/.config/nos-runner/env` on MIMOLETTE and run `install.sh`
(section 3), which writes it into the plist. The text below describes the rule when it is on.

**The rule.** Just before a Tart VM boots (`tart run` for a job VM, or the image build), the supervisor checks the host's
interface addresses (`ifconfig`; it does not depend on a bridge name). It boots the VM only when an interface holds
`SWM_LINUX_GW` (192.168.64.1). If the address does not come within `SWM_LINUX_GW_WAIT_S` (600 s), it boots the VM anyway,
for example when the Linux supervisor is stopped on purpose. It then writes `~/.local/state/swm-macos-runner/linux-gw-gave-up`
and does not wait again until it sees the address. The wait never fails the pass. If `ifconfig` fails, it does not wait.
A value of `SWM_LINUX_GW_WAIT_S` that is not whole seconds is logged and treated as 0 (the default, rule off). With the rule on, a typo therefore switches it off, and the log line says so.
The Linux supervisor's holder VM keeps 192.168.64.1 up at all times, also while the Linux supervisor is stopped, so
this wait is normally short.

**Turn it off** when the Linux runners no longer run on this machine. Either put this line in `~/.config/nos-runner/env` and run
`install.sh` (section 3), which writes it into the plist:

```text
SWM_LINUX_GW_WAIT_S=0
```

or set `SWM_LINUX_GW_WAIT_S=0` (or an empty `SWM_LINUX_GW`) in `scripts/swm-macos-runner/config.sh` and let the updater install it.
`install.sh` takes only `SWM_<NAME>_S=<seconds>` lines, so the addresses can be changed only in `config.sh`.
The rebuild hand-off below stays on: with no Linux supervisor on this machine, no request is written.

**Its own gateway.** During a job, every `SWM_NET_CHECK_S` (15 s), the supervisor checks for `SWM_GW` (192.168.65.1) on a
host interface. When it is missing while the VM runs, it writes `~/.local/state/runner-net/macos-gw-missing`
(`state=missing`, `vm=`, `beat=`) and logs it once. It does the same when a new VM got no IP within 180 s while
`tart run` still ran. The Linux supervisor counts each new report toward its ordered rebuild, which it alone starts,
within its limit of 2 per 24 hours. When the address is back, the supervisor removes the file. The job itself goes on:
the report never ends a VM by itself. A VM with no gateway does not count as "a runner is up" for the 1-hour clock.
Turn the report off with an empty `SWM_GW` in `config.sh`.

**The rebuild hand-off.** When the Linux supervisor rebuilds, it writes `~/.local/state/runner-net/rebuild-request` and
renews its `beat=` every pass. This supervisor then:

- During a job, reads the request every `SWM_NET_CHECK_S` (15 s) and at once deletes its runner at GitHub. GitHub refuses
  (HTTP 422) while the runner runs a job; it tries again every `SWM_UPDATE_IDLE_CHECK_S` (300 s). This supervisor does
  not cut the job short, but the Linux supervisor does: when this supervisor has not answered 120 s after the request
  began, the Linux supervisor stops this runner's VM (`tart stop mimolette-macos-<epoch>`) once for that request, and
  the job is lost (owner decision 2026-12-04). This supervisor then sees its job end with an error (it logs one failed
  start), deletes its runner at GitHub, and holds the next boot as below. A Tart VM that is not this runner's is never stopped: it blocks the rebuild, and the Linux side sends
  L-FOREIGN (`docs/runbooks/nos-runner.md`, sections 8 and 13). On success it ends the VM, as for an update. Before 2026-12-03 it read the request only every 300 s, so it
  never saw a request that lived 80 s, and its VM ran on with no network.
- Before the next VM boots, answers `state=released` in `~/.local/state/runner-net/macos-ack` and holds until the request is gone.
  It writes `released` only there, while no VM of its runs. The Linux supervisor starts its VMs only on that answer and
  when no `tart run` process is left.
- Answers `state=running` when it starts, and `state=stopped` when it exits on SIGTERM (after its VM is gone), so a
  stopped macOS supervisor does not hold a rebuild up. A crashed one answers nothing; after 120 s with no answer and no
  `tart run` process, the Linux side goes on without it. While a VM of this runner still runs, the Linux side stops it
  once, as above.
- Ignores a request whose `beat=` is `SWM_NET_STALE_S` (1200 s) old or more, so a crashed Linux supervisor cannot hold this runner.
  A hold lasts at most `SWM_NET_HOLD_MAX_S` (3600 s). After that the supervisor ignores that request for good
  (its id is in `~/.local/state/swm-macos-runner/rebuild-capped`) and answers `state=capped`: it holds no later VM start
  and ends no later runner.

`SWM_NET_CHECK_S` is a whole number of seconds and can go in `~/.config/nos-runner/env` like `SWM_LINUX_GW_WAIT_S`.

While it holds, this runner is offline, so the watchdog may move `SWM_MACOS_RUNNER` to `macos-latest` and back, with no alert.
