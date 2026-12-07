# Host-neutral Linux runner pool (draft)

**Status: draft, 2026-11-30; revised 2026-12-07. Docs only; no code changes. Andrew answered Q1 to Q12 on 2026-12-07; each answer is recorded under "Open questions", and the rest of the spec follows them. The four questions those answers raised (R1 to R4) were answered the same day and are recorded under "Questions raised by the decisions". The code references were re-read on `main` at 4d746cc.**

## Goal

Andrew's requirement (2026-11-30, verbatim): "All (or most) GH runners should
happen on MIMOLETTE; Linux and macOS. This should be modular enough that the
Linux runners can be moved to another machine."

So the Linux pools stay on MIMOLETTE for now, and the code must let a Linux
pool move to another host later (D2 in the rollout spec names an Intel
NUC7i5BNH). The move must not weaken any security property of today's pool.
Part 5 of the rollout adds a second Linux pool (`SWM_RUNNER`), and the same
mechanism must serve both: a new pool on a host, and the same pool on a new
host.

Andrew's decision on 2026-12-07 (Q3, A): every Linux pool (NOS and swm Linux)
moves to the NUC, and MIMOLETTE keeps the macOS pool only. If Kata fails the
H0 spike, the Linux pools stay on MIMOLETTE (Q1, A). Part 5 waits for the NUC:
the swm Linux pool lands directly on the NUC after H0 to H7, and MIMOLETTE
never runs a second Linux pool (R1, A).

Prior work this builds on:

- `docs/superpowers/specs/2026-11-10-nos-self-hosted-runner-design.md` (the NOS pool, live)
- `docs/superpowers/specs/2026-11-23-runner-fleet-rollout-design.md` (D1 to D8, decided)
- `docs/superpowers/plans/2026-11-23-runner-fleet-rollout-part1.md` (parts table; part 5 is the swm Linux pool)
- `docs/superpowers/specs/2026-12-01-runner-alert-rules-v2.md` (alert rules v2: the approved page texts)
- `docs/runbooks/nos-runner.md` (install, operate, undo; section 13 is the holder VM, canary and ordered rebuild)

Out of scope: the macOS pool (`scripts/swm-macos-runner/`) stays on
MIMOLETTE. It appears here where it shares code or host state with the Linux
pool.

## Seams: where the code is tied to macOS today

Line numbers are for `main` at 4d746cc (`4d746ccb66746b257568879fdd6f0593d76451f0`). The first draft pinned 329d629; the files that have not changed since then (`github-app.sh`, `smoke.sh`, `net/`, `launchd/`, `image/`, `wrangler.toml`) keep their numbers, and every file:line reference into the other files was read again at 4d746cc. Paths are relative to `scripts/nos-runner/` unless they start with `scripts/`, `docs/` or `workers/`.

| # | Seam | Evidence (file:line) | What is macOS-only |
|---|---|---|---|
| 1 | VM driver | `supervisor.sh:18` (`CONTAINER_BIN`), `:176` (`ctr`), `:214-233` (`container ls` name column and `ID` header), `:242-254` (IP column, form `192.168.64.3/24`), `:289` (`image inspect`), `:347`, `:357`, `:945` (`stop`), `:591` (`run -d --rm --name -c -m --env-file`), `:1011-1012` and `:1155-1156` (holder: `run -d --rm --name -c -m --entrypoint /bin/sleep IMAGE infinity`), `:1175` (`exec`, the canary); `install.sh:14-16`, `:115-123` (inspect exit 1 = missing, then `build`); `smoke.sh:6`, `:21`, `:28`, `:38` | Apple `container` 1.7.1 CLI and its table output. `-c` means CPUs there; in Docker `-c` means CPU shares, so the flags do not carry over as-is |
| 2 | Service manager | `install.sh:9` (`LAUNCHCTL_BIN`), `:19` (`~/Library/LaunchAgents`), `:21-22` (labels), `:96-110` (plist render), `:135` (`gui/<uid>` domain), `:139-164` (`print`, `bootout`, `bootstrap`), `:171-181` (updater cannot reload itself), `:186-199` (`kill SIGHUP`); `supervisor.sh:23`, `:32`, `:1671-1702` (`reload_updater`: at run time the supervisor boots the updater job out and in again, in `gui/<uid>`); `launchd/com.nightowlstudio.nos-runner.plist:23-26` (`KeepAlive`, `ExitTimeOut`), `launchd/com.nightowlstudio.nos-runner-update.plist:22-23` (`StartInterval 600`); `install.sh:72` and both plists (logs in `~/Library/Logs`) | launchd LaunchAgents in the GUI domain, at install time and at run time |
| 3 | Firewall and LAN guard | `net/nos-runner.pf:1-5`, `net/nos-runner-v6.pf:3` (`bridge100`); `net/pf-guard.sh:6` (`pfctl`), `:11` (ok file), `:14-15` (`com.apple/` anchors), `:51-73` (`pfctl -E` and its token), `:82` (needs `anchor "com.apple/*"` in the main ruleset), `:89-97` (expects 2 pass + 1 block); `net/com.nightowlstudio.nos-runner-pf.plist` (root LaunchDaemon, every 60 s); `net/install-pf.sh:13-14`, `:22-33` (`root:wheel`, `launchctl bootstrap system`); `supervisor.sh:235-240` (`pf_ok_fresh`: ok file younger than 10 min), `:1513-1518` (stop every slot and the holder when it fails); `config.sh:75` (`/var/run/nos-runner-pf.ok`) | pf anchors, a root LaunchDaemon. The ok-file contract itself is host-neutral |
| 4 | Secret store | `github-app.sh:28` (`security find-generic-password -s nos-runner-app-key -a nightowlstudiollc -w`); runbook section 2 (base64 PEM text on one line) | macOS login Keychain |
| 5 | CPU architecture | `image/Containerfile:13` (node `linux-arm64`), `:24-26` (gh `linux_arm64`), `:32` (runner `linux-arm64`); one SHA per artifact | arm64 only. An x86_64 host needs `x64` (node, runner) and `amd64` (gh) artifacts with their own SHAs |
| 6 | Constants and shell | `supervisor.sh:155-175` (`bounded`; `:157`: "macOS bash 3.2 has no timeout(1)"), `:250` and `:285` (`192.168.64.0/24` in a regex and a message), `config.sh:39-40` (`NOS_GW=192.168.64.1`, `NOS_PEER_GW=192.168.65.1`), `net/nos-runner.pf:4-5` (same subnet); `github-app.sh:15-16` (pipe, not here-string, for bash 3.2); both plists `:9` and `update.sh:9` (`/bin/bash`); runbook section 4 (`/bin/bash` commands) | Apple vmnet's default subnets; bash 3.2 as the floor |

Seams the first discovery pass missed:

| # | Seam | Evidence | Why it matters |
|---|---|---|---|
| 7 | VM name prefix and holder names | `supervisor.sh:216` (`listed_ours`: `$1 ~ /^mimolette-/`), `:218-220` (`listed_linux`: the prefix, or exactly one of the two holder names), `:248` (`bad_vm_ip` filter, the same names), `:553` (`name="mimolette-${n}-${t}"`), `:622-626` (count of ours); `:68-69` (holder names `nos-net-holder`, `nos-net-holder-2`) | A second pool on the same host whose names also start with `mimolette-` is "running, but no slot names it", so the first pool's `reconcile` stops it (`:343-348`), and `tend_slots` counts it against its own slots. The holder names are fixed: a second pool's holder needs its own names, or the two supervisors adopt, swap and stop one VM between them (`holder_fix` `:969-1003`, `holder_swap` `:1112-1166`). During a parallel run on two hosts, both hosts make runner names `mimolette-N-<epoch>` in the same org, which can collide |
| 8 | Pool identity literals and alert texts | `supervisor.sh:35-36` (`VAR_BODY` and `VAR_PATH` name `NOS_RUNNER` and `"visibility":"private"`), `:498` (`mimolette` as the only value it may overwrite), `:554` (`runner_group_id":1`), `:128`, `:153` (log class `pool=nos`), `:1583-1634` (`page_text`, the approved page table), `:893`, `:910`, `:1053`, `:1664`, `:1806-1808` (other page and notice texts); `update.sh:33`, `:73`, `:85`; `github-app.sh:28` (NOS key defaults) | Part 5's pool needs its own variable, visibility, label, group, App and alert texts. D7 already requires the visibility change. The page texts are approved word for word (`supervisor.sh:1583`). Four name MIMOLETTE (`:1596`, `:1606`, `:1616`, `:1621`), and others name a macOS place or command: `container system start` (`:1606`), the Keychain (`:1626`), `~/Library/Logs` (`:1631`, `update.sh:73`) and the path `scripts/nos-runner/install.sh` (`:1616`). Their links point at `nos-runner.md` anchors. A pool name prefix alone does not make them host-neutral |
| 9 | Homebrew paths | `supervisor.sh:15-17` (`_default_bin`), `github-app.sh:68-70` (`_default_jq`), `install.sh:14-16`, `smoke.sh:6`, both plists `:15-16` (`PATH` starts `/opt/homebrew/bin`) | Harmless on Linux (it falls back to `PATH`), but it is a host fact in code |
| 10 | Code shared with the macOS pool | `net/pf-guard.sh:16-21`, `:115-140` and `net/install-pf.sh:27-28` (the guard also loads the Tart anchors); `scripts/swm-macos-runner/supervisor.sh:13-17` (sources this `github-app.sh`), `:36-39` (sets its own key service); `scripts/swm-macos-runner/install.sh:18` (its env file is `~/.config/nos-runner/env`), `:142`, `:157` and `scripts/swm-macos-runner/update.sh:186` (copy and watch `scripts/nos-runner/github-app.sh` by path); `scripts/swm-macos-runner/config.sh:52-53` (Tart ok files) | A refactor of `github-app.sh` or the pf guard changes the macOS pool too. Its tests must run as well. The Q7 rename moves paths that the macOS pool reads |
| 11 | LAN probe addresses | `smoke.sh:45-48` (`10.0.15.1`, `192.168.0.1`, `10.0.15.63`); `smoke.sh:42` ("gateway DNS resolves") | They are MIMOLETTE's LAN. A new host may sit on another segment. On Linux, jobs do not use the gateway for DNS (Q11), so that probe changes |
| 12 | Disk path | `config.sh:76` (`NOS_DISK_PATH=${HOME}`), `supervisor.sh:234` | On Linux the images and VM disks live under the runtime's data root (for Docker, `/var/lib/docker`), not `$HOME` |
| 13 | GUI login | runbook section 4 ("the supervisor needs a GUI login before `container` runs"); NOS spec "MIMOLETTE facts" (the apiserver runs in `gui/501`) | macOS-only constraint; a Linux service needs no login |
| 14 | One host per pool, assumed by failover | `supervisor.sh:489-519` (`set_ubuntu` returns early only on the fallback or a hold, `:497-501`), `:1523-1531` and `:1546-1560` (every failing pass calls it), `:890`, `:907`, `:1308`, `:1380`, `:1406` (gateway, canary and rebuild faults call it too), `:1776-1781` (a plain SIGTERM calls it); `workers/nos-runner-watchdog/src/decide.js:53-55` (a change the watchdog did not make resets its counts), `:118-131` (it writes the label back after 2 good checks; its back-off counter `flaps` grows only on its own down switch, `:123-127`), `:144-151` (a switch to the fallback by any writer counts toward W-FLAP) | With two hosts on one variable, one failing host writes the fallback on every pass (about 30 s). The healthy host's runners make the watchdog write the label back after 2 checks, and the failing host overwrites it again. The whole pool runs hosted most of the time. Under alert rules v2 the switches push nothing (`set_ubuntu` logs class none, `supervisor.sh:491`; the watchdog's down and recovered are class none, `pools.js:18-22`). The third switch in 24 h sends a W-FLAP page, at most one per 24 h (`decide.js:7-9`), and the failing host's own incident pages once after 1 hour (`supervisor.sh:1636-1655`). This matters for the parallel run of a move (Q10) |
| 15 | Coupling to the macOS pool on the same host | `config.sh:36-58` (`NOS_GW=192.168.64.1`, `NOS_PEER_GW=192.168.65.1`, `NOS_NET_DIR=~/.local/state/runner-net`, rebuild limits); `supervisor.sh:26` and `:648-653` (`IFCONFIG_BIN`, `host_has`: is a gateway on a host interface); `:56-62` (rebuild request, macOS answer and macOS fault report, all in the shared dir); `:28` and `:794-886` (`peer_released`: `pgrep` for `tart run`, `:820`, `:879`); `:30`, `:829-830` and `:874-877` (`tart stop` on `mimolette-macos-*`); `:887-896` (L-FOREIGN page); `:1713-1715` and `:1768-1772` (the request's dir and beat); `scripts/swm-macos-runner/config.sh:56-76` (`SWM_LINUX_GW=192.168.64.1`, `SWM_NET_DIR`, `SWM_GW=192.168.65.1`) | The Linux supervisor reads the host's interfaces and the macOS runner's processes and files, and can stop the macOS runner's VM. All of it exists for one fault: the two pools' Apple VM networks sharing one host bridge (`supervisor.sh:634-646`, runbook section 13). On a host with no macOS runner it must be off. The comment at `scripts/swm-macos-runner/config.sh:60` says to turn `SWM_LINUX_GW` off "for when the Linux runners live on another machine". These values exist only as `config.sh` defaults (runbook section 13: the plist carries no knobs) |
| 16 | Holder VM and canary | `config.sh:59-74` (`NOS_HOLDER=1`, `NOS_HOLDER_CPUS=1`, `NOS_HOLDER_MEMORY=1g`, canary settings); `supervisor.sh:65-97` (names and state files); `:927-1166` (start, adopt, swap); `:1004-1020` (`holder_start`: the runner image with `/bin/sleep`, no env file, no JIT); `:1168-1329` (canary: `container exec` into the holder, `:1175`, with a script that reads `/proc/net/arp`, `:1203-1214`); `:1785-1786` (on SIGTERM the holder is left running) | The VM driver needs two calls it did not have: a run with another entrypoint, and an exec. The holder keeps the host's Linux VM network from ever having zero VMs (`:644`), and costs 1 CPU and 1 GB at all times. Whether a Linux host needs it is not verified. A stopped supervisor leaves it running, so a move must stop it |
| 17 | Shared files on one host | `update.sh:90-93` and `scripts/swm-macos-runner/update.sh:107-108` (`~/.local/state/dev-env-clone.lock`, the same path in both updaters, for the one clone); `config.sh:42` (`runner-net`, seam 15) | The code is host-neutral (a lock file under `$HOME`), but it is a fact of the host: every updater on a host shares one clone and orders its git step by this lock |
| 18 | One VM network, one owner | `supervisor.sh:218-220` (`listed_linux` sees only this pool's prefix and holder names), `:1414-1421` (`gw_order` stops this pool's slots and holder), `:1440-1457` (the drain waits until `listed_linux` is empty), `:56-58` (one request file per `NOS_NET_DIR`) | The holder, the gateway check and the ordered rebuild belong to one supervisor, but the VM network belongs to the host. With two Linux pools on MIMOLETTE's one Apple network, one pool's drain does not stop the other pool's VMs, so the "Linux side at zero VMs" step of the proven repair (`:642`) is not reached. Two pools with the same `NOS_NET_DIR` would also write the same request file. MIMOLETTE never runs a second Linux pool (R1), so this matters only if the NUC needs a holder or an ordered rebuild: H0 finds out (R2) |

### Already host-neutral

- The slot state machine: `slot_put`, `slot_load`, `reconcile`, `stop_slot`,
  `restart_stale_slots`, `deregister_pending`, `tend_slots`
  (`supervisor.sh:191-632`), once the VM calls go through a driver.
  `pass_body`, `cmd_once` and `cmd_run` are not: they run the gateway,
  holder and canary steps (seams 15, 16) and `reload_updater` (seam 2).
- JIT handoff: the 0600 env file, deleted right after `run`
  (`supervisor.sh:584-594`), and the image entrypoint that unsets it
  (`image/entrypoint.sh:6-13`).
- Failover: `set_ubuntu`, the hold rule, `remote_failover`, `failover_idle`
  (`supervisor.sh:489-537`). The supervisor only ever writes the fallback.
- GitHub App JWT and API calls (`github-app.sh:7-21`, `:30-82`): `openssl`,
  `base64 -d`, `curl` with headers on stdin.
- `notify` (ntfy URL on stdin, `supervisor.sh:123-151`), the 1-hour incident
  clock (`:1564-1669`, apart from its texts, seam 8), `planned_stop`
  (`:1736-1745`), the SIGHUP and SIGTERM traps (`:1749-1751`).
- `config.sh:79-85` already picks `sha256sum` or `shasum`.
- `update.sh`: `git fetch` plus `merge --ff-only` (`:152-153`), the
  24-hour failure clock and its page (`:58-88`; the page text is seam 8), and
  the clone lock (seam 17).
- `find -mmin` and `df -Pk` (`supervisor.sh:234-240`) work on both BSD and
  GNU.
- The watchdog's decision logic: a pool has no host field (see "Watchdog"
  below). Its W-LONG and W-FLAP texts do name MIMOLETTE (seam 8).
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
   and to the host's own addresses. Only internet egress and DNS remain. On
   Linux (Q11, A): DNS goes only to a public resolver, never to the gateway
   or the LAN DNS, and all IPv6 from the job bridge is dropped.
3. **Fail closed when the guard is not confirmed.** No fresh ok file means
   stop every VM and the holder, start none, fail over
   (`supervisor.sh:1513-1518`). A VM outside the guarded subnet is a sticky
   stop (`supervisor.sh:272-286`). The guard removes the ok file on any
   failure (`net/pf-guard.sh:27-37`).
4. **The fork guard.** From part 4 (D7) the image carries the job-started
   hook (`scripts/swm-macos-runner/guest/job-started.sh`), which denies fork
   PRs and unknown events, and fails closed. It lives in the image, so it moves
   with it. A pool whose runner group allows public repos must not start
   without it.
5. **Secrets stay out of argv, logs and files the job can read.** The App key
   (`github-app.sh:16-21`), the installation token (`github-app.sh:49`) and
   the JIT config (`supervisor.sh:571`, `:584-594`).
6. **The supervisor only writes the fallback value**; the watchdog is the only
   writer of the self-hosted label (`supervisor.sh:34-35`).
7. **No job-to-job traffic** (Q9, A: on every host). Two job environments on
   one bridge must not reach each other. Whether today's pf rules block
   VM-to-VM traffic on `bridge100` is not verified, and on MIMOLETTE the
   Linux VMs and the macOS Tart VM may share `bridge100` (see "Unverified").
   S0 tests MIMOLETTE first; if the traffic is open, pf is fixed there.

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
| `vm_list` | none | sets `VM_LIST`: one line per VM of this pool (runner VMs and holder), `NAME ADDR` (`ADDR` is `-` when it has no IPv4 yet) | rc 0: the runtime answered and the output parsed. rc 1: the runtime is down or the output is not understood (today: `KIND=apiserver`, `supervisor.sh:221-233`, `:268-271`). rc 2: the listing has no address column (today: the sticky `KIND=pf`, `supervisor.sh:247`, `:283-286`) |
| `vm_run NAME ENVFILE` | `NOS_CPUS`, `NOS_MEMORY`, `NOS_IMAGE`, `HOST_JOB_NET`, `HOST_JOB_DNS` | none | rc 0 only when the VM started detached with remove-on-exit. The env file is passed by path, never by content |
| `vm_run_holder NAME` | `NOS_HOLDER_CPUS`, `NOS_HOLDER_MEMORY`, `NOS_IMAGE`, `HOST_JOB_NET` | none | As `vm_run`, with no env file and the entrypoint `/bin/sleep` with `infinity` (today: `supervisor.sh:1011-1012`, `:1155-1156`) |
| `vm_exec NAME CMD...` | name, command | the command's stdout in `CTR_OUT` | the command's rc, or 124 after `NOS_CANARY_TIMEOUT_S` (today: `container exec`, `supervisor.sh:1175`) |
| `vm_stop NAME` | name | none | rc 0 when stopped or already gone |
| `vm_image_present TAG` | tag | none | rc 0 present, rc 1 surely missing, other rc a runtime fault (`install.sh:115-123`) |
| `vm_image_build TAG DIR` | tag, `image/`, `HOST_ARCH` | none | rc 0 only when the tag now exists |
| `vm_data_path` | none | the path whose free space limits jobs | prints nothing on error |

The supervisor keeps the name filter (seam 7), now as
`^${NOS_NAME_PREFIX}[0-9]+-[0-9]+$` plus the pool's own two holder names, and
the subnet check, now against `NOS_VM_SUBNET`.

**macOS implementation (`vm-apple-container.sh`).** Today's code:
`container ls` with the `ID` header check and the `IP` column,
`container run -d --rm --name N -c CPUS -m MEM --env-file F IMAGE`, the
holder's `container run ... --entrypoint /bin/sleep IMAGE infinity`,
`container exec`, `container stop`, `container image inspect`,
`container build -t`. The default network stays 192.168.64.0/24.
Byte-for-byte is possible for every call; only the place of the code changes.

**Linux candidates.**

| Option | Isolation compared with one VM per job today | Notes |
|---|---|---|
| Docker Engine + Kata Containers runtime (`--runtime io.containerd.kata.v2`) | Same class: one lightweight VM with its own guest kernel per container | Keeps the OCI image and the Containerfile. CLI close to `container` (`run -d --rm --name --cpus -m --env-file`, `ps --format`, `exec`, `stop`, `image inspect`, `build`). Needs hardware virtualization (`/dev/kvm`) |
| Podman + Kata | Same class as above | Daemonless, which suits a call-per-step supervisor. Podman's support for Kata's current shim-v2 runtime is not verified; check before choosing it over Docker |
| Docker or Podman + gVisor (`runsc`) | Weaker than a VM: a user-space kernel filters syscalls, but no hardware boundary | Some build tools hit unsupported syscalls; I/O is slower |
| Docker or Podman + runc (plain containers) | Much weaker: the job shares the host kernel. The image gives the `runner` user passwordless sudo (`image/Containerfile:28-30`), so a job is root in its container, and one kernel bug reaches the host | GitHub's Actions Runner Controller runs jobs this way; GitHub-hosted runners and actuated give each job a VM instead |
| Incus (or libvirt) full VMs, ephemeral | Same as today or stronger: a full VM per job | Needs a VM image, not an OCI image: a second image pipeline. Closest to the Tart design of the macOS pool |

**Recommendation: Docker Engine with the Kata runtime**, gated by a spike on
the NUC. Reasons: with Podman + Kata, it is one of the two options that keep
both the OCI image and the VM-per-job boundary; the CLI maps almost one to one onto today's calls;
the industry default for untrusted CI is a VM per job (GitHub-hosted runners,
actuated), and container-per-job (ARC) is the documented weaker pattern. If
Kata fails the spike, the Linux pools stay on MIMOLETTE (Q1, A).

Why Docker over Podman with the same runtime: Docker's support for shim-v2
runtimes such as Kata is documented, and Podman's is not verified (above).
If H0 shows Podman runs Kata, its daemonless model is worth a second look.

Linux implementation notes: a dedicated bridge network per host,
`--subnet ${NOS_VM_SUBNET}`, inter-container traffic off
(`com.docker.network.bridge.enable_icc=false`), no IPv6 on the network
(Q11, A), `--dns ${HOST_JOB_DNS}` on every run (Q11, A); `--cpus` (not
`-c`); `docker ps --filter name=^PREFIX --format '{{.Names}}'` plus
`docker inspect` for the address. Never mount `/var/run/docker.sock` into a
job.

### 2. Service manager (`drivers/svc-<name>.sh`)

| Function | Inputs | Output | Failure contract |
|---|---|---|---|
| `svc_render KIND OUT` | `supervisor` or `updater`; `@LIBEXEC@`, `@HOME@`, `@EXIT_TIMEOUT@`, `@NTFY_ENV@` | a unit file | rc 1 on any write error |
| `svc_put KIND FILE` | rendered file | sets `PUT=1` on change | as `put_file` today (`install.sh:81-94`) |
| `svc_load UNIT` | unit | none | writes the planned-stop marker first, stops, waits up to the exit timeout + 30 s, starts; clears the pending marker only on success (`install.sh:139-164`) |
| `svc_restart_code UNIT` | unit | none | SIGHUP; the manager respawns it (`install.sh:186-199`) |
| `svc_reload_updater` | the updater's unit | none | run time, from the supervisor: stop the updater, wait up to `NOS_RELOAD_WAIT_S`, start it; keep the pending marker on failure (today: `reload_updater`, `supervisor.sh:1671-1702`) |

Contract that both implementations keep: the stop timeout is above
`NOS_SHUTDOWN_MAX_S` (`config.sh:27`); a SIGTERM without the planned-stop
marker fails over; the updater never reloads its own unit
(`install.sh:171-181`); the supervisor reloads it instead.

**macOS:** today's LaunchAgents in `gui/<uid>`, unchanged.

**Linux (recommended: systemd system units with `User=`).** `KeepAlive` maps
to `Restart=always` (it also restarts after the clean exit 0 that SIGHUP
causes, `supervisor.sh:1764-1767`); `ExitTimeOut` to `TimeoutStopSec`;
`KillMode=mixed` so SIGTERM reaches only the supervisor first, as launchd
does; `StartInterval 600` to a `.timer` with `OnUnitActiveSec=600`; logs to
journald. Prior art: the Actions runner's own `svc.sh` installs a systemd
unit on Linux and a LaunchAgent on macOS. No GUI login is needed (seam 13).
How a supervisor running as a service user reloads the updater's units
under systemd is not designed yet (H3).

### 3. LAN guard (`drivers/guard-<name>.sh`, root)

The supervisor side does not change: `guard_ok_fresh` is today's
`pf_ok_fresh`, reading `NOS_GUARD_OK_FILE` (default: today's
`NOS_PF_OK_FILE`). The root side has one job, run at boot and every 60 s:

| Function | Contract |
|---|---|
| `guard_apply` | load the drop rules for every pool subnet on this host |
| `guard_verify` | list the loaded rules and count them against the expected shape |
| `guard_ok` / `guard_fail` | replace the ok file in one step (temp file + `mv`) only after both pass; remove it on any failure. One pool set's failure never removes another set's ok file (`net/pf-guard.sh:27-28`) |

**macOS:** today's `pf-guard.sh`, including the Tart anchors. If S0 finds
job-to-job traffic open, the fix is a pf rule change here (Q9, A), and the
expected rule count in `check_v4_anchor` (`net/pf-guard.sh:89-97`) changes
with it.

**Linux (recommended: nftables, its own table, root systemd timer).** One
`table inet nos_runner` with two base chains: `forward` (job to the LAN) and
`input` (job to the host's own addresses, which pf's `in` rule covers on
macOS but Linux routes through a different hook). Each drops
`ip saddr ${NOS_VM_SUBNET}` to the private set, with no accept rule for DNS
to the gateway (Q11, A: unlike `net/nos-runner.pf:4`), so the gateway and the
LAN DNS are dropped like any private address. Each also drops every IPv6
packet from the job bridge (Q11, A). In `forward`, DNS (port 53, udp and
tcp) from `${NOS_VM_SUBNET}` is accepted only to the `HOST_JOB_DNS`
addresses, and dropped to any other address (R4). A drop in any nftables
base chain is final, so Docker's own rules in other tables cannot reopen it.
Verification: `nft -j list table inet nos_runner` and a rule count, as
`check_v4_anchor` does today. DNS: each job gets the public resolvers with
`--dns` (Q11, A). The host-file value is `HOST_JOB_DNS="1.1.1.1 1.0.0.1
9.9.9.9"`: Cloudflare first, Quad9 as the fallback (R4). glibc's
`resolv.conf` uses at most 3 nameservers, tried in order on a timeout (from
memory, not verified; see Unverified). Today on
MIMOLETTE jobs resolve through the gateway, which forwards to the host's
resolvers, and those include the LAN DNS (NOS spec, Q1). Ok file:
`/run/nos-runner-guard.ok`.

### 4. Secret store (in `github-app.sh`)

| Function | Inputs | Output | Failure contract |
|---|---|---|---|
| `secret_app_key` | `GH_APP_KEY_DRIVER`, then `GH_APP_KEY_SERVICE`/`GH_APP_KEY_ACCOUNT` (Keychain) or `GH_APP_KEY_CRED` (credential name) | the key as base64 PEM text on stdout, as today | rc 1 with no output. Never writes a file, never puts the key in argv |

`app_jwt` calls `secret_app_key` instead of `security` directly. The default
driver is `keychain`, so `github-app.sh:28` behaves byte for byte the same
for both supervisors that source it (seam 10). Each host holds its own
private key for the same App, so each can be revoked alone (Q4, A).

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
root-equivalent (Q5, A: the NUC is dedicated to runners and the supervisor's
user is in the `docker` group). So the credential mainly protects the key at
rest and in backups, not against a compromised supervisor.

### 5. CPU architecture (image)

`HOST_ARCH` (`arm64` or `x86_64`) comes from the host config and becomes a
build argument. The Containerfile maps it to each upstream's name (runner and
node: `arm64`/`x64`; gh: `arm64`/`amd64`) and holds one SHA per arch per
artifact. The image tag format (`config.sh:103-112`) stays the same: each host
builds its own image locally. On x86_64 the native-module gap the NOS spec
names (`better-sqlite3` with no arm64 prebuild) goes away, since GitHub's
`ubuntu-latest` is x86_64 too.

### 6. Constants and shell

- `NOS_VM_SUBNET` replaces the literal 192.168.64.0/24 in the supervisor; the
  guard rules for each host are rendered from the same value. The subnet must
  not overlap the host's LAN.
- `NOS_GW`, `NOS_PEER_GW` and `NOS_NET_DIR` (Linux side) and
  `SWM_LINUX_GW` and `SWM_GW` (macOS side) become host-file values. They are
  empty on a host with no macOS runner, and on MIMOLETTE once no Linux pool
  runs there (seam 15).
- Shared scripts stay bash 3.2 compatible while MIMOLETTE is a host: the macOS
  pool and the Linux pool on MIMOLETTE both run under `/bin/bash` 3.2.
  `bounded` stays, rather than two code paths. `/bin/bash` exists on Ubuntu.
- `NOS_NAME_PREFIX` replaces the `mimolette-` literal, and each pool gets its
  own holder names (seam 7).
- `smoke.sh` probe addresses come from the host config (seam 11).

## Config: pool and host

Two kinds of file, both plain shell assignments that the installer validates
against a fixed key list:

- **Pool file**, `pools/<pool>.conf`: who the pool is. `POOL_ORG`,
  `POOL_VARIABLE` (`NOS_RUNNER`), `POOL_VISIBILITY` (`private` today; D7
  changes it), `POOL_LABEL`, `POOL_FALLBACK`, `POOL_GROUP_ID`,
  `POOL_APP_ID`, `POOL_INSTALLATION_ID`, `POOL_KEY_NAME`, `POOL_ALERT`
  (the pool's name in its texts, "NOS Linux runners" today, and its log tag,
  `pool=nos`), `POOL_ALLOWED_OWNERS` (fork guard; required when the runner
  group allows public repos), `POOL_UNIT` (service label stem).
- **Host file**, `hosts/<host>.conf`: where it runs. `HOST_VM_DRIVER`
  (`apple-container` or `docker-kata`), `HOST_SVC_DRIVER` (`launchd` or
  `systemd`), `HOST_GUARD_DRIVER` (`pf` or `nftables`), `HOST_SECRET_DRIVER`
  (`keychain` or `systemd-creds`), `HOST_ARCH`, `HOST_POOLS` (which pools run
  here), `HOST_JOB_DNS` (Linux, Q11; `1.1.1.1 1.0.0.1 9.9.9.9`, R4), the macOS coupling values (seam 15),
  and per pool on this host: name prefix, holder on or off and its names,
  subnet, slots, CPUs, memory, free-disk floor, LAN probe addresses. On the
  NUC: 1 slot per pool, 4 CPUs each (Q6, B), tunable later.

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

**Alert texts.** A page is not a prefix plus a message: each is an approved
sentence (seam 8), and some name the host, its log path, its runtime's
restart command or where its key lives. Those facts come from the host file
and the drivers, not the pool file. At the cut-over (C1) only the host name
in the approved v2 texts becomes a host-file value; every other approved word
stays the same, so MIMOLETTE's texts stay byte-identical (R3, A). The
Linux-specific texts (Linux commands and log paths) are drafted with the
H-step drivers and go to Andrew for word-for-word approval then.

**Part 5** waits for the NUC (R1, A): after H0 to H7 it is a new
`pools/swm-linux.conf`, `swm-linux` added to `HOST_POOLS` in the NUC's host
file, and a second instance install there. MIMOLETTE never runs a second
Linux pool. The name prefixes and holder names of the two pools on the NUC
must differ (seam 7). Whether the NUC's job network needs an owner for a
holder or an ordered rebuild at all is H0's question (seam 18, R2). **A host
move** is the same pool listed in a new host file and then removed from the
old one.

**RAM on MIMOLETTE.** MIMOLETTE has 16 GB. Today: NOS 2 slots x 4 GB
(`config.sh:7-9`), the NOS holder VM at 1 GB (`config.sh:64`), macOS 1 slot x
6144 MB (`scripts/swm-macos-runner/config.sh:11`), and the `buildkit` builder
VM at 2 GB (NOS spec, Q2). These are configured limits, not measured use, and
they add up to about 17 GB before macOS itself. No second Linux pool is added
to MIMOLETTE (R1, A), so this budget does not grow before the NOS pool moves.

### Watchdog

Verified in `workers/nos-runner-watchdog/src/pools.js:67-112`: a pool is org,
variable, label, fallback, visibility, App, cron, name and runbook anchors.
There is no host field. `getRunners` (`github.js:99-115`) counts online org
runners by label only. Under alert rules v2 the watchdog pushes nothing on a
failover or a recovery (`pools.js:16-31`: down, recovered, online and held are
class none). It pages W-LONG after 4 hours on the fallback (`decide.js:5-6`)
and W-FLAP on the third switch to the fallback in 24 hours (`decide.js:7-9`).

- **Host move:** the decision logic needs nothing as long as the label stays.
  Runners from both hosts count during a parallel run. The W-LONG and W-FLAP
  texts do change: both say "Open the runner log on MIMOLETTE"
  (`pools.js:41-42`), and `messages()` builds them for every pool, the macOS
  pool too. Under Q2 (B) they change in the cut-over (C1).
- **Label rename (Q2, B):** `pools.js:74` and the default in `decide.js:12`
  (`index.js:216-217` passes the pool's label) change in the same cut-over as
  the supervisor's label.
- **Part 5:** a new `POOLS` entry (`app: "swm"`, `org: smartwatermelon`,
  `variable: SWM_RUNNER`, its label, `fallback: ubuntu-latest`, visibility per
  D1, its name, runbook and anchors) and a third cron string in
  `wrangler.toml:8`. The NOS spec's Q4 lists 5 cron triggers per account on
  the free plan. Whether other Workers on the account use triggers is not
  checked. KV writes grow by about 144 a day per pool, against 1,000.

## Sequencing

Each step is one PR, with `bash scripts/nos-runner/tests/run-tests.sh` and
`shellcheck -S info` on every changed script. A step that touches
`github-app.sh` or the pf guard also runs
`bash scripts/swm-macos-runner/tests/run-tests.sh` (seam 10). Tests stay
hermetic: every runtime, service, firewall, secret and delete command is a
stub reached through a `*_BIN` variable. A new safety test runs its red phase
first in a disposable Linux container, never on a host (Protocol 3).

### Before part 5 (on MIMOLETTE)

S1 to S6 preserve behaviour. S0 may change the pf rules, S7 is not built
(Q10), and C1 is one failover event.

| Step | Change | Test approach |
|---|---|---|
| S0 | Job-to-job traffic test on MIMOLETTE first (Q9, A): one Linux VM to another, and a Linux VM to the macOS Tart VM, which may share `bridge100`. If it is open, fix pf there | Manual on MIMOLETTE, like `smoke.sh`. A pf fix adds `test-pf-guard.sh` cases for the new rule count, and runs both test suites (seam 10) |
| S1 | Pool identity into config: variable, visibility, label, group id, alert name, key name, name prefix with the anchored filter, holder names (seams 7, 8) | Existing suite unchanged and green. New cases: an exact-bytes check that the default `VAR_BODY` is today's string; a second prefix whose VMs a first-pool `reconcile` must not stop; `tend_slots` does not count them; a second pool's holder names are not adopted or stopped |
| S2 | Secret driver in `github-app.sh`, default `keychain` (seam 4) | `test-github-app.sh` unchanged; a stubbed `security` sees the same argv. Both test suites |
| S3 | VM driver extracted: `drivers/vm-apple-container.sh`, with `vm_run_holder` and `vm_exec` (seams 1, 16) | Existing container stub, unchanged. A driver contract test file that any VM driver must pass: rc 1 on no header, rc 2 on no address column, env file never in argv |
| S4 | Service driver extracted: `drivers/svc-launchd.sh`, with the supervisor's updater reload (seam 2) | `test-install.sh` with the launchctl stub, unchanged; same plist bytes rendered |
| S5 | Subnet and data path as config (seams 6, 12); `NOS_GUARD_OK_FILE` alias | Existing subnet tests; one with another subnet value |
| S6 | Host and pool files, with today's defaults, including the macOS coupling values (seam 15) | A MIMOLETTE install with no files renders the same plists and libexec bytes as before |
| S7 | Two-host failover (seam 14). **Not built: Q10 is B.** Required first if a pool ever runs on two or more hosts for good (see Q10). The design, kept for then: before it writes the fallback, the supervisor reads the org's runners and skips the write when an online runner with the pool label is not one of its own prefix; it still stops its own slots, and its own incident still pages after 1 hour | Stub runners list with a peer runner online: no PATCH, own slots stopped. No peer: today's PATCH, byte for byte. Runner list read fails: write the fallback (fail closed to hosted) |
| C1 | One cut-over, before part 5 (Q2, B and Q7, B): the label rename (for example `nos-linux`) and the code directory rename (for example `scripts/linux-runner/`). The names are examples, not decided. It covers `NOS_LABEL` (`config.sh:11`), the overwrite check (`supervisor.sh:498`), `pools.js:74`, `decide.js:12`, the host-specific alert texts (seam 8, "Watchdog"), the runbook, the unit names and libexec path (`install.sh:18-22`), the updater's watch and install paths (`update.sh:167-181`), and the macOS pool's paths into this directory (seam 10). In the alert texts only the host name becomes a host-file value; every other approved word stays (R3, A). Before it: check that no workflow in the fleet names `mimolette` literally (dev-env's own workflows do not, checked at 4d746cc). One failover event | Both test suites; `npm --prefix workers/nos-runner-watchdog test`; an exact-bytes check of the new `VAR_BODY` and labels; with MIMOLETTE's host file, every rendered alert text (supervisor, updater, watchdog) equals today's bytes (R3). The running updater calls `scripts/nos-runner/install.sh` by path (`update.sh:181`), so after the rename it cannot find it: the cut-over needs a planned install by hand on MIMOLETTE |

### When the real host exists

| Step | Change | Test approach |
|---|---|---|
| H0 | Spike on the NUC (throwaway): Kata runs the image; the nftables guard blocks the LAN, the host, the gateway's DNS and all IPv6 from the job bridge; DNS through `--dns` to the `HOST_JOB_DNS` addresses works, and DNS to any other address is blocked; jobs cannot reach each other; `exec` into a Kata VM works; one JIT job passes. Does Docker with Kata on the NUC need a holder VM or an ordered rebuild (seams 16, 18)? If not, seam 18 is closed; if yes, the question goes back to Andrew with the H0 data (R2, A). If Kata fails, the Linux pools stay on MIMOLETTE (Q1, A) | Manual, like the NOS spike (Q1 to Q2 there). Results written into this spec |
| H1 | Multi-arch Containerfile (seam 5) | Image hash test; build both arches in CI only if cheap, else on the hosts |
| H2 | `drivers/vm-docker-kata.sh` | The S3 contract test with a stubbed `docker` |
| H3 | `drivers/svc-systemd.sh` and unit templates, with the updater reload | Stubbed `systemctl`; rendered units compared to fixtures |
| H4 | `drivers/guard-nftables.sh` and its root timer | Stubbed `nft`, the same cases as `test-pf-guard.sh` (fail removes ok file, wrong rule count fails, one set's failure keeps the other's ok file) |
| H5 | `systemd-creds` secret driver | Stubbed reader; refuses a missing credentials dir |
| H6 | `smoke.sh` on Linux with host probe addresses: DNS resolves through each `HOST_JOB_DNS` address (1.1.1.1, 1.0.0.1, 9.9.9.9); DNS to the gateway, to the LAN DNS and to any other public address is blocked; IPv6 and a second job are blocked | Run on the new host only, like today |
| H7 | Runbook for the new host, and an `install.sh --remove` that writes the planned-stop marker and stops the holder | Install test for remove |

### In part 5 (after H0 to H7, on the NUC)

Part 5 waits for the NUC (R1, A). The swm Linux pool lands directly there;
MIMOLETTE never runs a second Linux pool.

| Step | Change | Test approach |
|---|---|---|
| P1 | `pools/swm-linux.conf`, second instance on the NUC, fork guard required | Two-pool test: two state dirs, two prefixes, two sets of holder names, one stubbed `docker`; neither stops the other's VMs |
| P2 | Watchdog `POOLS` entry and cron | `npm --prefix workers/nos-runner-watchdog test` with a third pool |

## What the new host must have

| Need | Value, from current config | Why |
|---|---|---|
| CPU | x86_64 or arm64 with hardware virtualization on, and `/dev/kvm` present | Kata needs KVM |
| CPU threads | Q6 (B): 1 slot per pool x 4 CPUs, set in the host file. Two pools ask for 8 vCPUs when both are busy, plus 1 per holder if Linux keeps it (seam 16) | If the NUC has 4 threads (fact 3, not yet checked), this is oversubscribed across pools when both are busy, as Q6 accepts |
| RAM | `NOS_MEMORY` 4 GB x 1 slot x 2 pools = 8 GB for jobs, plus 1 GB per holder if Linux keeps it (`config.sh:64`), plus per-VM overhead (measure in H0; Kata's base VM memory may add to the limit), plus the OS and image builds (about 2 to 4 GB). 16 GB recommended, 12 GB minimum before Kata's overhead is known | One job per pool at once |
| Disk | SSD. `NOS_MIN_FREE_GB` 20 (`config.sh:10`) free at all times, plus every image tag (old tags are never removed, runbook section 5), plus each job's writable layer. 120 GB or more recommended | The supervisor fails over below the floor |
| OS | Ubuntu Server 24.04 LTS (Q12, A), with nftables and `systemd-creds` | Same base as the image; its systemd 255 has `systemd-creds`; nftables is its default firewall backend |
| Network | Wired; outbound HTTPS to GitHub, ntfy.sh and package registries; outbound DNS to the public resolvers in `HOST_JOB_DNS` (1.1.1.1, 1.0.0.1, 9.9.9.9); no inbound ports; a job subnet that overlaps none of its LAN ranges; known LAN ranges for the smoke probes | Same as MIMOLETTE: nothing connects in |
| Power | Powers on after a power loss (BIOS setting); no login needed | The service starts at boot |
| Use | Dedicated to runners (Q5, A) | The supervisor's user is in the `docker` group, which is root-equivalent |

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
7. Whether it will run anything else. Answered by Q5 (A): no, it runs only
   the runners.
8. Whether its current OS can be wiped.

## Move runbook (outline)

Preconditions: H0 to H7 merged; host checklist done; the C1 cut-over done
(Q2, Q7).

1. **Install the new host.** Ubuntu Server 24.04 LTS, then Docker Engine,
   Kata, nftables, git, jq, curl, openssl. Clone dev-env over HTTPS to the
   updater's path. Write `/etc/runner-host`. Install the guard as root and
   confirm the ok file. Make a new private key for the pool's App for this
   host (Q4, A) and store it as an encrypted credential. In the host file,
   leave `NOS_GW` and `NOS_PEER_GW` empty: there is no macOS runner on this
   host (seam 15). Run `install.sh` for the
   pool with a name prefix unique to this host.
2. **Smoke.** `smoke.sh` with this host's probe addresses: internet and DNS
   through the public resolver reachable; router, LAN DNS, DNS to the gateway,
   IPv6, the host's own ssh port and a second job all blocked.
3. **Parallel run.** Both hosts register runners with the pool label, so both
   take jobs, and the watchdog counts both. Watch about a day of jobs in the
   new host's journal (Q10, B). There is no peer-aware failover (seam 14): if
   either host's self-check fails, its supervisor sets the variable to the
   fallback on every pass, the watchdog writes the label back, and the
   failing host overwrites it again, so the whole pool runs hosted. If that
   happens, remove the failing host's instance at once, or hold the variable.
4. **Switch.** On MIMOLETTE, remove the pool's instance with
   `install.sh --remove` (planned stop: idle VMs stop and deregister, busy VMs
   finish, the variable is kept). A stopped supervisor leaves its holder VM
   running (`supervisor.sh:1785-1786`), so stop the holder too, or set the
   pool's holder off before the remove. Remove the pool from
   `hosts/mimolette.conf`. When the last Linux pool leaves MIMOLETTE (Q3, A),
   turn off the coupling on the macOS side: `SWM_LINUX_GW` and `SWM_GW` empty
   (`scripts/swm-macos-runner/config.sh:61`, `:74`; seam 15).
5. **Retire.** After the 30-day rollback window (Q8, B), remove the pool's
   install and the old image tags on MIMOLETTE. Remove the pool's Keychain
   item there and revoke MIMOLETTE's key for the pool's App in GitHub (Q4, A)
   only if no pool left on MIMOLETTE uses that item or key (the macOS pool
   reads `swm-runner-app-key`, seam 10). Remove the pool's pf rules only if no other
   pool on MIMOLETTE uses them.

**Rollback.** During the parallel run: remove the new host's instance; the
old host never stopped. After the switch: run `install.sh` for the pool on
MIMOLETTE again (the clone and the Keychain item are still there during the
30-day window), then remove the new host's instance. At any time: a hold
(`NOS_RUNNER=ubuntu-24.04`, runbook section 6) sends all of the pool's CI to
GitHub-hosted runners while either host is repaired.

## Open questions

All twelve were answered by Andrew on 2026-12-07. The options stay as they
were asked; the chosen one is marked.

**Q1. Linux isolation if Kata fails. Decided (Andrew, 2026-12-07): A.** Kata
(VM per job) or nothing; if Kata fails the H0 spike, the Linux pools stay on
MIMOLETTE.

- A. **(chosen)** Kata (VM per job) or nothing: if it fails on the NUC, the
  Linux pool stays on MIMOLETTE. Same isolation as today.
- B. Accept gVisor: no hardware boundary, but a filtered kernel surface.
- C. Accept plain containers (runc), maybe rootless Podman: the job shares the
  host kernel, and job code is root in its container. Weakest.
- D. Full VMs (Incus or libvirt): same isolation, but a second image pipeline.

**Q2. The runner label after the move. Decided (Andrew, 2026-12-07): B.**
Rename to a host-neutral label (for example `nos-linux`) in one cut-over;
verify that no workflow names `mimolette` literally; the host-specific alert
texts (alert rules v2) change too. Step C1.

- A. Keep `mimolette` on every host. Nothing changes in the watchdog or the
  workflows, but the label names a host the pool no longer runs on.
- B. **(chosen)** Rename to a host-neutral label (for example `nos-linux`) in
  one cut-over: supervisor, `pools.js:74`, `decide.js:12`, runbook. Workflows
  read the variable, so they do not change (verify that no workflow names
  `mimolette` literally).

**Q3. Which Linux pools move, and does MIMOLETTE keep Linux slots? Decided
(Andrew, 2026-12-07): A.** Every Linux pool (NOS and swm Linux) moves to the
NUC; MIMOLETTE keeps macOS only. The requirement said "most" runners on
MIMOLETTE.

- A. **(chosen)** Move every Linux pool to the NUC; MIMOLETTE keeps macOS
  only.
- B. Both hosts serve the same labels for good: more capacity. Either host
  alone keeps the pool alive only after S7 (seam 14); without it, one failing
  host sends the whole pool to hosted runners.
- C. Split by pool: for example NOS on the NUC, swm Linux on MIMOLETTE.

**Q4. App key on the new host. Decided (Andrew, 2026-12-07): A.** A new
private key per host for the same App; each can be revoked alone.

- A. **(chosen)** A new private key for the same App, one per host (a GitHub
  App may hold several keys). Each host's key can be revoked alone.
- B. Copy the existing key. One less key to manage; a leak on either host
  needs a rotation on both.

**Q5. Supervisor privilege on Linux. Decided (Andrew, 2026-12-07): A.** The
NUC is dedicated to runners; the supervisor's user is in the `docker` group.
This also answers NUC fact 7: it runs nothing else. Docker's socket is
root-equivalent. Kata with Docker probably needs rootful Docker (not
verified; see Unverified).

- A. **(chosen)** A dedicated runner host, and the supervisor's user is in
  the `docker` group.
- B. The supervisor runs as root under systemd. The same power, said openly.
- C. A narrow sudo rule for the exact runtime commands. Harder to keep exact
  as the driver changes.

**Q6. CPU sizing on a 4-thread host. Decided (Andrew, 2026-12-07): B.** 1 slot
per pool x 4 CPUs (oversubscribed across pools when both are busy); the values
live in the host config, tunable later.

- A. 2 slots x 2 CPUs: same concurrency, slower jobs.
- B. **(chosen)** 1 slot x 4 CPUs: same job speed, half the concurrency.
- C. 2 slots x 4 CPUs, oversubscribed: fine when jobs are light, slow when both
  are heavy.

**Q7. Code home. Decided (Andrew, 2026-12-07): B.** Rename now (for example
`scripts/linux-runner/`), before part 5, in the same cut-over as the Q2 label
rename, so there is one failover event. Step C1.

- A. Keep `scripts/nos-runner/` as the home of the multi-pool, multi-host
  code; rename later, if at all. A rename changes unit names and the updater's
  watch path, which is a plist change and so a failover event (runbook
  section 5).
- B. **(chosen)** Rename now (for example `scripts/linux-runner/`), before
  part 5 adds a second pool.

**Q8. Rollback window after a switch. Decided (Andrew, 2026-12-07): B.** 30
days, then retire MIMOLETTE's install, images and per-host key. How long the
old host keeps its install, image and key before step 5 (Retire):

- A. 7 days: little disk held, and a week of normal load proves the new host.
- B. **(chosen)** 30 days: covers a monthly pattern (for example a Dependabot
  burst), but holds the old key and images longer.
- C. Until Andrew says so: no timer.

**Q9. Job-to-job traffic. Decided (Andrew, 2026-12-07): A.** Blocked on every
host. Test MIMOLETTE first (the Linux VMs and the Tart VM may share
`bridge100`) and fix pf there if it is open. Step S0.

- A. **(chosen)** Require it blocked on every host. Verify MIMOLETTE first; if
  pf does not block VM-to-VM traffic on `bridge100`, fix it there too.
- B. Require it only on Linux, where the fix is one network option.

**Q10. Two hosts on one pool variable (seam 14). Decided (Andrew, 2026-12-07):
B.** No peer-aware failover code. Keep each parallel run to about 1 day;
remove a failing host at once, or hold.

- A. Peer-aware failover (S7): a supervisor writes the fallback only when no
  other host's runner with the pool label is online. The watchdog still
  catches a peer that is online but broken. Needed for Q3 option B.
- B. **(chosen)** No code change: keep each parallel run short, and remove a
  failing host at once (runbook step 3).

**Known weak point (Q10).** Without S7, two hosts on one pool variable work
only for a short parallel run that someone watches. If a pool ever runs on
two or more hosts for good (more hosts added), S7 peer-aware failover becomes
required first.

**Q11. Linux job network: DNS and IPv6. Decided (Andrew, 2026-12-07): DNS A,
IPv6 A.** DNS: a public resolver per job (`--dns`), no DNS to the gateway or
the LAN DNS. IPv6: off on the job network, and all IPv6 from the job bridge
dropped.

- DNS. A **(chosen)**: a public resolver per job (`--dns`), and no DNS to the
  gateway; the job loses the LAN DNS's view, but cannot query it either. B:
  the host's resolvers, as today on MIMOLETTE (they include the LAN DNS).
- IPv6. A **(chosen)**: off on the job network, with all IPv6 from the job
  bridge dropped. B: as today, drop only ULA and link-local, and allow public
  IPv6.

**Q12. Operating system on the new host. Decided (Andrew, 2026-12-07): A.**
Ubuntu Server 24.04 LTS.

- A. **(chosen)** Ubuntu Server 24.04 LTS: same base as the job image,
  systemd 255.
- B. Debian 13: smaller base, and also systemd with nftables.
- C. Another systemd distribution Andrew already runs.

## Questions raised by the decisions

The first revision raised these four. Andrew answered all four on
2026-12-07.

1. **R1. Part 5 and Q3. Decided (Andrew, 2026-12-07): A.** Part 5 waits for
   the NUC; the swm Linux pool lands directly on the NUC after H0 to H7. No
   second Linux pool on MIMOLETTE. The question was: the rollout plan lands
   the swm Linux pool on MIMOLETTE in part 5
   (`docs/superpowers/plans/2026-11-23-runner-fleet-rollout-part1.md`, parts
   table), and Q3 (A) moves every Linux pool to the NUC. Does part 5 land on
   MIMOLETTE first and move later with NOS, or wait for the NUC?
2. **R2. Two Linux pools on one VM network (seam 18). Decided (Andrew,
   2026-12-07): A.** Defer until H0 shows whether Docker with Kata on the NUC
   needs a holder or an ordered rebuild at all. If not, the question goes
   away; if yes, it comes back to Andrew with the H0 data. The question was:
   which supervisor owns the holder, the gateway check and the ordered
   rebuild for the host's network, or does that move to a per-host piece?
3. **R3. New alert wording (Q2). Decided (Andrew, 2026-12-07): A.** At C1,
   only the host name becomes a host-file value; all other approved v2 words
   stay, so MIMOLETTE's output is identical. Linux-specific texts (Linux
   commands and log paths) are drafted with the H-step drivers and brought to
   Andrew for word-for-word approval then.
4. **R4. Public resolver (Q11). Decided (Andrew, 2026-12-07): A, with B as
   the fallback.** `HOST_JOB_DNS` = `1.1.1.1 1.0.0.1 9.9.9.9`: Cloudflare
   first, Quad9 third as the fallback. The guard must allow DNS to exactly
   these addresses.

## Unverified

- Whether pf's `block drop in quick inet from 192.168.64.0/24 to
  <nos_private>` stops one Apple `container` VM from reaching another on
  `bridge100`, or a Linux VM from reaching the macOS Tart VM when the two
  share `bridge100`. S0 tests it (Q9).
- Podman's support for Kata's shim-v2 runtime.
- Whether Kata under Docker needs rootful Docker.
- That glibc's `resolv.conf` uses at most 3 nameservers and tries them in
  order on a timeout (R4). From memory; check it against the glibc
  documentation before H6.
- Whether a Linux host needs the holder VM (seam 16). It exists for a fault
  seen with Apple's VM networks.
- `container exec` on container 1.7.1: the code marks it unproven live
  (`supervisor.sh:1222`).
- Real memory use of the MIMOLETTE VMs, against their configured limits.
- Kata's memory overhead per VM, and whether its base VM memory adds to
  `-m`.
- Whether Docker's embedded DNS works inside a Kata VM, and with `--dns`.
- Whether `container build` sets `TARGETARCH`. The design passes `HOST_ARCH`
  explicitly, so it does not depend on it.
- The NUC facts in its section.
- Cron triggers used by other Workers on the Cloudflare account.
