# Host-neutral Linux runner pool, part A: seams S0 to S6 on MIMOLETTE

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** After this plan, a new Linux host type needs only new driver files, one `hosts/<host>.conf` and one `pools/<pool>.conf`, with no edit to the supervisor's slot state machine, its failover logic or the tests of existing behaviour.

**Architecture:** The supervisor and the installer call a VM driver, a service driver and a secret function by fixed names. The macOS drivers are today's code, moved. `config.sh` loads a host file and a pool file, and its defaults stay today's values, so MIMOLETTE behaves as before.

**Tech Stack:** bash 3.2 (macOS `/bin/bash`) and bash 5 (Linux CI), awk, stubbed test harnesses in `scripts/nos-runner/tests/`, shellcheck, GitHub Actions for the full suite.

**Spec:** `docs/superpowers/specs/2026-11-30-linux-pool-portability-design.md`

## Global Constraints

- **Every task brief carries this whole section,** the live proof, the names and the driver contracts included. An implementer otherwise sees only their own task.
- **Scope:** Andrew confirmed on 2026-12-28 that R1 stands: the smartwatermelon Linux pool waits for the NUC, and MIMOLETTE never runs a second Linux pool. This plan covers spec steps S0 to S6 only. The label and directory rename (C1) is not in this plan, because its names are not decided and it is one failover event with a hand install. It gets its own plan (see "Later parts").
- **Merging changes the live pool.** The updater on MIMOLETTE installs each merge of Tasks 3 to 10 within about 10 minutes and restarts the supervisor. Task 5 also restarts the macOS supervisor. Merge one task at a time, and only when someone can watch the live proof.
- **Line references:** every `file:line` below was read at `6a1b396`. Paths are relative to `scripts/nos-runner/` unless they start with `scripts/` or `docs/`. Lines move when a task merges, so find the code by the function name given with each reference.
- **Behaviour on MIMOLETTE does not change.** These stay byte-identical in every task:
  - the two rendered LaunchAgent plists, every `container` argv and the Keychain `security` argv;
  - the variable body `{"name":"NOS_RUNNER","value":"ubuntu-latest","visibility":"private"}`;
  - every page and notice text, and every log line that `docs/runbooks/nos-runner.md` quotes.
- **The libexec file set grows only by the files a task names.** Today it is `supervisor.sh`, `config.sh`, `github-app.sh`, `update.sh` and `image.tag`. Drivers must be installed, so the set cannot stay identical. `tests/golden/libexec.txt` pins it, and a task may only add the lines that it lists.
- **Pin first, then move.** Task 2 writes the pins. No later task edits `tests/test-golden.sh`.
- **The approved alert texts are approved word for word.** The rendered bytes do not change in this plan. The host name inside them becomes a value in C1 (R3).
- **`tests/test-supervisor.sh` is edited in Task 2 only**, and there only to move its harness. Later PRs check that `git diff --stat origin/main -- scripts/nos-runner/tests/test-supervisor.sh` prints nothing.
- **Security properties 1 to 7 of the spec survive every step.** Each task names the ones it could break and the test that guards them.
- **Tests are hermetic.** Every runtime, service, firewall, secret and delete command is a stub reached through a `*_BIN` variable. "Tests never reach a real `container`, `tart`, `curl` or `rm`."
- **Destructive code.** `rm`, `mv`, `launchctl`, `pfctl`, `container stop` and similar commands are injected and stubbed. Tests marked **(safety)** have their first, red run only in a disposable Linux container, never on a host:

  ```bash
  podman run --rm -v "$PWD":/w:ro -w /w -e TMPDIR=/tmp docker.io/library/ubuntu:24.04 bash -c \
    'apt-get update -qq && apt-get install -y -qq jq openssl >/dev/null && bash scripts/nos-runner/tests/<file>'
  ```

  Run it from the worktree root. If podman cannot start, stop and report. Do not run the red phase on the Mac instead.
- **Test runs an agent starts take at most about 30 seconds.**
  - `tests/run-tests.sh` has no file or case filter. Run one file with `bash scripts/nos-runner/tests/<file>`.
  - `test-supervisor.sh` (2,333 lines) and `test-install.sh` (665 lines) have no case filter either, and their cases share state. Their run times are not measured. Treat both as over the limit: name them in the PR and let CI run them.
  - New cases go in new, small files. If a new file takes over 30 seconds, split it.
  - Never run the full suite locally. Never set `RUN_FULL_SUITE=1`.
- **Shell.** Everything MIMOLETTE runs is bash 3.2 compatible: no associative arrays, no `mapfile`, no `${x^^}`. No here-string carries a secret (`github-app.sh:15`). Never `((var++))` under `set -e`; use `((var += 1))`.
- **Lint.** The rule is the repo's: `shellcheck -S info <script>` on every changed script, with no `# shellcheck disable`. The pre-commit hook is the judge. The drafting agent reported that `supervisor.sh` and two test files already have findings under Andrew's `~/.shellcheckrc` (`enable=all`); this was not checked again (Questions, 9). A task adds no finding: compare each changed file with its `origin/main` copy, file for file. A dynamic driver `source` gets a `# shellcheck source=SCRIPTDIR/drivers/<default driver>` directive.
- **Shared code.** The macOS pool copies and watches `scripts/nos-runner/github-app.sh` by path (`scripts/swm-macos-runner/install.sh:143`, `:158`; `update.sh:186`). No file moves or renames of that path in this plan. A task that touches `github-app.sh` also runs the macOS pool's tests (named in Task 5). No task here changes `net/pf-guard.sh`.
- **One PR per task**, conventional commit title as given. No umbrella issue exists (see Questions, 4), so no commit carries `Advances #N` until Andrew names one.
- **Agents never** change MIMOLETTE, set secrets, write org variables or run installers. That work is in "Andrew's batch".
- **Tasks run in order.** Each task from 3 on starts after the previous task's live proof has passed.

### Live proof (after each merged task from 3 on)

The updater on MIMOLETTE fetches `main` every 600 s and runs the clone's `install.sh` when the last commit under `scripts/nos-runner` changed (`update.sh:169-181`). It watches the whole directory, so new subdirectories need no change to it. A script change restarts the supervisor with SIGHUP: no failover, and the VMs stay up.

1. Wait for the install. On MIMOLETTE, `cat ~/.local/state/nos-runner/installed-rev` prints the last commit that touched `scripts/nos-runner` (an agent session on MIMOLETTE can read it; checked 2026-12-28). From another machine, use `ssh mimolette-ro 'cat ~andrewrich/.local/state/nos-runner/installed-rev'`. If neither works, ask Andrew for batch step B1.
2. Note the time of `restarting on SIGHUP` in `~andrewrich/Library/Logs/nos-runner.log`.
3. Run one cheap private job. No cheap workflow on the pool has `workflow_dispatch`, so re-run the last `Validate` run of `nightowlstudiollc/night-owl-studio` (job `Contact form contract`: a checkout and one script):

   ```bash
   RUN="$(gh run list -R nightowlstudiollc/night-owl-studio --workflow validate.yml -L 1 --json databaseId -q '.[0].databaseId')"
   gh run rerun "${RUN}" -R nightowlstudiollc/night-owl-studio
   gh api "repos/nightowlstudiollc/night-owl-studio/actions/runs/${RUN}/jobs" -q '.jobs[] | [.name, .conclusion, .runner_name] | @tsv'
   ```

4. Pass: `conclusion` is `success` and `runner_name` is `mimolette-<slot>-<epoch>`, with an epoch **later than the time in step 2**. An older epoch is a VM that the old code started, so it proves nothing. Run the job again: each job uses up one VM, and its replacement comes from the new code. Read `runner_name`, not the check colour.
5. Fail: revert the PR. The updater reinstalls the old files. A driver file left in libexec is harmless, because the old code never reads it.

### Names and defaults

| Spec key | Name in this plan | Default |
| --- | --- | --- |
| `POOL_ORG` | `NOS_ORG` | `nightowlstudiollc` |
| `POOL_VARIABLE` | `NOS_VARIABLE` (new) | `NOS_RUNNER` |
| `POOL_VISIBILITY` | `NOS_VISIBILITY` (new) | `private` |
| `POOL_LABEL` | `NOS_LABEL` | `mimolette` |
| `POOL_FALLBACK` | `NOS_FALLBACK` (new) | `ubuntu-latest` |
| `POOL_GROUP_ID` | `NOS_GROUP_ID` (new) | `1` |
| `POOL_APP_ID`, `POOL_INSTALLATION_ID` | `NOS_APP_ID`, `NOS_INSTALLATION_ID` | `5703224`, `180668548` |
| `POOL_KEY_NAME` | `GH_APP_KEY_SERVICE`, `GH_APP_KEY_ACCOUNT` | `nos-runner-app-key`, `nightowlstudiollc` |
| `POOL_ALERT` (name in the texts) | `NOS_ALERT_NAME` (new) | `NOS Linux` |
| `POOL_ALERT` (log tag) | `NOS_POOL` (new) | `nos` |
| name prefix, holder name | `NOS_NAME_PREFIX`, `NOS_HOLDER_NAME` (new) | `mimolette-`, `nos-net-holder` |
| subnet, ok file | `NOS_VM_SUBNET`, `NOS_GUARD_OK_FILE` (new) | `192.168.64.0/24`, the value of `NOS_PF_OK_FILE` |
| `HOST_VM_DRIVER`, `HOST_SVC_DRIVER`, `HOST_SECRET_DRIVER` | the same (new) | `apple-container`, `launchd`, `keychain` |

### Driver contracts

**VM driver, `drivers/vm-<name>.sh`.** The caller must define `bounded SECS CMD...` (stdout to the file `${CTR_OUT}`, returns the command's rc or 124) and `log MSG`. The driver sets its own `*_BIN` default. rc 0 is success unless the table says otherwise.

| Function | Replaces | Contract |
| --- | --- | --- |
| `vm_list` | `refresh_ls` (`supervisor.sh:222-233`), the header scan in `bad_vm_ip` (`:247`) | Sets `VM_LIST`, one `NAME ADDR` line per VM. `ADDR` is `A.B.C.D`, `A.B.C.D/LEN` or `-`. rc 1: runtime down or output not understood; `VM_LIST` is empty. rc 2: no address column; `VM_LIST` still holds every name, with `-` |
| `vm_run NAME ENVFILE` | `start_slot` (`:602`) | Reads `NOS_CPUS`, `NOS_MEMORY`, `NOS_IMAGE`. Detached, removed on exit, no mounts. The env file goes by path only |
| `vm_run_holder NAME` | `holder_start` (`:1022-1023`), `holder_swap` (`:1166-1167`) | Reads `NOS_HOLDER_CPUS`, `NOS_HOLDER_MEMORY`, `NOS_IMAGE`. Runs `/bin/sleep infinity`. No env file |
| `vm_exec NAME CMD...` | `canary_probe` (`:1186`) | Stdout in `CTR_OUT`. The command's rc, or 124 after `NOS_CANARY_TIMEOUT_S` |
| `vm_stop NAME` | `reconcile` (`:347`), `stop_slot` (`:357`), `holder_stop_one` (`:956`) | rc 0: the runtime accepted the stop. Any other rc: unknown, the caller lists again |
| `vm_image_present TAG` | `local_check` (`:289`), `install.sh:117` | rc 0 present, rc 1 surely missing, other rc a runtime fault |
| `vm_image_build TAG DIR` | `install.sh:120` | Not bounded: a build takes minutes |
| `vm_data_path` | `free_gb` (`:234`) | Prints the path whose free space limits jobs. Prints nothing on error |

**Service driver, `drivers/svc-<name>.sh`.** `KIND` is `supervisor` or `updater`. The driver sets `SVC_SUP_UNIT` and `SVC_UPD_UNIT` when sourced.

| Function | Replaces | Contract |
| --- | --- | --- |
| `svc_prepare` | `install.sh:72` (its `Library` parts) | Creates the unit and log directories. rc 1 on failure. Not in the spec |
| `svc_render KIND OUT` | `xml_esc`, `render`, `ntfy_env` (`install.sh:32-40`, `:61-65`, `:97-113`) | Reads `LIBEXEC`, `HOME`, `SVC_EXIT_TIMEOUT`, `SVC_NTFY_TOPIC` (may be empty). rc 1 on a write error |
| `svc_put KIND FILE` | `install.sh:168-170` | Calls the installer's `put_file` with mode 0600 and repairs the mode. Sets `PUT` |
| `svc_load KIND` | `wait_gone`, `load` (`install.sh:140-164`) | For `supervisor`, writes the planned-stop marker first. Stops, waits up to `SVC_EXIT_TIMEOUT` + 30 s, removes the marker, starts. Clears `pending/load-<unit>` only on success. rc 1 when the start fails |
| `svc_restart_code KIND` | `install.sh:192` | Sends SIGHUP. The manager starts the new code |
| `svc_reload_updater` | `reload_updater` (`supervisor.sh:1687-1713`) | Runs in the supervisor. Reads `log`, `running`, `NOS_STATE_DIR`, `NOS_RELOAD_WAIT_S`. rc 0: nothing to do, reloaded, or cut short by a signal. rc 1: failed, marker kept. Never touches `SVC_SUP_UNIT` |

**Guard:** `guard_ok_fresh` replaces `pf_ok_fresh` (`supervisor.sh:235-240`). rc 0 only when `NOS_GUARD_OK_FILE` exists, is younger than 10 minutes and covers `NOS_VM_SUBNET` (decision 4).

**Secret:** `secret_app_key` replaces the `security` call in `app_jwt` (`github-app.sh:28`). It prints the key as base64 PEM text. rc 1 with no output on failure. It writes no file and puts no key in argv.

## Decisions this plan takes (review these)

**Read 4 and 10 first.** They go beyond the spec. Decision 4 adds a content rule to a fail-closed check, where the spec says the supervisor side of the guard does not change. It is safe for today's pool: `write_ok` in `net/pf-guard.sh:46-49` writes an empty file, checked at `6a1b396`. Decision 10 narrows which VM names the supervisor treats as its own.

1. **File layout after Task 10**, under `scripts/nos-runner/`:

   | Path | Role |
   | --- | --- |
   | `drivers/vm-apple-container.sh` | VM driver, today's `container` calls |
   | `drivers/svc-launchd.sh` | service driver, today's `launchctl` calls and plist render |
   | `github-app.sh` | also holds the default secret driver, `secret_app_key` (Keychain) |
   | `net/pf-guard.sh` | the pf guard's root side, unchanged and not moved |
   | `config.sh` | defaults, the loader and `nos_config_check` |
   | `hosts/mimolette.conf`, `pools/nos.conf` | host file and pool file |

2. **The Keychain driver stays inside `github-app.sh`.** The macOS installer copies only that file, so a separate driver would be missing on the macOS side. Another secret driver is a file `drivers/secret-<name>.sh` that redefines `secret_app_key`. The supervisor sources it after `github-app.sh`. This replaces the spec's `GH_APP_KEY_DRIVER` switch, so nothing in the environment can change the macOS pool's driver.
3. **The guard has no driver file on the supervisor side.** Its contract is the ok file, read by `guard_ok_fresh` in the supervisor. A new guard is a root script under `net/` that writes `NOS_GUARD_OK_FILE`. The root pf files change only through `install-pf.sh`, by hand.
4. **The ok file says which subnet is guarded.** An empty ok file means `192.168.64.0/24`, because today's guard writes an empty file for exactly that subnet. A non-empty file lists one guarded subnet per line. If `NOS_VM_SUBNET` is not covered, the guard counts as not confirmed. Without this, a host file could move the subnet away from the rules in `net/nos-runner.pf:4-5` and nothing would notice.
5. **The loader is in `config.sh`, not in a new file.** The supervisor, the installer and the tests already source it, and it is already in libexec.
6. **Conf files are parsed, never sourced.** A conf file cannot run code, and the environment can win over it. The grammar is fixed in Task 10.
7. **One name per value.** Conf files use the supervisor's own variable names, not the spec's `POOL_*` and `HOST_*` aliases. An alias table would be a second place to get a value wrong. Only values with no variable today take the spec's `HOST_*` name. The table is "Names and defaults" above.
8. **Not carried over:** `POOL_UNIT` goes to C1, which renames the units. `POOL_ALLOWED_OWNERS` goes to the rollout part that adds the fork guard. Until then `nos_config_check` accepts only `NOS_VISIBILITY=private`, so a conf file alone cannot open the pool wider (property 4).
9. **`vm_list` lists every VM, and the supervisor filters.** The spec says both sides filter by pool. One filter is easier to test, and the supervisor's filter is the cross-pool safety property. A driver may drop foreign VMs, but it must never drop one of this pool's.
10. **The name filter becomes narrower on purpose.** Today any name that starts with `mimolette-` is ours (`supervisor.sh:216`, `:219`, `:248`). The spec's filter is prefix, digits, `-`, digits. Every name the supervisor makes matches it (`:564`). A VM named by hand, for example `mimolette-test`, is no longer stopped or checked for its subnet. The prefix is compared as text, not as a regular expression.
11. **`ADDR` keeps an optional `/len`.** The wrong-network marker and its log line print the address as `container ls` gives it, and those bytes must not change.
12. **`vm_stop` reports only what the runtime said.** The spec wants rc 0 for "already gone". Today the supervisor lists again after a failed stop (`stop_slot`, `supervisor.sh:357-362`), and that listing decides. Keeping it adds no call.
13. **The alert name becomes a value now, the host name in C1.** `update.sh:33`, `:73`, `:85` and `install.sh:178` do not read `config.sh` and still say `nos` and `NOS Linux runners`. C1 owns them, because it already changes both files.
14. **Order: S1 first, S6 last, as in the spec.** A wrong name filter can stop another pool's VMs, so it is fixed first. S6 only wires files to values that S1 to S5 created. S0 is independent, so it blocks nothing.
15. **Deliberately not abstracted (YAGNI).** The holder, gateway, canary and rebuild code (`supervisor.sh:645-1515`, about 870 lines) stays in the supervisor. The off-switches exist already: `NOS_HOLDER=0`, `NOS_CANARY_EVERY_S=0`, empty `NOS_GW` and `NOS_PEER_GW`. This plan only routes its runtime calls through `vm_run_holder`, `vm_exec` and `vm_stop`, and makes the macOS coupling values host-file values. H0 decides whether Linux needs any of it.
16. **One pool per install.** Host files accept per-pool lines now, because the spec puts per-pool values there. Separate libexec directories, state directories and unit names for a second pool are P1. Until then the installer refuses to replace one pool with another.

## Review Focus

1. **Another pool's VM is never stopped or counted.** Condition: a VM `mimolette-swm-1-1700000000` or a holder `swm-net-holder` runs beside this pool. Expected: no stop, no adoption, and both slots start. Tests: `other_pool_vm_not_stopped`, `other_pool_vm_not_counted`, `other_pool_holder_not_adopted` (Task 4).
2. **A label other than `mimolette` still fails over.** Today `set_ubuntu` compares with the literal `mimolette` (`supervisor.sh:509`), but registration uses `NOS_LABEL` (`:565`). With a new label every failover would read as a manual hold. Tests: `label_change_still_fails_over`, `foreign_value_is_still_a_hold` (Task 3).
3. **A listing with no address column still stops the VMs.** Expected: `vm_list` returns 2 and still gives the names, the sticky marker is written, and every VM stops. A driver that returned an empty list would leave unguarded VMs running. Tests: `list_no_address_column` (Task 6), `no_address_column_stops_vms` (Task 7).
4. **A subnet the guard does not cover starts nothing.** Condition: `NOS_VM_SUBNET=10.88.0.0/24` with today's empty ok file. Expected: `KIND=pf`, no VM start, failover. Test: `guard_not_covering_subnet_fails_closed` (Task 9).
5. **A respawn in the middle of an install finds every file it sources.** launchd can restart the supervisor at any moment, and `RUNTIME_FILES` puts `supervisor.sh` first today (`install.sh:24`). Expected: drivers land before `config.sh`, and `config.sh` before `supervisor.sh`. Test: `install_puts_drivers_before_supervisor` (Task 7).

---

### Task 1: S0, record the job-to-job traffic test

Docs only. The test itself is batch step B2. It can run at any time and blocks no other task.

**Files:**

- Modify: `docs/superpowers/specs/2026-11-30-linux-pool-portability-design.md` (first item of "Unverified", and row S0)
- Modify: `docs/runbooks/nos-runner.md` (new last section `Job-to-job traffic`, numbered after the last one, so no existing anchor moves)

**Interfaces:**

- Consumes: the output of batch step B2, pasted by Andrew.
- Produces: nothing for later tasks.

**Property at risk:** 7 (no job-to-job traffic).

- [ ] **Step 1: Classify each of the three directions** with the rule of `smoke-lib.sh` `classify_block`: curl rc 28 with `time_connect` 0 is **blocked**. A `time_connect` above 0 is **open**. Any other result is **inconclusive**. A direction whose control failed is inconclusive.
- [ ] **Step 2: Write the runbook section:** the B2 commands, the date, the `container` and macOS versions, whether both VMs were on one bridge, and the three results.
- [ ] **Step 3: Update the spec.** Replace the first "Unverified" item with the result. If a direction is inconclusive, keep the item and say why.
- [ ] **Step 4: If any direction is open, stop there.** Report it to Andrew with the B2 output. Do not write a pf rule in this task. Two VMs on one bridge may exchange frames that pf never sees, so the fix is not known yet. Facts for that later PR:
  - `check_v4_anchor` expects 2 pass, 1 block, 3 total, and it serves both the NOS and the Tart anchor (`net/pf-guard.sh:89-97`, `:110`, `:120`).
  - A new rule count changes the listings in `tests/test-pf-guard.sh:66-68` and `:75-77`, and the cases `pf_guard_writes_ok_only_when_rules_listed` and `pf_guard_swm_tart_anchor`.
  - Both test suites run, and Andrew runs `install-pf.sh` with sudo. The updater never installs root files.
- [ ] **Step 5: Commit** `docs(nos-runner): record the job-to-job traffic test`

### Task 2: Shared test harness and the byte pins

No production file changes.

**Files:**

- Create: `tests/sup-harness.sh`, `tests/test-golden.sh`
- Create: `tests/golden/supervisor.plist`, `tests/golden/supervisor-topic.plist`, `tests/golden/updater.plist`, `tests/golden/updater-topic.plist`, `tests/golden/libexec.txt`
- Modify: `tests/test-supervisor.sh` (lines 5-9 and 13-351 move out)

**Interfaces:**

- Produces `tests/sup-harness.sh`, sourced after the caller sets `HERE`. Its name does not match `test-*.sh`, so `run-tests.sh` does not run it. It provides:
  - all helpers and stubs from `test-supervisor.sh:13-351`: `check`, `check_not`, `check_eq`, `count`, `reset [VALUE]`, `sup ARGS...`, `runs`, `holder_runs`, `age_incident SECS`, and `S`, `WORK`, `BIN`, `LINK`;
  - `SCRIPT`, from `SUP_SCRIPT` when that is set, else `${HERE}/../supervisor.sh`;
  - `STUB_VAR_NAME` (default `NOS_RUNNER`): the variable name the curl stub serves. Today it is a literal (`test-supervisor.sh:192`, `:199`);
  - `STUB_HOLDER_NAME` (default `nos-net-holder`): the holder name in the container stub (`:84`, `:87`, `:119`) and in `holder_runs`. `runs` matches `STUB_NAME_PREFIX` (default `mimolette-`). Later tasks set these and do not edit the harness;
  - `run_install [ENV=VAL...]`: runs `install.sh` (or `INSTALL_SCRIPT`) in the fake HOME `${WORK}/home`, with every command stubbed. It already sets `UNAME_BIN` to a stub that prints `Darwin`. Nothing reads that until Task 10, but the CI host is Linux, and later tasks must not edit these tests;
  - an `unset` line for every variable in "Names and defaults", beside the existing ones.
- Produces `tests/golden/libexec.txt`: one `MODE NAME` line per installed file, sorted by name.

**Property at risk:** none. This task guards 1, 5 and 6 for the later ones.

- [ ] **Step 1: Move the harness.** `test-supervisor.sh` keeps its first four lines and `HERE`, then sources the harness. Its last line stays `exit "${fail}"`.
- [ ] **Step 2: Prove that no assertion changed.**

  ```bash
  diff <(git show origin/main:scripts/nos-runner/tests/test-supervisor.sh | sed -n '/^echo "-- starts_two_slots_when_healthy"/,$p') \
       <(sed -n '/^echo "-- starts_two_slots_when_healthy"/,$p' scripts/nos-runner/tests/test-supervisor.sh)
  ```

  Pass: no output.
- [ ] **Step 3: Write `test-golden.sh`.** Before comparing, replace the epoch in names with `T`, the runner version and the 12-hex image hash with `V-H`, and the test's paths with `@HOME@` or `@S@`. If a string below differs from what `origin/main` produces, `origin/main` wins and the PR says so: these pins were read from the code, not run. Cases:
  - `golden_run_argv`: `run -d --rm --name mimolette-1-T -c 4 -m 4g --env-file @S@/state/jit-1.env nos-runner:V-H`
  - `golden_holder_argv`: `run -d --rm --name nos-net-holder -c 1 -m 1g --entrypoint /bin/sleep nos-runner:V-H infinity`
  - `golden_other_container_argv`: the first pass calls exactly `ls` and `image inspect nos-runner:V-H` besides the three runs. A due canary calls `exec nos-net-holder /bin/bash -c` and ends with `canary 192.168.64.1`. A failed self-check calls `stop mimolette-1-T`.
  - `golden_df_argv`: `-Pk @S@`. `golden_security_argv`: `find-generic-password -s nos-runner-app-key -a nightowlstudiollc -w`
  - `golden_var_body_patch` and `golden_var_body_post` (start with no variable): both bodies equal the string in Global Constraints.
  - `golden_jit_body`: `{"name":"mimolette-1-T","runner_group_id":1,"labels":["mimolette"],"work_folder":"_work"}`
  - `golden_page_texts`: cut the function out of the script with `sed -n '/^page_text() {/,/^}/p'` and `eval` it after sourcing `config.sh`. Compare `PAGE_KIND`, `PAGE_MSG` and `PAGE_CLICK` for `canary`, `gateway`, `firewall`, `container`, `network`, `image`, `disk`, `key` and `start` with literal strings copied from `supervisor.sh:1599-1643`.
  - `golden_drill_texts`: `test-alert` and `test-alert page`, with the time replaced by `HH:MM`.
  - `golden_log_tag`: a failover logs `ALERT class=none pool=nos kind=failover`.
  - `golden_plists`: call `run_install` with and without `NTFY_TOPIC=topic-abc.123`. `cmp` the four results with the golden files.
  - `golden_libexec`: the installed file list equals `golden/libexec.txt`.

  L-HOLDER, L-FOREIGN, L-STUCK, L-OK and the updater's texts are pinned by the existing cases in `test-supervisor.sh` and `test-install.sh`.
- [ ] **Step 4: Run** `bash scripts/nos-runner/tests/test-golden.sh`. Pass: exit 0 and no `FAIL`, on unchanged production code. Note the run time in the PR.
- [ ] **Step 5: Check that the pins bite.** In a scratch copy of the tree, change one letter in `VAR_BODY`, one page text and one plist key. Each run prints `FAIL` for the matching case.
- [ ] **Step 6: Lint** the two scripts. `git diff --stat origin/main -- scripts/nos-runner ':!scripts/nos-runner/tests'` prints nothing.
- [ ] **Step 7: Commit** `test(nos-runner): share the supervisor harness and pin today's bytes`

### Task 3: S1a, pool identity in config

**Files:**

- Modify: `config.sh`, `supervisor.sh`, `install.sh`
- Test: Create `tests/test-pool-identity.sh`

**Interfaces:**

- Consumes: `tests/sup-harness.sh` with `STUB_VAR_NAME` (Task 2).
- Produces in `config.sh`: `NOS_POOL`, `NOS_VARIABLE`, `NOS_VISIBILITY`, `NOS_FALLBACK`, `NOS_GROUP_ID`, `NOS_ALERT_NAME`, `GH_APP_KEY_SERVICE` and `GH_APP_KEY_ACCOUNT`, with the defaults in "Names and defaults".
- Produces `nos_config_check` in `config.sh`: prints `config: <NAME> is not valid: <value>` to stderr for the first bad value and returns 1. Rules, each for the whole value:

  | Name | Rule |
  | --- | --- |
  | `NOS_ORG` | `[A-Za-z0-9-]+` |
  | `NOS_POOL` | `[a-z0-9-]+` |
  | `NOS_VARIABLE` | `[A-Z][A-Z0-9_]*` |
  | `NOS_VISIBILITY` | exactly `private` (decision 8) |
  | `NOS_LABEL`, `NOS_FALLBACK` | `[A-Za-z0-9._-]+`, and the two differ |
  | `NOS_GROUP_ID`, `NOS_APP_ID`, `NOS_INSTALLATION_ID` | `[0-9]+` |
  | `NOS_ALERT_NAME` | `[A-Za-z0-9 ]+` |
  | `GH_APP_KEY_SERVICE`, `GH_APP_KEY_ACCOUNT` | `[A-Za-z0-9._-]+` |

**Properties at risk:** 4, guarded by `visibility_all_is_refused`. 6, guarded by `only_the_fallback_is_written`.

- [ ] **Step 1: Write the failing tests.** `L` is `NOS_LABEL=nos-linux`.
  - `label_change_still_fails_over`: `reset nos-linux`, then a pass with `L` and 19 GB free. The variable becomes `ubuntu-latest`, with one PATCH.
  - `foreign_value_is_still_a_hold`: with `L`, the values `ubuntu-24.04` and `mimolette` each stay unchanged, with no PATCH, and log `NOS_RUNNER held at <value>; not changed:`.
  - `label_used_for_registration`: with `L`, the JIT body has `"labels":["nos-linux"]`.
  - `variable_name_and_fallback_from_config`: with `NOS_VARIABLE=OTHER_RUNNER`, `STUB_VAR_NAME=OTHER_RUNNER` and `NOS_FALLBACK=ubuntu-24.04`, the PATCH URL ends in `/actions/variables/OTHER_RUNNER`. The body is `{"name":"OTHER_RUNNER","value":"ubuntu-24.04","visibility":"private"}`. No log line contains `NOS_RUNNER`.
  - `group_id_from_config`: with `NOS_GROUP_ID=7`, the JIT body has `"runner_group_id":7`.
  - `key_item_from_config`: with `GH_APP_KEY_SERVICE=other-key` and `GH_APP_KEY_ACCOUNT=other-org`, the `security` argv is `find-generic-password -s other-key -a other-org -w`.
  - `alert_name_and_tag_from_config`: with `NOS_ALERT_NAME='Other Linux'` and `NOS_POOL=other`, `test-alert` sends a text that starts with `Other Linux runners drill:` and logs `pool=other`.
  - `only_the_fallback_is_written`: across this file, no PATCH or POST body carries the label as `value`.
  - `visibility_all_is_refused`: with `NOS_VISIBILITY=all`, `once` exits 1 with no `curl` and no `container` call.
  - `bad_identity_is_refused`: the same for `NOS_VARIABLE='X","value":"y'`, for an `NOS_ORG` with a slash, and for `NOS_FALLBACK=mimolette`.
  - `install_refuses_bad_config`: `NOS_VISIBILITY=all` makes `install.sh` exit 1 before it writes a file or calls `launchctl`.
- [ ] **Step 2: Run** `bash scripts/nos-runner/tests/test-pool-identity.sh`. Expected: `label_used_for_registration`, `key_item_from_config` and `only_the_fallback_is_written` pass today. Every other case prints `FAIL`.
- [ ] **Step 3: Implement.**
  - `supervisor.sh:35-36`: build `VAR_BODY` and `VAR_PATH` from the config values. Call `nos_config_check || exit 1` before the final `case`.
  - `set_ubuntu` (`:503-530`): compare with `NOS_FALLBACK` and `NOS_LABEL`.
  - Use `NOS_VARIABLE` and `NOS_FALLBACK` in the log lines at `:510`, `:515`, `:522`, `:528`, `:1788`, `:1790` and `:1791`.
  - `start_slot` (`:565`): use `NOS_GROUP_ID`. `notify` (`:128`) and `log_none` (`:153`): use `pool=${NOS_POOL}`.
  - Texts at `:904`, `:921`, `:1064`, `:1602`, `:1607-1642`, `:1675`, `:1817` and `:1819`: replace only the leading `NOS Linux` with `${NOS_ALERT_NAME}`. No other word changes.
  - `install.sh:46`: the config subshell also runs `nos_config_check`, and its failure is a `die`.
- [ ] **Step 4: Run** `test-pool-identity.sh`, `test-golden.sh` and `test-alert-links.sh`. Pass: exit 0 for each, no `FAIL`. Lint the changed scripts.
- [ ] **Step 5: Commit** `refactor(nos-runner): read the pool's identity from config`. CI runs `test-supervisor.sh` and `test-install.sh`. Then do the live proof.

### Task 4: S1b, name prefix and holder names

**Files:**

- Modify: `config.sh`, `supervisor.sh`
- Test: Create `tests/test-pool-names.sh`

**Interfaces:**

- Consumes: `nos_config_check` (Task 3).
- Produces in `config.sh`: `NOS_NAME_PREFIX` (`mimolette-`) and `NOS_HOLDER_NAME` (`nos-net-holder`). The second holder name is always `${NOS_HOLDER_NAME}-2`.
- Extends `nos_config_check`: the prefix matches `[a-z0-9][a-z0-9-]*-`; the holder name matches `[a-z0-9][a-z0-9-]*` and does not start with the prefix.
- "Ours" means: the name starts with the prefix as literal text, and the rest matches `^[0-9]+-[0-9]+$`. One shared awk function serves `listed_ours`, `listed_linux` and `bad_vm_ip`.

**Properties at risk:** 1 and 3. A filter that is too narrow would leave one of our own VMs running off the guarded subnet. Guards: `own_vm_off_subnet_still_stops` and `unnamed_own_vm_still_stopped`.

- [ ] **Step 1: Write the failing tests (safety).** The foreign VM is `mimolette-swm-1-1700000000`, added to `${S}/running`.
  - `other_pool_vm_not_stopped`: after two passes, no `stop` names it, and both slots run.
  - `other_pool_vm_not_counted`: with the foreign VM running and `STUB_STOP_FAIL=1`, two slots still start.
  - `other_pool_vm_off_subnet_ignored`: with `NOS_SLOTS=0`, `NOS_HOLDER=0` and `STUB_VM_IP=10.0.5.2/24`, there is no marker and no failover.
  - `other_pool_holder_not_adopted`: with `swm-net-holder` running, the pass starts `nos-net-holder`. It neither stops the other holder nor writes its name to `state/holder`.
  - `holder_name_from_config`: with `NOS_HOLDER_NAME` and `STUB_HOLDER_NAME` set to `swm-net-holder`, and `nos-net-holder` running, the pass starts `swm-net-holder` and does not stop `nos-net-holder`.
  - `prefix_from_config`: with `NOS_NAME_PREFIX` and `STUB_NAME_PREFIX` set to `nuc-`, the starts are named `nuc-1-T` and `nuc-2-T`, and a running `mimolette-1-5` is left alone.
  - `prefix_is_literal_text`: `NOS_NAME_PREFIX='.*-'` is refused by `nos_config_check` with no `container` call.
  - `unnamed_own_vm_still_stopped`: `mimolette-9-1` is stopped.
  - `own_vm_off_subnet_still_stops`: `STUB_VM_IP=10.0.5.2/24` with our own slots writes the marker and stops both.
- [ ] **Step 2: Run the red phase in the Linux container** with the Global Constraints command and `test-pool-names.sh`. Expected: `FAIL` for the three `other_pool_vm_*` cases, `holder_name_from_config`, `prefix_from_config` and `prefix_is_literal_text`. The other three pass.
- [ ] **Step 3: Implement.**
  - Change the filters (`supervisor.sh:216`, `:219`, `:248`), the holder names (`:68-69`) and the VM name in `start_slot` (`:564`).
  - `tend_slots` (`:635`): print `${NOS_NAME_PREFIX%-}` where `mimolette` stands, so the default line keeps its bytes.
  - Leave `mimolette-macos-` at `:841` alone. It names the macOS pool's VMs.
- [ ] **Step 4: Run** `test-pool-names.sh`, `test-golden.sh` and `test-pool-identity.sh`. Pass: exit 0, no `FAIL`. Lint.
- [ ] **Step 5: Commit** `refactor(nos-runner): name prefix and holder names per pool`. Then do the live proof.

### Task 5: S2, `secret_app_key`

**Files:**

- Modify: `github-app.sh`, `supervisor.sh`, `config.sh`
- Test: Create `tests/test-secret-driver.sh`. `tests/test-github-app.sh` stays unchanged.

**Interfaces:**

- Produces `secret_app_key` in `github-app.sh`: no arguments, contract as in "Driver contracts".
- Produces `HOST_SECRET_DRIVER` in `config.sh` (`keychain`). `nos_config_check` requires `[a-z0-9-]+`.
- Supervisor rule: when the value is not `keychain`, source `${HERE}/drivers/secret-${HOST_SECRET_DRIVER}.sh` right after `github-app.sh`. If the file is missing, log `no secret driver <name>` and exit 1. Never fall back to the Keychain.
- `github-app.sh` never reads `HOST_SECRET_DRIVER`, so the macOS pool cannot change.

**Property at risk:** 5, guarded by `key_never_in_argv` (existing) and `secret_driver_key_not_in_argv`.

- [ ] **Step 1: Write the failing tests.** Cases with another driver use a copied tree in `${WORK}/lib` with `supervisor.sh`, `config.sh`, `github-app.sh`, `image/` and `drivers/secret-fake.sh`, run through `SUP_SCRIPT`.
  - `keychain_argv_default`: calling `secret_app_key` gives the argv `find-generic-password -s nos-runner-app-key -a nightowlstudiollc -w`.
  - `secret_failure_prints_nothing`: when `security` prints text and exits 44, `secret_app_key` returns 1 with empty stdout, and `app_jwt` returns 1.
  - `secret_driver_replaces_keychain`: with `HOST_SECRET_DRIVER=fake`, a pass starts slots and `security` is never called.
  - `secret_driver_missing_exits_1`: with `HOST_SECRET_DRIVER=nosuch`, exit 1, with no `security` and no `curl` call.
  - `secret_driver_key_not_in_argv`: the same pass started slots, and the fake key text is in no `*.argv` file.
- [ ] **Step 2: Run** `bash scripts/nos-runner/tests/test-secret-driver.sh`. Expected: all five `FAIL`.
- [ ] **Step 3: Implement.** `app_jwt` (`github-app.sh:28`) calls `secret_app_key` in place of `security`. Keep both `GH_APP_KEY_*` fallbacks in `github-app.sh`: the macOS side and `test-github-app.sh` rely on them.
- [ ] **Step 4: Run** `test-secret-driver.sh`, `test-github-app.sh` and `test-golden.sh`. For the macOS pool, run `bash scripts/swm-macos-runner/tests/test-config.sh`. Name `scripts/swm-macos-runner/tests/test-supervisor.sh`, `test-install.sh` and `test-update.sh` in the PR and let CI run them. Pass: exit 0, no `FAIL`. Lint.
- [ ] **Step 5: Commit** `refactor(runners): read the App key through secret_app_key`
- [ ] **Step 6: Live proof on both pools.** The macOS updater watches `github-app.sh`, so this merge also reinstalls and restarts the macOS supervisor. It waits for a running job first. Besides the NOS proof, one job must pass on a `mimolette-macos-<epoch>` runner whose epoch is after that restart. Re-run the last `bash-tests` run of `smartwatermelon/dotfiles`.

### Task 6: S3a, the VM driver and its contract test

The driver is added but not yet used.

**Files:**

- Create: `drivers/vm-apple-container.sh`
- Test: Create `tests/contract-vm-driver.sh`, `tests/stubs/vm-apple-container.sh`, `tests/test-vm-apple-container.sh`

**Interfaces:**

- Produces the eight `vm_*` functions of "Driver contracts".
- Produces `tests/contract-vm-driver.sh DRIVER_FILE STUB_FILE`: exit 0 when the driver holds the contract. It never names a runtime or a flag. Its name does not match `test-*.sh`, so it runs only through a per-driver test. It takes the real `bounded` from `supervisor.sh` with `sed -n '/^bounded() {/,/^}/p'`.
- A stub file describes one fake runtime to the contract. It defines:

  | Function | Meaning |
  | --- | --- |
  | `stub_init DIR` | write the fake runtime in `DIR` and export its `*_BIN` |
  | `stub_vms LINES` | the running VMs, one `NAME ADDR` per line, `-` for no address |
  | `stub_mode OP MODE` | `list`: `ok`, `down`, `garbled`, `noaddr`, `hang`. `run`, `stop`, `build`: `ok`, `fail`. `image`: `present`, `missing`, `fault`. `exec`: `ok`, `hang`, or a number for the rc |
  | `stub_argv` | print every argv the fake runtime got |
  | `stub_props NAME` | print `detached=0/1 autoremove=0/1 mounts=N envfile=PATH/- command=TEXT/-` for a started VM |

  H2 writes `tests/stubs/vm-docker-kata.sh` and runs the same contract file unchanged.

**Properties at risk:** 1, guarded by `run_is_ephemeral_without_mounts`. 3, guarded by `list_no_address_column`. 5, guarded by `env_content_never_in_argv`.

- [ ] **Step 1: Write the contract cases (safety):**
  - `list_names_and_addresses`: two VMs, one without an address, give rc 0. `VM_LIST` has both names. The addresses are `192.168.64.2` (with or without `/24`) and `-`.
  - `list_empty_is_ok`: no VMs at all gives rc 0.
  - `list_runtime_down`, `list_garbled_output`, `list_hangs` (`NOS_CONTAINER_TIMEOUT=1`): rc 1 and an empty `VM_LIST`.
  - `list_no_address_column`: rc 2, and `VM_LIST` holds every name with `-`.
  - `run_is_ephemeral_without_mounts`: `detached=1 autoremove=1 mounts=0`, and `envfile` is the path given.
  - `env_content_never_in_argv`: the env file holds `NOS_JIT=CONTRACTSECRET`. `stub_argv` does not contain `CONTRACTSECRET`.
  - `holder_has_no_env_file`: `envfile=-`, `mounts=0`, `command=/bin/sleep infinity`.
  - `exec_output_and_rc`: stdout is in `CTR_OUT`, and rc 3 comes back as 3. `exec_timeout_is_124`: with `NOS_CANARY_TIMEOUT_S=1`.
  - `run_ok_and_failed`, `stop_ok_and_failed`, `build_ok_and_failed`: rc 0, then non-zero.
  - `image_present_missing_fault`: rc 0, rc 1, then an rc above 1.
  - `data_path_is_absolute`: one line that starts with `/`.
- [ ] **Step 2: Write `test-vm-apple-container.sh`.** It runs the contract with the Apple stub, then checks these cases:
  - `apple_exact_argv`, with `I` for the image tag: `ls`; `run -d --rm --name N -c 4 -m 4g --env-file F I`; `run -d --rm --name H -c 1 -m 1g --entrypoint /bin/sleep I infinity`; `exec H /bin/bash -c X`; `stop N`; `image inspect I`; `build -t I DIR`.
  - `apple_no_id_header_is_logged`: the log has `container ls printed no ID header; treating the apiserver as down`.
  - `apple_rows_without_ip`: a row with an empty IP cell, where the later columns shift left, gives `-`.
- [ ] **Step 3: Run the red phase in the Linux container.** Expected: `FAIL` with "no driver file".
- [ ] **Step 4: Write the driver** from the code named in the contract table. `vm_data_path` prints `NOS_DISK_PATH`. The `CONTAINER_BIN` default is the one in `install.sh:14-16`.
- [ ] **Step 5: Run** `test-vm-apple-container.sh`. Pass: exit 0, no `FAIL`.
- [ ] **Step 6: Check that the contract bites.** In a scratch copy, make `vm_list` return an empty list with rc 2, and add `-v /tmp:/tmp` to `vm_run`. The matching two cases print `FAIL`.
- [ ] **Step 7: Lint and commit** `feat(nos-runner): VM driver for Apple container, with a contract test`. The updater reruns the installer, but no installed file changes, so there is no restart. Live proof: step 1 only.

### Task 7: S3b, the supervisor and the installer use the VM driver

**Files:**

- Modify: `supervisor.sh`, `install.sh`, `config.sh`, `tests/golden/libexec.txt`
- Test: Create `tests/test-driver-wiring.sh`

**Interfaces:**

- Consumes: the `vm_*` functions (Task 6) and `HOST_SECRET_DRIVER` (Task 5).
- Produces `HOST_VM_DRIVER` in `config.sh` (`apple-container`). `nos_config_check` requires `[a-z0-9-]+`.
- Supervisor: sources `${HERE}/drivers/vm-${HOST_VM_DRIVER}.sh`. A missing file logs `no VM driver <name>` and exits 1.
- `refresh_ls` keeps its name and sets:

  | `vm_list` rc | `LS_OK` | `LS_NOADDR` | `RUNNING` |
  | --- | --- | --- | --- |
  | 0 | 1 | 0 | `VM_LIST` |
  | 2 | 1 | 1 | `VM_LIST` |
  | other | 0 | 0 | unchanged |

- `RUNNING` now has no header row, so the `NR > 1` tests go. The three places that append a bare name (`:640`, `:1029`, `:1175`) stay as they are: a line with no address counts as `-`.
- `bad_vm_ip` prints `header no-IP-column` when `LS_NOADDR` is 1, so the marker and its reason keep their bytes.
- Installer: `RUNTIME_FILES` becomes, in this order: `drivers/vm-<driver>.sh`; `drivers/secret-<driver>.sh` when it is not `keychain`; `github-app.sh`; `config.sh`; `supervisor.sh`; `update.sh`. Mode 0755, as today. `${LIBEXEC}/drivers` is created first.
- Installer: the config subshell (`install.sh:46-50`) also prints `HOST_VM_DRIVER`, `HOST_SECRET_DRIVER` and `NOS_CONTAINER_TIMEOUT`, and `install.sh` sets them before it sources the driver.
- Installer: it defines `log` and an unbounded `bounded` (drop the seconds, discard the output). `image inspect` has no time limit there today.
- `golden/libexec.txt` gains `0755 drivers/vm-apple-container.sh`.

**Properties at risk:** 1 and 5 (the env file is still removed right after `vm_run`), guarded by `test-golden.sh` and the existing `jit_not_in_argv`. 3, guarded by `no_address_column_stops_vms`.

- [ ] **Step 1: Write the failing tests (safety):**
  - `no_address_column_stops_vms`: with `STUB_LS_HEADER` lacking `IP`, both slots and the holder stop. `state/subnet-bad` holds exactly `header no-IP-column`, and the variable becomes `ubuntu-latest`.
  - `guard_failure_wins_over_runtime`: a stale ok file together with `STUB_LS_FAIL=1` opens an incident with `cause=firewall`.
  - `runtime_down_keeps_slot_state`: with `STUB_LS_FAIL=1`, `slot-1` keeps its `name=`.
  - `vm_driver_missing_exits_1`: a copied tree without `drivers/`, with no `curl` call.
  - `install_puts_drivers_before_supervisor`: in the `mv` log, the driver's line comes before `config.sh`, and `config.sh` comes before `supervisor.sh`.
  - `driver_change_sends_hup`: a changed driver in libexec gives one `kill SIGHUP` and no `bootout`.
  - `supervisor_names_no_runtime`: outside comments, `supervisor.sh` contains neither `CONTAINER_BIN` nor a call to `ctr`.
- [ ] **Step 2: Run the red phase in the Linux container.** Expected: `FAIL` for the last four. The first three describe today's behaviour and pass.
- [ ] **Step 3: Implement** every replacement in the contract table except `free_gb` (Task 9). Remove `ctr` (`supervisor.sh:176`) and the `CONTAINER_BIN` lines from `supervisor.sh:18` and `install.sh:14-16`. Keep the log texts `container run failed (rc`, `container stop … failed` and the reason texts in `local_check`, because the runbook quotes them. Leave `smoke.sh` alone (H6).
- [ ] **Step 4: Run** `test-driver-wiring.sh`, `test-golden.sh`, `test-pool-names.sh` and `test-vm-apple-container.sh`. Pass: exit 0, no `FAIL`. Lint.
- [ ] **Step 5: Commit** `refactor(nos-runner): call the VM runtime through the driver`. Then do the live proof. Also check in the log that no line says `no VM driver`, and that a holder is still listed.

### Task 8: S4, the service driver

**Files:**

- Create: `drivers/svc-launchd.sh`
- Modify: `install.sh`, `supervisor.sh`, `config.sh`, `tests/golden/libexec.txt`
- Test: Create `tests/test-svc-launchd.sh`. `tests/test-install.sh` stays unchanged.

**Interfaces:**

- Consumes: the `RUNTIME_FILES` rule (Task 7).
- Produces the `svc_*` functions of "Driver contracts" and `HOST_SVC_DRIVER` in `config.sh` (`launchd`). `nos_config_check` requires `[a-z0-9-]+`.
- `svc-launchd.sh` sets `SVC_SUP_UNIT=com.nightowlstudio.nos-runner` and `SVC_UPD_UNIT=com.nightowlstudio.nos-runner-update`. It reads the templates from `../launchd` next to its own file, so `svc_render` works only from the clone.
- It uses `${ID_BIN:-id}`, `${LAUNCHCTL_BIN:-launchctl}`, `${SLEEP_BIN:-sleep}` and `${RM_BIN:-rm}`.
- These stay in `install.sh`: `put_file`, the root check, the pending markers, the `NOS_FROM_UPDATER` branch (`:171-181`) and the restart logic (`:187-199`). They now use `SVC_SUP_UNIT`, `SVC_UPD_UNIT` and the driver calls. `install.sh` sets `sup_booted=1` when `svc_load supervisor` returns 0, and `rc=1` when an `svc_*` call fails.
- `cmd_once` (`supervisor.sh:1732`) runs `svc_reload_updater || RELOAD_FAILED=1`.
- The config subshell in `install.sh` also prints `HOST_SVC_DRIVER`. `RUNTIME_FILES` gains `drivers/svc-<driver>.sh` after the VM driver. `golden/libexec.txt` gains `0755 drivers/svc-launchd.sh`.

**Property at risk:** 6, and the planned-stop rule. A reload without the marker fails over; a marker left behind hides a real stop. Guards: `load_writes_marker_before_stop` and `load_removes_marker_before_start`.

- [ ] **Step 1: Write the failing tests (safety):**
  - `render_matches_golden`: the four plists equal the golden files.
  - `render_escapes_xml`: a HOME with `&` and `<` is escaped.
  - `load_writes_marker_before_stop`: the `launchctl` stub sees `planned-stop` at `bootout`.
  - `load_removes_marker_before_start`: the stub sees no marker at `bootstrap`.
  - `load_updater_writes_no_marker`. `load_waits_for_the_old_job`: 3 loaded prints give 4 `print` calls, and then `bootstrap`.
  - `load_failure_keeps_pending`: a failed `bootstrap` gives rc 1, and `pending/load-<unit>` stays.
  - `reload_never_touches_the_supervisor`: no `launchctl` argv ends in `com.nightowlstudio.nos-runner`.
  - `reload_stops_on_signal`: when `running` turns false during the wait, rc 0, no `bootstrap`, and the marker stays.
  - `reload_without_uid_fails`: an `id` stub that prints nothing gives rc 1 and no `launchctl` call.
  - `svc_driver_missing_exits_1`: supervisor and installer. The installer writes no file.
  - `no_launchctl_outside_the_driver`: outside comments, `install.sh` and `supervisor.sh` do not contain `LAUNCHCTL_BIN`, `gui/` or `LaunchAgents`.
- [ ] **Step 2: Run the red phase in the Linux container.** Expected: every case `FAIL`.
- [ ] **Step 3: Implement** by moving the code named in the contract table. Keep every message, the `install:` prefixes included.
- [ ] **Step 4: Run** `test-svc-launchd.sh`, `test-golden.sh` and `test-driver-wiring.sh`. Pass: exit 0, no `FAIL`. Lint.
- [ ] **Step 5: Commit** `refactor(nos-runner): manage the jobs through a service driver`. Then do the live proof. Also check that the supervisor log has no `stopping: switching` line at the install time. That line would mean a SIGTERM, so a plist changed.

### Task 9: S5, subnet, guard file and data path

**Files:**

- Modify: `config.sh`, `supervisor.sh`
- Test: Create `tests/test-network-config.sh`

**Interfaces:**

- Consumes: `vm_data_path` (Task 6).
- Produces in `config.sh`: `NOS_VM_SUBNET` and `NOS_GUARD_OK_FILE`. When `NOS_GUARD_OK_FILE` is unset, it takes the value of `NOS_PF_OK_FILE`, so the old name still works.
- Produces `NOS_GUARD_DEFAULT_SUBNET=192.168.64.0/24` in `config.sh`: what an empty ok file covers (decision 4). It is a plain assignment, not a setting.
- Produces `guard_ok_fresh` in `supervisor.sh` (contract above).
- Extends `nos_config_check`: `NOS_VM_SUBNET` is `A.B.C.0/24` with each part 0 to 255, and other prefix lengths are refused. `NOS_GW` is empty or lies in `NOS_VM_SUBNET`. This catches a new host file that forgets to turn the macOS gateway check off.
- The subnet check compares the first three octets as literal text. An address may carry `/len`.

**Properties at risk:** 2 and 3, guarded by the cases marked (safety).

- [ ] **Step 1: Write the failing tests.** `N` is `NOS_VM_SUBNET=10.88.0.0/24 NOS_GW='' NOS_HOLDER=0`.
  - `other_subnet_accepted`: with `N`, `STUB_VM_IP=10.88.0.5/24` and an ok file that holds `10.88.0.0/24`, both slots start and stay.
  - `other_subnet_violation_stops` **(safety)**: the same with `STUB_VM_IP=192.168.64.2/24` stops both. The log has `is outside 10.88.0.0/24`.
  - `subnet_dots_are_literal` **(safety)**: `STUB_VM_IP=10.880.0.5/24` is outside.
  - `guard_not_covering_subnet_fails_closed` **(safety)**: with `N` and an empty ok file, no VM starts. The variable becomes `ubuntu-latest`, and the incident has `cause=firewall`. The log has `does not cover 10.88.0.0/24`.
  - `guard_other_line_does_not_cover` **(safety)**: an ok file with `10.88.0.0/240` and `110.88.0.0/24` does not count.
  - `guard_empty_file_covers_the_default`: today's empty file and the default subnet start two slots.
  - `guard_file_from_config`: `NOS_GUARD_OK_FILE` wins over `NOS_PF_OK_FILE`.
  - `bad_subnet_refused`: `10.88.0.0/16`, `10.88.0.1/24`, `300.1.1.0/24` and `.*` each exit 1 with no `container` call.
  - `gateway_outside_subnet_refused`: `NOS_VM_SUBNET=10.88.0.0/24` with the default `NOS_GW`.
  - `data_path_from_driver`: in a copied tree whose driver prints `/data`, `df` gets `-Pk /data`.
  - `data_path_unknown_is_a_disk_fault`: a driver that prints nothing gives `cause=disk`, and `df` is not called.
- [ ] **Step 2: Run the red phase in the Linux container.** Expected: `FAIL` for all but `subnet_dots_are_literal` and `guard_empty_file_covers_the_default`.
- [ ] **Step 3: Implement** in `free_gb` (`supervisor.sh:234`), `pf_ok_fresh` (`:235-240`), `bad_vm_ip` (`:250`) and `local_check` (`:264-267`, `:285`). A missing or stale file keeps today's reason text. The new reason applies only when the file is fresh but does not cover the subnet. Change neither `net/pf-guard.sh` nor the `.pf` files.
- [ ] **Step 4: Run** `test-network-config.sh`, `test-golden.sh` and `test-driver-wiring.sh`. Pass: exit 0, no `FAIL`. Lint.
- [ ] **Step 5: Commit** `refactor(nos-runner): job subnet, guard file and data path from config`. Then do the live proof.

### Task 10: S6, host and pool files

**Files:**

- Create: `hosts/mimolette.conf`, `pools/nos.conf`
- Modify: `config.sh`, `install.sh`, `tests/golden/libexec.txt`
- Modify: `tests/test-install.sh` (only `run_install` at `:120-124` and the direct call at `:440-441`: add `UNAME_BIN` with a stub that prints `Darwin`, because CI runs on Linux)
- Modify: `docs/runbooks/nos-runner.md` (new last section `Host and pool files`, numbered after the last one), `CLAUDE.md` (the `scripts/nos-runner/` line names the drivers and conf files)
- Test: Create `tests/test-conf-files.sh`

**Interfaces:**

- Consumes: every variable from Tasks 3 to 9.
- **Loader** `_nos_load_conf FILE SCOPE KEYS`, in `config.sh`, before the defaults. `SCOPE` is a pool name, or empty for unscoped lines only. It sets each allowed key that is not set yet. rc 1 on any bad line, with `config: <file>:<line>: <reason>` on stderr. `config.sh` then returns 1, and its callers exit.
- **Precedence:** environment, then `<pool>:` lines of the host file, then its other lines, then the pool file, then the defaults. The files load in that order, and the first value wins.
- **Empty values:** only `NOS_GW` and `NOS_PEER_GW` may be empty, in a file or in the environment. For any other key an empty environment value counts as unset, as `:=` does today, and an empty value in a file is an error. Test for "set" with `${!key+x}`, which works in bash 3.2.
- **Grammar,** one item per line. A line is blank, starts with `#`, or is `KEY=VALUE`, or `<pool>:KEY=VALUE` in a host file.
  - No spaces around `=`, no quotes, no comment after a value. The value runs to the end of the line. Its characters are `A-Za-z0-9`, space, and `. _ : / -`.
  - An unknown key, a key twice in one scope, or a bad character is an error. The last line may lack a newline.
- **Pool keys,** all required, so that a new pool can never fall back to the NOS App or variable: `NOS_POOL` (equal to the file's base name in the clone), `NOS_ORG`, `NOS_VARIABLE`, `NOS_VISIBILITY`, `NOS_LABEL`, `NOS_FALLBACK`, `NOS_GROUP_ID`, `NOS_APP_ID`, `NOS_INSTALLATION_ID`, `GH_APP_KEY_SERVICE`, `GH_APP_KEY_ACCOUNT`, `NOS_ALERT_NAME`.
- **Host keys:** `HOST_POOLS` (required, space-separated), `HOST_VM_DRIVER`, `HOST_SVC_DRIVER`, `HOST_SECRET_DRIVER`, `HOST_GUARD_DRIVER`, `HOST_ARCH`, `HOST_JOB_NET`, `HOST_JOB_DNS`, `NOS_NAME_PREFIX`, `NOS_SLOTS`, `NOS_CPUS`, `NOS_MEMORY`, `NOS_MIN_FREE_GB`, `NOS_SHUTDOWN_MAX_S`, `NOS_HOLDER`, `NOS_HOLDER_NAME`, `NOS_HOLDER_CPUS`, `NOS_HOLDER_MEMORY`, `NOS_CANARY_EVERY_S`, `NOS_VM_SUBNET`, `NOS_GUARD_OK_FILE`, `NOS_GW`, `NOS_PEER_GW`, `NOS_DISK_PATH`. Nothing reads `HOST_GUARD_DRIVER`, `HOST_ARCH`, `HOST_JOB_NET` or `HOST_JOB_DNS` on MIMOLETTE. They are allowed now so that a Linux host file and its drivers need no loader edit.
- **Pool name:** `config.sh` reads `NOS_POOL` from the pool file first, because the host file's scope needs it. With no pool file it is the environment's value, or `nos`. An environment `NOS_POOL` that differs from the pool file is an error.
- **Which files:** `config.sh` reads `NOS_HOST_FILE` and `NOS_POOL_FILE` when set, and a set path that cannot be read is an error. Otherwise it reads `host.conf` and `pool.conf` beside itself. If those do not exist, only the defaults apply. The clone has no such files beside `config.sh`; libexec does.
- **Installer selection:**
  - Pool: `NOS_POOL`, default `nos`, gives `pools/<pool>.conf`.
  - Host: the one line in `NOS_RUNNER_HOST_FILE`. Its default is `~/.config/runner-host` when `${UNAME_BIN:-uname} -s` prints `Darwin`, else `/etc/runner-host`. A missing file means `mimolette` on Darwin and is an error elsewhere. The name must match `[a-z0-9-]+`.
  - It refuses a pool that `HOST_POOLS` does not list. On MIMOLETTE that enforces R1.
  - It refuses when `pool.conf` in libexec names another pool. An installed supervisor with no `pool.conf` counts as `nos`.
  - It installs the two files as `host.conf` and `pool.conf`, mode 0644, before the drivers. A change marks a restart. `golden/libexec.txt` gains these two lines.
  - All of these checks run before the image build.
- **`hosts/mimolette.conf`** sets each host key to today's default, with `HOST_POOLS=nos`, `HOST_GUARD_DRIVER=pf` and `HOST_ARCH=arm64`. It leaves out `HOST_JOB_NET` and `HOST_JOB_DNS` (unused) and `NOS_DISK_PATH` (the default is `$HOME`, and a conf file has no variables). **`pools/nos.conf`** sets every pool key.

**Properties at risk:** 2 and 3 (a host file can move the subnet; Task 9's checks hold) and 4 (`visibility_all_is_refused` runs again through a pool file).

- [ ] **Step 1: Write the failing tests:**
  - `mimolette_files_equal_defaults`: every pool and host key has the same value with the two shipped files and with none. This keeps the files and the defaults from drifting apart.
  - `precedence_env_host_pool_default`: `NOS_LABEL` from the environment beats the pool file. For `NOS_SLOTS`, a `nos:` line beats an unscoped line, which beats the default.
  - `other_pools_line_ignored`: `swm:NOS_SLOTS=9` has no effect on pool `nos`.
  - `empty_gateway_in_host_file`: `NOS_GW=` gives an empty value, not the default.
  - `empty_gateway_in_env_wins`: `NOS_GW=''` in the environment beats a value in the host file.
  - `old_guard_name_in_env_wins`: `NOS_PF_OK_FILE` in the environment beats `NOS_GUARD_OK_FILE` in the host file.
  - `conf_is_never_executed`: the value `$(touch ${WORK}/pwned)` is an error, and the file does not exist afterward.
  - `conf_errors`: an unknown key, a host key in a pool file, a pool key in a host file, a duplicate, quotes, a space before `=`, an empty `NOS_SLOTS=`, and a pool file without `NOS_APP_ID`. Each gives rc 1 and names the file and the line. A good last line with no newline is read.
  - `bad_conf_in_libexec_exits_1`: the supervisor makes no `curl` and no `container` call. It never continues on defaults, because on another host the defaults name the wrong pool.
  - `install_default_host_is_mimolette`, `install_linux_without_host_file_fails`, `install_unknown_host_fails`.
  - `install_refuses_unlisted_pool`: `NOS_POOL=other` with a valid `pools/other.conf` on `mimolette`. No file is written, and no `container` or `launchctl` call is made.
  - `install_refuses_to_replace_a_pool` **(safety)**: libexec holds `pool.conf` with `NOS_POOL=nos`, and the host lists both pools. Installing `other` exits 1 and leaves every libexec file as it was.
  - `host_file_change_sends_hup`: one `kill SIGHUP`, no `bootout`, and the plists are unchanged.
- [ ] **Step 2: Run the red phase in the Linux container.** Expected: every case `FAIL`.
- [ ] **Step 3: Implement** the loader, the two conf files and the installer changes.
- [ ] **Step 4: Run** `test-conf-files.sh`, `test-golden.sh`, `test-network-config.sh` and `test-pool-identity.sh`. Pass: exit 0, no `FAIL`. Lint.
- [ ] **Step 5: Write the runbook section:** the grammar, the precedence, the key lists, how to add a host and how to add a pool. Say that the updater installs a changed conf file, and that a hand edit in libexec lasts only until the next install.
- [ ] **Step 6: Commit** `feat(nos-runner): host and pool files`. Then do the live proof, and check that `~/.local/libexec/nos-runner/` holds `host.conf` and `pool.conf`.

### Task 11: Proof of abstraction (acceptance test)

This is the test of Andrew's requirement: "let's make sure the Linux pools are still abstracted from the hardware".

**Files:**

- Create: `tests/test-host-neutral.sh`
- Create, under `tests/fixtures/fakehost/`: `drivers/vm-fake.sh`, `drivers/svc-fake.sh`, `drivers/secret-fake.sh`, `net/guard-fake.sh`, `hosts/fakehost.conf`, `pools/fakepool.conf`
- No production file changes. If this task needs one, the abstraction has a gap: stop and report it.

**Interfaces:**

- Consumes: the driver contracts, the conf grammar (Task 10) and `contract-vm-driver.sh` (Task 6).
- The fixtures:
  - `fakehost.conf`: `HOST_POOLS=fakepool`, all driver keys `fake`, `HOST_ARCH=x86_64`, `HOST_JOB_NET=fakenet`, `NOS_NAME_PREFIX=fakehost-`, `NOS_SLOTS=1`, `NOS_HOLDER=0`, `NOS_CANARY_EVERY_S=0`, `NOS_VM_SUBNET=10.88.0.0/24`, `NOS_GW=`, `NOS_PEER_GW=`.
  - `fakepool.conf`: `NOS_POOL=fakepool`, `NOS_ORG=fake-org`, `NOS_VARIABLE=FAKE_RUNNER`, `NOS_VISIBILITY=private`, `NOS_LABEL=fake-linux`, `NOS_FALLBACK=ubuntu-24.04`, `NOS_GROUP_ID=7`, `NOS_APP_ID=1`, `NOS_INSTALLATION_ID=2`, `GH_APP_KEY_SERVICE=fake-key`, `GH_APP_KEY_ACCOUNT=fake-org`, `NOS_ALERT_NAME=Fake Linux`.
  - The fake drivers use only a stub named by `FAKE_VM_BIN` or `FAKE_SVC_BIN`. `guard-fake.sh` writes `10.88.0.0/24` to the ok file, whose path the test sets in the environment.
- **Test tree:** a copy of `scripts/nos-runner/` without `tests/`, with the fixtures added. `runner-host` says `fakehost`, and the `uname` stub prints `Linux`. The test runs the real `install.sh` there, then the installed supervisor through `SUP_SCRIPT`.
- **Tripwires:** `CONTAINER_BIN`, `LAUNCHCTL_BIN`, `SECURITY_BIN`, `TART_BIN`, `PGREP_BIN` and `IFCONFIG_BIN` point at a stub that records the call and exits 99.

**Properties at risk:** none, since no production code changes. The test shows that 1, 3, 5 and 6 hold with foreign drivers.

- [ ] **Step 1: Write the tests (safety):**
  - `production_files_unmodified`: the installed `supervisor.sh`, `config.sh` and `github-app.sh` equal the repo's files (`cmp`).
  - `install_uses_the_fake_drivers`: exit 0. The fake service got a load of `supervisor` and of `updater`. Libexec holds the three fake drivers and no Apple or launchd driver.
  - `slot_starts_on_the_fake_host`: one pass makes one `vm_run` of `fakehost-1-T`. The driver saw `HOST_JOB_NET=fakenet`. The JIT request went to `/orgs/fake-org/` with `"runner_group_id":7` and `"labels":["fake-linux"]`.
  - `second_pass_starts_nothing`. `finished_job_is_replaced`: the VM leaves the fake's list. The next pass deletes its runner and starts one new VM.
  - `foreign_vms_left_alone`: `mimolette-1-5` and `nos-net-holder` on the fake runtime are never stopped.
  - `failover_writes_the_pools_values`: remove the ok file and run a pass. The VM stops. One PATCH goes to `/orgs/fake-org/actions/variables/FAKE_RUNNER` with the body `{"name":"FAKE_RUNNER","value":"ubuntu-24.04","visibility":"private"}`.
  - `hold_respected`: with the value `mimolette`, there is no PATCH. `recovers_when_the_guard_returns`: a new ok file, and the next pass starts one VM.
  - `updater_reload_uses_the_fake_service`: the pending marker for `SVC_UPD_UNIT` gives one reload, and the marker goes.
  - `page_carries_the_pools_name`: age the incident by 3700 s. The page starts with `Fake Linux runners:`, and the log has `pool=fakepool`.
  - `no_macos_command_called`: every tripwire log is empty.
  - `fake_driver_holds_the_contract`: `contract-vm-driver.sh` passes for `vm-fake.sh`, unchanged.
  - `supervisor_has_no_host_literals`: in the non-comment lines of `supervisor.sh`, `192.168.`, its escaped form `192\.168\.`, `NOS_RUNNER`, `launchctl` and `find-generic-password` appear nowhere. `mimolette` in lower case appears only as `mimolette-macos-`. `MIMOLETTE` appears only in `PAGE_MSG=` lines and in the two canary reasons (`:1319`, `:1338`). C1 owns those.
- [ ] **Step 2: Run the first run in the Linux container.** Expected: exit 0. A `FAIL` is a gap in Tasks 3 to 10. Fix it in its own PR, not here.
- [ ] **Step 3: Check that the test bites.** In a scratch copy, put the literal `mimolette` back into `set_ubuntu`. `failover_writes_the_pools_values` prints `FAIL`.
- [ ] **Step 4: State the limits in the test's header comment.** The page bodies still name MIMOLETTE and Apple's service until C1 and the H steps. `update.sh` still names the NOS pool. The fake proves the seams, not Kata, systemd or nftables.
- [ ] **Step 5: Lint and commit** `test(nos-runner): a second host and pool need no supervisor change`. No libexec file changes. Live proof: step 1 only.

---

## Andrew's batch

Run everything on MIMOLETTE, as the login user, in a GUI session. No step here needs sudo. After a merge, the updater installs changed scripts, drivers and conf files within about 10 minutes, and it builds a new image if `image/` changed. No task here changes `image/`. The updater never installs the root pf guard. No task here changes it, so there is no `install-pf.sh` step unless S0 leads to a later fix. `~/.config/runner-host` is not needed on MIMOLETTE.

**B1. After each of Tasks 3 to 11, only if the agent asks** (it tries the read-only ssh account first):

```bash
cat ~/.local/state/nos-runner/installed-rev                             # the merge commit's SHA
git -C ~/.local/share/dev-env log -1 --format=%H -- scripts/nos-runner  # the same SHA
ls -R ~/.local/libexec/nos-runner                                       # the files in tests/golden/libexec.txt
grep -E 'SIGHUP|self-check|started mimolette' ~/Library/Logs/nos-runner.log | tail -n 8
```

Expected: `restarting on SIGHUP` near the install time, and no `self-check failed` after it. If the SHA is old after 20 minutes, read `tail -n 50 ~/Library/Logs/nos-runner-update.log`.

**B2. S0, the job-to-job traffic test, once.** Choose a quiet time with no job running. It adds two small VMs for a few minutes. Their names start with `s0-`, so the supervisor ignores them. These exact commands have not been run before.

1. Setup. Expected: an image tag, a `mimolette-macos-…` name, and the versions.

   ```bash
   export TART_HOME=/Volumes/extra-vieille/Caches/tart
   IMG="$(cat ~/.local/libexec/nos-runner/image.tag)"; echo "$IMG"
   MV="$(pgrep -lf 'tart run' | awk '{print $NF}' | grep '^mimolette-macos-' | head -n 1)"; echo "$MV"
   container --version; sw_vers -productVersion
   ifconfig | grep -E '^bridge1|inet 192\.168\.6[45]\.1 '
   ```

   Keep the `ifconfig` output: one bridge or two decides how to read the results.
2. Start a listener in a Linux VM and read its address. Expected: a `192.168.64.x` address.

   ```bash
   container run -d --rm --name s0-listener -c 1 -m 1g --entrypoint /usr/bin/python3 "$IMG" -m http.server 8000
   sleep 10; container ls | grep -E '^ID|s0-listener'
   LIP=192.168.64.N      # type the address from the line above, without /24
   ```

3. Control: the listener answers itself. Expected: `200`.

   ```bash
   container exec s0-listener curl -s -m 5 -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8000/
   ```

4. Linux to Linux, with an internet control in the same VM. Expected if blocked: `github rc=0`, then `connect=0.000000 rc=28`.

   ```bash
   container run --rm --name s0-probe -c 1 -m 1g --entrypoint /bin/bash "$IMG" -c \
     "curl -sS -m 15 -o /dev/null https://github.com; echo github rc=\$?; curl -s -m 8 -o /dev/null -w 'connect=%{time_connect} ' http://$LIP:8000/; echo rc=\$?"
   ```

5. macOS to Linux. Expected if blocked: `connect=0.000000 rc=28`.

   ```bash
   tart exec "$MV" /bin/bash -c "curl -s -m 8 -o /dev/null -w 'connect=%{time_connect} ' http://$LIP:8000/; echo rc=\$?"
   ```

6. Linux to macOS. Start a listener in the macOS VM, check it from inside, then probe it. Expected: `control rc=0`, then, if blocked, `connect=0.000000 rc=28`.

   ```bash
   MIP="$(tart ip "$MV")"; echo "$MIP"
   tart exec "$MV" /usr/bin/nc -lk 8000 >/dev/null 2>&1 &
   sleep 3; tart exec "$MV" /usr/bin/nc -z 127.0.0.1 8000; echo "control rc=$?"
   container run --rm --name s0-probe -c 1 -m 1g --entrypoint /bin/bash "$IMG" -c \
     "curl -s -m 8 -o /dev/null -w 'connect=%{time_connect} ' http://$MIP:8000/; echo rc=\$?"
   ```

7. Clean up. Expected: no `s0-` line.

   ```bash
   tart exec "$MV" /usr/bin/pkill -f 'nc -lk 8000'
   container stop s0-listener; container ls | grep s0- || echo clean
   ```

8. Paste all the output to the agent (Task 1). A `connect=` value above 0 means that direction is **open**: a job can reach another job. That does not stop Tasks 2 to 11, but it needs its own fix (Task 1, step 4).

## Later parts

- **C1, label and directory rename:** the new names are not decided, it is one failover event, and it needs a hand install. It gets its own plan after this one ships. It also owns the host name in the alert texts, `POOL_UNIT`, and the literals in `update.sh` and `install.sh`. After the rename the old value `mimolette` reads as a manual hold, so the variable must change in the same cut-over.
- **S7, two-host failover:** not built (Q10, B). It is required before any pool runs on two hosts for good.
- **H0 to H7, the NUC:** gated on the hardware and its facts. H0 is the Kata spike. H1 owns seam 5 (CPU architecture), H2 to H5 the Linux drivers, H6 seam 11 (`smoke.sh` probe addresses), and H7 the runbook and `install.sh --remove`.
- **P1 and P2, the smartwatermelon Linux pool and its watchdog entry:** after H0 to H7, on the NUC (R1). P1 adds a separate libexec directory, state directory and unit names per pool, and needs the fork guard.

**Where each seam ends up:**

- **Handled here:** 1 and 16 (Tasks 6, 7), 2 (Task 8), 4 (Task 5), 6 and 12 (Task 9), 7 (Task 4), 15 (Task 10).
- **Split:** 3 (ok file in Task 9, nftables in H4). 8 (Task 3; the host name, `update.sh` and `install.sh` texts in C1). 9 (the `container` path moves into its driver; the `jq` and `tart` lookups stay and fall back to `PATH`). 10 (Task 5; the shared paths in C1).
- **Deferred by name:** `NOS_NET_DIR` (a path under `$HOME`, and a conf file has no variables) and the macOS pool's `SWM_LINUX_GW` and `SWM_GW` stay `config.sh` defaults. The spec makes them host-file values. They change in the move runbook, when the NOS pool leaves MIMOLETTE.
- **Deferred:** 5 (H1), 11 (H6), 13 (H3: systemd needs no login), 14 (S7), 18 (H0, R2).
- **No change needed:** 17, the shared clone lock. It is host-neutral already.

## Questions the sources do not answer

1. **The C1 names.** `nos-linux` and `scripts/linux-runner/` are examples in the spec. Andrew decides the label, the directory and the unit names before the C1 plan.
2. **Has the S0 test ever run?** No record was found in the spec, the runbook or `docs/STATUS.md`. If it has, Andrew gives the result and B2 is skipped.
3. **Container 1.8.0.** MIMOLETTE moved from 1.7.1 to 1.8.0 on 2026-12-16. The code comments still cite 1.7.1 for the `container ls` format (`supervisor.sh:214`). The runbook asks for the section 13 bridge drill again on 1.8.0, and no result is recorded. Tasks 6 and 7 pin today's parsing, which works on the live pool, but they do not re-verify it.
4. **An umbrella issue.** A search of dev-env issues for portability, host-neutral and NUC found none. dev-env#352 is related but covers the 2026-12-16 outage. Andrew, or the coordinating session with his approval, opens one before Task 2 so that commits can say `Advances #N`.
5. **Does a re-run read the variable again?** If a re-run keeps the old `runs-on` value, the live proof needs a fresh pull request in a private NOS repo instead. `runner_name` shows which case it is.
6. **Can the read-only ssh account read the supervisor's state directory?** Not tested. An agent session on MIMOLETTE itself can read `installed-rev` (checked 2026-12-28). B1 is the fallback.
7. **Does podman run on the agent's machine?** The binary is installed, but a container was not started. Without it, the red phases need another disposable Linux environment.
8. **Part 5 in the rollout plan.** `docs/superpowers/plans/2026-11-23-runner-fleet-rollout-part1.md:148` still puts the swm Linux pool on MIMOLETTE. R1 overrules it. Should that row be corrected?
9. **Which shellcheck result does the hook enforce?** The repo rule says `shellcheck -S info` is clean. The drafting agent saw findings in existing files under `enable=all`. Nobody checked which is right. Task 2's implementer runs the command on unchanged `supervisor.sh` and records the result in the PR.
