# Host-neutral Linux runner pool (draft)

**Status: draft, 2026-11-30. Docs only; no code changes. Every open question below is marked DECISION NEEDED (Andrew). Nothing here is settled until he answers.**

## Goal

Andrew's requirement (2026-11-30, verbatim): "All (or most) GH runners should
happen on MIMOLETTE; Linux and macOS. This should be modular enough that the
Linux runners can be moved to another machine."

So the Linux pools stay on MIMOLETTE for now, and the code must let a Linux
pool move to another host later (D2 in the rollout spec names an Intel
NUC7i5BNH). The move must not weaken any security property of today's pool.
Part 5 of the rollout adds a second Linux pool (`SWM_RUNNER`) on MIMOLETTE,
and the same mechanism must serve both: a new pool on the same host, and the
same pool on a new host.

Prior work this builds on:

- `docs/superpowers/specs/2026-11-10-nos-self-hosted-runner-design.md` (the NOS pool, live)
- `docs/superpowers/specs/2026-11-23-runner-fleet-rollout-design.md` (D1 to D8, decided)
- `docs/superpowers/plans/2026-11-23-runner-fleet-rollout-part1.md` (parts table; part 5 is the swm Linux pool)
- `docs/runbooks/nos-runner.md` (install, operate, undo)

Out of scope: the macOS pool (`scripts/swm-macos-runner/`) stays on
MIMOLETTE. It appears here only where it shares code with the Linux pool.

## Seams: where the code is tied to macOS today

Line numbers are for `main` at 329d629. Paths are relative to `scripts/nos-runner/` unless they start with `scripts/`, `docs/` or `workers/`.

| # | Seam | Evidence (file:line) | What is macOS-only |
|---|---|---|---|
| 1 | VM driver | `supervisor.sh:18` (`CONTAINER_BIN`), `:98` (`ctr`), `:144-159` (`container ls` header and name column), `:168-180` (IP column, form `192.168.64.3/24`), `:212` (`image inspect`), `:268`, `:278` (`stop`), `:503` (`run -d --rm --name -c -m --env-file`); `install.sh:15-17`, `:118-125` (inspect exit 1 = missing, then `build`); `smoke.sh:6`, `:21`, `:28`, `:38` | Apple `container` 1.7.1 CLI and its table output. `-c` means CPUs there; in Docker `-c` means CPU shares, so the flags do not carry over as-is |
| 2 | Service manager | `install.sh:9` (`LAUNCHCTL_BIN`), `:21` (`~/Library/LaunchAgents`), `:23-24` (labels), `:98-112` (plist render), `:137` (`gui/<uid>` domain), `:150-175` (`print`, `bootout`, `bootstrap`), `:182-188` (updater cannot reload itself), `:195-207` (`kill SIGHUP`); `launchd/com.nightowlstudio.nos-runner.plist:23-26` (`KeepAlive`, `ExitTimeOut`), `launchd/com.nightowlstudio.nos-runner-update.plist:22-23` (`StartInterval 600`); `install.sh:74` and both plists (logs in `~/Library/Logs`) | launchd LaunchAgents in the GUI domain |
| 3 | Firewall and LAN guard | `net/nos-runner.pf:1-5`, `net/nos-runner-v6.pf:3` (`bridge100`); `net/pf-guard.sh:6` (`pfctl`), `:11` (ok file), `:14-15` (`com.apple/` anchors), `:51-73` (`pfctl -E` and its token), `:82` (needs `anchor "com.apple/*"` in the main ruleset), `:89-97` (expects 2 pass + 1 block); `net/com.nightowlstudio.nos-runner-pf.plist` (root LaunchDaemon, every 60 s); `net/install-pf.sh:13-14`, `:22-33` (`root:wheel`, `launchctl bootstrap system`); `supervisor.sh:161-166` (`pf_ok_fresh`: ok file younger than 10 min), `:190-192`, `:554` (stop all slots when it fails); `config.sh:29` (`/var/run/nos-runner-pf.ok`) | pf anchors, a root LaunchDaemon. The ok-file contract itself is host-neutral |
| 4 | Secret store | `github-app.sh:28` (`security find-generic-password -s nos-runner-app-key -a nightowlstudiollc -w`); runbook section 2 (base64 PEM text on one line) | macOS login Keychain |
| 5 | CPU architecture | `image/Containerfile:13` (node `linux-arm64`), `:24-26` (gh `linux_arm64`), `:32` (runner `linux-arm64`); one SHA per artifact | arm64 only. An x86_64 host needs `x64` (node, runner) and `amd64` (gh) artifacts with their own SHAs |
| 6 | Constants and shell | `supervisor.sh:79-97` (`bounded`: "macOS bash 3.2 has no timeout(1)"), `:168-176` and `:208` (`192.168.64.0/24` in a regex and a message), `net/nos-runner.pf:4-5` (same subnet); `github-app.sh:15-16` (pipe, not here-string, for bash 3.2); both plists `:9` and `update.sh:8` (`/bin/bash`); runbook section 4 (`/bin/bash` commands) | Apple vmnet's default subnet; bash 3.2 as the floor |

Seams the first discovery pass missed:

| # | Seam | Evidence | Why it matters |
|---|---|---|---|
| 7 | VM name prefix | `supervisor.sh:146` (`listed_ours`: `$1 ~ /^mimolette-/`), `:174` (`bad_vm_ip` filter), `:472` (`name="mimolette-${n}-${t}"`), `:533-537` (count of ours) | A second pool on the same host whose names also start with `mimolette-` is "running, but no slot names it", so the first pool's `reconcile` stops it (`:264-269`), and `tend_slots` counts it against its own slots. During a parallel run on two hosts, both hosts make runner names `mimolette-N-<epoch>` in the same org, which can collide |
| 8 | Pool identity literals | `supervisor.sh:25-26` (`VAR_BODY` and `VAR_PATH` name `NOS_RUNNER` and `"visibility":"private"`), `:419` (`mimolette` as the only value it may overwrite), `:110`, `:437` (alert text "NOS runner"), `:473` (`runner_group_id":1`); `github-app.sh:28` (NOS key defaults) | Part 5's pool needs its own variable, visibility, label, group, App and alert prefix. D7 already requires the visibility change |
| 9 | Homebrew paths | `supervisor.sh:15-17` (`_default_bin`), `github-app.sh:68-70` (`_default_jq`), `install.sh:15-17`, `smoke.sh:6`, both plists `:15-16` (`PATH` starts `/opt/homebrew/bin`) | Harmless on Linux (it falls back to `PATH`), but it is a host fact in code |
| 10 | Code shared with the macOS pool | `net/pf-guard.sh:16-21`, `:115-140` and `net/install-pf.sh:27-28` (the guard also loads the Tart anchors); `scripts/swm-macos-runner/supervisor.sh:13-17` (sources this `github-app.sh`), `:30-32` (sets its own key service); `scripts/swm-macos-runner/config.sh:52-53` (Tart ok files) | A refactor of `github-app.sh` or the pf guard changes the macOS pool too. Its tests must run as well |
| 11 | LAN probe addresses | `smoke.sh:45-48` (`10.0.15.1`, `192.168.0.1`, `10.0.15.63`) | They are MIMOLETTE's LAN. A new host may sit on another segment |
| 12 | Disk path | `config.sh:30` (`NOS_DISK_PATH=${HOME}`), `supervisor.sh:160` | On Linux the images and VM disks live under the runtime's data root (for Docker, `/var/lib/docker`), not `$HOME` |
| 13 | GUI login | runbook section 4 ("the supervisor needs a GUI login before `container` runs"); NOS spec "MIMOLETTE facts" (the apiserver runs in `gui/501`) | macOS-only constraint; a Linux service needs no login |
| 14 | One host per pool, assumed by failover | `supervisor.sh:413-438` (`set_ubuntu` returns early only on the fallback or a hold), `:561-568` (every failing pass calls it), `:631-632` (a plain SIGTERM calls it); `workers/nos-runner-watchdog/src/decide.js:43-45` (a change the watchdog did not make resets its counts), `:103-116` (it writes the label back after 2 good checks; its back-off counter `flaps` grows only on its own down switch) | With two hosts on one variable, one failing host writes the fallback on every pass (about 30 s). The healthy host's runners make the watchdog write the label back after 2 checks, and the failing host overwrites it again. The whole pool runs hosted most of the time, with a pair of alerts per cycle. This matters for the parallel run of a move and for Q3 option B |

### Already host-neutral

- The slot state machine: `slot_put`, `slot_load`, `reconcile`, `stop_slot`,
  `restart_stale_slots`, `deregister_pending`, `tend_slots`, `cmd_once`,
  `cmd_run` (`supervisor.sh:121-592`), once the VM calls go through a driver.
- JIT handoff: the 0600 env file, deleted right after `run`
  (`supervisor.sh:496-506`), and the image entrypoint that unsets it
  (`image/entrypoint.sh:6-13`).
- Failover: `set_ubuntu`, the hold rule, `remote_failover`, `failover_idle`
  (`supervisor.sh:410-456`). The supervisor only ever writes the fallback.
- GitHub App JWT and API calls (`github-app.sh:7-21`, `:30-82`): `openssl`,
  `base64 -d`, `curl` with headers on stdin.
- `notify` (ntfy URL on stdin), `planned_stop`, the SIGHUP and SIGTERM
  traps.
- `config.sh:33-39` already picks `sha256sum` or `shasum`.
- `update.sh`: `git fetch` plus `merge --ff-only`, the failure counter and
  alert.
- `find -mmin` and `df -Pk` (`supervisor.sh:160-165`) work on both BSD and
  GNU.
- The watchdog Worker: it has no host field at all (see "Watchdog" below).
- Workflows: `runs-on: ${{ vars.NOS_RUNNER || 'ubuntu-latest' }}` names a
  label, not a host.

## Security properties that must survive a move

Each Linux driver is judged against these. A driver that cannot hold one is
not a candidate unless Andrew accepts the gap in writing.

1. **One fresh environment per job.** A JIT runner takes exactly one job; the
   VM is removed when it exits (`--rm`); no shared folders, host mounts,
   runtime socket or Keychain in the job.
2. **No LAN access from a job.** Private ranges (RFC 1918, link-local, CGNAT,
   ULA and link-local IPv6) are dropped for job traffic, both to other hosts
   and to the host's own addresses. Only internet egress and DNS remain.
3. **Fail closed when the guard is not confirmed.** No fresh ok file means
   stop every VM, start none, fail over (`supervisor.sh:190-192`, `:554`). A
   VM outside the guarded subnet is a sticky stop (`supervisor.sh:196-209`).
   The guard removes the ok file on any failure (`net/pf-guard.sh:27-37`).
4. **The fork guard.** From part 4 (D7) the image carries the job-started
   hook (`scripts/swm-macos-runner/guest/job-started.sh`), which denies fork
   PRs and unknown events, and fails closed. It lives in the image, so it moves
   with it. A pool whose runner group allows public repos must not start
   without it.
5. **Secrets stay out of argv, logs and files the job can read.** The App key
   (`github-app.sh:16-21`), the installation token (`github-app.sh:49`) and
   the JIT config (`supervisor.sh:465`).
6. **The supervisor only writes the fallback value**; the watchdog is the only
   writer of the self-hosted label (`supervisor.sh:24`).

New for Linux: **no job-to-job traffic.** Two job environments on one bridge
must not reach each other. Whether today's pf rules block VM-to-VM traffic on
`bridge100` is not verified (see "Unverified").

## Target shape: one driver interface per seam

The supervisor, installer and updater call only these functions. Each host
type sources one implementation per seam from `drivers/`. The macOS
implementation is today's code moved, with the same commands, flags, parsing
and messages. All driver calls that touch the runtime go through `bounded`
with `NOS_CONTAINER_TIMEOUT`, as today. Every external command stays
injected through a `*_BIN` variable.

### 1. VM driver (`drivers/vm-<name>.sh`)

| Function | Inputs | Output | Failure contract |
|---|---|---|---|
| `vm_list` | none | sets `VM_LIST`: one line per VM of this pool, `NAME ADDR` (`ADDR` is `-` when it has no IPv4 yet) | rc 0: the runtime answered and the output parsed. rc 1: the runtime is down or the output is not understood (today: `KIND=apiserver`, `supervisor.sh:148-159`). rc 2: the listing has no address column (today: the sticky `KIND=pf`, `supervisor.sh:173`, `:209`) |
| `vm_run NAME ENVFILE` | `NOS_CPUS`, `NOS_MEMORY`, `NOS_IMAGE`, `HOST_JOB_NET` | none | rc 0 only when the VM started detached with remove-on-exit. The env file is passed by path, never by content |
| `vm_stop NAME` | name | none | rc 0 when stopped or already gone |
| `vm_image_present TAG` | tag | none | rc 0 present, rc 1 surely missing, other rc a runtime fault (`install.sh:118-125`) |
| `vm_image_build TAG DIR` | tag, `image/`, `HOST_ARCH` | none | rc 0 only when the tag now exists |
| `vm_data_path` | none | the path whose free space limits jobs | prints nothing on error |

The supervisor keeps the name filter (seam 7), now as
`^${NOS_NAME_PREFIX}[0-9]+-[0-9]+$`, and the subnet check, now against
`NOS_VM_SUBNET`.

**macOS implementation (`vm-apple-container.sh`).** Today's code:
`container ls` with the `ID` header check and the `IP` column,
`container run -d --rm --name N -c CPUS -m MEM --env-file F IMAGE`,
`container stop`, `container image inspect`, `container build -t`. The
default network stays 192.168.64.0/24. Byte-for-byte is possible for every
call; only the place of the code changes.

**Linux candidates.**

| Option | Isolation compared with one VM per job today | Notes |
|---|---|---|
| Docker Engine + Kata Containers runtime (`--runtime io.containerd.kata.v2`) | Same class: one lightweight VM with its own guest kernel per container | Keeps the OCI image and the Containerfile. CLI close to `container` (`run -d --rm --name --cpus -m --env-file`, `ps --format`, `stop`, `image inspect`, `build`). Needs hardware virtualization (`/dev/kvm`) |
| Podman + Kata | Same class as above | Daemonless, which suits a call-per-step supervisor. Podman's support for Kata's current shim-v2 runtime is not verified; check before choosing it over Docker |
| Docker or Podman + gVisor (`runsc`) | Weaker than a VM: a user-space kernel filters syscalls, but no hardware boundary | Some build tools hit unsupported syscalls; I/O is slower |
| Docker or Podman + runc (plain containers) | Much weaker: the job shares the host kernel. The image gives the `runner` user passwordless sudo (`image/Containerfile:28-30`), so a job is root in its container, and one kernel bug reaches the host | GitHub's Actions Runner Controller runs jobs this way; GitHub-hosted runners and actuated give each job a VM instead |
| Incus (or libvirt) full VMs, ephemeral | Same as today or stronger: a full VM per job | Needs a VM image, not an OCI image: a second image pipeline. Closest to the Tart design of the macOS pool |

**Recommendation: Docker Engine with the Kata runtime**, gated by a spike on
the NUC. Reasons: with Podman + Kata, it is one of the two options that keep
both the OCI image and the VM-per-job boundary; the CLI maps almost one to one onto today's calls;
the industry default for untrusted CI is a VM per job (GitHub-hosted runners,
actuated), and container-per-job (ARC) is the documented weaker pattern. If
Kata fails the spike, the fallback is not chosen here: see Q1.

Why Docker over Podman with the same runtime: Docker's support for shim-v2
runtimes such as Kata is documented, and Podman's is not verified (above).
If H0 shows Podman runs Kata, its daemonless model is worth a second look.

Linux implementation notes: a dedicated bridge network per host,
`--subnet ${NOS_VM_SUBNET}`, inter-container traffic off
(`com.docker.network.bridge.enable_icc=false`), IPv6 per Q11; `--cpus` (not
`-c`); `docker ps --filter name=^PREFIX --format '{{.Names}}'` plus
`docker inspect` for the address. Never mount `/var/run/docker.sock` into a
job.

### 2. Service manager (`drivers/svc-<name>.sh`, install time only)

| Function | Inputs | Output | Failure contract |
|---|---|---|---|
| `svc_render KIND OUT` | `supervisor` or `updater`; `@LIBEXEC@`, `@HOME@`, `@EXIT_TIMEOUT@`, `@NTFY_ENV@` | a unit file | rc 1 on any write error |
| `svc_put KIND FILE` | rendered file | sets `PUT=1` on change | as `put_file` today (`install.sh:83-96`) |
| `svc_load UNIT` | unit | none | writes the planned-stop marker first, stops, waits up to the exit timeout + 30 s, starts; clears the pending marker only on success (`install.sh:159-175`) |
| `svc_restart_code UNIT` | unit | none | SIGHUP; the manager respawns it (`install.sh:194-207`) |

Contract that both implementations keep: the stop timeout is above
`NOS_SHUTDOWN_MAX_S` (`config.sh:20-21`); a SIGTERM without the planned-stop
marker fails over; the updater never reloads its own unit
(`install.sh:182-188`).

**macOS:** today's LaunchAgents in `gui/<uid>`, unchanged.

**Linux (recommended: systemd system units with `User=`).** `KeepAlive` maps
to `Restart=always` (it also restarts after the clean exit 0 that SIGHUP
causes, `supervisor.sh:621-623`); `ExitTimeOut` to `TimeoutStopSec`;
`KillMode=mixed` so SIGTERM reaches only the supervisor first, as launchd
does; `StartInterval 600` to a `.timer` with `OnUnitActiveSec=600`; logs to
journald. Prior art: the Actions runner's own `svc.sh` installs a systemd
unit on Linux and a LaunchAgent on macOS. No GUI login is needed (seam 13).

### 3. LAN guard (`drivers/guard-<name>.sh`, root)

The supervisor side does not change: `guard_ok_fresh` is today's
`pf_ok_fresh`, reading `NOS_GUARD_OK_FILE` (default: today's
`NOS_PF_OK_FILE`). The root side has one job, run at boot and every 60 s:

| Function | Contract |
|---|---|
| `guard_apply` | load the drop rules for every pool subnet on this host |
| `guard_verify` | list the loaded rules and count them against the expected shape |
| `guard_ok` / `guard_fail` | replace the ok file in one step (temp file + `mv`) only after both pass; remove it on any failure. One pool set's failure never removes another set's ok file (`net/pf-guard.sh:27-28`) |

**macOS:** today's `pf-guard.sh`, unchanged, including the Tart anchors.

**Linux (recommended: nftables, its own table, root systemd timer).** One
`table inet nos_runner` with two base chains: `forward` (job to the LAN) and
`input` (job to the host's own addresses, which pf's `in` rule covers on
macOS but Linux routes through a different hook). Each drops
`ip saddr ${NOS_VM_SUBNET}` to the private set, and handles IPv6 from the
job bridge per Q11. A drop in any nftables base chain is final, so Docker's
own rules in other tables cannot reopen it. Verification: `nft -j list table
inet nos_runner` and a rule count, as `check_v4_anchor` does today. DNS is
Q11: today jobs resolve through the gateway, which forwards to the host's
resolvers, and those include the LAN DNS (NOS spec, Q1). Ok file:
`/run/nos-runner-guard.ok`.

### 4. Secret store (in `github-app.sh`)

| Function | Inputs | Output | Failure contract |
|---|---|---|---|
| `secret_app_key` | `GH_APP_KEY_DRIVER`, then `GH_APP_KEY_SERVICE`/`GH_APP_KEY_ACCOUNT` (Keychain) or `GH_APP_KEY_CRED` (credential name) | the key as base64 PEM text on stdout, as today | rc 1 with no output. Never writes a file, never puts the key in argv |

`app_jwt` calls `secret_app_key` instead of `security` directly. The default
driver is `keychain`, so `github-app.sh:28` behaves byte for byte the same
for both supervisors that source it (seam 10).

**Linux options.**

- A root-owned file, mode 0400, owned by the service user. Simple. Any
  process of that user can read it at any time, and backups copy it in
  clear.
- **systemd credentials (recommended).** `systemd-creds encrypt` stores the
  key encrypted to the host (and to the TPM, when one is present);
  `LoadCredentialEncrypted=` hands it to the unit in a private
  `$CREDENTIALS_DIRECTORY` for the life of the process. Prior art: systemd's
  documented way to give services secrets. The content stays base64 PEM text,
  so `_pem` does not change.

Honest limit: on Linux the supervisor needs the runtime socket, which is
root-equivalent (Q5). So the credential mainly protects the key at rest and in
backups, not against a compromised supervisor.

### 5. CPU architecture (image)

`HOST_ARCH` (`arm64` or `x86_64`) comes from the host config and becomes a
build argument. The Containerfile maps it to each upstream's name (runner and
node: `arm64`/`x64`; gh: `arm64`/`amd64`) and holds one SHA per arch per
artifact. The image tag format (`config.sh:57-65`) stays the same: each host
builds its own image locally. On x86_64 the native-module gap the NOS spec
names (`better-sqlite3` with no arm64 prebuild) goes away, since GitHub's
`ubuntu-latest` is x86_64 too.

### 6. Constants and shell

- `NOS_VM_SUBNET` replaces the literal 192.168.64.0/24 in the supervisor; the
  guard rules for each host are rendered from the same value. The subnet must
  not overlap the host's LAN.
- Shared scripts stay bash 3.2 compatible while MIMOLETTE is a host: the macOS
  pool and the Linux pool on MIMOLETTE both run under `/bin/bash` 3.2.
  `bounded` stays, rather than two code paths. `/bin/bash` exists on Ubuntu.
- `NOS_NAME_PREFIX` replaces the `mimolette-` literal (seam 7).
- `smoke.sh` probe addresses come from the host config (seam 11).

## Config: pool and host

Two kinds of file, both plain shell assignments that the installer validates
against a fixed key list:

- **Pool file**, `pools/<pool>.conf`: who the pool is. `POOL_ORG`,
  `POOL_VARIABLE` (`NOS_RUNNER`), `POOL_VISIBILITY` (`private` today; D7
  changes it), `POOL_LABEL`, `POOL_FALLBACK`, `POOL_GROUP_ID`,
  `POOL_APP_ID`, `POOL_INSTALLATION_ID`, `POOL_KEY_NAME`, `POOL_ALERT`
  ("NOS runner"), `POOL_ALLOWED_OWNERS` (fork guard; required when the runner
  group allows public repos), `POOL_UNIT` (service label stem).
- **Host file**, `hosts/<host>.conf`: where it runs. `HOST_VM_DRIVER`
  (`apple-container` or `docker-kata`), `HOST_SVC_DRIVER` (`launchd` or
  `systemd`), `HOST_GUARD_DRIVER` (`pf` or `nftables`), `HOST_SECRET_DRIVER`
  (`keychain` or `systemd-creds`), `HOST_ARCH`, `HOST_POOLS` (which pools run
  here), and per pool on this host: name prefix, subnet, slots, CPUs, memory,
  free-disk floor, LAN probe addresses.

The host is named by a one-line file written at first install
(`~/.config/runner-host` on macOS, `/etc/runner-host` on Linux); the code
never guesses it from `hostname`. On macOS a missing file means `mimolette`,
which keeps today's install working. On Linux a missing file is an error.
Precedence: environment, then host file, then pool file, then the defaults in
`config.sh`.

The defaults in `config.sh` stay exactly today's values, so a MIMOLETTE
install with no new files behaves as now. Each (host, pool) instance gets its
own state dir, libexec dir and unit names. The ok file belongs to the guarded
network, not the instance: pools that share a job network read the same ok
file.

**Part 5** is then a new `pools/swm-linux.conf`, `swm-linux` added to
`HOST_POOLS` in `hosts/mimolette.conf`, and a second instance install. Both
Linux pools on MIMOLETTE share Apple `container`, its 192.168.64.0/24 network
and the NOS pf anchor, so both read `/var/run/nos-runner-pf.ok`. The guard
needs no new rules and `install-pf.sh` needs no sudo run (verify in part 5
that the second pool's VMs get addresses in 192.168.64.0/24). The name
prefixes must differ (seam 7). **A host move** is the same pool listed in a new host file
and then removed from the old one.

**RAM on MIMOLETTE for part 5.** MIMOLETTE has 16 GB. Today: NOS 2 slots x
4 GB (`config.sh:7-9`), macOS 1 slot x 6144 MB
(`scripts/swm-macos-runner/config.sh:11`), and the `buildkit` builder VM at
2 GB (NOS spec, Q2). These are configured limits, not measured use, and they
add up to about 16 GB before macOS itself. My reading, not a decision: part
5's "existing RAM budget" means the swm Linux pool takes slots from NOS or
shares them; the host file is where such a split would live. Measure real use
before part 5. If the limits hold, this is one argument for the move.

### Watchdog

Verified in `workers/nos-runner-watchdog/src/pools.js:43-72`: a pool is org,
variable, label, fallback, visibility, App and cron. There is no host field.
`getRunners` (`github.js:86-98`) counts online org runners by label only.

- **Host move: nothing**, as long as the label stays. Runners from both hosts
  count during a parallel run.
- **Label rename (Q2):** `pools.js:49` and the default in `decide.js:7`
  change in the same cut-over as the supervisor's label.
- **Part 5:** a new `POOLS` entry (`app: "swm"`, `org: smartwatermelon`,
  `variable: SWM_RUNNER`, its label, `fallback: ubuntu-latest`, visibility per
  D1) and a third cron string in `wrangler.toml:8`. The NOS spec's Q4 lists 5
  cron triggers per account on the free plan. Whether other Workers on the
  account use triggers is not checked. KV writes grow by about 144 a day per
  pool, against 1,000.

## Sequencing

Each step is one PR, with `bash scripts/nos-runner/tests/run-tests.sh` and
`shellcheck -S info` on every changed script. A step that touches
`github-app.sh` or the pf guard also runs
`bash scripts/swm-macos-runner/tests/run-tests.sh` (seam 10). Tests stay
hermetic: every runtime, service, firewall, secret and delete command is a
stub reached through a `*_BIN` variable. A new safety test runs its red phase
first in a disposable Linux container, never on a host (Protocol 3).

### Before part 5 (behaviour-preserving, macOS only)

| Step | Change | Test approach |
|---|---|---|
| S1 | Pool identity into config: variable, visibility, label, group id, alert text, key name, name prefix with the anchored filter (seams 7, 8) | Existing suite unchanged and green. New cases: an exact-bytes check that the default `VAR_BODY` is today's string; a second prefix whose VMs a first-pool `reconcile` must not stop; `tend_slots` does not count them |
| S2 | Secret driver in `github-app.sh`, default `keychain` (seam 4) | `test-github-app.sh` unchanged; a stubbed `security` sees the same argv. Both test suites |
| S3 | VM driver extracted: `drivers/vm-apple-container.sh` (seam 1) | Existing container stub, unchanged. A driver contract test file that any VM driver must pass: rc 1 on no header, rc 2 on no address column, env file never in argv |
| S4 | Service driver extracted: `drivers/svc-launchd.sh` (seam 2) | `test-install.sh` with the launchctl stub, unchanged; same plist bytes rendered |
| S5 | Subnet and data path as config (seams 6, 12); `NOS_GUARD_OK_FILE` alias | Existing subnet tests; one with another subnet value |
| S6 | Host and pool files, with today's defaults | A MIMOLETTE install with no files renders the same plists and libexec bytes as before |
| S7 | Two-host failover (seam 14), as Q10 decides. With option A: before it writes the fallback, the supervisor reads the org's runners and skips the write when an online runner with the pool label is not one of its own prefix; it still stops its own slots and alerts once | Stub runners list with a peer runner online: no PATCH, own slots stopped. No peer: today's PATCH, byte for byte. Runner list read fails: write the fallback (fail closed to hosted) |

### In part 5

| Step | Change | Test approach |
|---|---|---|
| P1 | `pools/swm-linux.conf`, second instance on MIMOLETTE, fork guard required | Two-pool test: two state dirs, two prefixes, one stubbed `container`; neither stops the other's VMs |
| P2 | Watchdog `POOLS` entry and cron | `npm --prefix workers/nos-runner-watchdog test` with a third pool |

### When the real host exists

| Step | Change | Test approach |
|---|---|---|
| H0 | Spike on the NUC (throwaway): Kata runs the image; the nftables guard blocks the LAN and the host; jobs cannot reach each other; one JIT job passes | Manual, like the NOS spike (Q1 to Q2 there). Results written into this spec |
| H1 | Multi-arch Containerfile (seam 5) | Image hash test; build both arches in CI only if cheap, else on the hosts |
| H2 | `drivers/vm-docker-kata.sh` | The S3 contract test with a stubbed `docker` |
| H3 | `drivers/svc-systemd.sh` and unit templates | Stubbed `systemctl`; rendered units compared to fixtures |
| H4 | `drivers/guard-nftables.sh` and its root timer | Stubbed `nft`, the same cases as `test-pf-guard.sh` (fail removes ok file, wrong rule count fails, one set's failure keeps the other's ok file) |
| H5 | `systemd-creds` secret driver | Stubbed reader; refuses a missing credentials dir |
| H6 | `smoke.sh` on Linux with host probe addresses | Run on the new host only, like today |
| H7 | Runbook for the new host, and an `install.sh --remove` that writes the planned-stop marker | Install test for remove |

## What the new host must have

| Need | Value, from current config | Why |
|---|---|---|
| CPU | x86_64 or arm64 with hardware virtualization on, and `/dev/kvm` present | Kata needs KVM |
| CPU threads | `NOS_CPUS` 4 x `NOS_SLOTS` 2 = 8 vCPUs today (`config.sh:7-8`) | A host with fewer threads oversubscribes; see Q6 |
| RAM | `NOS_MEMORY` 4 GB x 2 slots = 8 GB for jobs, plus per-VM overhead (measure in H0; Kata's base VM memory may add to the limit), plus the OS and image builds (about 2 to 4 GB). 16 GB recommended, 12 GB minimum | Two jobs at once, as today |
| Disk | SSD. `NOS_MIN_FREE_GB` 20 (`config.sh:10`) free at all times, plus every image tag (old tags are never removed, runbook section 5), plus each job's writable layer. 120 GB or more recommended | The supervisor fails over below the floor |
| OS | A systemd Linux with nftables and `systemd-creds`. Suggested: Ubuntu Server 24.04 LTS (Q12) | Same base as the image; its systemd 255 has `systemd-creds`; nftables is its default firewall backend |
| Network | Wired; outbound HTTPS to GitHub, ntfy.sh and package registries; no inbound ports; a job subnet that overlaps none of its LAN ranges; known LAN ranges for the smoke probes | Same as MIMOLETTE: nothing connects in |
| Power | Powers on after a power loss (BIOS setting); no login needed | The service starts at boot |
| Use | Dedicated to runners, or Andrew accepts the risk of Q5 | The supervisor holds root-equivalent access |

### Facts Andrew must supply about the NUC7i5BNH

1. Installed RAM. Intel's spec sheet lists a 32 GB maximum in two SO-DIMM
   slots (from memory; check it).
2. Storage: the M.2 drive and anything in the 2.5-inch bay. SSD or HDD, and
   size.
3. CPU, from `lscpu`. Intel lists the i5-7260U as 2 cores and 4 threads (from
   memory; check it).
4. Whether VT-x is on in the BIOS, and whether the TPM (Intel PTT) is on.
5. BIOS version. Intel has ended support for NUC7 boards; say whether the
   latest BIOS and CPU microcode are installed
   (`/sys/devices/system/cpu/vulnerabilities/*` shows the side-channel
   mitigations, which matter for VM isolation on this CPU generation).
6. Where it sits on the network: wired or wireless, which subnet, and the
   addresses of the router, LAN DNS and any host it must never reach.
7. Whether it will run anything else.
8. Whether its current OS can be wiped.

## Move runbook (outline)

Preconditions: H0 to H7 merged; host checklist done; the pool's label
decision (Q2) made.

1. **Install the new host.** OS, then Docker Engine, Kata, nftables, git,
   jq, curl, openssl. Clone dev-env over HTTPS to the updater's path. Write
   `/etc/runner-host`. Install the guard as root and confirm the ok file.
   Store the App key (Q4) as an encrypted credential. Run `install.sh` for
   the pool with a name prefix unique to this host.
2. **Smoke.** `smoke.sh` with this host's probe addresses: internet and DNS
   reachable; router, LAN DNS, the host's own ssh port and a second job all
   blocked.
3. **Parallel run.** Both hosts register runners with the pool label, so both
   take jobs, and the watchdog counts both. Watch a day of jobs in the new
   host's journal. Known risk until S7 lands (seam 14): if either host's
   self-check fails, its supervisor sets the variable to the fallback on
   every pass. The watchdog writes the label back, and the failing host
   overwrites it again, so the whole pool runs hosted. If that happens,
   remove the failing host's instance at once, or hold the variable.
4. **Switch.** On MIMOLETTE, remove the pool's instance with
   `install.sh --remove` (planned stop: idle VMs stop and deregister, busy VMs
   finish, the variable is kept). Remove the pool from
   `hosts/mimolette.conf`.
5. **Retire.** After the rollback window (its length is Q8),
   remove the old image tags and the pool's Keychain item on MIMOLETTE, and
   revoke that host's App key in GitHub if it had its own. Remove the pool's
   pf rules only if no other pool on MIMOLETTE uses them.

**Rollback.** During the parallel run: remove the new host's instance; the
old host never stopped. After the switch: run `install.sh` for the pool on
MIMOLETTE again (the clone and the Keychain item are still there during the
window), then remove the new host's instance. At any time: a hold
(`NOS_RUNNER=ubuntu-24.04`, runbook section 6) sends all of the pool's CI to
GitHub-hosted runners while either host is repaired.

## Open questions

**Q1. Linux isolation if Kata fails. DECISION NEEDED (Andrew).**

- A. Kata (VM per job) or nothing: if it fails on the NUC, the Linux pool
  stays on MIMOLETTE. Same isolation as today.
- B. Accept gVisor: no hardware boundary, but a filtered kernel surface.
- C. Accept plain containers (runc), maybe rootless Podman: the job shares the
  host kernel, and job code is root in its container. Weakest.
- D. Full VMs (Incus or libvirt): same isolation, but a second image pipeline.

**Q2. The runner label after the move. DECISION NEEDED (Andrew).**

- A. Keep `mimolette` on every host. Nothing changes in the watchdog or the
  workflows, but the label names a host the pool no longer runs on.
- B. Rename to a host-neutral label (for example `nos-linux`) in one
  cut-over: supervisor, `pools.js:49`, `decide.js:7`, runbook. Workflows read
  the variable, so they do not change (verify that no workflow names
  `mimolette` literally).

**Q3. Which Linux pools move, and does MIMOLETTE keep Linux slots? DECISION
NEEDED (Andrew).** The requirement says "most" runners on MIMOLETTE.

- A. Move every Linux pool to the NUC; MIMOLETTE keeps macOS only.
- B. Both hosts serve the same labels for good: more capacity. Either host
  alone keeps the pool alive only after S7 (seam 14); without it, one failing
  host sends the whole pool to hosted runners.
- C. Split by pool: for example NOS on the NUC, swm Linux on MIMOLETTE.

**Q4. App key on the new host. DECISION NEEDED (Andrew).**

- A. A new private key for the same App, one per host (a GitHub App may hold
  several keys). Each host's key can be revoked alone.
- B. Copy the existing key. One less key to manage; a leak on either host
  needs a rotation on both.

**Q5. Supervisor privilege on Linux. DECISION NEEDED (Andrew).** Docker's
socket is root-equivalent. Kata with Docker probably needs rootful Docker
(not verified; see Unverified).

- A. A dedicated runner host, and the supervisor's user is in the `docker`
  group.
- B. The supervisor runs as root under systemd. The same power, said openly.
- C. A narrow sudo rule for the exact runtime commands. Harder to keep exact
  as the driver changes.

**Q6. CPU sizing on a 4-thread host. DECISION NEEDED (Andrew).**

- A. 2 slots x 2 CPUs: same concurrency, slower jobs.
- B. 1 slot x 4 CPUs: same job speed, half the concurrency.
- C. 2 slots x 4 CPUs, oversubscribed: fine when jobs are light, slow when both
  are heavy.

**Q7. Code home. DECISION NEEDED (Andrew).**

- A. Keep `scripts/nos-runner/` as the home of the multi-pool, multi-host
  code; rename later, if at all. A rename changes unit names and the updater's
  watch path, which is a plist change and so a failover event (runbook
  section 5).
- B. Rename now (for example `scripts/linux-runner/`), before part 5 adds a
  second pool.

**Q8. Rollback window after a switch. DECISION NEEDED (Andrew).** How long
the old host keeps its install, image and key before step 5 (Retire).

- A. 7 days: little disk held, and a week of normal load proves the new host.
- B. 30 days: covers a monthly pattern (for example a Dependabot burst),
  but holds the old key and images longer.
- C. Until Andrew says so: no timer.

**Q9. Job-to-job traffic. DECISION NEEDED (Andrew).**

- A. Require it blocked on every host. Verify MIMOLETTE first; if pf does not
  block VM-to-VM traffic on `bridge100`, fix it there too.
- B. Require it only on Linux, where the fix is one network option.

**Q10. Two hosts on one pool variable (seam 14). DECISION NEEDED (Andrew).**

- A. Peer-aware failover (S7): a supervisor writes the fallback only when no
  other host's runner with the pool label is online. The watchdog still
  catches a peer that is online but broken. Needed for Q3 option B.
- B. No code change: keep each parallel run short, and remove a failing host
  at once (runbook step 3).

**Q11. Linux job network: DNS and IPv6. DECISION NEEDED (Andrew).**

- DNS. A: a public resolver per job (`--dns`), and no DNS to the gateway; the
  job loses the LAN DNS's view, but cannot query it either. B: the host's
  resolvers, as today on MIMOLETTE (they include the LAN DNS).
- IPv6. A: off on the job network, with all IPv6 from the job bridge dropped.
  B: as today, drop only ULA and link-local, and allow public IPv6.

**Q12. Operating system on the new host. DECISION NEEDED (Andrew).**

- A. Ubuntu Server 24.04 LTS: same base as the job image, systemd 255.
- B. Debian 13: smaller base, and also systemd with nftables.
- C. Another systemd distribution Andrew already runs.

## Unverified

- Whether pf's `block drop in quick inet from 192.168.64.0/24 to
  <nos_private>` stops one Apple `container` VM from reaching another on
  `bridge100`.
- Podman's support for Kata's shim-v2 runtime.
- Whether Kata under Docker needs rootful Docker.
- Debian 13's systemd and nftables details (Q12 option B), from memory.
- Real memory use of the MIMOLETTE VMs, against their configured limits.
- Kata's memory overhead per VM, and whether its base VM memory adds to
  `-m`.
- Whether Docker's embedded DNS works inside a Kata VM.
- Whether `container build` sets `TARGETARCH`. The design passes `HOST_ARCH`
  explicitly, so it does not depend on it.
- The NUC facts in its section.
- Cron triggers used by other Workers on the Cloudflare account.
