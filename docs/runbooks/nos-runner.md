# NOS runner: install, operate, undo

Private nightowlstudiollc CI jobs run on MIMOLETTE, in one Apple container VM per job.
The `NOS_RUNNER` org variable picks the runner label: `mimolette` or `ubuntu-latest`.
A supervisor on MIMOLETTE keeps two runner slots up. A Cloudflare Worker, the watchdog,
checks every 10 minutes and moves the variable to `ubuntu-latest` when the runner is down.
The same Worker also watches the smartwatermelon macOS pool, on its own cron (section 7).
Design: `docs/superpowers/specs/2026-11-10-nos-self-hosted-runner-design.md`.

## 1. The two GitHub Apps

Andrew creates both in the GitHub UI and installs them on nightowlstudiollc only.

| App | Permissions | Key lives in |
|---|---|---|
| `nos-runner` (App ID 5703224, installation 180668548) | org: Self-hosted runners write, Variables write | MIMOLETTE login Keychain |
| `nos-runner-watchdog` | org: Self-hosted runners read, Variables write; repos: Actions write | Worker secret |
| `swm-runner-watchdog` (smartwatermelon, for the macOS pool) | org: Self-hosted runners read, Variables write; repos: Actions write | Worker secrets `SWM_*` |

`swm-runner-watchdog` has the same permissions as `nos-runner-watchdog`, and no more.
It is installed on smartwatermelon, not nightowlstudiollc. Its setup is in `docs/runbooks/swm-macos-runner.md` (section 10).

A leaked key reaches only that App's permissions.

Install each watchdog App on **All repositories** of its org. With a smaller selection,
the watchdog sees fewer repos and reports no error.

## 2. Store the supervisor key in the Keychain

Back up and verify the MIMOLETTE login Keychain before any change, and verify it after.

The supervisor reads the key from Keychain item `nos-runner-app-key`, account `nightowlstudiollc`.
The item holds the PEM as base64 text, on one line.

1. Back up the login Keychain and confirm the backup opens.
2. Make the base64 text of the downloaded PEM. Do not paste the PEM in chat.
3. Add the item in Keychain Access. The `security -w` prompt cuts text at 128 characters, so do not use it.
4. Check the item. This prints nothing when the key is a valid private key:

   ```bash
   security find-generic-password -s nos-runner-app-key -a nightowlstudiollc -w | base64 -d | openssl pkey -noout
   ```

   If macOS asks whether `security` may read the item, choose **Always Allow**.
   The supervisor reads it under launchd, where a prompt would block it with no window (not yet verified).
5. Verify the Keychain again, then delete the PEM file.

## 3. Prepare the watchdog keys

The Worker needs each key as PKCS8. Convert each PEM once.

NOS:

```bash
openssl pkcs8 -topk8 -nocrypt -in nos-runner-watchdog.pem -out nos-runner-watchdog.pkcs8.pem
```

smartwatermelon (macOS pool):

```bash
openssl pkcs8 -topk8 -nocrypt -in swm-runner-watchdog.*.pem -out swm-runner-watchdog.pkcs8.pem
op document create swm-runner-watchdog.pkcs8.pem --title swm-runner-watchdog-pkcs8 --vault Automation
```

Set the contents as the Worker secret `APP_KEY_PKCS8` (NOS) or `SWM_APP_KEY_PKCS8` (macOS) (section 7).
Keep the PEM until the secret works, then delete both files.

## 4. First install on MIMOLETTE

Run these in a terminal on MIMOLETTE, in a GUI login session.

1. Clone dev-env to the path the updater uses. Use HTTPS: the repo is
   public, and the updater pulls under launchd with no SSH agent.

   ```bash
   git clone https://github.com/smartwatermelon/dev-env ~/.local/share/dev-env
   ```

2. Install the pf guard once, as root. It blocks job VMs from the LAN.
   The guard runs every 60 s and loads the NOS anchors and the Tart anchors (`swm-tart.pf`, `swm-tart-v6.pf`)
   for the smartwatermelon macOS runner:

   ```bash
   sudo /bin/bash ~/.local/share/dev-env/scripts/nos-runner/net/install-pf.sh
   ```

3. Install the LaunchAgents as the login user, not root:

   ```bash
   /bin/bash ~/.local/share/dev-env/scripts/nos-runner/install.sh
   ```

The image builds on first install. This takes about 3 minutes.

The ntfy topic is a secret. Never commit it.
Put `NTFY_TOPIC=<topic>` in `~/.config/nos-runner/env` (mode 0600),
or pass `NTFY_TOPIC` as an environment variable to `install.sh`, which saves it there.
Without a topic, `install.sh` warns and no alerts go out.

After a reboot, the supervisor needs a GUI login before `container` runs.
Until someone logs in, the Worker sees no runner and falls back to GitHub-hosted runners.

## 5. Updates

The updater LaunchAgent runs every 600 s. It pulls the clone and runs `install.sh` when `scripts/nos-runner/` changed.

- **Script change.** The supervisor restarts on SIGHUP. It finishes its pass and exits.
  The variable and the VMs are untouched, so there is no failover and no alert.
- **Image change.** The image tag is `nos-runner:<RUNNER_VERSION>-<hash>`. The hash covers every file
  in `scripts/nos-runner/image/`, so any change there (not only a version bump) builds a new image.
  `install.sh` builds it first, then writes the tag to `image.tag` in libexec, where the supervisor reads it.
  That is a script change, so the restart is SIGHUP and there is no failover.
  Old image tags are not removed. Remove them by hand when disk is low.
- **Plist change.** `install.sh` runs `bootout` and `bootstrap`. Before `bootout` it writes
  `~/.local/state/nos-runner/planned-stop`, so the supervisor's SIGTERM keeps `NOS_RUNNER` and sends no alert.
  The marker is removed once the job is gone, and the supervisor ignores one older than its shutdown window.
  If `bootstrap` then fails, the watchdog sees the runner offline and fails over.
- **Any other SIGTERM** (`launchctl bootout` by hand, a logout) fails over to `ubuntu-latest`, then recovers.
  No push goes out for the switch. The log shows `NOS_RUNNER set to ubuntu-latest (was …): supervisor stopped`.
  During a hold, the supervisor leaves the variable alone. Recovery can take up to about 160 minutes.
  To end it sooner, see "After a manual fix" in section 6.
- **Updater plist change.** A job cannot reload itself. When `install.sh` runs from the updater and the updater's
  plist changed, it writes the new plist and leaves the marker
  `~/.local/state/nos-runner/pending/load-com.nightowlstudio.nos-runner-update`.
  On its next pass (about 30 s) the supervisor, a separate job, reloads the updater: `bootout`, a wait until the job
  is gone, then `bootstrap`. It removes the marker only after `bootstrap` works, and it never reloads its own job.
  A failed reload keeps the marker, logs `cannot reload com.nightowlstudio.nos-runner-update`, and counts as a failed pass.
  After 1 hour of failed passes the supervisor sends its "new runners keep failing to start" page (section 8).
  No push asks you to run `install.sh`. A hand run of `install.sh` (section 4, step 3) also loads the updater and removes the marker.
- **Runner image missing (page L-IMAGE).** The supervisor found no image for the tag in `image.tag`.
  Run `install.sh` on MIMOLETTE (section 4, step 3): it builds a missing image before anything else (about 3 minutes).
- **Updater fails for 24 hours (page LU-STALE).** A pass fails when the git fetch or fast-forward fails,
  the revision cannot be read, or `install.sh` fails. The first failed pass after a good one writes its time to
  `~/.local/state/nos-runner/update-fail-since`. When no pass has been good for 24 hours, the updater sends one page:
  "NOS Linux runners: the updater has failed for 24 hours, so the runners keep old code. Read the log: tail -n 50
  ~/Library/Logs/nos-runner-update.log". It links to this section and writes `update-alerted`; later failures stay quiet.
  The first good pass after that sends "NOS Linux runners: fixed. The updater works again." (quiet) and clears both files.
  A good pass with no page sends nothing. A failed ntfy delivery is tried again on the next failed or good pass.
  To find the cause, read the log; for `git update failed`, see the last line of section 9.
  `NOS_UPDATE_STALE_S` overrides the 24 hours, but `install.sh` does not carry it into the plist: a hand edit of the
  plist lasts only until the next `install.sh`.
  The updater needs `NTFY_TOPIC` in its plist, which `install.sh` writes from the env file.
  Without it the updater logs `NTFY_TOPIC is unset` and sends nothing.
- On a quiet night the supervisor restarts each slot about hourly (`NOS_IDLE_MAX_S`). That is normal.
- A pf rule change needs `install-pf.sh` again with sudo. The updater never touches root files.

## 6. Hold, release and full stop

Setting `NOS_RUNNER=ubuntu-latest` is not a lasting undo.
The watchdog sees a healthy runner and moves the variable back to `mimolette` after healthy checks.

**Hold.** Set the org variable `NOS_RUNNER` to `ubuntu-24.04`.
CI runs on GitHub-hosted runners. The watchdog leaves the variable alone and sends no push.
Any value other than `mimolette`, `ubuntu-latest` or unset counts as a hold.
The supervisor also leaves a hold alone: a self-check failure or a SIGTERM does not change it.

**Release.** Set `NOS_RUNNER` to `ubuntu-latest`.
The watchdog moves it back to `mimolette` after healthy checks.

**After a manual fix.** After you repair the runner by hand, do not wait for the watchdog to recover. Do this:

1. Confirm both slots are up. The supervisor log shows `started mimolette-N-…` for each slot,
   or the org runners page lists 2 idle `mimolette` runners.
2. Run this in your own terminal. Agents cannot write org variables:

   ```bash
   gh variable set NOS_RUNNER --org nightowlstudiollc --body mimolette
   ```

3. Expect no "recovered" alert, because the watchdog sees a change it did not make and resets its miss and good counts.
   If the runners are unhealthy, the watchdog fails over again after 2 bad checks (about 20 minutes).

**Full stop.** Do all three, in this order:

1. Hold: set `NOS_RUNNER=ubuntu-24.04`.
2. Stop both LaunchAgents. The hold stays set:

   ```bash
   launchctl bootout "gui/$(id -u)/com.nightowlstudio.nos-runner"
   launchctl bootout "gui/$(id -u)/com.nightowlstudio.nos-runner-update"
   ```

3. Disable the Worker cron (section 7, step 5).

## 7. Deploy the watchdog Worker

One Worker watches both pools. Each pool has its own cron, so each tick gets its own subrequest and CPU budget:

| Pool | Cron | Variable | KV keys | App secrets |
|---|---|---|---|---|
| NOS | `*/10 * * * *` | `NOS_RUNNER` | unprefixed: `state`, `token`, `pendingReruns`, `skips`, `drill` | `APP_ID`, `INSTALLATION_ID`, `APP_KEY_PKCS8` |
| smartwatermelon macOS | `5,15,25,35,45,55 * * * *` | `SWM_MACOS_RUNNER` | prefixed `swm-macos:` | `SWM_APP_ID`, `SWM_INSTALLATION_ID`, `SWM_APP_KEY_PKCS8` |

`NTFY_TOPIC` and `NTFY_TOKEN` are shared. Each alert text names its pool: "NOS Linux runners" or "SWM macOS runners".
The two crons never fire in the same minute. `scheduled()` picks the pool from `event.cron` and matches it exactly.
Both crons must fire every 10 minutes: each pool's repo rotation predicts a tick's first repo from the tick time in 10-minute steps (`PERIOD_MS`),
so a quiet tick writes no KV except a new token. `state` is written only when its content changes.
A tick with no cron (a manual run) is the NOS pool. A cron that no pool owns logs `unknown cron` and does nothing.

Deploy with wrangler (it calls the Cloudflare API), never the dashboard. Run each command
from `workers/nos-runner-watchdog/`, logged in to the nightowlstudio account (`npx wrangler@4 whoami`).
First deployed 2026-11-12. The macOS pool was added after that.

1. The KV namespace `nos-runner-watchdog-state` exists. Its ID is in `wrangler.toml`, binding `STATE`.
   To make a new one: `npx wrangler@4 kv namespace create nos-runner-watchdog-state`, then update the ID.
2. Check the account's Cron Trigger count before the first deploy with two crons: the Free plan allows 5 across the account.
   This Worker now uses 2. Count the others in the dashboard (Workers and Pages). It must be 4 or fewer before the deploy.
3. Set the secrets before the deploy when you add a pool, so the old code ignores them.
   Set the five NOS secrets from 1Password, piped so they never print:

   ```bash
   printf '%s' <app-id> | npx wrangler@4 secret put APP_ID
   printf '%s' <installation-id> | npx wrangler@4 secret put INSTALLATION_ID
   op document get nos-runner-watchdog-pkcs8 --vault Automation | npx wrangler@4 secret put APP_KEY_PKCS8
   op read op://Automation/nos-runner-ntfy-topic/password | tr -d '\n' | npx wrangler@4 secret put NTFY_TOPIC
   op read op://Automation/nos-runner-ntfy-token/password | tr -d '\n' | npx wrangler@4 secret put NTFY_TOKEN
   ```

   The watchdog App is ID 5732501, installation 181333652. The ntfy topic is only for this runner.
   `NTFY_TOKEN` is an access token for the paid ntfy.sh account (Supporter tier).
   Without it, ntfy.sh counts Worker posts against one quota shared by all of Cloudflare and returns 429.
   Even with it, ntfy.sh drops about half of the connections from Workers (HTTP 522 after about 20 s),
   so the Worker tries each alert up to 3 times (measured 2026-11-12).

   Set the three macOS secrets:

   ```bash
   printf '%s' <app-id> | npx wrangler@4 secret put SWM_APP_ID
   printf '%s' <installation-id> | npx wrangler@4 secret put SWM_INSTALLATION_ID
   op document get swm-runner-watchdog-pkcs8 --vault Automation | npx wrangler@4 secret put SWM_APP_KEY_PKCS8
   ```

   A macOS pool with any of its three secrets missing stays silent: it logs `pool swm-macos not configured`,
   makes no KV write and sends no alert. So a partial set, or a deploy before the secrets, is safe but also does nothing.
   Only the macOS pool is quiet this way. The NOS pool keeps its alert path, so a lost NOS secret still pages
   after about 1 hour of skipped checks (W-BLIND-KEY or W-BLIND-OTHER, section 8).
4. Upload the Worker and both crons: `npm test && npx wrangler@4 deploy`.
   The output lists both crons under the triggers. They come from `wrangler.toml`.
   `workers_dev = false`, so the Worker has no public URL.
5. Check both pools after 20 minutes: `npx wrangler@4 kv key list --binding STATE --remote` lists `state` and `swm-macos:state`.
   - Never `kv key get token` or `kv key get swm-macos:token`: those keys hold live installation tokens.
   - **NOS tick at a `:x0` minute.** After a deploy that changes the crons, check that a NOS tick at a `:00`, `:10`, ... minute still runs:
     watch `npx wrangler@4 tail` through one such minute. The tail is the proof. Workers Logs (`[observability]` in `wrangler.toml`) now also keeps the `tick {...}` line of each tick that reached a decision
     (a tick whose input failed logs only a `tick skipped` line; a failed variable write logs both; dashboard: Workers & Pages > nos-runner-watchdog > Observability / Logs); both plans retain it for 7 days (Free ingests up to 0.5 GB a day, shared across the account; Paid 5 TB; checked 2026-12-14 against [Observability pricing](https://developers.cloudflare.com/observability/pricing/) and [Workers Logs limits](https://developers.cloudflare.com/workers/observability/logs/workers-logs/); this pricing applies from 2026-12-01). `state` is written only when it changes, so
     `kv key get state --binding STATE --remote` shows the current `lastVar` but not that the last tick ran.
     Cron dispatch matches `event.cron` exactly, and a mismatch would make the NOS pool fall silent.
   - If `SWM_MACOS_RUNNER` is unset, about 20 minutes after the deploy the watchdog creates it as `mimolette-macos`.
     It sends no push for that. No workflow reads the variable until a pilot switches to it.
6. To stop one pool (full stop), take its cron out of `wrangler.toml` and run `npx wrangler@4 triggers deploy`.
   The other pool keeps running.
   - NOS: remove `"*/10 * * * *"` from `crons`.
   - macOS: remove `"5,15,25,35,45,55 * * * *"` from `crons`.

   To stop both, set `crons = []`. Put the crons back and run the command again to start. (Not yet tested.)
   A stopped watchdog does not move a variable back, so hold the variable first (section 6, and section 6 of the macOS runbook).

## 8. Alerts

All pushes go to the ntfy topic. The topic also carries the SWM macOS runners' pushes
(`docs/runbooks/swm-macos-runner.md`, section 7, lists them).
The rules are in `docs/superpowers/specs/2026-12-01-runner-alert-rules-v2.md`:

- A **page** (ntfy priority 4, makes a sound) says what is broken and where to look.
  Each page carries a link (ntfy `Click`): tap the notification to open the runbook section for that fault.
- A **"fixed" notice** (priority 2, quiet) goes out only when the same sender paged for that incident.
- No push goes out at a failover. Jobs move to GitHub-hosted runners and nothing pages until a limit below is reached.
- Every push logs `ALERT class=<page|quiet> pool=nos kind=<kind>`. An event that sends nothing logs `ALERT class=none pool=nos kind=<kind>`.

**Watchdog (the Cloudflare Worker), NOS Linux runners:**

- **W-BLOCKED**, at once: the runners are unhealthy and the watchdog's own switch to the hosted runner failed.
  Link: the org's Actions variables page, `https://github.com/organizations/nightowlstudiollc/settings/variables/actions`
  (this URL form is not yet checked in a browser).
  "NOS Linux runners are down and the switch to GitHub-hosted runners failed, so jobs are stuck. On the page this
  opens, set NOS_RUNNER to ubuntu-latest."
- **W-LONG**, once per incident: `NOS_RUNNER` is still on the hosted runner 4 hours after the watchdog first read it there.
  Link: section 9.
  "NOS Linux runners have been off for 4 hours; jobs run on GitHub-hosted runners. Open the runner log on MIMOLETTE
  to find the cause."
- **W-FLAP**: the third switch of the pool to the hosted runner inside 24 hours, by any writer. Link: section 9.
  "NOS Linux runners went down 3 times in 24 hours; jobs moved to GitHub-hosted runners each time. Open the runner
  log on MIMOLETTE to find the repeating cause."
- **W-BLIND-KEY**: 6 skipped checks in a row (about 1 hour), and the last one failed because GitHub refused the
  watchdog's sign-in (HTTP 401 or 403). Link: section 1.
  "The NOS Linux runners' watchdog has not worked for 1 hour: GitHub refused its key. It cannot move jobs if the
  runners fail. Check its GitHub App and key."
- **W-BLIND-OTHER**: the same, for any other cause (GitHub 5xx or 429, network, internal error). Link: this section.
  "The NOS Linux runners' watchdog has not worked for 1 hour: GitHub or the network did not answer. It cannot move
  jobs if the runners fail. Check githubstatus.com."
  If GitHub is up, watch one tick with `npx wrangler@4 tail` (section 7) to see the error.
- **W-OK**, quiet: the condition of a W-BLOCKED, W-LONG or W-BLIND page has cleared. W-FLAP has no "fixed" notice.
  "NOS Linux runners: fixed. The problem in the last page has cleared."

The SWM macOS runners get the same watchdog texts with "SWM macOS runners" and `SWM_MACOS_RUNNER` (`macos-latest`).

**Supervisor (on MIMOLETTE).** It pages once per incident, after 1 hour of continuous failure:

- The clock starts at the first failed pass of any cause: a self-check, the token, a failed start, or a failed
  reload of the updater (section 5). A change of cause does not restart it.
- Only a good pass (every check true, no failed start) ends the incident. A pass cut short by a signal,
  or one where only GitHub answered 5xx or 429 to a runner request, neither starts nor ends it.
- The page names the cause of the latest failed pass.
- The clock lives in `~/.local/state/nos-runner/incident` (`since=`, `paged=`, `cause=`), so a supervisor restart keeps it.
  Delete that file only to start the clock again.

The pages:

- **L-FIREWALL**: the pf guard's ok file is missing or older than 10 minutes. Link: section 9.
  "NOS Linux runners: the firewall guard that keeps job VMs off the home network is not confirmed, so no runner
  starts. Jobs move to GitHub-hosted runners. Read the guard log."
- **L-CONTAINER**: Apple's container service does not answer. Link: section 10.
  "NOS Linux runners: Apple's container service does not answer, so no runner starts. Jobs move to GitHub-hosted
  runners. On MIMOLETTE run: container system start"
- **L-NETWORK**: a job VM is outside the guarded network, or `container ls` has no IP column. Link: section 11.
  "NOS Linux runners: a job VM got an address outside the guarded network, so starts are blocked until you clear it.
  Jobs move to GitHub-hosted runners. Follow the runbook."
- **L-IMAGE**: the runner image is missing. Link: section 5.
  "NOS Linux runners: the runner image is missing, so no runner starts. Jobs move to GitHub-hosted runners. On
  MIMOLETTE run: /bin/bash ~/.local/share/dev-env/scripts/nos-runner/install.sh"
- **L-DISK**: under 20 GB free on the home disk, or `df` did not answer. Link: section 12.
  "NOS Linux runners: MIMOLETTE's disk is below 20 GB free or did not answer, so no runner starts. Jobs move to
  GitHub-hosted runners. Free disk space."
- **L-KEY**: the supervisor cannot mint a GitHub App token. Link: section 2.
  "NOS Linux runners: the supervisor cannot sign in to GitHub, so no runner starts. Jobs move to GitHub-hosted
  runners. Check its key in the Keychain."
- **L-START**: any other failure: starts keep failing, or the updater reload keeps failing. Link: section 9.
  "NOS Linux runners: new runners keep failing to start. Jobs move to GitHub-hosted runners. Read the log: tail -n
  100 ~/Library/Logs/nos-runner.log"
- **L-GATEWAY** (text approved 2026-12-03): a runner VM network has no gateway, and the automatic ordered
  rebuild gave up (section 13). Link: section 13.
  "NOS Linux runners: the job VMs have no network gateway on MIMOLETTE, and the automatic rebuild did not fix it. Jobs
  move to GitHub-hosted runners. Follow the runbook to restart both runners, Linux first."
  Passes while a rebuild can still help count for the 1-hour clock (cause `gw-repair`) but never page.
- **L-CANARY** (text approved 2026-12-04): the holder VM's canary failed 3 checks in a row while MIMOLETTE itself
  reached GitHub, and no ordered rebuild fixed it, or no rebuild try was left (section 13). After 1 hour of failed
  passes, as any cause. Link: section 13.
  "NOS Linux: VM network broken, rebuild failed. Jobs on GitHub runners."
  A canary fault that a rebuild fixes never pages.
- **L-HOLDER** (text approved 2026-12-04): the holder VM (section 13) failed 3 tries in a row
  (`NOS_HOLDER_START_TRIES`): it did not start, or it exited within 300 s of its start. Sent at once, not after 1
  hour, and once per run of failed tries. No L-OK follows it. Link: section 13.
  "NOS Linux: network-keeper VM will not start. Runners started without it."
- **L-FOREIGN** (text approved 2026-12-04): an ordered rebuild waits, because a `tart run` process that is not the
  macOS runner's VM is alive (section 13). That VM is never stopped. Sent at once, once per rebuild request. Link:
  section 13.
  "NOS Linux: rebuild blocked by another macOS VM. Jobs on GitHub runners."
- **L-STUCK**: an ordered rebuild still waits in its first phase 10 minutes after it began (`NOS_GW_DRAIN_PAGE_S`).
  A wait for another macOS VM sends L-FOREIGN, not this page. A normal wait ends in about 3 minutes. Examples: the list of `tart run`
  processes cannot be read, a Linux VM does not stop, or the macOS runner VM came back after one stop. Jobs move to
  GitHub-hosted runners. Sent once per rebuild request. Read the supervisor log for the wait it names. Link:
  section 13.
  "NOS Linux: rebuild stuck over 10 min. Jobs on GitHub runners."
- **L-OK**, quiet: the first good pass after a page. "NOS Linux runners: fixed. Runners start again."

**Updater:** LU-STALE after 24 hours with no good pass, and LU-OK after it (section 5).

**Logged, never sent:** the supervisor's switch of `NOS_RUNNER` (`kind=failover`), a failed write of it
(`kind=variable-write`), a new wrong-network marker (`kind=subnet-marker`), each failed holder try before
L-HOLDER (`kind=holder-start` or `kind=holder-exit`, section 13), and a changed updater plist
(`kind=updater-plist`, from `install.sh`). The watchdog sends nothing at a failover, nor for a new
variable or a hold.

One long outage can send two pages: the supervisor's cause page at 1 hour and the watchdog's W-LONG at 4 hours.

**Alert drill.** Test both alert paths without failing anything:

- Supervisor, on MIMOLETTE: `/bin/bash ~/.local/libexec/nos-runner/supervisor.sh test-alert`.
  It sends "NOS Linux runners drill: supervisor alert path (HH:MM). No action needed." at quiet priority (2)
  and exits 0 only when ntfy accepted it.
  Add `page` (`supervisor.sh test-alert page`) to send "NOS Linux runners drill (page): supervisor alert path (HH:MM).
  Test of a page; no action needed." at page priority (4): after a deploy, check that the phone makes a sound.
  It reads the topic from `~/.config/nos-runner/env` and touches no VM, slot or variable.
- Watchdog, from `workers/nos-runner-watchdog/`: `npx wrangler@4 kv key put drill 1 --binding STATE --remote`.
  The next tick sends "NOS Linux runners drill: watchdog alert path. No action needed.", then deletes `drill`.
  Read the result with `npx wrangler@4 kv key get drill-result --binding STATE --remote`: `ok` and `tries` (1 to 3).
  KV reads can lag a write by about 2 minutes.
  The watchdog's page form is "NOS Linux runners drill: watchdog page path. No action needed.".
  How to start it is not written here yet; see the Worker source.
- Watchdog, SWM macOS runners: the same, with the prefixed keys:
  `npx wrangler@4 kv key put swm-macos:drill 1 --binding STATE --remote`.
  The next macOS tick (up to about 10 minutes) sends "SWM macOS runners drill: watchdog alert path. No action needed."
  Read `npx wrangler@4 kv key get swm-macos:drill-result --binding STATE --remote`.
  The NOS pool must send no new alert. A plain `drill` key belongs to NOS, and the macOS tick does not touch it.

**Recovery backoff.** After repeated outages, recovery waits longer each time:
20, then 40, then 80, then 160 minutes.
One stable hour resets the backoff.

## 9. Logs

On MIMOLETTE:

- `~/Library/Logs/nos-runner.log`: the supervisor.
- `~/Library/Logs/nos-runner-update.log`: the updater.
- `/var/log/nos-runner-pf.log`: the pf guard (root). It logs every failed check,
  and says when pf was disabled or the anchor was empty before it loaded the rules.

```bash
tail -n 100 ~/Library/Logs/nos-runner.log
tail -n 50 ~/Library/Logs/nos-runner-update.log
```

Key lines to look for:

- `was still registered after its VM exited; deleted`: normal after a job. GitHub keeps a JIT runner listed for a while,
  so the supervisor deletes it. A VM exit is not a failed start: a runner that dies before its job is not detected yet.
- `slot N: runner ID idle for S s (limit L s); restarting`: the runner waited longer than `NOS_IDLE_MAX_S` (default 3600, `0` disables)
  for a job, so the supervisor deleted it and stops the VM. A fresh VM starts in its place. One slot restarts per pass.
  A `delete failed (HTTP 422)` line instead means the runner had just taken a job; the VM keeps running.
- `restart deferred, another slot is down or not yet online`: the slot is due for an idle restart, but another slot has no VM,
  or GitHub does not report that slot's runner as online. The restart waits, so it does not remove the last online runner.
  A failed or unclear GitHub reply also makes the restart wait. The line shows once for each runner.
- `container run failed`: a failed start. Three in a row fail over.
- `NOS_RUNNER set to ubuntu-latest`: the supervisor failed over. The reason follows. No push goes out for it.
- `incident opened (cause …)`: the first failed pass; the 1-hour clock starts (section 8).
  `incident ended after N s; no page was delivered for it`: a good pass ended it before a page went out.
- `stopping: switching NOS_RUNNER`: the supervisor got SIGTERM.
- `held at <value>; not changed`: a manual hold is set, so the supervisor did not fail over the variable.
- `could not be stopped; runner … deleted`: the container apiserver did not answer. The idle runner was removed
  from GitHub, and the next pass with a working `container ls` stops the VM.
- `no IPv4 address in container ls yet`: a VM has no IP yet. Normal for a few seconds after a start.
- `ntfy delivery failed`: an alert did not send. Check the topic and the network.
- `gateway 192.168.64.1 is on no host interface while Linux VMs run (pass N of 3)`, `ordered rebuild …`,
  `giving up until it is back`: the gateway check and the ordered rebuild (section 13).
- `updater plist changed: reloading com.nightowlstudio.nos-runner-update`: the supervisor reloads the updater (section 5).
  `cannot reload com.nightowlstudio.nos-runner-update`: that reload failed; the next pass tries again.
- `git update failed; will retry` (update log): the fetch or the fast-forward failed, so the clone is behind. The updater retries. Both updaters take the lock file `~/.local/state/dev-env-clone.lock` for their git step and wait up to 60 s for each other; `git update failed: the clone lock stayed busy for 60 s` means the other updater held it that long (a lock over 300 s old is broken). If it repeats, run `git -C ~/.local/share/dev-env fetch origin` and `git -C ~/.local/share/dev-env merge --ff-only origin/main` by hand to see the error.

## 10. The container service does not answer

Page L-CONTAINER. `container ls` failed, timed out (60 s) or printed no header on every pass for 1 hour.
No NOS VM starts, and idle runners are removed from GitHub.

On MIMOLETTE, in a GUI login session, run:

```bash
container system start
```

Then check that `container ls` prints its `ID IMAGE ...` header. The next supervisor pass (about 30 s) starts the slots.
If this incident paged, "NOS Linux runners: fixed. Runners start again." follows.

`container` is pinned on MIMOLETTE (`brew pin container`, 2026-12-16), so `brew upgrade` skips it.
`tart` is not pinned. To move to a new `container` version, run `brew unpin container` first, and plan for
the service stop and a section 11 repair.

If `container system start` or `container system stop` hangs, stop the container launchd jobs by hand.
On 2026-12-16 `container system start` hung at "Testing access to container-apiserver...", and while the apiserver was
in that state `container system stop` hung too (section 11, steps 2b and 2e). A `launchctl bootout` stopped it:

```bash
launchctl bootout "user/$(id -u)/com.apple.container.apiserver"
launchctl bootout "user/$(id -u)/com.apple.container.container-network-vmnet.default"
```

Both lines were run on 2026-12-16 and stopped the hung service. `container system stop` printed these two labels
(`label=user/501/...`) at 13:47. To see the labels on another machine, run `launchctl list | grep container`.

While the service is down, no NOS VM holds 192.168.64.0/24, so Tart (the SWM macOS runners) can take that subnet.
The macOS guard then blocks every macOS start. This was seen on 2026-12-01; the link between the two is not proven.
After the service is back, check the SWM macOS runners too (`docs/runbooks/swm-macos-runner.md`, section 11).

What is verified, and what is not:

- `container system start` restored the NOS Linux runners once: on 2026-12-01 at 11:05 PST, and slot 1 started at 11:05:50.
- The same fault is in the supervisor log on 2026-11-16 and on 2026-11-30. On 2026-11-30 it started at 10:39 and lasted about 25 hours.
- A Homebrew upgrade of `container` stops the service. On 2026-12-16 at 08:05:17 PST, Homebrew replaced `container`
  1.7.1_3 with 1.8.0 on MIMOLETTE (the time of the new Cellar directory). At 08:05:38 the supervisor logged
  `self-check failed: container apiserver does not answer`, and at 08:05:39 it set `NOS_RUNNER` to `ubuntu-latest`.
  The Linux runners stayed down until about 14:19, 6 hours later. Not verified: what ran the upgrade.
- Not verified: why the service stops answering at other times, and that `container system start` is enough every time.
  If it does not help, read the supervisor log (section 9). If the service answers but a job VM has a wrong address,
  use section 11.
- A different fault looks the same from inside a job (no DNS, no network) while the service still answers: the job VMs
  have no gateway (section 13). On 2026-12-02 a `container system stop` and `start` brought the Linux VMs back for less
  than an hour; the next macOS VM replacement broke them again. For that fault, use section 13, not this section.

## 11. A job VM is on the wrong network

Page L-NETWORK. A `mimolette-*` VM had an IPv4 address outside 192.168.64.0/24, the network the pf rules cover,
or `container ls` had no IP column. The supervisor stopped every VM and wrote `~/.local/state/nos-runner/subnet-bad`,
which names the VM and its address. No VM starts while that file exists. It does not clear itself.

1. Read the marker: `cat ~/.local/state/nos-runner/subnet-bad`.
2. Fix the container network, so that new VMs get a 192.168.64.x address. The procedure below worked once, on
   2026-12-16 (container 1.8.0, macOS 27.3). Why it works is inferred, not proven. Do steps 2a to 2g in order and run the check after each one.
3. Delete `~/.local/state/nos-runner/subnet-bad`.
4. The next pass starts the slots. Check the supervisor log for `started mimolette-N-…`,
   and check that the new VMs show a 192.168.64.x address in `container ls`.

One known way the subnets can collide: while the container service is down, Tart can take 192.168.64.0/24 (section 10).

### What happened on 2026-12-16

At about 13:32 PST the owner ran `container system start`. The service came up, and at 13:33 the supervisor started the
holder and 2 slots. At 13:33:57 it wrote the marker: `VM mimolette-1-1797456803 192.168.66.3/24 is outside 192.168.64.0/24`.
`bridge100` then carried 192.168.65.1 of the macOS runner (a Tart VM had run since 13:06).

With container 1.8.0 and no `subnet` in `~/.config/container/config.toml`, vmnet picks the subnet of the `default`
network at each `container system start`. The pin file is a `[network]` table with `subnet = "192.168.64.0/24"`.
This is from the 1.8.0 source and docs as read by a research agent on 2026-12-16; the citations were not re-checked
for this runbook. They are, in apple/container tag 1.8.0: `docs/tutorials/container-system-config-tutorial.md` lines
14, 21, 25 and 54-55 (the `[network] subnet` key and the required stop and start), and
`Sources/APIServer/APIServer+Start.swift` lines 325-332 (the default network is built from the config, and vmnet
picks the subnet when none is set). Two facts were measured on MIMOLETTE: at start the service copies the pin file, read-only, to
`~/Library/Application Support/com.apple.container/config/config.toml`, and that copy still applied after the source
file was moved away, until the copy was moved away too.

What was tried and did not work:

- An ordered rebuild alone (section 13, the manual ordered rebuild). It did not give the Linux network 192.168.64.0/24.
- Removing the pin alone. Without the pin and with nothing else running, vmnet gave `default` 192.168.65.0/24, so
  192.168.64.0/24 was not available to vmnet.
- Starting with the pin in place, at 13:47. `container system start` hung at "Testing access to container-apiserver...".
  The system log repeated every 10 s: `InternetSharing ... [com.apple.NetworkSharing:daemon] netrbCreateNetwork: unable to fulfill network`,
  then `container-network-vmnet ... helper failed [id=default] [error=unsupported: "failed to create vmnet network with status vmnet_return_t(rawValue: 1001)"]`.
  This failed also with both supervisors booted out, no Tart VM and no `bridge100` or `vmenet` interface on the host,
  so "the macOS network was built first" was not the cause.

### The procedure that worked (once, 2026-12-16 14:17 PST)

On MIMOLETTE, in a GUI login session:

- **2a. Stop both supervisors and the VMs** as in steps 3 and 4 of "Page L-GATEWAY: the manual ordered rebuild" (section 13).
  On 2026-12-16 each `launchctl bootout gui/501/...` printed `Boot-out failed: 3: No such process`, although both
  supervisors did stop (the Linux log shows `stopping:` at 14:01:49, and the Tart VM was gone). Cause unknown.
  Check: `pgrep -fl 'tart run'` prints nothing.
- **2b. Stop the container service:** `container system stop`. If it hangs, use the `launchctl bootout` lines in section 10.
  Check: `pgrep -fl 'container-apiserver|container-network-vmnet'` prints nothing, and
  `ifconfig | grep -E '^(bridge1[0-9]{2}|vmenet[0-9]+):'` prints nothing.
- **2c. Write the pin** in `~/.config/container/config.toml`:

  ```toml
  [network]
  subnet = "192.168.64.0/24"
  ```

  A stale read-only copy in `~/Library/Application Support/com.apple.container/config/config.toml` also applies. If you
  change or remove the pin, replace that copy too (move it away while the service is stopped).
- **2d. Restart the InternetSharing daemon:** `sudo killall InternetSharing`. launchd starts `/usr/libexec/InternetSharing`
  again on demand. The old daemon had run since boot on 2026-12-15 10:39.
  Check: `pgrep -fl InternetSharing` shows a new process id, or nothing until the next step.
  Use this step when `container system start` fails with the log signature above (`netrbCreateNetwork: unable to fulfill network`,
  then `vmnet_return_t(rawValue: 1001)`). Inferred, not proven: the old daemon kept a stale reservation for 192.168.64.0/24
  from the Linux VMs orphaned at 08:05.
- **2e. Start the service:** `container system start`.
  Check: `container network list` shows `default` with `192.168.64.0/24`.
- **2f. Delete the marker** (step 3) and start only the Linux supervisor:
  `launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/com.nightowlstudio.nos-runner.plist`.
  Check: the log shows `started mimolette-N-…`, and `container ls` shows 192.168.64.x addresses (on 2026-12-16 the holder
  started at 14:19:03, the slots at 14:19:04 and 14:19:06, on 192.168.64.2 to .4).
- **2g. Start the macOS supervisor** (section 13, step 6).
  Check: `ifconfig | grep -E 'inet 192\.168\.6[45]\.1 '` shows 192.168.64.1 on `bridge100` and 192.168.65.1 on `bridge101`.
  Then release the holds (`NOS_RUNNER=mimolette`, `SWM_MACOS_RUNNER=mimolette-macos`).

Not verified: that this works again, that step 2d is the part that mattered, and that the pin survives a `container`
upgrade. Steps 2a to 2g were done once, in a different order in part (the pin was restored and the service restarted
after the repair, and step 2d came after the failed starts). The macOS 27.3 bridge tests of 2026-12-14 and 2026-12-15
ran with container 1.7.1; this incident does not tell us whether that result holds with 1.8.0.

## 12. Disk low

Page L-DISK. Free space on the home disk (`NOS_DISK_PATH`, default `$HOME`) was under 20 GB (`NOS_MIN_FREE_GB`),
or `df` did not answer, on every pass for 1 hour. No VM starts while it lasts.

Check the free space with `df -h ~`.

The scripts have no cleanup command. Old runner image tags are never removed (section 5, "Image change"):
each change under `scripts/nos-runner/image/` builds a new `nos-runner:<RUNNER_VERSION>-<hash>` tag, and the old ones stay.
Removing old tags by hand is the only cleanup this runbook names; no command for it is tested here.
Keep the tag named in `~/.local/libexec/nos-runner/image.tag`: the supervisor runs that one.

When free space is 20 GB or more again, the next pass starts the slots.

## 13. The job VMs have no gateway

The Linux runners and the macOS runner on MIMOLETTE each have a VM network: the Linux runners on 192.168.64.0/24
(gateway 192.168.64.1), the macOS runner on 192.168.65.0/24 (gateway 192.168.65.1). The healthy layout has two host
bridges, one per gateway: Linux on `bridge100`, macOS on `bridge101`. In that layout the hourly VM replacement on
either side is harmless (it held for more than 5 hours on 2026-12-03).

**The fault (proven live, 2026-12-03, macOS 27.2.1).** When the macOS network is built while the Linux network has no
VM, the two networks share one bridge. Then:

- Whichever side starts a VM last holds the gateway. The other side's VM keeps running with a dead network: no
  gateway, no DNS. The fault is symmetric: it can hit the Linux runners or the macOS runner.
- Any VM stop on either side can remove the shared bridge for both.
- On 2026-12-02 15:34 both networks had no VM for a few seconds and the macOS VM started first. The Linux runners
  looked healthy (a VM ran, had a 192.168.64.x address, its runner was registered) but could not reach GitHub.

**The only repair that works:** both sides at zero VMs at the same time (no `tart run` process, no Linux VM, the
holder included), then the Linux VMs first, then the macOS VM. Restarting only one supervisor does NOT repair the
shared layout: on 2026-12-03 at 12:13:45 and at 12:23:29 a restart of only the macOS supervisor removed the shared
bridge, and the Linux gateway with it.

**Seen again on 2026-12-16 (macOS 27.3.0).** While the Linux side was down, the macOS runner took `bridge100` with
192.168.65.1. After the repair in section 11, the ordered start (Linux first, then macOS) gave the two-bridge layout
again: 192.168.64.1 on `bridge100`, 192.168.65.1 on `bridge101`. During that repair, `launchctl bootout` of both
supervisors printed `Boot-out failed: 3: No such process` although both stopped. Cause unknown.

**Re-test with container 1.8.0.** The shared bridge may be the upstream fault in apple/container issue 2051.
MIMOLETTE runs macOS 27.3.0. The 27.3 bridge tests of 2026-12-14 and 2026-12-15 ran with container 1.7.1, and the
2026-12-16 event above is not a clean test of 1.8.0. Repeat the drill in this section (both layouts) with 1.8.0
before you trust or remove any part of this workaround. Other Tart network modes (for example bridged or softnet) are deferred until that re-test.

### What the supervisors do

- **Holder VM (prevent).** The Linux supervisor keeps one small permanent VM, `nos-net-holder`, so the Linux network
  never has zero VMs and the macOS network can never be built first. It is not a runner: it has no JIT config, no
  token and no env file, and its command is `sleep infinity` from the runner image already on the machine
  (`--entrypoint /bin/sleep`, 1 CPU, 1 GB). No image is pulled for it. It has two names, `nos-net-holder` and
  `nos-net-holder-2`; `name=` in `~/.local/state/nos-runner/holder` says which one is the holder now.
  - The idle rule (`NOS_IDLE_MAX_S`), a job, a failover and a stop or restart of the supervisor never stop it.
  - It stops in only three cases: the LAN guard is not confirmed or a VM is on the wrong network (sections 9 and 11;
    it is a VM that could reach the LAN), an ordered rebuild (below), and `NOS_HOLDER` set to anything but 1.
  - When it is gone, the next pass starts it again, before any runner VM. A failed start, or an exit within 300 s of
    its start, is a failed try. Every pass tries again. While the failed tries are under `NOS_HOLDER_START_TRIES`
    (3), no runner VM starts. At the limit the supervisor sends L-HOLDER once (section 8), and the runner VMs start
    without the holder. It keeps trying the holder on every pass, with no second page. After 300 s of holder
    uptime the count goes back to 0, and a new run of failures can page again.
  - To fix it, read the log (`grep holder: ~/Library/Logs/nos-runner.log`), then check the runner image
    (`container image list`) and the container service (`container system status`).
  - A new runner image moves it with an overlap, so one holder runs at every moment (owner decision 2026-12-04).
    On a clean pass, the supervisor starts a spare from the new image under the other name and writes
    `~/.local/state/nos-runner/holder-swap`. On a later pass it runs the canary in the spare. When the check passes, the
    spare becomes the holder, and then the old holder stops. When the spare does not start or fails its check, the
    spare stops, the old holder stays, and the log says why. The next try comes after `NOS_HOLDER_SWAP_RETRY_S` (600
    s, the updater's interval). A failed swap sends no page and does not count as a canary fault.
  - No swap starts or goes on while a gateway fault is counted, a rebuild runs, a give-up stands, a canary check has
    failed or is pending after a rebuild, or the holder is being retried. A swap needs the canary (`NOS_GW` set and
    `NOS_CANARY_EVERY_S` above 0). During the overlap both holders count as Linux VMs. The LAN guard and a rebuild stop
    both of them.
  - A swap cut short (crash, signal) is settled on the next pass:
    1. The old holder is gone: the spare becomes the holder.
    2. The spare is gone: the swap is dropped.
    3. Two holders run and no swap is in progress: the one that `name=` does not name stops.
- **Canary (detect, Linux side).** Every 60 s (`NOS_CANARY_EVERY_S`), once the holder is that old, the Linux supervisor
  runs a check inside the holder (`container exec`): is the gateway a complete entry in the VM's ARP table, does
  `api.github.com` resolve, and does it answer HTTPS (any HTTP status counts). When DNS or GitHub fails inside, the
  supervisor tries GitHub from MIMOLETTE itself:
  - The host fails too: a GitHub or internet outage. It is logged once and counts neither way.
  - The host works: a VM network fault. After 3 such checks in a row (`NOS_CANARY_FAIL_PASSES`), the supervisor moves
    jobs to GitHub-hosted runners (a hold stays), and the 1-hour clock runs with cause `canary` (page L-CANARY,
    section 8) only when no rebuild can help. It also orders the same rebuild as a gateway fault (below), from the same
    2 tries in 24 hours. Until a check of the new holder passes, the passes count as cause `gw-repair` and never page.
    A good check ends the incident with no page. When the new holder fails 3 checks again, the next try runs. With no
    try left, the supervisor writes `~/.local/state/nos-runner/canary-gave-up`, and cause `canary` pages L-CANARY after
    1 hour. The first good check ends that too. As for every cause, the watchdog, not the supervisor, moves `NOS_RUNNER`
    back to `mimolette`. While the holder is not running, no check runs, and those passes do not count.
- **Start order (prevent, macOS side).** Off by default since 2026-12-15. When on (`SWM_LINUX_GW_WAIT_S=600`), the macOS
  supervisor starts no VM until a host interface holds 192.168.64.1, for at most 600 s.
  See `docs/runbooks/swm-macos-runner.md`, section 13.
- **Gateway checks (detect, both sides).** The signals are the host's own interface addresses (`ifconfig`), so a
  GitHub or internet outage never counts.
  - Linux: a pass where a Linux VM (a runner or the holder) is listed and no interface holds 192.168.64.1 (`NOS_GW`).
  - macOS: during a job, every 15 s, the macOS supervisor checks for 192.168.65.1. When it is missing while its VM runs,
    it writes `~/.local/state/runner-net/macos-gw-missing` (`state=missing`, `vm=`, `beat=`). The Linux supervisor
    counts each new report as a fault pass.
  - 3 fault passes within 900 s (`NOS_GW_MISS_PASSES`, `NOS_GW_MISS_WINDOW_S`) start a rebuild. They need not be in a
    row: a VM start between passes can bring the bridge back to one side and take it from the other. While a fault is
    being counted, the Linux supervisor starts and restarts no VM, so its own hourly replacement cannot hide it.
- **Repair (ordered rebuild).** The Linux supervisor writes `~/.local/state/runner-net/rebuild-request` (`id=`,
  `phase=`, `at=`, `beat=`) and stops its runner VMs and the holder. Every pass renews `beat=`, also one where the token
  or a self-check fails. Then:
  1. `drain`: it waits until no Linux VM is listed (the holder included), every slot's runner is deleted at GitHub,
     and there is positive proof that no macOS VM runs. Both are needed:
     - the macOS supervisor answered in `~/.local/state/runner-net/macos-ack`: `state=released` for this request in the
       last 120 s (it writes that only while it runs no VM and holds the next start), or `state=stopped` (it exited after
       its VM was gone); and
     - `pgrep -lf '(^|/)tart run( |$)'` finds no process.

     A missing 192.168.65.1 is not proof: on 2026-12-03 it was gone while the macOS VM ran on. The macOS runner ends
     its VM only when its runner is idle (GitHub refuses the delete during a job). It sees the request within 15 s.
     The wait is at most `NOS_GW_DRAIN_MAX_S` (25200 s, over the 6-hour job limit), except in these cases:
     - **No answer in 120 s** (`NOS_PEER_ANSWER_S`) after the drain began, and every `tart run` is the macOS runner's
       own VM (`mimolette-macos-<epoch>`): the Linux supervisor stops that VM (`tart stop`), checks that no `tart run`
       is left, and goes on. Only `released` for this request and `stopped` are answers; `running` and `capped` are
       not. A job on that VM is lost (owner decision 2026-12-04). The macOS supervisor then logs one failed start,
       deletes its runner at GitHub, and holds its next boot. The VM is stopped once per request: the request id is
       written to `~/.local/state/nos-runner/gw-mac-stopped` first, and a VM that comes back is not stopped again.
       A new request may stop it once more.
     - **No answer in 120 s and no `tart run` at all:** the macOS supervisor is down or runs older code, and the
       rebuild goes on. Any later macOS VM boots after the Linux network, in the right order.
     - **Another `tart run`** (any VM not named `mimolette-macos-<epoch>`): it is never stopped and the drain waits for
       it. The Linux supervisor sets `NOS_RUNNER` to `ubuntu-latest` and sends L-FOREIGN once per request (section
       8). When that VM ends, the rebuild goes on by itself.

     Loop guard: each request is one of the 2 tries in 24 hours, and it stops the macOS VM at most once. A restarted
     macOS supervisor boots no VM while the request is live: it holds every boot and answers `released`.
  2. `start`: the holder starts first, then the runner VMs, in the same pass. When 192.168.64.1 is on a host interface,
     the supervisor deletes the request, and the macOS runner starts its VM. The wait is at most `NOS_GW_UP_S` (600 s).

  A try that runs out of time deletes the request; both runners go on as before, the holder starts again, and the
  next detection counts toward the limit. A Linux supervisor stopped by SIGTERM deletes the request. If it crashes,
  the macOS runner ignores a request with no new beat for 1200 s; a restarted Linux supervisor renews the beat and goes
  on with the same request. Running Linux jobs are stopped by a rebuild.
- **Limit.** At most 2 rebuilds in 24 hours (`NOS_GW_REPAIR_MAX`, `NOS_GW_REPAIR_WINDOW_S`; the start times are in
  `~/.local/state/nos-runner/gw-attempts`). When a fault is found again after that, the supervisor gives up: it writes
  `~/.local/state/nos-runner/gw-gave-up`, sets `NOS_RUNNER` to `ubuntu-latest` (a hold stays), and keeps its VMs
  running, so it sees the gateway come back. The give-up ends by itself then. Before you rely on the next automatic
  repair, check how many tries are left: `cat ~/.local/state/nos-runner/gw-attempts`.
- **Pages.** L-GATEWAY or L-CANARY (section 8), once, after 1 hour of failed passes and only after the give-up. While
  a rebuild can still help, neither pages. L-FOREIGN and L-HOLDER go out at once; L-STUCK goes out 10 minutes into a
  rebuild that still waits.

### How to see them

```bash
container ls                                    # nos-net-holder (or -2) is listed with a 192.168.64.x address
cat ~/.local/state/nos-runner/holder            # started=, image=, name=
cat ~/.local/state/nos-runner/holder-swap       # only during an image move: name=, image=, started= of the spare
cat ~/.local/state/nos-runner/canary            # at=, result= ok|fault|outage|unknown, gw=, dns=, gh=, host=
grep -E 'holder|canary|gateway|ordered rebuild' ~/Library/Logs/nos-runner.log | tail -n 40
ls -l ~/.local/state/runner-net/                # rebuild-request, macos-ack, macos-gw-missing
ifconfig | grep -E 'inet 192\.168\.6[45]\.1 '   # healthy: two lines, on two different bridges
```

### How to turn each part off

Settings are in `scripts/nos-runner/config.sh` (Linux) and `scripts/swm-macos-runner/config.sh` (macOS). The Linux
supervisor's plist carries no knobs, so change a value in `config.sh` and let the updater install it.

- Holder: `NOS_HOLDER=0`. The next pass stops a running holder, and the canary stops with it.
- Canary only: `NOS_CANARY_EVERY_S=0`.
- Linux gateway check and rebuild: `NOS_GW=` (empty). The holder still runs.
- Rebuild only: `NOS_GW_REPAIR_MAX=0`. The first detection gives up and the page follows after 1 hour.
- macOS fault report: `SWM_GW=` (empty), see `docs/runbooks/swm-macos-runner.md`, section 13.
- The Linux supervisor stops counting macOS reports when `NOS_PEER_GW=` (empty); that also means "no macOS runner"
  to the rebuild, which then starts without waiting for one.

### Page L-GATEWAY: the manual ordered rebuild

On MIMOLETTE, in a GUI login session:

1. Hold both runners, so no job waits for a runner while it is down:

   ```bash
   gh variable set NOS_RUNNER --org nightowlstudiollc --body ubuntu-24.04
   gh variable set SWM_MACOS_RUNNER --org smartwatermelon --visibility all --body macos-26
   ```

   Agents cannot write org variables: run these in your own terminal. Without the hold, the Linux supervisor's SIGTERM
   in step 3 sets `NOS_RUNNER` to `ubuntu-latest` (section 5).
2. Wait until the macOS runner runs no job (the org runners page shows `mimolette-macos` idle). Its bootout ends a job.
3. Stop both supervisors, macOS first, then the holder (it outlives the Linux supervisor on purpose):

   ```bash
   launchctl bootout "gui/$(id -u)/com.smartwatermelon.swm-macos-runner"
   launchctl bootout "gui/$(id -u)/com.nightowlstudio.nos-runner"
   container stop nos-net-holder
   container stop nos-net-holder-2
   ```

   The holder runs under one of the two names (two during an image move), so one of these may say it does not exist.

4. Check that nothing is left. Each command prints nothing when all are gone (it can take a few seconds):

   ```bash
   ifconfig | grep -E '^(bridge1[0-9]{2}|vmenet[0-9]+):'
   pgrep -fl 'tart run'
   container ls | grep -E '^(mimolette-|nos-net-holder)'
   ```

5. Start the Linux supervisor alone. It starts the holder first, then its runners. Wait about 30 s and check that the
   gateway is back:

   ```bash
   launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/com.nightowlstudio.nos-runner.plist
   ifconfig | grep 'inet 192.168.64.1 '
   ```

6. Start the macOS supervisor. Check that 192.168.64.1 is still there and 192.168.65.1 is on a second bridge:

   ```bash
   launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/com.smartwatermelon.swm-macos-runner.plist
   ifconfig | grep -E 'inet 192\.168\.6[45]\.1 '
   ```

7. Release both holds (section 6 here, and section 6 of `docs/runbooks/swm-macos-runner.md`).

The 2026-12-03 runs used `launchctl bootout`, `bootstrap` and `kickstart -k` on these two jobs; the command lines
above are built from the labels in this runbook, not copied from those runs. The `container stop nos-net-holder` lines and the
`pgrep` line are new with the holder and have not yet been run on MIMOLETTE. To let the automatic rebuild try again
before 24 hours pass, delete `~/.local/state/nos-runner/gw-attempts`.
