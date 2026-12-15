#!/usr/bin/env bash
# supervisor.sh under /bin/bash with stub container, curl, df, rm, security, openssl, launchctl: slots, JIT handoff, failover.
set -uo pipefail
unset CDPATH
unset BASH_ENV GH_TOKEN NOS_TOKEN GITHUB_API_URL NOS_IMAGE NOS_API_STATUS_FILE
unset NOS_ORG NOS_SLOTS NOS_CPUS NOS_MEMORY NOS_LABEL NOS_MIN_FREE_GB NTFY_BASE JQ_BIN NOS_CONTAINER_TIMEOUT
unset NOS_PAGE_AFTER_S NOS_RELOAD_WAIT_S IFCONFIG_BIN NOS_NET_DIR NOS_GW NOS_PEER_GW NOS_GW_MISS_PASSES NOS_GW_REPAIR_MAX
unset NOS_GW_REPAIR_WINDOW_S NOS_GW_DRAIN_MAX_S NOS_GW_UP_S NOS_GW_MISS_WINDOW_S PGREP_BIN TART_BIN NOS_PEER_ANSWER_S NOS_HOLDER NOS_HOLDER_CPUS
unset NOS_HOLDER_MEMORY NOS_CANARY_EVERY_S NOS_CANARY_TIMEOUT_S NOS_CANARY_FAIL_PASSES

HERE="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${HERE}/../supervisor.sh"
WORK="${TMPDIR:-/tmp}/nos-runner-sup-test-$$"
BIN="${WORK}/bin"
S="${WORK}/s"
mkdir -p "${BIN}"
trap '/bin/rm -rf "${WORK}"' EXIT

fail=0
_pass() { echo "  PASS: $1"; }
_fail() { echo "  FAIL: $1" >&2; fail=1; }
check() {
  local name="$1"
  shift
  if "$@"; then _pass "${name}"; else _fail "${name}"; fi
}
check_not() {
  local name="$1"
  shift
  if "$@"; then _fail "${name}"; else _pass "${name}"; fi
}
# check_eq NAME WANT CMD...: pass when CMD prints WANT.
check_eq() {
  local name="$1" want="$2" got
  shift 2
  got="$("$@")"
  if [[ "${got}" == "${want}" ]]; then _pass "${name}"; else _fail "${name} (got '${got}', want '${want}')"; fi
}
# count PATTERN FILE: matching lines (0 when the file is missing).
count() {
  if [[ ! -f "$2" ]]; then
    echo 0
    return
  fi
  grep -c -E -e "$1" "$2" || true
}

GB=1048576

# container stub (container 1.7.1 formats): ls lists a buildkit VM plus $S/running; run records the env file; stop drops the name.
cat >"${BIN}/container" <<STUB
#!/usr/bin/env bash
S="${S}"
echo "\$*" >>"\${S}/container.argv"
echo "container \$*" >>"\${S}/order.log"
case "\$1" in
  ls)
    [[ -z "\${STUB_LS_FAIL:-}" ]] || exit 1
    [[ -z "\${STUB_LS_HANG:-}" ]] || exec sleep 30
    [[ -z "\${STUB_LS_SLEEP:-}" ]] || sleep "\${STUB_LS_SLEEP}"
    [[ -z "\${STUB_LS_EMPTY:-}" ]] || exit 0
    echo "\${STUB_LS_HEADER:-ID IMAGE OS ARCH STATE IP CPUS MEMORY STARTED}"
    echo "buildkit moby/buildkit:latest linux arm64 running \${STUB_BUILDKIT_IP:-192.168.64.3/24} 2 2048MB 2026-11-10T10:00:00Z"
    if [[ -f "\${S}/running" ]]; then
      while read -r n; do
        [[ -n "\${n}" ]] && echo "\${n} nos-runner:2.338.2 linux arm64 running \${STUB_VM_IP-192.168.64.2/24} 4 4096MB 2026-11-10T10:00:00Z"
      done <"\${S}/running"
    fi
    ;;
  image)
    [[ "\$2" == inspect && -z "\${STUB_IMAGE_MISSING:-}" ]] || exit 1
    echo '[{}]'
    ;;
  run)
    name=""
    envf=""
    prev=""
    for a in "\$@"; do
      if [[ "\${prev}" == --name ]]; then name="\${a}"; fi
      if [[ "\${prev}" == --env-file ]]; then envf="\${a}"; fi
      prev="\${a}"
    done
    # Holder VMs (both names) have no env file: logged apart; STUB_HOLDER_RUN_FAIL fails both, STUB_SPARE_RUN_FAIL the -2.
    if [[ "\${name}" == nos-net-holder || "\${name}" == nos-net-holder-2 ]]; then
      echo "\$*" >>"\${S}/holder.argv"
      [[ -z "\${STUB_HOLDER_RUN_FAIL:-}" ]] || exit 1
      [[ "\${name}" != nos-net-holder-2 || -z "\${STUB_SPARE_RUN_FAIL:-}" ]] || exit 1
      [[ ! -f "\${S}/shared" ]] || echo linux >"\${S}/bridge"
      echo "\${name}" >>"\${S}/running"
      echo "\${name}"
      exit 0
    fi
    echo "\${envf}" >>"\${S}/envfile.paths"
    if [[ -f "\${envf}" ]]; then
      ls -l "\${envf}" | cut -c1-10 >>"\${S}/envfile.mode"
      cat "\${envf}" >>"\${S}/envfile.content"
    else
      echo missing >>"\${S}/envfile.mode"
    fi
    [[ -z "\${STUB_RUN_FAIL:-}" ]] || exit 1
    [[ ! -f "\${S}/shared" ]] || echo linux >"\${S}/bridge"
    [[ -n "\${STUB_RUN_EXITS:-}" ]] || echo "\${name}" >>"\${S}/running"
    echo "\${name}"
    ;;
  stop)
    shift
    [[ -z "\${STUB_STOP_FAIL:-}" ]] || exit 1
    for n in "\$@"; do
      grep -vxF -e "\${n}" "\${S}/running" >"\${S}/running.tmp" || true
      cat "\${S}/running.tmp" >"\${S}/running"
    done
    [[ ! -f "\${S}/shared" ]] || echo none >"\${S}/bridge"
    ;;
  exec)
    # The canary: STUB_CANARY is its line (default all ok); STUB_CANARY_NONE prints nothing.
    echo "\$2" >>"\${S}/exec.names"
    [[ -z "\${STUB_CANARY_NONE:-}" ]] || exit 1
    # STUB_CANARY_SPARE is the line for nos-net-holder-2 only (a spare on a new image).
    if [[ "\$2" == nos-net-holder-2 && -n "\${STUB_CANARY_SPARE:-}" ]]; then
      echo "\${STUB_CANARY_SPARE}"
      exit 0
    fi
    echo "\${STUB_CANARY:-canary gw=ok dns=ok gh=ok}"
    ;;
esac
STUB

# curl stub: routes by method and URL; the org variable lives in $S/var.value (no file = 404).
cat >"${BIN}/curl" <<STUB
#!/usr/bin/env bash
S="${S}"
echo "\$*" >>"\${S}/curl.argv"
method=""
data=""
url=""
hdr_stdin=0
prio=none
click=none
while [[ \$# -gt 0 ]]; do
  case "\$1" in
    -X) method="\$2"; shift 2 ;;
    -d | --data) data="\$2"; shift 2 ;;
    -H)
      [[ "\$2" == @- ]] && hdr_stdin=1
      [[ "\$2" == "Priority: "* ]] && prio="\${2#Priority: }"
      [[ "\$2" == "Click: "* ]] && click="\${2#Click: }"
      shift 2
      ;;
    -K) url="\$(sed -n 's/^url = "\(.*\)"\$/\1/p')"; shift 2 ;;
    -w | --max-time | --retry) shift 2 ;;
    -*) shift ;;
    *) url="\$1"; shift ;;
  esac
done
if [[ "\${hdr_stdin}" -eq 1 ]]; then cat >>"\${S}/curl.stdin"; fi
case "\${url}" in
  https://ntfy.sh/*)
    echo "\${url} \${data}" >>"\${S}/ntfy.log"
    echo "\${data}" >>"\${S}/ntfy.msg"
    echo "\${prio}" >>"\${S}/ntfy.prio"
    echo "\${click}" >>"\${S}/ntfy.click"
    if [[ -n "\${STUB_NTFY_FAIL:-}" ]]; then exit 22; fi
    exit 0
    ;;
esac
echo "\${method} \${url} \${data}" >>"\${S}/requests.log"
echo "curl \${method} \${url}" >>"\${S}/order.log"
echo "\${method} \${url} \${data}" >>"${WORK}/all-requests.log"
reply() { printf '%s\n%s' "\$1" "\$2"; }
setvar() { printf '%s' "\${data}" | sed -n 's/.*"value":"\([^"]*\)".*/\1/p' >"\${S}/var.value"; }
case "\${method} \${url}" in
  "POST "*/app/installations/*/access_tokens)
    if [[ -n "\${STUB_TOKEN_FAIL:-}" ]]; then reply '{"message":"boom"}' 500; else reply '{"token":"ghs_stubtok"}' 201; fi
    ;;
  "GET "*/actions/runners/*)
    if [[ -n "\${STUB_RUNNER_GET_FAIL:-}" ]]; then reply '{"message":"boom"}' 500; exit 0; fi
    id="\${url##*/}"
    # Per-ID readiness: S/getfail gets HTTP 500, S/garbled a 200 that is not JSON, S/offline status offline.
    if grep -qx "\${id}" "\${S}/getfail" 2>/dev/null; then reply '{"message":"boom"}' 500; exit 0; fi
    if grep -qx "\${id}" "\${S}/garbled" 2>/dev/null; then reply '<html>' 200; exit 0; fi
    if grep -qx "\${id}" "\${S}/busy" 2>/dev/null; then b=true; else b=false; fi
    if grep -qx "\${id}" "\${S}/offline" 2>/dev/null; then st=offline; else st=online; fi
    reply "{\"id\":\${id},\"status\":\"\${st}\",\"busy\":\${b}}" 200
    ;;
  "POST "*/actions/runners/generate-jitconfig)
    if [[ -n "\${STUB_JIT_CODE:-}" ]]; then reply '{"message":"boom"}' "\${STUB_JIT_CODE}"; exit 0; fi
    n=\$((\$(cat "\${S}/jit.n" 2>/dev/null || echo 0) + 1))
    echo "\${n}" >"\${S}/jit.n"
    id=\$((100 + n))
    reply "{\"runner\":{\"id\":\${id},\"name\":\"x\"},\"encoded_jit_config\":\"JITSECRET-\${id}\"}" 201
    ;;
  "GET "*/actions/variables/NOS_RUNNER)
    if [[ -f "\${S}/var.value" ]]; then
      reply "{\"name\":\"NOS_RUNNER\",\"value\":\"\$(cat "\${S}/var.value")\"}" 200
    else
      reply '{"message":"Not Found"}' 404
    fi
    ;;
  "PATCH "*/actions/variables/NOS_RUNNER)
    if [[ -n "\${STUB_PATCH_FAIL:-}" ]]; then reply '{"message":"boom"}' 500; exit 0; fi
    if [[ -f "\${S}/var.value" ]]; then setvar; reply '' 204; else reply '{"message":"Not Found"}' 404; fi
    ;;
  "POST "*/actions/variables) setvar; reply '' 201 ;;
  # The canary's host-side probe (no method, no token): STUB_HOST_DOWN fails it as curl would (exit 6).
  " https://api.github.com/")
    echo host >>"\${S}/host-probe.log"
    if [[ -n "\${STUB_HOST_DOWN:-}" ]]; then exit 6; fi
    reply '{}' 200
    ;;
  "DELETE "*/actions/runners/*)
    if [[ -n "\${STUB_DELETE_BUSY:-}" ]]; then
      reply '{"message":"Runner \\"x\\" is currently running a job and cannot be deleted."}' 422
    elif [[ -n "\${STUB_DELETE_FAIL:-}" ]]; then
      reply '{"message":"boom"}' 500
    elif grep -qx "\${url##*/}" "\${S}/gone" 2>/dev/null; then
      reply '{"message":"Not Found"}' 404
    else
      reply '' 204
    fi
    ;;
  *) reply '{"message":"unexpected"}' 500 ;;
esac
STUB

# df stub: POSIX output; available KB from STUB_DF_AVAIL_KB (default 100 GB).
cat >"${BIN}/df" <<STUB
#!/usr/bin/env bash
echo "\$*" >>"${S}/df.argv"
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/disk3s1 500000000 1 \${STUB_DF_AVAIL_KB:-$((100 * GB))} 50% /"
STUB

# rm stub: logs, and deletes only paths inside this test's state dir.
cat >"${BIN}/rm" <<STUB
#!/usr/bin/env bash
echo "\$*" >>"${S}/rm.argv"
for a in "\$@"; do
  case "\${a}" in
    "${S}"/*) [[ -f "\${a}" ]] && /bin/rm -f -- "\${a}" ;;
  esac
done
exit 0
STUB

cat >"${BIN}/security" <<STUB
#!/usr/bin/env bash
echo "\$*" >>"${S}/security.argv"
printf '%s' 'STUBKEY' | base64
STUB
cat >"${BIN}/openssl" <<STUB
#!/usr/bin/env bash
echo "\$*" >>"${S}/openssl.argv"
if [[ "\$1" == base64 ]]; then base64 | tr -d '\n'; exit 0; fi
printf 'SIGNATURE'
STUB
# launchctl stub: print says "loaded" for STUB_LC_LOADED_PRINTS calls, then "gone" (113); bootstrap fails on request.
cat >"${BIN}/launchctl" <<STUB
#!/usr/bin/env bash
echo "\$*" >>"${S}/launchctl.argv"
if [[ "\$1" == print ]]; then
  n="\$(cat "${S}/lc.loaded" 2>/dev/null || echo "\${STUB_LC_LOADED_PRINTS:-0}")"
  if [[ "\${n}" -gt 0 ]]; then
    echo "\$((n - 1))" >"${S}/lc.loaded"
    exit 0
  fi
  exit 113
fi
if [[ "\$1" == bootstrap && -n "\${STUB_LC_BOOTSTRAP_FAIL:-}" ]]; then exit 5; fi
exit 0
STUB
cat >"${BIN}/sleep-stub" <<STUB
#!/usr/bin/env bash
echo "\$*" >>"${S}/sleep.argv"
STUB
# ifconfig stub: 192.168.64.1 unless STUB_NO_GW (then a decoy 192.168.64.10 that must not count).

# 192.168.65.1 (macOS gateway) only with STUB_PEER_GW. STUB_IFCONFIG_FAIL makes it fail.
cat >"${BIN}/ifconfig" <<STUB
#!/usr/bin/env bash
echo "ifconfig" >>"${S}/ifconfig.argv"
[[ -z "\${STUB_IFCONFIG_FAIL:-}" ]] || exit 1
printf 'lo0: flags=8049<UP,LOOPBACK,RUNNING,MULTICAST> mtu 16384\\n\\tinet 127.0.0.1 netmask 0xff000000\\n'
# Shared-bridge mode (S/shared, the 2026-12-03 drill): one bridge; S/bridge says which gateway it holds now.
if [[ -f "${S}/shared" ]]; then
  case "\$(cat "${S}/bridge" 2>/dev/null)" in
    linux) printf 'bridge100: flags=8a63<UP> mtu 1500\\n\\tinet 192.168.64.1 netmask 0xffffff00 broadcast 192.168.64.255\\n' ;;
    macos) printf 'bridge100: flags=8a63<UP> mtu 1500\\n\\tinet 192.168.65.1 netmask 0xffffff00 broadcast 192.168.65.255\\n' ;;
  esac
  exit 0
fi
if [[ -z "\${STUB_NO_GW:-}" ]]; then
  printf 'bridge100: flags=8a63<UP> mtu 1500\\n\\tinet 192.168.64.1 netmask 0xffffff00 broadcast 192.168.64.255\\n'
else
  printf 'en9: flags=8863<UP> mtu 1500\\n\\tinet 192.168.64.10 netmask 0xffffff00 broadcast 192.168.64.255\\n'
fi
if [[ -n "\${STUB_PEER_GW:-}" ]]; then
  printf 'bridge101: flags=8a63<UP> mtu 1500\\n\\tinet 192.168.65.1 netmask 0xffffff00 broadcast 192.168.65.255\\n'
fi
STUB
# pgrep stub: STUB_PGREP forces its exit (0 prints one runner VM line); else it lists ${S}/tart-procs (exit 1 when empty).
cat >"${BIN}/pgrep" <<STUB
#!/usr/bin/env bash
echo "\$*" >>"${S}/pgrep.argv"
if [[ -n "\${STUB_PGREP:-}" ]]; then
  [[ "\${STUB_PGREP}" != 0 ]] || echo "21862 /opt/homebrew/bin/tart run --no-graphics mimolette-macos-1700000000"
  exit "\${STUB_PGREP}"
fi
if [[ -s "${S}/tart-procs" ]]; then
  cat "${S}/tart-procs"
  exit 0
fi
exit 1
STUB
# tart stub: logs its arguments; "stop NAME" removes NAME's line from tart-procs unless STUB_TART_STOP_FAIL is set.
cat >"${BIN}/tart" <<STUB
#!/usr/bin/env bash
echo "\$*" >>"${S}/tart.argv"
if [[ "\$1" == stop && -z "\${STUB_TART_STOP_FAIL:-}" && -f "${S}/tart-procs" ]]; then
  grep -v " \$2\\\$" "${S}/tart-procs" >"${S}/tart-procs.tmp" || true
  cat "${S}/tart-procs.tmp" >"${S}/tart-procs"
fi
exit 0
STUB
chmod +x "${BIN}"/*

export PATH="${BIN}:${PATH}"
export CONTAINER_BIN="${BIN}/container" CURL_BIN="${BIN}/curl" DF_BIN="${BIN}/df" RM_BIN="${BIN}/rm"
export SECURITY_BIN="${BIN}/security" OPENSSL_BIN="${BIN}/openssl" LAUNCHCTL_BIN="${BIN}/launchctl" SLEEP_BIN="${BIN}/sleep-stub"
export NOS_STATE_DIR="${S}/state" NOS_PF_OK_FILE="${S}/pf.ok" NOS_DISK_PATH="${S}" NTFY_TOPIC=stubtopic
export NOS_INTERVAL=60
export IFCONFIG_BIN="${BIN}/ifconfig" NOS_NET_DIR="${S}/net" PGREP_BIN="${BIN}/pgrep" TART_BIN="${BIN}/tart"

# reset [VAR_VALUE]: fresh state; pf ok file fresh; the org variable set (default mimolette).
reset() {
  /bin/rm -rf "${S}"
  mkdir -p "${S}"
  touch "${S}/pf.ok"
  printf '%s' "${1-mimolette}" >"${S}/var.value"
}
sup() { /bin/bash "${SCRIPT}" "$@" 2>>"${S}/sup.err"; }
# runs: runner-slot VM starts only; the holder VM's starts are holder_runs.
runs() { count '^run .*--name mimolette-' "${S}/container.argv"; }
holder_runs() { count '^run .*--name nos-net-holder ' "${S}/container.argv"; }
# age_incident SECS: move the open incident's start SECS seconds into the past (the 1-hour clock, without waiting).
age_incident() {
  local old
  old="$(($(date +%s || true) - $1))"
  sed "s/^since=.*/since=${old}/" "${S}/state/incident" >"${S}/state/incident.new" && mv "${S}/state/incident.new" "${S}/state/incident"
}
inc_since() { sed -n 's/^since=//p' "${S}/state/incident" 2>/dev/null; }
LINK="https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/nos-runner.md"

echo "-- starts_two_slots_when_healthy"
reset
sup once
check_eq "starts_two_slots_when_healthy: two container runs" 2 runs
check "starts_two_slots_when_healthy: slot 1 name" grep -qE '^run .*--name mimolette-1-[0-9]+ ' "${S}/container.argv"
check "starts_two_slots_when_healthy: slot 2 name" grep -qE '^run .*--name mimolette-2-[0-9]+ ' "${S}/container.argv"
check "starts_two_slots_when_healthy: flags and image" \
  grep -qE '^run -d --rm --name mimolette-1-[0-9]+ -c 4 -m 4g --env-file [^ ]+ nos-runner:2\.338\.2-[0-9a-f]{12}$' "${S}/container.argv"
check "starts_two_slots_when_healthy: jit body" grep -qE \
  '^POST .*/orgs/nightowlstudiollc/actions/runners/generate-jitconfig \{"name":"mimolette-1-[0-9]+","runner_group_id":1,"labels":\["mimolette"\],"work_folder":"_work"\}$' \
  "${S}/requests.log"
check_eq "starts_two_slots_when_healthy: no variable write" 0 count '^(PATCH|POST) .*/actions/variables' "${S}/requests.log"
check_eq "starts_two_slots_when_healthy: no alert" 0 count . "${S}/ntfy.log"
sup once
check_eq "starts_two_slots_when_healthy: second pass starts nothing" 2 runs

echo "-- restarts_slot_after_container_exits"
reset
sup once
slot1="$(grep -o 'mimolette-1-[0-9]*' "${S}/running")"
grep -vxF -e "${slot1}" "${S}/running" >"${S}/running.tmp"
cat "${S}/running.tmp" >"${S}/running"
sup once
check_eq "restarts_slot_after_container_exits: one more run" 3 runs
last_run="$(grep '^run ' "${S}/container.argv" | tail -n 1)"
check "restarts_slot_after_container_exits: the new run is slot 1" grep -qE -e '--name mimolette-1-' <<<"${last_run}"
check "restarts_slot_after_container_exits: old runner deleted" grep -qE '^DELETE .*/orgs/nightowlstudiollc/actions/runners/101 ' "${S}/requests.log"
check_eq "restarts_slot_after_container_exits: two runner VMs running" 2 count '^mimolette-' "${S}/running"

echo "-- container_run_has_no_mount_or_volume_flags"
check "container_run_has_no_mount_or_volume_flags: runs were made" grep -q '^run ' "${S}/container.argv"
check_not "container_run_has_no_mount_or_volume_flags" \
  grep -qE -e '^run .*( )(-v|--volume|--mount)( |=|$)' "${S}/container.argv"

echo "-- jit_not_in_argv"
check "jit_not_in_argv: env file held NOS_JIT" grep -qx 'NOS_JIT=JITSECRET-101' "${S}/envfile.content"
check_not "jit_not_in_argv: no argv carries the JIT" grep -q JITSECRET "${S}"/*.argv
check_eq "jit_not_in_argv: env file was mode 600" -rw------- sort -u "${S}/envfile.mode"
gone=0
while read -r f; do
  [[ -e "${f}" ]] && gone=1
  grep -q -e "${f}" "${S}/rm.argv" || gone=1
done <"${S}/envfile.paths"
check "jit_not_in_argv: env files removed with RM_BIN" test "${gone}" -eq 0
check_not "jit_not_in_argv: token not in argv" grep -q ghs_stubtok "${S}"/*.argv

echo "-- selfcheck_failure_stops_slots_and_deregisters"
reset
sup once
echo 102 >"${S}/busy"
STUB_DF_AVAIL_KB=$((19 * GB)) sup once || true
check_eq "selfcheck_failure_stops_slots_and_deregisters: variable is ubuntu-latest" ubuntu-latest cat "${S}/var.value"
check "selfcheck_failure_stops_slots_and_deregisters: PATCH body" grep -qxF \
  'PATCH https://api.github.com/orgs/nightowlstudiollc/actions/variables/NOS_RUNNER {"name":"NOS_RUNNER","value":"ubuntu-latest","visibility":"private"}' \
  "${S}/requests.log"
check_eq "failover_sends_nothing: no push (N3 removed)" 0 count . "${S}/ntfy.log"
check "failover_sends_nothing: ALERT class=none log line" grep -q 'supervisor: ALERT class=none pool=nos kind=failover$' "${S}/sup.err"
check "selfcheck_failure_stops_slots_and_deregisters: busy checked" grep -qE '^GET .*/orgs/nightowlstudiollc/actions/runners/101 ' "${S}/requests.log"
check "selfcheck_failure_stops_slots_and_deregisters: idle slot 1 stopped" grep -qE '^stop mimolette-1-[0-9]+$' "${S}/container.argv"
check_not "selfcheck_failure_stops_slots_and_deregisters: busy slot 2 left" grep -qE '^stop mimolette-2-' "${S}/container.argv"
check "selfcheck_failure_stops_slots_and_deregisters: runner 101 deleted" grep -qE '^DELETE .*/orgs/nightowlstudiollc/actions/runners/101 ' "${S}/requests.log"
check_not "selfcheck_failure_stops_slots_and_deregisters: runner 102 kept" grep -qE '^DELETE .*/actions/runners/102 ' "${S}/requests.log"
check_eq "selfcheck_failure_stops_slots_and_deregisters: no new slot" 2 runs
patch_at="$(grep -n '^curl PATCH .*/variables/NOS_RUNNER' "${S}/order.log" | head -n 1 | cut -d: -f1)"
stop_at="$(grep -n '^container stop mimolette-1-' "${S}/order.log" | head -n 1 | cut -d: -f1)"
check "selfcheck_failure_stops_slots_and_deregisters: variable set before idle stop" test "${patch_at:-999}" -lt "${stop_at:-0}"
STUB_DF_AVAIL_KB=$((19 * GB)) sup once || true
check_eq "selfcheck_failure_stops_slots_and_deregisters: still no push" 0 count . "${S}/ntfy.log"
check_eq "selfcheck_failure_stops_slots_and_deregisters: one variable write" \
  1 count '^(PATCH|POST) .*/actions/variables' "${S}/requests.log"
STUB_DF_AVAIL_KB=$((20 * GB)) sup once
check_eq "selfcheck_failure_stops_slots_and_deregisters: 20 GB restarts the stopped slot only" 3 runs

echo "-- no_alert_when_var_already_ubuntu"
reset ubuntu-latest
STUB_DF_AVAIL_KB=$((19 * GB)) sup once || true
check_eq "no_alert_when_var_already_ubuntu: no alert" 0 count . "${S}/ntfy.log"
check "no_alert_when_var_already_ubuntu: GET was made" grep -q '^GET .*/actions/variables/NOS_RUNNER' "${S}/requests.log"
check_eq "no_alert_when_var_already_ubuntu: no write" 0 count '^(PATCH|POST) .*/actions/variables' "${S}/requests.log"

echo "-- hold_value_never_overwritten"
reset ubuntu-24.04
STUB_DF_AVAIL_KB=$((19 * GB)) sup once || true
check_eq "hold_value_never_overwritten: self-check keeps the hold" ubuntu-24.04 cat "${S}/var.value"
check_eq "hold_value_never_overwritten: self-check writes nothing" 0 count '^(PATCH|POST) .*/actions/variables' "${S}/requests.log"
check_eq "hold_value_never_overwritten: self-check sends no alert" 0 count . "${S}/ntfy.log"
check "hold_value_never_overwritten: logged" grep -q 'held at ubuntu-24.04' "${S}/sup.err"
reset ubuntu-24.04
env /bin/bash "${SCRIPT}" run 2>>"${S}/sup.err" &
pid=$!
n=0
for _ in $(seq 100); do
  n="$(runs)"
  [[ "${n}" -lt 2 ]] || break
  sleep 0.1
done
kill -TERM "${pid}" 2>/dev/null
wait "${pid}" 2>/dev/null || true
check_eq "hold_value_never_overwritten: slots ran before SIGTERM" 2 runs
check_eq "hold_value_never_overwritten: SIGTERM keeps the hold" ubuntu-24.04 cat "${S}/var.value"
check_eq "hold_value_never_overwritten: SIGTERM writes nothing" 0 count '^(PATCH|POST) .*/actions/variables' "${S}/requests.log"
check_eq "hold_value_never_overwritten: SIGTERM sends no alert" 0 count . "${S}/ntfy.log"
check_eq "hold_value_never_overwritten: SIGTERM still stops idle slots" 2 count '^stop mimolette-' "${S}/container.argv"
reset ''
STUB_DF_AVAIL_KB=$((19 * GB)) sup once || true
check_eq "hold_value_never_overwritten: an empty value is written" ubuntu-latest cat "${S}/var.value"

echo "-- variable_missing_uses_post"
reset
/bin/rm -f "${S}/var.value"
STUB_DF_AVAIL_KB=$((19 * GB)) sup once || true
check "variable_missing_uses_post: PATCH tried" grep -q '^PATCH .*/actions/variables/NOS_RUNNER ' "${S}/requests.log"
check "variable_missing_uses_post: POST made" grep -qxF \
  'POST https://api.github.com/orgs/nightowlstudiollc/actions/variables {"name":"NOS_RUNNER","value":"ubuntu-latest","visibility":"private"}' \
  "${S}/requests.log"
check_eq "variable_missing_uses_post: variable is ubuntu-latest" ubuntu-latest cat "${S}/var.value"
check_eq "variable_missing_uses_post: no push" 0 count . "${S}/ntfy.log"

echo "-- no_ntfy_topic_warns"
reset
NTFY_TOPIC='' STUB_DF_AVAIL_KB=$((19 * GB)) sup once || true
age_incident 3700
NTFY_TOPIC='' STUB_DF_AVAIL_KB=$((19 * GB)) sup once || true
check_eq "no_ntfy_topic_warns: variable still written" ubuntu-latest cat "${S}/var.value"
check_eq "no_ntfy_topic_warns: no ntfy call" 0 count . "${S}/ntfy.log"
check "no_ntfy_topic_warns: stderr warning" grep -q 'NTFY_TOPIC' "${S}/sup.err"
check "no_ntfy_topic_warns: an unsent page leaves paged=0" grep -qx 'paged=0' "${S}/state/incident"

# bg_run [ENV=VAL...]: start `supervisor.sh run` in the background; sets pid.
bg_run() {
  env "$@" /bin/bash "${SCRIPT}" run 2>>"${S}/sup.err" &
  pid=$!
}
# wait_runs N: poll up to 10 s until N container runs are logged.
wait_runs() {
  local i=0 n=0
  while [[ "${n}" -lt "$1" && "${i}" -lt 100 ]]; do
    sleep 0.1
    ((i += 1))
    n="$(runs)"
  done
}
# wait_ls: poll up to 10 s until the supervisor has called container ls.
wait_ls() {
  local i=0
  while ! grep -q '^ls' "${S}/container.argv" 2>/dev/null && [[ "${i}" -lt 100 ]]; do
    sleep 0.1
    ((i += 1))
  done
}
# end_pid [SIG]: send SIG (default TERM), wait up to 15 s, kill -9 after; sets exited (0 = in time) and rc.
end_pid() {
  local i=0
  if [[ -n "${1:-}" ]]; then kill "-$1" "${pid}" 2>/dev/null; fi
  while kill -0 "${pid}" 2>/dev/null && [[ "${i}" -lt 150 ]]; do
    sleep 0.1
    ((i += 1))
  done
  exited=0
  if kill -0 "${pid}" 2>/dev/null; then
    kill -9 "${pid}" 2>/dev/null
    exited=1
  fi
  rc=0
  wait "${pid}" 2>/dev/null || rc=$?
}

echo "-- sigterm_sets_ubuntu_then_exits"
reset
bg_run
wait_runs 2
check_eq "sigterm_sets_ubuntu_then_exits: run started slots" 2 runs
end_pid TERM
check "sigterm_sets_ubuntu_then_exits: exited within 15 s" test "${exited}" -eq 0
check "sigterm_sets_ubuntu_then_exits: exit 0" test "${rc}" -eq 0
check_eq "sigterm_sets_ubuntu_then_exits: variable is ubuntu-latest" ubuntu-latest cat "${S}/var.value"
check_eq "sigterm_sets_ubuntu_then_exits: no push" 0 count . "${S}/ntfy.log"
check "sigterm_sets_ubuntu_then_exits: ALERT class=none log line" grep -q 'supervisor: ALERT class=none pool=nos kind=failover$' "${S}/sup.err"
check_eq "sigterm_sets_ubuntu_then_exits: idle slots stopped" 2 count '^stop mimolette-' "${S}/container.argv"

echo "-- planned_stop_keeps_variable"
reset
bg_run
wait_runs 2
mkdir -p "${S}/state" && date +%s >"${S}/state/planned-stop"
end_pid TERM
check "planned_stop_keeps_variable: exited within 15 s, exit 0" test "${exited}${rc}" = 00
check_eq "planned_stop_keeps_variable: variable kept" mimolette cat "${S}/var.value"
check_eq "planned_stop_keeps_variable: no write" 0 count '^(PATCH|POST) .*/actions/variables' "${S}/requests.log"
check_eq "planned_stop_keeps_variable: no alert" 0 count . "${S}/ntfy.log"
check_eq "planned_stop_keeps_variable: idle slots still stopped" 2 count '^stop mimolette-' "${S}/container.argv"
check_not "planned_stop_keeps_variable: marker consumed" test -e "${S}/state/planned-stop"
check "planned_stop_keeps_variable: logged" grep -q 'planned reload by install.sh' "${S}/sup.err"

echo "-- planned_stop_stale_or_bad_fails_over"
for marker in 1000 garbage; do
  reset
  bg_run
  wait_runs 2
  mkdir -p "${S}/state" && echo "${marker}" >"${S}/state/planned-stop"
  end_pid TERM
  check_eq "planned_stop_stale_or_bad_fails_over (${marker}): variable is ubuntu-latest" ubuntu-latest cat "${S}/var.value"
  check_eq "planned_stop_stale_or_bad_fails_over (${marker}): no push" 0 count . "${S}/ntfy.log"
  check_not "planned_stop_stale_or_bad_fails_over (${marker}): marker removed" test -e "${S}/state/planned-stop"
done

echo "-- sigterm_stops_idle_keeps_busy"
reset
echo 102 >"${S}/busy"
bg_run
wait_runs 2
end_pid TERM
check "sigterm_stops_idle_keeps_busy: exited" test "${exited}${rc}" = 00
check "sigterm_stops_idle_keeps_busy: idle slot 1 stopped" grep -qE '^stop mimolette-1-' "${S}/container.argv"
check_not "sigterm_stops_idle_keeps_busy: busy slot 2 left" grep -qE '^stop mimolette-2-' "${S}/container.argv"
check "sigterm_stops_idle_keeps_busy: runner 101 deleted" grep -qE '^DELETE .*/actions/runners/101 ' "${S}/requests.log"
check_not "sigterm_stops_idle_keeps_busy: runner 102 kept" grep -qE '^DELETE .*/actions/runners/102 ' "${S}/requests.log"
check "sigterm_stops_idle_keeps_busy: slot 2 state kept" grep -qE '^name=mimolette-2-' "${S}/state/slot-2"

# age_slot N: make slot N's VM look 2 hours old.
age_slot() {
  local old
  old="$(( $(date +%s || true) - 7200 ))"
  sed "s/^started=.*/started=${old}/" "${S}/state/slot-$1" >"${S}/state/slot-$1.new" && mv "${S}/state/slot-$1.new" "${S}/state/slot-$1"
}

echo "-- idle_restart_replaces_old_idle_slot"
reset
sup once
age_slot 1
NOS_IDLE_MAX_S=3600 sup once
del_at="$(grep -n '^curl DELETE .*/runners/101' "${S}/order.log" | head -n 1 | cut -d: -f1)"
stop_at="$(grep -n '^container stop mimolette-1-' "${S}/order.log" | head -n 1 | cut -d: -f1)"
check "idle_restart_replaces_old_idle_slot: delete before stop" test -n "${del_at}" -a -n "${stop_at}" -a "${del_at:-0}" -lt "${stop_at:-0}"
check "idle_restart_replaces_old_idle_slot: logged" grep -q 'slot 1: runner 101 idle for' "${S}/sup.err"
NOS_IDLE_MAX_S=3600 sup once
check_eq "idle_restart_replaces_old_idle_slot: one new VM" 3 runs

echo "-- idle_restart_skips_young_slot"
reset
sup once
NOS_IDLE_MAX_S=3600 sup once
check_eq "idle_restart_skips_young_slot: no delete" 0 count '^DELETE .*/actions/runners/101 ' "${S}/requests.log"
check_not "idle_restart_skips_young_slot: no stop" grep -qE '^stop mimolette-1-' "${S}/container.argv"

echo "-- idle_restart_skips_busy"
reset
sup once
age_slot 1
echo 101 >"${S}/busy"
NOS_IDLE_MAX_S=3600 sup once
check_eq "idle_restart_skips_busy: no delete" 0 count '^DELETE .*/actions/runners/101 ' "${S}/requests.log"
check_not "idle_restart_skips_busy: no stop" grep -qE '^stop mimolette-1-' "${S}/container.argv"

echo "-- idle_restart_skips_unknown"
reset
sup once
age_slot 1
STUB_RUNNER_GET_FAIL=1 NOS_IDLE_MAX_S=3600 sup once
check_eq "idle_restart_skips_unknown: no delete" 0 count '^DELETE .*/actions/runners/101 ' "${S}/requests.log"
check_not "idle_restart_skips_unknown: no stop" grep -qE '^stop mimolette-1-' "${S}/container.argv"

echo "-- idle_restart_delete_fails_keeps_vm"
reset
sup once
age_slot 1
STUB_DELETE_FAIL=1 NOS_IDLE_MAX_S=3600 sup once
check_not "idle_restart_delete_fails_keeps_vm: no stop" grep -qE '^stop mimolette-1-' "${S}/container.argv"
check "idle_restart_delete_fails_keeps_vm: slot keeps VM" grep -qE '^name=mimolette-1-' "${S}/state/slot-1"

echo "-- idle_restart_delete_422_keeps_vm"
reset
sup once
age_slot 1
STUB_DELETE_BUSY=1 NOS_IDLE_MAX_S=3600 sup once
check_not "idle_restart_delete_422_keeps_vm: no stop" grep -qE '^stop mimolette-1-' "${S}/container.argv"
check_not "idle_restart_delete_422_keeps_vm: no dropped marker" test -e "${S}/state/dropped-1"
check "idle_restart_delete_422_keeps_vm: slot keeps VM" grep -qE '^name=mimolette-1-' "${S}/state/slot-1"
check "idle_restart_delete_422_keeps_vm: slot keeps id" grep -qx 'id=101' "${S}/state/slot-1"
check "idle_restart_delete_422_keeps_vm: logs HTTP 422" grep -q 'HTTP 422' "${S}/sup.err"

echo "-- idle_restart_stop_fails_marks_dropped"
reset
sup once
age_slot 1
STUB_STOP_FAIL=1 NOS_IDLE_MAX_S=3600 sup once
check "idle_restart_stop_fails_marks_dropped: marker" test -e "${S}/state/dropped-1"
check_eq "idle_restart_stop_fails_marks_dropped: nothing started" 2 runs

echo "-- idle_restart_not_a_fail"
reset
sup once
age_slot 1
NOS_IDLE_MAX_S=3600 sup once
check "idle_restart_not_a_fail: fails=0" grep -qx 'fails=0' "${S}/state/slot-1"

echo "-- idle_restart_disabled_at_zero"
reset
sup once
age_slot 1
NOS_IDLE_MAX_S=0 sup once
check_eq "idle_restart_disabled_at_zero: no delete" 0 count '^DELETE .*/actions/runners/101 ' "${S}/requests.log"

echo "-- idle_restart_refreshes_vm_list"
reset
sup once
age_slot 1
NOS_IDLE_MAX_S=3600 sup once
# A restart needs every other slot up, so the freed slot cannot start in the same pass; the proof is an ls after the stop.
stop_at="$(grep -n '^container stop mimolette-1-' "${S}/order.log" | head -n 1 | cut -d: -f1)"
check "idle_restart_refreshes_vm_list: slot 1 stopped" test -n "${stop_at}"
ls_after="$(tail -n +"$((${stop_at:-0} + 1))" "${S}/order.log" | grep -c '^container ls' || true)"
check "idle_restart_refreshes_vm_list: ls runs again after the stop" test "${ls_after:-0}" -ge 1

echo "-- idle_restart_deferral_logged_once"
reset
sup once
age_slot 1
age_slot 2
NOS_IDLE_MAX_S=3600 sup once
# Hold slot 1 down for two passes by keeping its old runner registered.
for i in 1 2; do
  printf 'name=\nid=101\nfails=0\nstarted=0\n' >"${S}/state/slot-1"
  NOS_IDLE_MAX_S=3600 sup once
done
check_eq "idle_restart_deferral_logged_once: one deferral line for slot 2" 1 count 'slot 2: .*restart deferred' "${S}/sup.err"

echo "-- idle_restart_one_slot_per_pass"
reset
sup once
age_slot 1
age_slot 2
NOS_IDLE_MAX_S=3600 sup once
check_eq "idle_restart_one_slot_per_pass: one delete this pass" 1 count '^DELETE .*/actions/runners/10[12] ' "${S}/requests.log"
check_eq "idle_restart_one_slot_per_pass: other slot untouched this pass" 0 count '^DELETE .*/actions/runners/102 ' "${S}/requests.log"
# Pass B only starts slot 1 again; pass C restarts slot 2.
NOS_IDLE_MAX_S=3600 sup once
NOS_IDLE_MAX_S=3600 sup once
check_eq "idle_restart_one_slot_per_pass: other slot restarted once slot 1 is up" 1 count '^DELETE .*/actions/runners/102 ' "${S}/requests.log"

echo "-- idle_restart_waits_for_other_slot"
reset
sup once
age_slot 1
age_slot 2
NOS_IDLE_MAX_S=3600 sup once
# Pass A restarted slot 1 (runner 101 deleted, VM stopped). Slot 1 has no VM until a later pass starts it.
check_eq "idle_restart_waits_for_other_slot: pass A deletes 101" 1 count '^DELETE .*/actions/runners/101 ' "${S}/requests.log"
for i in 1 2 3 4; do
  grep -qE '^name=mimolette-1-' "${S}/state/slot-1" && break
  NOS_IDLE_MAX_S=3600 sup once
  # Slot 1 had no VM when this pass began, so slot 2 must not be touched by it.
  check_eq "idle_restart_waits_for_other_slot: pass ${i}: slot 2 not deleted" 0 count '^DELETE .*/actions/runners/102 ' "${S}/requests.log"
  check_not "idle_restart_waits_for_other_slot: pass ${i}: slot 2 not stopped" grep -qE '^stop mimolette-2-' "${S}/container.argv"
done
check "idle_restart_waits_for_other_slot: slot 1 got a new VM" grep -qE '^name=mimolette-1-' "${S}/state/slot-1"
NOS_IDLE_MAX_S=3600 sup once
check_eq "idle_restart_waits_for_other_slot: slot 2 restarts once slot 1 is up" 1 count '^DELETE .*/actions/runners/102 ' "${S}/requests.log"

# dev-env#314: a peer counts only when GitHub reports its exact runner ID online.
echo "-- idle_restart_waits_for_replacement_online"
reset
sup once
age_slot 1
age_slot 2
NOS_IDLE_MAX_S=3600 sup once
check_eq "idle_restart_waits_for_replacement_online: pass A rotates slot 1" 1 count '^DELETE .*/actions/runners/101 ' "${S}/requests.log"
# Pass B starts the replacement, runner 103, which GitHub reports offline from now on.
echo 103 >"${S}/offline"
NOS_IDLE_MAX_S=3600 sup once
check "idle_restart_waits_for_replacement_online: slot 1 has runner 103" grep -qx 'id=103' "${S}/state/slot-1"
for mode in offline getfail garbled; do
  /bin/rm -f "${S}/offline" "${S}/getfail" "${S}/garbled"
  echo 103 >"${S}/${mode}"
  NOS_IDLE_MAX_S=3600 sup once
  check "idle_restart_waits_for_replacement_online (${mode}): runner 103 asked for" grep -qE '^GET .*/actions/runners/103 ' "${S}/requests.log"
  check_eq "idle_restart_waits_for_replacement_online (${mode}): 102 kept" 0 count '^DELETE .*/actions/runners/102 ' "${S}/requests.log"
  check_not "idle_restart_waits_for_replacement_online (${mode}): slot 2 VM kept" grep -qE '^stop mimolette-2-' "${S}/container.argv"
  check "idle_restart_waits_for_replacement_online (${mode}): slot 2 state kept" grep -qx 'id=102' "${S}/state/slot-2"
done
check "idle_restart_waits_for_replacement_online: deferral logged" grep -q 'slot 2: runner 102 idle .*restart deferred' "${S}/sup.err"
/bin/rm -f "${S}/offline" "${S}/getfail" "${S}/garbled"
NOS_IDLE_MAX_S=3600 sup once
check_eq "idle_restart_waits_for_replacement_online: 102 deleted once 103 is online" 1 count '^DELETE .*/actions/runners/102 ' "${S}/requests.log"
check "idle_restart_waits_for_replacement_online: slot 2 VM stopped" grep -qE '^stop mimolette-2-' "${S}/container.argv"
check_eq "idle_restart_waits_for_replacement_online: 103 kept" 0 count '^DELETE .*/actions/runners/103 ' "${S}/requests.log"

echo "-- idle_restart_busy_peer_counts_online"
reset
sup once
age_slot 1
echo 102 >"${S}/busy"
NOS_IDLE_MAX_S=3600 sup once
check_eq "idle_restart_busy_peer_counts_online: idle 101 rotated" 1 count '^DELETE .*/actions/runners/101 ' "${S}/requests.log"
check_eq "idle_restart_busy_peer_counts_online: busy 102 kept" 0 count '^DELETE .*/actions/runners/102 ' "${S}/requests.log"

echo "-- idle_restart_offline_stale_peer_rotates_first"
# Slot 2's runner never came online and is stale too: slot 1 waits, slot 2 (whose peer is online) rotates.
reset
sup once
age_slot 1
age_slot 2
echo 102 >"${S}/offline"
NOS_IDLE_MAX_S=3600 sup once
check_eq "idle_restart_offline_stale_peer_rotates_first: online 101 kept" 0 count '^DELETE .*/actions/runners/101 ' "${S}/requests.log"
check_not "idle_restart_offline_stale_peer_rotates_first: slot 1 VM kept" grep -qE '^stop mimolette-1-' "${S}/container.argv"
check_eq "idle_restart_offline_stale_peer_rotates_first: offline 102 rotated" 1 count '^DELETE .*/actions/runners/102 ' "${S}/requests.log"

echo "-- idle_restart_one_slot_needs_no_peer"
reset
NOS_SLOTS=1 sup once
age_slot 1
echo 101 >"${S}/offline"
NOS_SLOTS=1 NOS_IDLE_MAX_S=3600 sup once
check_eq "idle_restart_one_slot_needs_no_peer: 101 rotated" 1 count '^DELETE .*/actions/runners/101 ' "${S}/requests.log"
check "idle_restart_one_slot_needs_no_peer: slot 1 VM stopped" grep -qE '^stop mimolette-1-' "${S}/container.argv"

echo "-- sigterm_mid_pass_starts_no_vm"
reset
bg_run STUB_LS_SLEEP=2
wait_ls
end_pid TERM
check "sigterm_mid_pass_starts_no_vm: exited within 15 s, exit 0" test "${exited}${rc}" = 00
check_eq "sigterm_mid_pass_starts_no_vm: no VM started" 0 runs
check_eq "sigterm_mid_pass_starts_no_vm: no JIT minted" 0 count 'generate-jitconfig' "${S}/requests.log"
check_eq "sigterm_mid_pass_starts_no_vm: variable is ubuntu-latest" ubuntu-latest cat "${S}/var.value"

echo "-- subnet_alert_not_repeated_in_run_loop"
reset ubuntu-latest
printf 'mimolette-1-1\n' >"${S}/running"
bg_run NOS_INTERVAL=1 STUB_VM_IP=10.0.5.2/24
i=0
passes=0
while [[ "${passes}" -lt 4 && "${i}" -lt 150 ]]; do
  sleep 0.1
  ((i += 1))
  passes="$(count '^ls' "${S}/container.argv")"
done
end_pid TERM
check "subnet_alert_not_repeated_in_run_loop: several passes ran" test "${passes}" -ge 4
check_eq "subnet_alert_not_repeated_in_run_loop: no push inside the hour" 0 count . "${S}/ntfy.log"
check_eq "subnet_alert_not_repeated_in_run_loop: one incident opened" 1 count 'incident opened' "${S}/sup.err"

echo "-- hup_exits_without_failover"
reset
bg_run
wait_runs 2
end_pid HUP
check "hup_exits_without_failover: exited within 15 s" test "${exited}" -eq 0
check "hup_exits_without_failover: exit 0" test "${rc}" -eq 0
check_eq "hup_exits_without_failover: variable untouched" mimolette cat "${S}/var.value"
check_eq "hup_exits_without_failover: no PATCH" 0 count '^curl PATCH' "${S}/order.log"
check_eq "hup_exits_without_failover: no ntfy" 0 count . "${S}/ntfy.log"
check_eq "hup_exits_without_failover: no stop" 0 count '^stop ' "${S}/container.argv"
check_eq "hup_exits_without_failover: no DELETE" 0 count '^DELETE' "${S}/requests.log"
check "hup_exits_without_failover: slot state kept" grep -qE '^name=mimolette-1-' "${S}/state/slot-1"

echo "-- hup_mid_pass_mints_and_starts_nothing"
reset
bg_run STUB_LS_SLEEP=2
wait_ls
end_pid HUP
check "hup_mid_pass: exited within 15 s, exit 0" test "${exited}${rc}" = 00
check_eq "hup_mid_pass: no VM started" 0 runs
check_eq "hup_mid_pass: no JIT minted" 0 count 'generate-jitconfig' "${S}/requests.log"
check_eq "hup_mid_pass: variable untouched" mimolette cat "${S}/var.value"

echo "-- ntfy_topic_not_in_argv"
reset
STUB_DF_AVAIL_KB=$((19 * GB)) sup once || true
age_incident 3700
STUB_DF_AVAIL_KB=$((19 * GB)) sup once || true
check_eq "ntfy_topic_not_in_argv: alert sent" 1 count . "${S}/ntfy.log"
check_not "ntfy_topic_not_in_argv: topic absent from curl argv" grep -q stubtopic "${S}/curl.argv"
check "ntfy_topic_not_in_argv: curl reads its config from stdin" grep -q -- '-K -' "${S}/curl.argv"

echo "-- container_ls_hang_is_apiserver_failure"
reset
pid=""
NOS_CONTAINER_TIMEOUT=1 STUB_LS_HANG=1 /bin/bash "${SCRIPT}" once 2>>"${S}/sup.err" &
pid=$!
end_pid
check "container_ls_hang_is_apiserver_failure: pass ended within the bound" test "${exited}" -eq 0
check_eq "container_ls_hang_is_apiserver_failure: variable is ubuntu-latest" ubuntu-latest cat "${S}/var.value"
check_eq "container_ls_hang_is_apiserver_failure: no VM started" 0 runs
check "container_ls_hang_is_apiserver_failure: logged as apiserver" grep -q 'apiserver does not answer' "${S}/sup.err"

echo "-- vm_ip_outside_subnet_is_pf_failure"
reset
sup once
echo 102 >"${S}/busy"
STUB_VM_IP=10.0.5.2/24 sup once || true
check_eq "vm_ip_outside_subnet_is_pf_failure: variable is ubuntu-latest" ubuntu-latest cat "${S}/var.value"
check_eq "vm_ip_outside_subnet_is_pf_failure: no immediate push" 0 count . "${S}/ntfy.log"
check "vm_ip_outside_subnet_is_pf_failure: ALERT class=none log line" grep -q 'supervisor: ALERT class=none pool=nos kind=subnet-marker$' "${S}/sup.err"
check "vm_ip_outside_subnet_is_pf_failure: idle slot 1 stopped" grep -qE '^stop mimolette-1-' "${S}/container.argv"
check "vm_ip_outside_subnet_is_pf_failure: busy slot 2 stopped too" grep -qE '^stop mimolette-2-' "${S}/container.argv"
check "vm_ip_outside_subnet_is_pf_failure: logged with the IP" grep -q '10.0.5.2/24' "${S}/sup.err"
check "vm_ip_outside_subnet_is_pf_failure: log names the subnet" grep -q '192.168.64.0/24' "${S}/sup.err"
check "vm_ip_outside_subnet_is_pf_failure: marker kept" test -f "${S}/state/subnet-bad"
sup once || true
check_eq "vm_ip_outside_subnet_is_pf_failure: marker blocks new VMs" 2 runs
check_eq "vm_ip_outside_subnet_is_pf_failure: still no push" 0 count . "${S}/ntfy.log"
/bin/rm -f "${S}/state/subnet-bad"
sup once
check_eq "vm_ip_outside_subnet_is_pf_failure: starts again once the marker is removed" 4 runs

reset ubuntu-latest
sup once
STUB_VM_IP=10.0.5.2/24 sup once || true
check_eq "subnet_marker_waits_the_hour: no push" 0 count . "${S}/ntfy.log"
age_incident 3700
sup once || true
check_eq "subnet_marker_waits_the_hour: one page after 1 hour" 1 count . "${S}/ntfy.log"
check "subnet_marker_waits_the_hour: L-NETWORK ALERT log line" grep -q 'supervisor: ALERT class=page pool=nos kind=L-NETWORK$' "${S}/sup.err"
sup once || true
check_eq "subnet_marker_waits_the_hour: not repeated" 1 count . "${S}/ntfy.log"

echo "-- vm_ip_rules"
reset
sup once
STUB_BUILDKIT_IP=10.0.5.3/24 sup once
check_eq "vm_ip_rules: a non-mimolette VM elsewhere is ignored" mimolette cat "${S}/var.value"
STUB_VM_IP=192.168.64.77 sup once
check_eq "vm_ip_rules: an address without a prefix inside the subnet passes" mimolette cat "${S}/var.value"
STUB_VM_IP=192.168.640.2/24 sup once || true
check_eq "vm_ip_rules: 192.168.640.x is outside" ubuntu-latest cat "${S}/var.value"
reset
sup once
STUB_VM_IP='' sup once
check_eq "vm_ip_rules: a VM with no IP yet is not a failure" mimolette cat "${S}/var.value"
check "vm_ip_rules: a VM with no IP is logged" grep -q 'no IPv4 address' "${S}/sup.err"

reset
sup once
STUB_LS_HEADER="ID IMAGE OS ARCH STATE ADDR CPUS MEMORY STARTED" sup once || true
check_eq "vm_ip_rules: a header with no IP column fails closed" ubuntu-latest cat "${S}/var.value"
check "vm_ip_rules: no IP column stops the VMs" grep -qE '^stop mimolette-1-' "${S}/container.argv"
check "vm_ip_rules: no IP column has its own reason" grep -q "has no IP column" "${S}/sup.err"

echo "-- three_failed_slot_starts_is_selfcheck_failure"
reset
STUB_RUN_FAIL=1 sup once || true
STUB_RUN_FAIL=1 sup once || true
check_eq "three_failed_slot_starts_is_selfcheck_failure: two failures do not switch" mimolette cat "${S}/var.value"
check_eq "three_failed_slot_starts_is_selfcheck_failure: no push after two" 0 count . "${S}/ntfy.log"
STUB_RUN_FAIL=1 sup once || true
check_eq "three_failed_slot_starts_is_selfcheck_failure: third failure switches" ubuntu-latest cat "${S}/var.value"
check_eq "three_failed_slot_starts_is_selfcheck_failure: no push inside the hour" 0 count . "${S}/ntfy.log"
check_eq "three_failed_slot_starts_is_selfcheck_failure: failed runners deleted" \
  6 count '^DELETE .*/actions/runners/' "${S}/requests.log"
left=0
while read -r f; do [[ -e "${f}" ]] && left=1; done <"${S}/envfile.paths"
check "three_failed_slot_starts_is_selfcheck_failure: env files removed on failure" test "${left}" -eq 0

echo "-- failed_failover_write_keeps_fail_counts"
reset
STUB_RUN_FAIL=1 sup once || true
STUB_RUN_FAIL=1 sup once || true
STUB_RUN_FAIL=1 STUB_PATCH_FAIL=1 sup once || true
check_eq "failed_failover_write_keeps_fail_counts: write failed" mimolette cat "${S}/var.value"
check "failed_failover_write_keeps_fail_counts: count kept" grep -qx 'fails=3' "${S}/state/slot-1"
sup once || true
check_eq "failed_failover_write_keeps_fail_counts: next pass retries the failover" ubuntu-latest cat "${S}/var.value"
check_eq "failed_failover_write_keeps_fail_counts: no start on that pass" 6 runs

echo "-- stale_or_missing_pf_ok_file_starts_no_slot"
reset
/bin/rm -f "${S}/pf.ok"
sup once || true
check_eq "stale_or_missing_pf_ok_file_starts_no_slot: missing starts no slot" 0 runs
check_eq "stale_or_missing_pf_ok_file_starts_no_slot: missing switches to ubuntu" ubuntu-latest cat "${S}/var.value"
reset
touch -t 202001010000 "${S}/pf.ok"
sup once || true
check_eq "stale_or_missing_pf_ok_file_starts_no_slot: stale starts no slot" 0 runs
check_eq "stale_or_missing_pf_ok_file_starts_no_slot: stale switches to ubuntu" ubuntu-latest cat "${S}/var.value"

echo "-- other self-checks"
reset
STUB_LS_FAIL=1 sup once || true
check_eq "apiserver_down_is_selfcheck_failure" ubuntu-latest cat "${S}/var.value"
reset
STUB_IMAGE_MISSING=1 sup once || true
check_eq "missing_image_is_selfcheck_failure" ubuntu-latest cat "${S}/var.value"
check_eq "missing_image_starts_no_slot" 0 runs

echo "-- ls_without_header_is_apiserver_failure"
reset
sup once
printf '101\n102\n' >"${S}/busy"
STUB_LS_EMPTY=1 sup once || true
check_eq "ls_without_header_is_apiserver_failure: variable is ubuntu-latest" ubuntu-latest cat "${S}/var.value"
check "ls_without_header_is_apiserver_failure: logged" grep -q 'no ID header' "${S}/sup.err"
check "ls_without_header_is_apiserver_failure: slot 1 state kept" grep -qE '^name=mimolette-1-' "${S}/state/slot-1"
check "ls_without_header_is_apiserver_failure: slot 2 state kept" grep -qE '^name=mimolette-2-' "${S}/state/slot-2"
check_eq "ls_without_header_is_apiserver_failure: no VM started" 2 runs
check_not "ls_without_header_is_apiserver_failure: no exit markers" test -e "${S}/state/exited-1"

echo "-- apiserver_down_deregisters_idle_runners"
reset
sup once
echo 102 >"${S}/busy"
STUB_LS_FAIL=1 STUB_STOP_FAIL=1 sup once || true
check_eq "apiserver_down_deregisters_idle_runners: variable is ubuntu-latest" ubuntu-latest cat "${S}/var.value"
check "apiserver_down_deregisters_idle_runners: idle runner 101 deleted" grep -qE '^DELETE .*/orgs/nightowlstudiollc/actions/runners/101 ' "${S}/requests.log"
check_not "apiserver_down_deregisters_idle_runners: busy runner 102 kept" grep -qE '^DELETE .*/actions/runners/102 ' "${S}/requests.log"
check "apiserver_down_deregisters_idle_runners: slot 1 VM name kept" grep -qE '^name=mimolette-1-' "${S}/state/slot-1"
check "apiserver_down_deregisters_idle_runners: slot 2 VM name kept" grep -qE '^name=mimolette-2-' "${S}/state/slot-2"
check_eq "apiserver_down_deregisters_idle_runners: no push inside the hour" 0 count . "${S}/ntfy.log"
STUB_LS_FAIL=1 STUB_STOP_FAIL=1 sup once || true
check_eq "apiserver_down_deregisters_idle_runners: second down pass sends no push" 0 count . "${S}/ntfy.log"
check_eq "apiserver_down_deregisters_idle_runners: no VM started while down" 2 runs
stops="$(count '^stop mimolette-1-' "${S}/container.argv")"
sup once || true
check_eq "apiserver_down_deregisters_idle_runners: healthy pass stops the dropped VM" $((stops + 1)) count '^stop mimolette-1-' "${S}/container.argv"
check_not "apiserver_down_deregisters_idle_runners: busy VM left running" grep -qE '^stop mimolette-2-' "${S}/container.argv"
check_eq "apiserver_down_deregisters_idle_runners: slot 1 gets a fresh runner" 3 runs
check "apiserver_down_deregisters_idle_runners: slot 1 has the new runner" grep -qx 'id=103' "${S}/state/slot-1"
check_not "apiserver_down_deregisters_idle_runners: marker cleared" test -e "${S}/state/dropped-1"

echo "-- dropped_marker_cleared_by_any_stop"
reset
sup once
echo 102 >"${S}/busy"
STUB_LS_FAIL=1 STUB_STOP_FAIL=1 sup once || true
check "dropped_marker_cleared_by_any_stop: marker written" test -e "${S}/state/dropped-1"
STUB_LS_FAIL=1 sup once || true
check_not "dropped_marker_cleared_by_any_stop: a good stop clears the marker" test -e "${S}/state/dropped-1"
sup once || true
check "dropped_marker_cleared_by_any_stop: slot 1 restarted" grep -qE '^name=mimolette-1-' "${S}/state/slot-1"
stops="$(count '^stop mimolette-1-' "${S}/container.argv")"
sup once || true
check_eq "dropped_marker_cleared_by_any_stop: new VM in slot 1 is not stopped" "${stops}" count '^stop mimolette-1-' "${S}/container.argv"

echo "-- exit_with_runner_registered_is_not_failed_start"
# 2026-11-12: GitHub still listed each JIT runner 12-23 s after its job finished; DELETE got 204 every time.
reset
for _ in 1 2 3 4 5; do STUB_RUN_EXITS=1 sup once || true; done
check_eq "exit_with_runner_registered_is_not_failed_start: never switches" mimolette cat "${S}/var.value"
check "exit_with_runner_registered_is_not_failed_start: fails stays 0" grep -qx 'fails=0' "${S}/state/slot-1"
check_eq "exit_with_runner_registered_is_not_failed_start: no alert" 0 count . "${S}/ntfy.log"
check "exit_with_runner_registered_is_not_failed_start: runner deleted" grep -qE '^DELETE .*/actions/runners/101 ' "${S}/requests.log"
reset
STUB_RUN_FAIL=1 sup once || true
STUB_RUN_EXITS=1 sup once || true
sup once || true
check "exit_with_runner_registered_is_not_failed_start: a VM exit resets a run-failure count" grep -qx 'fails=0' "${S}/state/slot-1"

echo "-- short_job_runner_gone_is_good_start"
reset
for _ in 1 2 3 4 5; do
  seq 101 120 >"${S}/gone"
  STUB_RUN_EXITS=1 sup once || true
done
check_eq "short_job_runner_gone_is_good_start: fast exits after a job never switch" mimolette cat "${S}/var.value"
check "short_job_runner_gone_is_good_start: fails stays 0" grep -qx 'fails=0' "${S}/state/slot-1"
check_eq "short_job_runner_gone_is_good_start: slots restart every pass" 10 runs

echo "-- unknown_delete_result_keeps_count"
reset
STUB_RUN_EXITS=1 sup once || true
STUB_RUN_EXITS=1 STUB_DELETE_FAIL=1 sup once || true
check "unknown_delete_result_keeps_count: fails unchanged" grep -qx 'fails=0' "${S}/state/slot-1"
check "unknown_delete_result_keeps_count: id kept" grep -qx 'id=101' "${S}/state/slot-1"
check "unknown_delete_result_keeps_count: marker kept" test -f "${S}/state/exited-1"
sup once
check "unknown_delete_result_keeps_count: next pass deletes it" grep -qE '^DELETE .*/actions/runners/101 ' "${S}/requests.log"
check_not "unknown_delete_result_keeps_count: then the marker is gone" test -f "${S}/state/exited-1"

echo "-- pf_stale_stops_all_without_token"
reset
sup once
echo 102 >"${S}/busy"
touch -t 202001010000 "${S}/pf.ok"
STUB_TOKEN_FAIL=1 sup once || true
check "pf_stale_stops_all_without_token: slot 1 stopped" grep -qE '^stop mimolette-1-' "${S}/container.argv"
check "pf_stale_stops_all_without_token: busy slot 2 stopped too" grep -qE '^stop mimolette-2-' "${S}/container.argv"
check_eq "pf_stale_stops_all_without_token: no variable write without a token" mimolette cat "${S}/var.value"
check_eq "pf_stale_stops_all_without_token: no immediate push" 0 count . "${S}/ntfy.log"
check "pf_stale_stops_all_without_token: the self-check cause is named, not the key" grep -qx 'cause=firewall' "${S}/state/incident"
sup once || true
check_eq "pf_stale_stops_all_without_token: retry sets ubuntu-latest" ubuntu-latest cat "${S}/var.value"
check "pf_stale_stops_all_without_token: retry deletes runner 101" grep -qE '^DELETE .*/actions/runners/101 ' "${S}/requests.log"
check "pf_stale_stops_all_without_token: retry deletes runner 102" grep -qE '^DELETE .*/actions/runners/102 ' "${S}/requests.log"
check_eq "pf_stale_stops_all_without_token: no VM started" 2 runs

echo "-- token_failure_pages_after_the_hour"
reset
STUB_TOKEN_FAIL=1 sup once || true
STUB_TOKEN_FAIL=1 sup once || true
check_eq "token_failure_pages_after_the_hour: no push inside the hour" 0 count . "${S}/ntfy.log"
check "token_failure_pages_after_the_hour: cause key" grep -qx 'cause=key' "${S}/state/incident"
check_eq "token_failure_pages_after_the_hour: no VM started" 0 runs
age_incident 3700
STUB_TOKEN_FAIL=1 sup once || true
STUB_TOKEN_FAIL=1 sup once || true
check_eq "token_failure_pages_after_the_hour: one page" 1 count . "${S}/ntfy.log"
check_eq "token_failure_pages_after_the_hour: priority 4" 4 cat "${S}/ntfy.prio"
check "token_failure_pages_after_the_hour: ALERT log line" grep -q 'supervisor: ALERT class=page pool=nos kind=L-KEY$' "${S}/sup.err"
sup once
check_eq "token_failure_pages_after_the_hour: recovers" 2 runs
check_eq "token_failure_pages_after_the_hour: L-OK follows" 2 count . "${S}/ntfy.log"
check_eq "token_failure_pages_after_the_hour: L-OK is quiet" 2 sed -n 2p "${S}/ntfy.prio"
check "token_failure_pages_after_the_hour: L-OK ALERT log line" grep -q 'supervisor: ALERT class=quiet pool=nos kind=L-OK$' "${S}/sup.err"
sup once
check_eq "token_failure_pages_after_the_hour: no further push" 2 count . "${S}/ntfy.log"

echo "-- github_side_jitconfig_errors_are_not_failed_starts"
for code in 503 429; do
  reset
  for _ in 1 2 3 4; do STUB_JIT_CODE="${code}" sup once || true; done
  check_eq "github_side_jitconfig_errors_are_not_failed_starts: ${code} never switches" mimolette cat "${S}/var.value"
  check "github_side_jitconfig_errors_are_not_failed_starts: ${code} keeps fails=0" grep -qx 'fails=0' "${S}/state/slot-1"
done
reset
for _ in 1 2 3; do STUB_JIT_CODE=422 sup once || true; done
check_eq "github_side_jitconfig_errors_are_not_failed_starts: 422 counts and switches" ubuntu-latest cat "${S}/var.value"

echo "-- stop_failure_keeps_slot_state"
reset
sup once
touch -t 202001010000 "${S}/pf.ok"
STUB_STOP_FAIL=1 sup once || true
check "stop_failure_keeps_slot_state: slot 1 name kept" grep -qE '^name=mimolette-1-' "${S}/state/slot-1"
check "stop_failure_keeps_slot_state: slot 2 name kept" grep -qE '^name=mimolette-2-' "${S}/state/slot-2"
check_not "stop_failure_keeps_slot_state: runner not deleted while VM lives" grep -qE '^DELETE .*/actions/runners/101 ' "${S}/requests.log"
touch "${S}/pf.ok"
sup once
check_eq "stop_failure_keeps_slot_state: listed VMs get no second VM" 2 runs

echo "-- unnamed_mimolette_vm_is_stopped"
reset
sup once
echo mimolette-9-1 >>"${S}/running"
sup once
check "unnamed_mimolette_vm_is_stopped: orphan stopped" grep -qx 'stop mimolette-9-1' "${S}/container.argv"
check_not "unnamed_mimolette_vm_is_stopped: buildkit untouched" grep -q 'buildkit' "${S}/container.argv"
check_eq "unnamed_mimolette_vm_is_stopped: no extra VM" 2 runs

echo "-- never_more_than_nos_slots_vms"
reset
sup once
slot1="$(grep -o 'mimolette-1-[0-9]*' "${S}/running")"
grep -vxF -e "${slot1}" "${S}/running" >"${S}/running.tmp"
cat "${S}/running.tmp" >"${S}/running"
echo mimolette-9-1 >>"${S}/running"
STUB_STOP_FAIL=1 sup once || true
check_eq "never_more_than_nos_slots_vms: orphan holds the slot, no start" 2 runs

echo "-- failed_delete_blocks_restart"
reset
sup once
slot1="$(grep -o 'mimolette-1-[0-9]*' "${S}/running")"
grep -vxF -e "${slot1}" "${S}/running" >"${S}/running.tmp"
cat "${S}/running.tmp" >"${S}/running"
STUB_DELETE_FAIL=1 sup once || true
check_eq "failed_delete_blocks_restart: no new VM while runner 101 is registered" 2 runs
check "failed_delete_blocks_restart: id kept for retry" grep -qx 'id=101' "${S}/state/slot-1"
sup once
check_eq "failed_delete_blocks_restart: retry deletes 101" 2 count '^DELETE .*/actions/runners/101 ' "${S}/requests.log"
check_eq "failed_delete_blocks_restart: then slot 1 restarts" 3 runs

echo "-- failed_start_keeps_undeleted_runner"
reset
STUB_RUN_FAIL=1 STUB_DELETE_FAIL=1 sup once || true
check "failed_start_keeps_undeleted_runner: id kept for retry" grep -qx 'id=101' "${S}/state/slot-1"
sup once
check_eq "failed_start_keeps_undeleted_runner: retry deletes 101" 2 count '^DELETE .*/actions/runners/101 ' "${S}/requests.log"
check "failed_start_keeps_undeleted_runner: slot 1 then starts" grep -qE '^name=mimolette-1-' "${S}/state/slot-1"

echo "-- test_alert_sends_one_alert_and_touches_nothing"
reset
sup test-alert
check_eq "test_alert_sends_one_alert_and_touches_nothing: exit 0" 0 echo $?
check_eq "test_alert_sends_one_alert_and_touches_nothing: one alert" 1 count . "${S}/ntfy.log"
check_eq "test_alert_is_quiet: priority 2" 2 cat "${S}/ntfy.prio"
check "test_alert_is_quiet: ALERT log line" grep -q 'supervisor: ALERT class=quiet pool=nos kind=drill$' "${S}/sup.err"
check "test_alert_sends_one_alert_and_touches_nothing: drill text" grep -q 'NOS Linux runners drill: supervisor alert path' "${S}/ntfy.log"
check_not "test_alert_sends_one_alert_and_touches_nothing: no GitHub call" test -s "${S}/requests.log"
check_not "test_alert_sends_one_alert_and_touches_nothing: no container call" test -s "${S}/container.argv"
check_not "test_alert_sends_one_alert_and_touches_nothing: no slot state" test -e "${S}/state"
check_eq "test_alert_sends_one_alert_and_touches_nothing: variable untouched" mimolette cat "${S}/var.value"

echo "-- test_alert_fails_when_ntfy_fails"
reset
STUB_NTFY_FAIL=1 sup test-alert
check_eq "test_alert_fails_when_ntfy_fails: exit 1" 1 echo $?

echo "-- test_alert_reads_topic_from_env_file"
reset
printf 'NTFY_TOPIC=filetopic\n' >"${S}/env"
NTFY_TOPIC='' NOS_ENV_FILE="${S}/env" sup test-alert
check_eq "test_alert_reads_topic_from_env_file: exit 0" 0 echo $?
check "test_alert_reads_topic_from_env_file: URL" grep -q '^https://ntfy.sh/filetopic ' "${S}/ntfy.log"
reset
NTFY_TOPIC='' NOS_ENV_FILE="${S}/missing" sup test-alert
check_eq "test_alert_reads_topic_from_env_file: no topic exits 1" 1 echo $?
check_not "test_alert_reads_topic_from_env_file: no topic sends nothing" test -s "${S}/ntfy.log"

echo "-- never_writes_mimolette"
writes="$(grep -E '^(PATCH|POST) [^ ]*/actions/variables' "${WORK}/all-requests.log")"
check "never_writes_mimolette: variable writes were logged" test -n "${writes}"
check_not "never_writes_mimolette" grep -q mimolette <<<"${writes}"
check_not "never_writes_mimolette: launchctl unused" test -e "${S}/launchctl.argv"

echo "-- config"
img="$(
  unset NOS_IMAGE
  # shellcheck source=SCRIPTDIR/../config.sh
  source "${HERE}/../config.sh"
  echo "${NOS_IMAGE}"
)"
check "image_tag_from_containerfile" grep -qE '^nos-runner:2\.338\.2-[0-9a-f]{12}$' <<<"${img}"

echo "-- test_alert_page_form"
reset
sup test-alert page
check_eq "test_alert_page_form: exit 0" 0 echo $?
check_eq "test_alert_page_form: priority 4" 4 cat "${S}/ntfy.prio"
check "test_alert_page_form: ALERT log line" grep -q 'supervisor: ALERT class=page pool=nos kind=drill-page$' "${S}/sup.err"
check "test_alert_page_form: says it is a test" grep -q 'drill (page)' "${S}/ntfy.log"
check_not "test_alert_page_form: no GitHub call" test -s "${S}/requests.log"

echo "-- variable_write_failure_sends_nothing"
reset
STUB_PATCH_FAIL=1 STUB_DF_AVAIL_KB=$((19 * GB)) sup once || true
check_eq "variable_write_failure_sends_nothing: variable unchanged" mimolette cat "${S}/var.value"
check_eq "variable_write_failure_sends_nothing: no push (X1 removed)" 0 count . "${S}/ntfy.log"
check "variable_write_failure_sends_nothing: ALERT class=none log line" grep -q 'supervisor: ALERT class=none pool=nos kind=variable-write$' "${S}/sup.err"
check_not "variable_write_failure_sends_nothing: no mark file" test -e "${S}/state/variable-write-alerted"
age_incident 3700
STUB_PATCH_FAIL=1 STUB_DF_AVAIL_KB=$((19 * GB)) sup once || true
check_eq "variable_write_failure_sends_nothing: the 1-hour page names the self-check cause" 1 count . "${S}/ntfy.msg"
check "variable_write_failure_sends_nothing: that page is L-DISK" grep -q 'supervisor: ALERT class=page pool=nos kind=L-DISK$' "${S}/sup.err"

echo "-- page_refused_is_retried"
reset
STUB_LS_FAIL=1 sup once || true
age_incident 3700
STUB_NTFY_FAIL=1 STUB_LS_FAIL=1 sup once || true
check_eq "page_refused_is_retried: refused page was tried" 1 count . "${S}/ntfy.log"
check "page_refused_is_retried: refused page leaves paged=0" grep -qx 'paged=0' "${S}/state/incident"
STUB_LS_FAIL=1 sup once || true
check_eq "page_refused_is_retried: accepted page follows" 2 count . "${S}/ntfy.log"
check "page_refused_is_retried: accepted page sets paged=1" grep -qx 'paged=1' "${S}/state/incident"
STUB_LS_FAIL=1 sup once || true
check_eq "page_refused_is_retried: silent after an accepted page" 2 count . "${S}/ntfy.log"

# --- alert rules v2: the 1-hour clock (docs/superpowers/specs/2026-12-01-runner-alert-rules-v2.md)

L_CONTAINER="NOS Linux runners: Apple's container service does not answer, so no runner starts. Jobs move to GitHub-hosted runners. On MIMOLETTE run: container system start"
L_OK="NOS Linux runners: fixed. Runners start again."

echo "-- acceptance_container_down_59_minutes_sends_nothing"
reset
sup once
STUB_LS_FAIL=1 sup once || true
check "acceptance 59 min: incident opened" test -f "${S}/state/incident"
age_incident 3540
STUB_LS_FAIL=1 sup once || true
check_eq "acceptance 59 min: no push while down" 0 count . "${S}/ntfy.log"
sup once
check_eq "acceptance 59 min: no push after it answers again" 0 count . "${S}/ntfy.log"
check_not "acceptance 59 min: the good pass ends the incident" test -e "${S}/state/incident"
check "acceptance 59 min: logged as ended before its page" grep -q 'no page was delivered' "${S}/sup.err"

echo "-- acceptance_container_down_61_minutes_pages_once"
reset
sup once
STUB_LS_FAIL=1 sup once || true
age_incident 3660
STUB_LS_FAIL=1 sup once || true
STUB_LS_FAIL=1 sup once || true
check_eq "acceptance 61 min: exactly one push" 1 count . "${S}/ntfy.log"
check "acceptance 61 min: the L-CONTAINER text" grep -qxF -- "${L_CONTAINER}" "${S}/ntfy.msg"
check_eq "acceptance 61 min: Click link" "${LINK}#10-the-container-service-does-not-answer" cat "${S}/ntfy.click"
check_eq "acceptance 61 min: priority 4" 4 cat "${S}/ntfy.prio"
check "acceptance 61 min: ALERT log line" grep -q 'supervisor: ALERT class=page pool=nos kind=L-CONTAINER$' "${S}/sup.err"
sup once
check_eq "acceptance 61 min: a good pass sends one more push" 2 count . "${S}/ntfy.log"
check_eq "acceptance 61 min: it is L-OK" "${L_OK}" sed -n 2p "${S}/ntfy.msg"
check_eq "acceptance 61 min: L-OK priority 2" 2 sed -n 2p "${S}/ntfy.prio"
check_eq "acceptance 61 min: L-OK has no Click link" none sed -n 2p "${S}/ntfy.click"
sup once
check_eq "acceptance 61 min: nothing more" 2 count . "${S}/ntfy.log"

echo "-- acceptance_restart_keeps_the_clock"
reset
bg_run NOS_INTERVAL=1 STUB_LS_FAIL=1
i=0
while [[ ! -f "${S}/state/incident" && "${i}" -lt 100 ]]; do
  sleep 0.1
  ((i += 1))
done
since0="$(inc_since)"
end_pid HUP
check "acceptance restart: incident opened before the restart" test -n "${since0}"
sleep 1.2
for sig in HUP TERM; do
  passes="$(count '^ls' "${S}/container.argv")"
  bg_run NOS_INTERVAL=1 STUB_LS_FAIL=1
  i=0
  while [[ "$(count '^ls' "${S}/container.argv")" -le "${passes}" && "${i}" -lt 100 ]]; do
    sleep 0.1
    ((i += 1))
  done
  sleep 0.3
  end_pid "${sig}"
  check_eq "acceptance restart (${sig}): the clock kept its start" "${since0}" inc_since
done
check_eq "acceptance restart: one incident opened in all" 1 count 'incident opened' "${S}/sup.err"
check_eq "acceptance restart: no push" 0 count . "${S}/ntfy.log"

echo "-- change_of_cause_keeps_the_clock"
reset
sup once
STUB_LS_FAIL=1 sup once || true
age_incident 3000
since0="$(inc_since)"
STUB_DF_AVAIL_KB=$((19 * GB)) sup once || true
check_eq "change_of_cause_keeps_the_clock: start kept" "${since0}" inc_since
check "change_of_cause_keeps_the_clock: latest cause stored" grep -qx 'cause=disk' "${S}/state/incident"
age_incident 3700
STUB_DF_AVAIL_KB=$((19 * GB)) sup once || true
check_eq "change_of_cause_keeps_the_clock: one page" 1 count . "${S}/ntfy.log"
check "change_of_cause_keeps_the_clock: names the latest cause" grep -q 'supervisor: ALERT class=page pool=nos kind=L-DISK$' "${S}/sup.err"

echo "-- failed_starts_keep_the_clock"
reset
STUB_RUN_FAIL=1 sup once || true
since0="$(inc_since)"
check "failed_starts_keep_the_clock: one failed start opens the incident" test -n "${since0}"
check "failed_starts_keep_the_clock: cause start" grep -qx 'cause=start' "${S}/state/incident"
for _ in 1 2 3 4 5; do STUB_RUN_FAIL=1 sup once || true; done
check_eq "failed_starts_keep_the_clock: the failover reset of fails= does not end it" "${since0}" inc_since
age_incident 3700
STUB_RUN_FAIL=1 sup once || true
check_eq "failed_starts_keep_the_clock: one page" 1 count . "${S}/ntfy.log"
check "failed_starts_keep_the_clock: L-START" grep -q 'supervisor: ALERT class=page pool=nos kind=L-START$' "${S}/sup.err"

echo "-- github_side_error_is_neutral"
reset
STUB_LS_FAIL=1 sup once || true
since0="$(inc_since)"
STUB_JIT_CODE=503 sup once || true
check_eq "github_side_error_is_neutral: the incident stays open" "${since0}" inc_since
sup once
check_not "github_side_error_is_neutral: a good pass ends it" test -e "${S}/state/incident"

echo "-- each cause pages its own text and link"
# page_case CAUSE KIND ANCHOR TEXT SETUP...: open an incident with SETUP, age it past the hour, check the one page.
page_case() {
  local cause="$1" kind="$2" anchor="$3" text="$4"
  shift 4
  reset
  # A VM must run before its address can be wrong; every other cause starts from an empty pool.
  if [[ "${cause}" == network ]]; then sup once; fi
  env "$@" /bin/bash "${SCRIPT}" once 2>>"${S}/sup.err" || true
  age_incident 3700
  env "$@" /bin/bash "${SCRIPT}" once 2>>"${S}/sup.err" || true
  check_eq "page ${kind}: one push" 1 count . "${S}/ntfy.log"
  check "page ${kind}: cause ${cause}" grep -qx "cause=${cause}" "${S}/state/incident"
  check "page ${kind}: text" grep -qxF -- "${text}" "${S}/ntfy.msg"
  check_eq "page ${kind}: Click link" "${LINK}#${anchor}" cat "${S}/ntfy.click"
  check_eq "page ${kind}: priority 4" 4 cat "${S}/ntfy.prio"
  check "page ${kind}: ALERT log line" grep -q "supervisor: ALERT class=page pool=nos kind=${kind}$" "${S}/sup.err"
}
page_case firewall L-FIREWALL 9-logs \
  "NOS Linux runners: the firewall guard that keeps job VMs off the home network is not confirmed, so no runner starts. Jobs move to GitHub-hosted runners. Read the guard log." \
  NOS_PF_OK_FILE="${S}/no-such-pf.ok"
page_case container L-CONTAINER 10-the-container-service-does-not-answer "${L_CONTAINER}" STUB_LS_FAIL=1
page_case network L-NETWORK 11-a-job-vm-is-on-the-wrong-network \
  "NOS Linux runners: a job VM got an address outside the guarded network, so starts are blocked until you clear it. Jobs move to GitHub-hosted runners. Follow the runbook." \
  STUB_VM_IP=10.0.5.2/24
page_case image L-IMAGE 5-updates \
  "NOS Linux runners: the runner image is missing, so no runner starts. Jobs move to GitHub-hosted runners. On MIMOLETTE run: /bin/bash ~/.local/share/dev-env/scripts/nos-runner/install.sh" \
  STUB_IMAGE_MISSING=1
page_case disk L-DISK 12-disk-low \
  "NOS Linux runners: MIMOLETTE's disk is below 20 GB free or did not answer, so no runner starts. Jobs move to GitHub-hosted runners. Free disk space." \
  STUB_DF_AVAIL_KB=$((19 * GB))
page_case key L-KEY 2-store-the-supervisor-key-in-the-keychain \
  "NOS Linux runners: the supervisor cannot sign in to GitHub, so no runner starts. Jobs move to GitHub-hosted runners. Check its key in the Keychain." \
  STUB_TOKEN_FAIL=1
page_case start L-START 9-logs \
  "NOS Linux runners: new runners keep failing to start. Jobs move to GitHub-hosted runners. Read the log: tail -n 100 ~/Library/Logs/nos-runner.log" \
  STUB_RUN_FAIL=1

echo "-- old_or_bad_incident_state_loads_with_defaults"
reset
mkdir -p "${S}/state"
printf 'since=%s\n' "$(($(date +%s) - 3700))" >"${S}/state/incident"
STUB_LS_FAIL=1 sup once || true
check_eq "old state without paged=: pages as not yet paged" 1 count . "${S}/ntfy.log"
reset
mkdir -p "${S}/state"
printf 'since=garbage\npaged=yes\n' >"${S}/state/incident"
STUB_LS_FAIL=1 sup once || true
check_eq "garbled state: starts a new clock, no push" 0 count . "${S}/ntfy.log"
check "garbled state: since rewritten as a number" grep -qE '^since=[0-9]+$' "${S}/state/incident"
reset
mkdir -p "${S}/state"
printf 'since=%s\n' "$(($(date +%s) - 100))" >"${S}/state/incident"
sup once
check_eq "old state, good pass: no L-OK without paged=1" 0 count . "${S}/ntfy.log"
reset
mkdir -p "${S}/state"
: >"${S}/state/token-alerted"
: >"${S}/state/subnet-alerted"
: >"${S}/state/variable-write-alerted"
bg_run
wait_runs 2
end_pid HUP
check_not "run removes the obsolete token-alerted mark" test -e "${S}/state/token-alerted"
check_not "run removes the obsolete subnet-alerted mark" test -e "${S}/state/subnet-alerted"
check_not "run removes the obsolete variable-write-alerted mark" test -e "${S}/state/variable-write-alerted"

# --- Gateway check and ordered rebuild (incident 2026-12-02, drill 2026-12-03).
REQ="${S}/net/rebuild-request"
ACK="${S}/net/macos-ack"
MFAULT="${S}/net/macos-gw-missing"
GL="https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/nos-runner.md#13-the-job-vms-have-no-gateway"
L_GATEWAY="NOS Linux runners: the job VMs have no network gateway on MIMOLETTE, and the automatic rebuild did not fix it. Jobs move to GitHub-hosted runners. Follow the runbook to restart both runners, Linux first."
L_CANARY="NOS Linux: VM network broken, rebuild failed. Jobs on GitHub runners."
req() { sed -n "s/^$1=//p" "${REQ}" 2>/dev/null; }
stops() { count '^stop mimolette-' "${S}/container.argv"; }
holder_stops() { count '^stop nos-net-holder$' "${S}/container.argv"; }
# nogw [ENV=VAL...]: one pass with no Linux gateway on any host interface.
nogw() { env STUB_NO_GW=1 "$@" /bin/bash "${SCRIPT}" once 2>>"${S}/sup.err" || true; }
# ack_released: the macOS supervisor's answer to the current request, beat now.
ack_released() { printf 'req=%s\nstate=released\nbeat=%s\n' "$(req id)" "$(date +%s)" >"${ACK}"; }
# mac_report [AGE]: the macOS supervisor's "my VM runs and my gateway is gone" report, beat AGE seconds ago (default 0).
mac_report() { printf 'state=missing\nvm=mimolette-macos-1\nbeat=%s\n' "$(($(date +%s) - ${1:-0}))" >"${MFAULT}"; }
# drain_req [AT_AGE]: a rebuild request in its drain phase, begun AT_AGE seconds ago (default 0).
drain_req() {
  mkdir -p "${S}/net"
  printf 'id=1700000000\nphase=drain\nat=%s\nbeat=1\n' "$(($(date +%s) - ${1:-0}))" >"${REQ}"
}
# shared OWNER: switch the stubs to the drill's shared-bridge layout; OWNER (linux | macos | none) holds the gateway.
shared() {
  : >"${S}/shared"
  echo "$1" >"${S}/bridge"
}
# first_run_name: the --name of the first container run in the log.
first_run_name() { grep '^run ' "${S}/container.argv" | head -n 1 | sed 's/.*--name \([^ ]*\) .*/\1/'; }

echo "-- holder_started_first_and_never_a_runner"
reset
sup once
check "holder: one holder start" test "$(holder_runs)" -eq 1
check_eq "holder: two runner starts" 2 runs
check "holder: the holder starts before the runners" test "$(first_run_name)" = nos-net-holder
check "holder: its command is sleep, from the runner image" grep -qE \
  '^run -d --rm --name nos-net-holder -c 1 -m 1g --entrypoint /bin/sleep nos-runner:2\.338\.2-[0-9a-f]{12} infinity$' "${S}/container.argv"
check_not "holder: no env file" grep -q -e '--env-file' "${S}/holder.argv"
check_eq "holder: no JIT minted for it" 2 count 'generate-jitconfig' "${S}/requests.log"
check "holder: state file" grep -qE '^started=[0-9]+$' "${S}/state/holder"
check_not "holder: no mount or volume flags" grep -qE -e '( )(-v|--volume|--mount)( |=|$)' "${S}/holder.argv"
sup once
check_eq "holder: a listed holder is not started again" 1 holder_runs
check_eq "holder: still two runner starts" 2 runs

echo "-- holder_never_replaced_by_idle_rule_failover_or_signal"
reset
sup once
age_slot 1
age_slot 2
NOS_IDLE_MAX_S=3600 sup once
NOS_IDLE_MAX_S=3600 sup once
check "holder idle: a runner slot was restarted" test "$(stops)" -ge 1
check "holder idle: the holder was not stopped" test "$(holder_stops)" -eq 0
STUB_DF_AVAIL_KB=$((19 * GB)) sup once || true
check_eq "holder failover: idle slots stopped, holder kept" 0 holder_stops
check "holder failover: still listed" grep -qx nos-net-holder "${S}/running"
reset
bg_run
wait_runs 2
end_pid TERM
check "holder SIGTERM: idle slots stopped" test "$(stops)" -eq 2
check_eq "holder SIGTERM: holder kept" 0 holder_stops
check "holder SIGTERM: logged" grep -q 'holder nos-net-holder left running' "${S}/sup.err"
reset
bg_run
wait_runs 2
end_pid HUP
check_eq "holder SIGHUP: holder kept" 0 holder_stops
sup once
check_eq "holder adopted after a restart: not started again" 1 holder_runs

echo "-- holder_restarted_when_gone"
reset
sup once
# holder_gone: the holder VM exited (it leaves the stub's running list).
holder_gone() {
  grep -vx nos-net-holder "${S}/running" >"${S}/running.tmp" || true
  cat "${S}/running.tmp" >"${S}/running"
}
sed "s/^started=.*/started=$(($(date +%s) - 600))/" "${S}/state/holder" >"${S}/state/holder.new" && cat "${S}/state/holder.new" >"${S}/state/holder"
holder_gone
sup once
check_eq "holder gone: started again" 2 holder_runs
check "holder gone: logged" grep -q 'holder: nos-net-holder is gone (started [0-9]*); starting it again' "${S}/sup.err"
# A holder that exits soon after each start: each exit is a failed try; the runner VMs wait until the limit.
reset
sup once
for _ in 1 2 3; do
  holder_gone
  sup once
done
check_eq "holder exits at once: started again on each pass" 4 holder_runs
check_eq "holder exits at once: each exit counted" 3 count 'exited within 300 s of its start' "${S}/sup.err"
check "holder exits at once: ALERT class=none" grep -q 'ALERT class=none pool=nos kind=holder-exit$' "${S}/sup.err"
check_not "holder exits at once: not the plain gone line" grep -q 'is gone (started' "${S}/sup.err"
check_eq "holder exits at once: one L-HOLDER page at the limit" 1 count 'kind=L-HOLDER' "${S}/sup.err"

echo "-- holder_start_failure_holds_runners_then_pages"
reset
STUB_HOLDER_RUN_FAIL=1 sup once
STUB_HOLDER_RUN_FAIL=1 sup once
check_eq "holder fails: runner VMs wait before the limit" 0 runs
check_eq "holder fails: a try on each pass" 2 count 'holder: container run nos-net-holder failed' "${S}/sup.err"
check "holder fails: ALERT class=none" grep -q 'ALERT class=none pool=nos kind=holder-start$' "${S}/sup.err"
check "holder fails: the wait is logged" grep -q 'no runner VM starts while nos-net-holder is retried (2 of 3' "${S}/sup.err"
check_eq "holder fails: no push before the limit" 0 count . "${S}/ntfy.log"
check_not "holder fails: not a failed pass" test -e "${S}/state/incident"
STUB_HOLDER_RUN_FAIL=1 sup once
check_eq "holder fails 3 times: one page" 1 count . "${S}/ntfy.log"
check "holder fails 3 times: ALERT class=page kind=L-HOLDER" grep -q 'ALERT class=page pool=nos kind=L-HOLDER$' "${S}/sup.err"
check "holder fails 3 times: page text" grep -qx 'NOS Linux: network-keeper VM will not start. Runners started without it.' "${S}/ntfy.msg"
check "holder fails 3 times: link to section 13" grep -q 'nos-runner.md#13-the-job-vms-have-no-gateway$' "${S}/ntfy.click"
check_eq "holder fails 3 times: runner VMs start anyway" 2 runs
STUB_HOLDER_RUN_FAIL=1 sup once
STUB_HOLDER_RUN_FAIL=1 sup once
check_eq "holder still fails: tried on every pass" 5 holder_runs
check_eq "holder still fails: logged up to the limit only" 3 count 'holder: container run nos-net-holder failed' "${S}/sup.err"
check_eq "holder still fails: no second page" 1 count . "${S}/ntfy.log"
sup once
check "holder fails: started once it works" grep -qx nos-net-holder "${S}/running"
check "holder fails: count kept until 300 s up" test -e "${S}/state/holder-tries"
sed "s/^started=.*/started=$(($(date +%s) - 300))/" "${S}/state/holder" >"${S}/state/holder.new" && cat "${S}/state/holder.new" >"${S}/state/holder"
sup once
check_not "holder up 300 s: count cleared" test -e "${S}/state/holder-tries"
check_not "holder up 300 s: page mark cleared" test -e "${S}/state/holder-paged"
holder_gone
sed "s/^started=.*/started=$(($(date +%s) - 600))/" "${S}/state/holder" >"${S}/state/holder.new" && cat "${S}/state/holder.new" >"${S}/state/holder"
for _ in 1 2 3; do STUB_HOLDER_RUN_FAIL=1 sup once; done
check_eq "new failure run: pages again" 2 count . "${S}/ntfy.log"
# An unsent page (no topic) is sent on the next failed try.
reset
for _ in 1 2 3; do STUB_HOLDER_RUN_FAIL=1 NTFY_TOPIC='' sup once; done
check_not "holder page unsent: not marked paged" test -e "${S}/state/holder-paged"
STUB_HOLDER_RUN_FAIL=1 sup once
check_eq "holder page unsent: sent on the next try" 1 count . "${S}/ntfy.log"
# A bad NOS_HOLDER_START_TRIES falls back to 3; 1 pages on the first failure and holds nothing.
reset
for _ in 1 2; do STUB_HOLDER_RUN_FAIL=1 NOS_HOLDER_START_TRIES=x sup once; done
check_eq "bad tries setting: falls back to 3" 0 runs
check "bad tries setting: logged" grep -q "NOS_HOLDER_START_TRIES='x' is not a whole number above 0; using 3" "${S}/sup.err"
reset
STUB_HOLDER_RUN_FAIL=1 NOS_HOLDER_START_TRIES=1 sup once
check_eq "tries 1: page at once" 1 count . "${S}/ntfy.log"
check_eq "tries 1: runner VMs start" 2 runs

echo "-- holder_image_swap: a spare on the new image runs before the old holder stops"
NEW=nos-runner:2.338.2-bbbbbbbbbbbb
NEW2=nos-runner:2.339.0-cccccccccccc
spare_runs() { count '^run .*--name nos-net-holder-2 ' "${S}/container.argv"; }
hstate() { sed -n "s/^$1=//p" "${S}/state/holder"; }
reset
sup once
NOS_IMAGE="${NEW}" sup once
check_eq "swap: spare started on the new image" 1 count "^run .*--name nos-net-holder-2 .*${NEW} infinity" "${S}/container.argv"
check "swap: swap in progress" test -e "${S}/state/holder-swap"
check_eq "swap: old holder not stopped yet" 0 holder_stops
check_eq "swap: two holders run" 2 count '^nos-net-holder' "${S}/running"
NOS_IMAGE="${NEW}" sup once
check "swap: the spare was checked" grep -qx nos-net-holder-2 "${S}/exec.names"
check "swap: the spare is the holder" test "$(hstate name)" = nos-net-holder-2
check_eq "swap: on the new image" "${NEW}" hstate image
check_eq "swap: the old holder stopped" 1 holder_stops
check "swap: the spare started before the old holder stopped" test "$(grep -n -- '--name nos-net-holder-2 ' "${S}/order.log" | head -n 1 | cut -d: -f1)" -lt "$(grep -nx 'container stop nos-net-holder' "${S}/order.log" | head -n 1 | cut -d: -f1)"
check_not "swap: done" test -e "${S}/state/holder-swap"
check_eq "swap: runner VMs untouched" 0 stops
NOS_IMAGE="${NEW}" sup once
check "swap: stable afterward" test "$(spare_runs)" -eq 1
check_eq "swap: no further stop" 1 holder_stops
NOS_IMAGE="${NEW2}" sup once
NOS_IMAGE="${NEW2}" sup once
check_eq "swap back: the first name is the holder again" nos-net-holder hstate name
check_eq "swap back: on the newer image" "${NEW2}" hstate image
check_eq "swap back: the -2 holder stopped" 1 count '^stop nos-net-holder-2$' "${S}/container.argv"
check_eq "swap: no page" 0 count . "${S}/ntfy.log"

echo "-- holder_image_swap_failure_keeps_the_old_holder"
reset
sup once
NOS_IMAGE="${NEW}" sup once
STUB_CANARY_SPARE="canary gw=fail dns=fail gh=fail" NOS_IMAGE="${NEW}" sup once
check_eq "swap fails: the spare stopped" 1 count '^stop nos-net-holder-2$' "${S}/container.argv"
check_eq "swap fails: the old holder kept" 0 holder_stops
check "swap fails: the old holder still listed" grep -qx nos-net-holder "${S}/running"
check_not "swap fails: the old holder keeps its name" grep -qx 'name=nos-net-holder-2' "${S}/state/holder"
check "swap fails: logged" grep -q 'spare nos-net-holder-2 on .* failed its check (fault' "${S}/sup.err"
check_not "swap fails: not a canary fault of the holder" test -e "${S}/state/canary-miss"
check_eq "swap fails: no page" 0 count . "${S}/ntfy.log"
NOS_IMAGE="${NEW}" sup once
check_eq "swap fails: no new try before the retry time" 1 spare_runs
NOS_IMAGE="${NEW}" NOS_HOLDER_SWAP_RETRY_S=0 sup once
check_eq "swap fails: tried again at the next check" 2 spare_runs
reset
sup once
STUB_SPARE_RUN_FAIL=1 NOS_IMAGE="${NEW}" sup once
check "spare does not start: logged" grep -q 'spare nos-net-holder-2 on .* did not start (rc 1); nos-net-holder kept' "${S}/sup.err"
check "spare does not start: old holder still listed" grep -qx nos-net-holder "${S}/running"
check_not "spare does not start: no swap in progress" test -e "${S}/state/holder-swap"

echo "-- holder_image_swap_cut_short: each crash point leaves a state the next pass settles"
# The old holder exits during the overlap: the spare becomes the holder, and no new holder starts.
reset
sup once
NOS_IMAGE="${NEW}" sup once
holder_gone
NOS_IMAGE="${NEW}" sup once
check_eq "old gone: the spare is the holder" nos-net-holder-2 hstate name
check_eq "old gone: no holder start" 1 holder_runs
check_not "old gone: swap file cleared" test -e "${S}/state/holder-swap"
# Crash after the spare was named the holder, before the old one stopped: the next pass stops the old one.
reset
sup once
NOS_IMAGE="${NEW}" sup once
printf 'started=%s\nimage=%s\nname=nos-net-holder-2\n' "$(date +%s)" "${NEW}" >"${S}/state/holder"
NOS_IMAGE="${NEW}" sup once
check_eq "named, not stopped: the old holder stopped" 1 holder_stops
check "named, not stopped: the spare runs" grep -qx nos-net-holder-2 "${S}/running"
check_not "named, not stopped: swap file cleared" test -e "${S}/state/holder-swap"
# The spare is gone with the swap file left: the swap is dropped and the old holder stays.
reset
sup once
NOS_IMAGE="${NEW}" sup once
grep -vx nos-net-holder-2 "${S}/running" >"${S}/running.tmp" || true
cat "${S}/running.tmp" >"${S}/running"
sup once
check "spare gone: logged" grep -q 'spare nos-net-holder-2 is gone; image swap dropped, nos-net-holder kept' "${S}/sup.err"
check "spare gone: old holder kept" grep -qx nos-net-holder "${S}/running"
check_eq "spare gone: nothing stopped" 0 holder_stops
# Two holders and no swap file (state lost): the one the state does not name stops.
reset
sup once
echo nos-net-holder-2 >>"${S}/running"
sup once
check_eq "two holders, no swap: the unnamed one stopped" 1 count '^stop nos-net-holder-2$' "${S}/container.argv"
check_eq "two holders, no swap: the named one kept" 0 holder_stops
# A fault during the overlap: no swap step, both run; the rebuild stops both and drops the swap.
reset
sup once
NOS_IMAGE="${NEW}" sup once
NOS_IMAGE="${NEW}" nogw
check "fault in overlap: swap kept" test -e "${S}/state/holder-swap"
check_eq "fault in overlap: neither holder stopped" 0 count '^stop nos-net-holder' "${S}/container.argv"
check_not "fault in overlap: the spare not checked" grep -qx nos-net-holder-2 "${S}/exec.names"
NOS_IMAGE="${NEW}" nogw
NOS_IMAGE="${NEW}" nogw
check_eq "fault in overlap: rebuild ordered" drain req phase
check_eq "fault in overlap: both holders stopped" 2 count '^stop nos-net-holder' "${S}/container.argv"
check_not "fault in overlap: swap dropped" test -e "${S}/state/holder-swap"

echo "-- holder_switch_off"
reset
sup once
NOS_HOLDER=0 sup once
check_eq "holder off: a listed holder is stopped" 1 holder_stops
NOS_HOLDER=0 sup once
check_eq "holder off: not started again" 1 holder_runs
reset
NOS_HOLDER=0 sup once
check_eq "holder off from the start: never started" 0 holder_runs

echo "-- holder_stopped_by_the_lan_guard"
reset
sup once
NOS_PF_OK_FILE="${S}/no-such-pf.ok" sup once || true
check_eq "pf stale: holder stopped with the slots" 1 holder_stops
NOS_PF_OK_FILE="${S}/no-such-pf.ok" sup once || true
check_eq "pf stale: holder not started while it lasts" 1 holder_runs
sup once
check_eq "pf back: holder started again" 2 holder_runs
# With no holder listed, a stop keeps the holder state (its start time spots an early exit).
holder_gone
NOS_PF_OK_FILE="${S}/no-such-pf.ok" sup once || true
check "pf stale, holder already gone: state kept" grep -q '^started=' "${S}/state/holder"
reset
NOS_SLOTS=0 sup once
STUB_VM_IP=10.0.5.2/24 NOS_SLOTS=0 sup once || true
check "holder off the subnet: is a network fault" grep -q 'VM nos-net-holder 10.0.5.2/24 is outside 192.168.64.0/24' "${S}/sup.err"
check_eq "holder off the subnet: stopped" 1 holder_stops
# A spare holder (the other name, during an image move) is checked too.
reset
mkdir -p "${S}"
echo nos-net-holder-2 >"${S}/running"
STUB_VM_IP=10.0.5.2/24 NOS_SLOTS=0 sup once || true
check "spare holder off the subnet: is a network fault" grep -q 'VM nos-net-holder-2 10.0.5.2/24 is outside 192.168.64.0/24' "${S}/sup.err"

echo "-- gateway_missing_detected: VMs listed and no gateway on NOS_GW_MISS_PASSES fault passes -> rebuild request"
reset
mkdir -p "${S}/state"
# An attempt older than the 24-hour window does not count.
echo "$(($(date +%s) - 90000))" >"${S}/state/gw-attempts"
sup once
check_eq "detect: two slots up" 2 runs
nogw
nogw
check_not "detect: no request after two passes" test -e "${REQ}"
check_eq "detect: two fault passes recorded" 2 count . "${S}/state/gw-miss"
check_eq "detect: nothing stopped yet" 0 stops
nogw
check "detect: request written on the third pass" test -e "${REQ}"
check_eq "detect: phase drain" drain req phase
check "detect: beat written" grep -qE '^beat=[0-9]{10,}$' "${REQ}"
check_eq "detect: both Linux VMs stopped" 2 stops
check_eq "detect: the holder stopped too" 1 holder_stops
check_eq "detect: one attempt in the window" 1 count "^$(req id)\$" "${S}/state/gw-attempts"
check "detect: logged" grep -q 'ordered rebuild [0-9]* (try 1 of 2): stopping the Linux VMs and the holder' "${S}/sup.err"
check "detect: decoy 192.168.64.10 did not count as the gateway" \
  grep -q 'gateway 192.168.64.1 is on no host interface while Linux VMs run (fault pass 3 of 3 in 900 s)' "${S}/sup.err"
check "detect: a failed pass with cause gw-repair" grep -qx 'cause=gw-repair' "${S}/state/incident"
check_eq "detect: no push" 0 count . "${S}/ntfy.log"
check_eq "detect: NOS_RUNNER untouched" mimolette cat "${S}/var.value"

echo "-- ordered_rebuild: waits for proof the macOS VM is gone, then the holder, then the runners, then the request ends"
nogw STUB_PEER_GW=1
check_eq "order: still drain while the macOS runner has not answered" drain req phase
check_eq "order: no Linux start while waiting" 2 runs
check "order: runners deleted during drain" grep -qE '^DELETE .*/actions/runners/102 ' "${S}/requests.log"
check "order: wait logged" grep -q 'waiting for the macOS runner to end its VM and answer released' "${S}/sup.err"
nogw STUB_PEER_GW=1
check_eq "order: still no Linux start on the next pass" 2 runs
ack_released
: >"${S}/container.argv"
nogw STUB_PEER_GW=1
check_eq "order: phase start after the answer and no tart run process" start req phase
check_eq "order: the holder starts first" nos-net-holder first_run_name
check_eq "order: then the two runners, in that pass" 2 runs
check "order: pgrep looked for tart run" grep -qF -- '-lf (^|/)tart run( |$)' "${S}/pgrep.argv"
check "order: logged" grep -q 'the macOS runner answered released and no tart run process is left; starting the Linux VMs first' "${S}/sup.err"
nogw STUB_PEER_GW=1
check "order: request kept while the gateway is not back" test -e "${REQ}"
sup once
check_not "order: request removed once the gateway is back" test -e "${REQ}"
check "order: logged" grep -q 'gateway 192.168.64.1 is back; the macOS runner may start again' "${S}/sup.err"
check_not "order: incident ended" test -e "${S}/state/incident"
check_eq "order: no push for a repaired fault" 0 count . "${S}/ntfy.log"
check_eq "order: no extra starts" 2 runs
check_eq "order: one holder start" 1 holder_runs

echo "-- defect_1_gateway_gone_is_not_released: 192.168.65.1 absent while a tart run process lives (drill 12:14:58)"
# Live: the Linux stop removed the shared bridge, so 192.168.65.1 was on no interface; the old code read "released".

# The macOS VM (PID 21862) ran on with no gateway.
reset
sup once
: >"${S}/container.argv"
drain_req
STUB_PGREP=0 nogw
check_eq "defect 1: no answer, macOS gateway gone, tart run alive: still drain" drain req phase
check_eq "defect 1: no Linux start" 0 runs
check_eq "defect 1: no holder start" 0 holder_runs
check_eq "defect 1: holder stopped for the rebuild" 1 holder_stops
check_not "defect 1: the old inference is gone" grep -q 'no host interface holds the macOS gateway' "${S}/sup.err"
STUB_PGREP=1 nogw
check_eq "defect 1: no answer and no tart run process: still drain (an answer is required)" drain req phase
ack_released
STUB_PGREP=0 nogw
check_eq "defect 1: answer, but a tart run process lives: still drain" drain req phase
check "defect 1: logged" grep -q 'but a tart run process is still alive; waiting' "${S}/sup.err"
STUB_PGREP=3 nogw
check_eq "defect 1: pgrep error: still drain" drain req phase
check "defect 1: pgrep error logged" grep -q 'pgrep failed (exit 3)' "${S}/sup.err"
STUB_PGREP=1 nogw
check_eq "defect 1: answer and no tart run process: start" start req phase
reset
drain_req
printf 'req=1700000000\nstate=released\nbeat=%s\n' "$(($(date +%s) - 600))" >"${ACK}"
nogw STUB_PEER_GW=1
check_eq "old answer: an answer older than 120 s does not count" drain req phase
printf 'req=1699999999\nstate=released\nbeat=%s\n' "$(date +%s)" >"${ACK}"
nogw
check_eq "other request: an answer to another request does not count" drain req phase
printf 'req=1700000000\nstate=capped\nbeat=%s\n' "$(date +%s)" >"${ACK}"
nogw
check_eq "capped: a withdrawn answer does not count" drain req phase
printf 'req=\nstate=stopped\nbeat=%s\n' "$(($(date +%s) - 5000))" >"${ACK}"
nogw
check_eq "stopped: the macOS supervisor exited after its VM: start" start req phase
check "stopped: logged" grep -q 'the macOS supervisor answered stopped and no tart run process is left' "${S}/sup.err"
reset
drain_req
nogw NOS_PEER_GW=''
check_eq "no macOS runner configured: start" start req phase

echo "-- silent_macos_supervisor: no answer in 120 s and only the runner's VM -> stop it once, then rebuild"
MACVM="21862 /opt/homebrew/bin/tart run --no-graphics mimolette-macos-1700000000"
FOREIGNVM="31337 /opt/homebrew/bin/tart run my-dev-vm"
reset
drain_req 60
echo "${MACVM}" >"${S}/tart-procs"
nogw
check_eq "silent: under 120 s, still drain" drain req phase
check_not "silent: under 120 s, nothing stopped" test -e "${S}/tart.argv"
drain_req 130
: >"${S}/container.argv"
nogw
check_eq "silent: the runner VM stopped by name" "stop mimolette-macos-1700000000" cat "${S}/tart.argv"
check "silent: the stop logged" grep -q 'gave no answer in 120 s; stopping the macOS runner VM mimolette-macos-1700000000 (a job on it is lost)' "${S}/sup.err"
check_eq "silent: then phase start" start req phase
check_eq "silent: the holder starts first" nos-net-holder first_run_name
check "silent: why logged" grep -q 'this supervisor stopped the macOS runner VM (mimolette-macos-1700000000), and no tart run process is left' "${S}/sup.err"
# A VM that does not go away, or comes back: never stopped twice for one request.
reset
drain_req 130
echo "${MACVM}" >"${S}/tart-procs"
STUB_TART_STOP_FAIL=1 nogw
check_eq "silent, VM stays: still drain" drain req phase
check "silent, VM stays: wait logged" grep -q 'but a tart run process is still alive (pgrep exit 0); waiting' "${S}/sup.err"
STUB_TART_STOP_FAIL=1 nogw
STUB_TART_STOP_FAIL=1 nogw
check_eq "silent, VM stays: one stop per request" 1 count . "${S}/tart.argv"
check "silent, VM stays: the second wait logged" grep -q 'runs again after this supervisor stopped it once for this request' "${S}/sup.err"
check_eq "silent, VM stays: no Linux start" 0 holder_runs
# No answer and no tart run at all: an old or stopped macOS supervisor does not hold the rebuild (either install order).
reset
drain_req 130
nogw
check_eq "no answer, no VM: start" start req phase
check "no answer, no VM: logged" grep -q 'gave no answer in 120 s and no tart run process is left (it is down or runs older code)' "${S}/sup.err"
check_not "no answer, no VM: nothing stopped" test -e "${S}/tart.argv"
# An answer with a runner VM still alive is the old wait: nothing is stopped.
reset
drain_req 600
echo "${MACVM}" >"${S}/tart-procs"
ack_released
nogw
check_eq "answered, VM alive: still drain" drain req phase
check_not "answered, VM alive: nothing stopped" test -e "${S}/tart.argv"
# pgrep found something but printed no line: a plain wait, no stop, no page.
reset
drain_req 130
printf ' \n' >"${S}/tart-procs"
nogw
check_eq "unreadable pgrep: still drain" drain req phase
check_not "unreadable pgrep: nothing stopped" test -e "${S}/tart.argv"
check_eq "unreadable pgrep: no page" 0 count . "${S}/ntfy.log"
check "unreadable pgrep: logged" grep -q 'pgrep found a tart run process but printed no usable line' "${S}/sup.err"
# The same wait 10 minutes after the drain began: jobs move and one L-STUCK page goes out per request.
reset
sup once
drain_req 600
printf ' \n' >"${S}/tart-procs"
nogw
nogw
check_eq "stuck drain: still drain" drain req phase
check_not "stuck drain: nothing stopped" test -e "${S}/tart.argv"
check_eq "stuck drain: jobs moved to GitHub-hosted runners" ubuntu-latest cat "${S}/var.value"
check_eq "stuck drain: one page over two passes" 1 count . "${S}/ntfy.log"
check "stuck drain: L-STUCK text" grep -qx 'NOS Linux: rebuild stuck over 10 min. Jobs on GitHub runners.' "${S}/ntfy.msg"
check_eq "stuck drain: link" "${GL}" cat "${S}/ntfy.click"
check "stuck drain: ALERT log line" grep -q 'supervisor: ALERT class=page pool=nos kind=L-STUCK$' "${S}/sup.err"
NOS_GW_DRAIN_PAGE_S=10m nogw
check "bad NOS_GW_DRAIN_PAGE_S: logged" grep -q "NOS_GW_DRAIN_PAGE_S='10m' is not a whole number above 0; using 600" "${S}/sup.err"
# The guard cannot be written: no stop.
reset
drain_req 130
echo "${MACVM}" >"${S}/tart-procs"
mkdir -p "${S}/state/gw-mac-stopped"
nogw
check_not "unwritable guard: nothing stopped" test -e "${S}/tart.argv"
check "unwritable guard: logged" grep -q 'gw-mac-stopped, so the macOS runner VM is not stopped' "${S}/sup.err"
NOS_PEER_ANSWER_S=x nogw
check "bad NOS_PEER_ANSWER_S: logged" grep -q "NOS_PEER_ANSWER_S='x' is not a whole number above 0; using 120" "${S}/sup.err"

echo "-- foreign_tart_vm: blocks the rebuild, is never stopped, one L-FOREIGN page per request"
reset
sup once
# 300 s old: past the 120 s answer wait, under the 600 s L-STUCK limit (the first pass still stops the Linux VMs).
drain_req 300
printf '%s\n%s\n' "${FOREIGNVM}" "${MACVM}" >"${S}/tart-procs"
nogw
nogw
check_eq "foreign: still drain" drain req phase
check_not "foreign: no VM stopped, not even the runner's" test -e "${S}/tart.argv"
check "foreign: wait logged" grep -q "another macOS VM is running (/opt/homebrew/bin/tart run my-dev-vm); it is not the runner's" "${S}/sup.err"
check_eq "foreign: jobs moved to GitHub-hosted runners" ubuntu-latest cat "${S}/var.value"
check_eq "foreign: one page over two passes" 1 count . "${S}/ntfy.log"
check "foreign: L-FOREIGN text (approved)" grep -qx 'NOS Linux: rebuild blocked by another macOS VM. Jobs on GitHub runners.' "${S}/ntfy.msg"
check_eq "foreign: link" "${GL}" cat "${S}/ntfy.click"
check "foreign: ALERT log line" grep -q 'supervisor: ALERT class=page pool=nos kind=L-FOREIGN$' "${S}/sup.err"
echo "${MACVM}" >"${S}/tart-procs"
ack_released
nogw
check_eq "foreign gone: still waits for the runner VM the macOS side answered for" drain req phase
: >"${S}/tart-procs"
nogw
check_eq "foreign gone: the rebuild goes on by itself" start req phase
check_eq "foreign gone: still one page" 1 count . "${S}/ntfy.log"
# A new request is a new fault: it may page again.
printf 'id=1700000500\nphase=drain\nat=%s\nbeat=1\n' "$(($(date +%s) - 300))" >"${REQ}"
echo "${FOREIGNVM}" >"${S}/tart-procs"
# The first pass stops the Linux VMs of the last start; the second reaches the macOS check.
nogw
nogw
check_eq "foreign, new request: a second page" 2 count . "${S}/ntfy.log"
# A foreign VM that blocked an old request and then ends: the L-STUCK clock starts at its end, so no second page yet.
reset
drain_req 3600
echo "${FOREIGNVM}" >"${S}/tart-procs"
nogw
check_eq "foreign then other wait: L-FOREIGN only" 1 count . "${S}/ntfy.log"
printf ' \n' >"${S}/tart-procs"
nogw
check_eq "foreign then other wait: no L-STUCK at once" 1 count . "${S}/ntfy.log"
echo "$(($(date +%s) - 700))" >"${S}/state/gw-foreign-seen"
nogw
check_eq "foreign then other wait: L-STUCK 10 min after the foreign VM ended" 2 count . "${S}/ntfy.log"
check "foreign then other wait: L-STUCK text" grep -qx 'NOS Linux: rebuild stuck over 10 min. Jobs on GitHub runners.' "${S}/ntfy.msg"

echo "-- ordered_rebuild_waits_for_deregistration: a runner GitHub will not delete blocks the start"
reset
sup once
nogw NOS_GW_MISS_PASSES=1
ack_released
nogw STUB_DELETE_BUSY=1
check_eq "422: still drain" drain req phase
check "422: logged" grep -q "waiting until slot 1's runner is deleted at GitHub" "${S}/sup.err"
check_eq "422: no start" 2 runs
ack_released
nogw
check_eq "422: deleted, answer and no tart run: start" start req phase

echo "-- ordered_rebuild_timeouts: a drain or a start past its limit ends the try and frees the macOS runner"
reset
drain_req 100
nogw STUB_PEER_GW=1 NOS_GW_DRAIN_MAX_S=50
check_not "drain limit: request removed" test -e "${REQ}"
check "drain limit: logged" grep -q 'no proof within 50 s that the macOS VM is gone; this try failed' "${S}/sup.err"
check_eq "drain limit: the holder starts again" 1 holder_runs
reset
mkdir -p "${S}/net"
printf 'id=1700000000\nphase=start\nat=%s\nbeat=1\n' "$(($(date +%s) - 100))" >"${REQ}"
nogw NOS_GW_UP_S=50
check_not "up limit: request removed" test -e "${REQ}"
check "up limit: logged" grep -q 'not back 50 s after the Linux start; this try failed' "${S}/sup.err"
reset
mkdir -p "${S}/net"
printf 'garbage\n' >"${REQ}"
sup once
check_not "garbled request: removed" test -e "${REQ}"

echo "-- defect_3_vm_start_between_passes: the second half of the drill (11:55:54 to 11:57:05)"
# Shared bridge held by Linux. The macOS VM is deleted at its idle limit: the bridge goes, 192.168.64.1 with it.
reset
shared linux
sup once
age_slot 1
echo none >"${S}/bridge"
NOS_IDLE_MAX_S=3600 sup once || true
NOS_IDLE_MAX_S=3600 sup once || true
check_eq "defect 3: two fault passes" 2 count . "${S}/state/gw-miss"
check_eq "defect 3: the hourly idle restart did not run while the fault is counted" 0 stops
check_eq "defect 3: no Linux VM started while counting" 2 runs
check "defect 3: freeze logged" grep -q 'no Linux VM starts or restarts while the gateway fault is being counted' "${S}/sup.err"
check_eq "defect 3: the bridge stayed gone" none cat "${S}/bridge"
NOS_IDLE_MAX_S=3600 sup once || true
check "defect 3: rebuild requested on the third fault pass" test -e "${REQ}"
check_eq "defect 3: phase drain" drain req phase
# A VM start elsewhere brings 192.168.64.1 back between fault passes: the count is not reset.
reset
shared none
sup once
echo none >"${S}/bridge"
sup once || true
check_eq "between: one fault pass" 1 count . "${S}/state/gw-miss"
echo linux >"${S}/bridge"
sup once
check_eq "between: a clean pass keeps the count" 1 count . "${S}/state/gw-miss"
echo none >"${S}/bridge"
sup once || true
sup once || true
check "between: rebuild on the third fault pass in the window" test -e "${REQ}"
# A fault pass older than the window does not count.
reset
shared none
sup once
echo none >"${S}/bridge"
mkdir -p "${S}/state"
printf '%s\n%s\n' "$(($(date +%s) - 1000))" "$(($(date +%s) - 950))" >"${S}/state/gw-miss"
sup once || true
check_not "window: two old fault passes and one new: no rebuild" test -e "${REQ}"
check_eq "window: old lines dropped" 1 count . "${S}/state/gw-miss"
# A bad window is logged and replaced; a window too short for the pass interval is widened (2 x 3 x 60 s here).
reset
shared none
sup once
echo none >"${S}/bridge"
NOS_GW_MISS_WINDOW_S=abc sup once || true
check "window: a bad value is logged" grep -q "NOS_GW_MISS_WINDOW_S='abc' is not whole seconds; using 900" "${S}/sup.err"
NOS_GW_MISS_WINDOW_S=0900 sup once || true
check "window: a zero-padded value is logged, not read as octal" grep -q "NOS_GW_MISS_WINDOW_S='0900' is not whole seconds" "${S}/sup.err"
echo "$(($(date +%s) - 200))" >"${S}/state/gw-miss"
NOS_GW_MISS_WINDOW_S=10 sup once || true
check_eq "window: widened to 360 s, so a pass 200 s old still counts" 2 count . "${S}/state/gw-miss"
check "window: widening logged" grep -q 'NOS_GW_MISS_WINDOW_S=10 is shorter than 2 x 3 passes x 60 s; using 360' "${S}/sup.err"

echo "-- macos_side_detection: the macOS runner's fault report counts toward the same rebuild"
# Linux holds the bridge; the macOS VM runs with no gateway (drill 10:55:30) and reports it.
reset
shared linux
sup once
mac_report 30
sup once || true
check_eq "macOS report: one fault pass" 1 count . "${S}/state/gw-miss"
check "macOS report: logged" grep -q 'the macOS runner reports its gateway 192.168.65.1 on no host interface while its VM runs (fault pass 1 of 3' "${S}/sup.err"
check "macOS report: a failed pass with cause gw-repair" grep -qx 'cause=gw-repair' "${S}/state/incident"
: >"${S}/container.argv"
age_slot 1
NOS_IDLE_MAX_S=3600 sup once || true
check_eq "macOS report: the same report counts once" 1 count . "${S}/state/gw-miss"
check "macOS report: the beat counted is on disk" test -s "${S}/state/gw-peer-seen"
check_eq "macOS report: still a fault while fresh: no idle restart" 0 stops
check_eq "macOS report: still a fault while fresh: no start" 0 runs
check "macOS report: still a failed pass" grep -qx 'cause=gw-repair' "${S}/state/incident"
mac_report 20
sup once || true
mac_report 10
sup once || true
check "macOS report: rebuild on the third report" test -e "${REQ}"
check_eq "macOS report: Linux VMs and holder stopped" 2 stops
check_eq "macOS report: holder stopped" 1 holder_stops
# After the give-up, a fresh report keeps the give-up between new reports (no flapping of NOS_RUNNER).
reset
shared linux
sup once
mkdir -p "${S}/state"
: >"${S}/state/gw-gave-up"
mac_report 30
sup once || true
sup once || true
check "macOS report after give-up: still given up on the same report" test -e "${S}/state/gw-gave-up"
check_eq "macOS report after give-up: jobs on GitHub-hosted runners" ubuntu-latest cat "${S}/var.value"
check_not "macOS report after give-up: not cleared" grep -q 'rebuild give-up cleared' "${S}/sup.err"
/bin/rm -f "${MFAULT}"
sup once
check_not "macOS report gone: give-up cleared" test -e "${S}/state/gw-gave-up"
reset
sup once
mac_report 300
sup once
check_not "macOS report: an old report is ignored" test -e "${S}/state/gw-miss"
mac_report
NOS_PEER_GW='' sup once
check_not "macOS report: ignored with no macOS runner set" test -e "${S}/state/gw-miss"
# The seen file cannot be written (a directory in its place): the report is not counted, so it cannot count every pass.
reset
shared linux
sup once
mkdir -p "${S}/state/gw-peer-seen"
mac_report 30
sup once || true
sup once || true
check_not "seen file unwritable: no fault pass counted" test -e "${S}/state/gw-miss"
check "seen file unwritable: logged" grep -q 'gw-peer-seen; report not counted' "${S}/sup.err"

echo "-- no_false_detection: GitHub down, ifconfig failing, or no VM listed -> no rebuild"
reset
sup once
for _ in 1 2 3 4; do STUB_RUNNER_GET_FAIL=1 STUB_JIT_CODE=503 sup once || true; done
check_not "outage: gateway present, GitHub failing: no request" test -e "${REQ}"
check_not "outage: no miss counted" test -e "${S}/state/gw-miss"
for _ in 1 2 3 4; do STUB_IFCONFIG_FAIL=1 sup once || true; done
check_not "ifconfig fails: no request" test -e "${REQ}"
check "ifconfig fails: logged" grep -q 'ifconfig failed; gateway check skipped this pass' "${S}/sup.err"
reset
for _ in 1 2 3 4; do nogw STUB_RUN_EXITS=1 NOS_HOLDER=0; done
check_not "no VM listed: no request" test -e "${REQ}"
check_not "no VM listed: no miss counted" test -e "${S}/state/gw-miss"
reset
for _ in 1 2 3 4; do nogw NOS_GW=''; done
check_not "NOS_GW empty: check off" test -e "${REQ}"
check_not "NOS_GW empty: no ifconfig call" test -e "${S}/ifconfig.argv"
check_eq "NOS_GW empty: the holder still runs" 1 holder_runs

echo "-- beat_without_token_or_checks: the request's beat is renewed even when the token or a self-check fails"
reset
drain_req
STUB_TOKEN_FAIL=1 sup once || true
check "no token: beat renewed" test "$(req beat)" -gt 1
check_eq "no token: phase kept" drain req phase
drain_req
STUB_LS_FAIL=1 sup once || true
check "container down: beat renewed" test "$(req beat)" -gt 1
drain_req
NOS_GW='' sup once || true
check_not "check off: an old request is removed, not renewed" test -e "${REQ}"
check "check off: logged" grep -q 'gateway check is off (NOS_GW is empty); removing the old rebuild request' "${S}/sup.err"

echo "-- rebuild_never_pages_while_it_can_help"
reset
drain_req
nogw STUB_PEER_GW=1
age_incident 3700
nogw STUB_PEER_GW=1
check_eq "no page during a rebuild past the hour" 0 count . "${S}/ntfy.log"

echo "-- attempt_limit_and_single_page: NOS_GW_REPAIR_MAX rebuilds in the window -> give up, one L-GATEWAY page"
reset
mkdir -p "${S}/state"
t_now="$(date +%s)"
printf '%s\n%s\n' "$((t_now - 7200))" "$((t_now - 3600))" >"${S}/state/gw-attempts"
sup once
nogw
nogw
nogw
check_not "limit: no request" test -e "${REQ}"
check "limit: give-up marker" test -e "${S}/state/gw-gave-up"
check "limit: logged" grep -q 'gateway fault still there after 2 ordered rebuilds in 86400 s; giving up until it is gone' "${S}/sup.err"
check "limit: cause gateway" grep -qx 'cause=gateway' "${S}/state/incident"
check_eq "limit: jobs moved to GitHub-hosted runners" ubuntu-latest cat "${S}/var.value"
check_eq "limit: no page inside the hour" 0 count . "${S}/ntfy.log"
check "limit: Linux VMs left running" test "$(stops)" -eq 0
check_eq "limit: holder left running" 0 holder_stops
age_incident 3700
nogw
check_eq "limit: one page after the hour" 1 count . "${S}/ntfy.log"
check "limit: L-GATEWAY text" grep -qxF -- "${L_GATEWAY}" "${S}/ntfy.msg"
check_eq "limit: L-GATEWAY link" "${GL}" cat "${S}/ntfy.click"
check_eq "limit: priority 4" 4 cat "${S}/ntfy.prio"
check "limit: ALERT log line" grep -q 'supervisor: ALERT class=page pool=nos kind=L-GATEWAY$' "${S}/sup.err"
nogw
before="$(runs)"
# Slot 1's VM exits; after the give-up its slot is still started again.
grep -v '^mimolette-1-' "${S}/running" >"${S}/running.tmp" || true
cat "${S}/running.tmp" >"${S}/running"
nogw
check "limit: VMs still started after giving up, so a returning gateway is seen" test "$(runs)" -gt "${before}"
check_eq "limit: still one page" 1 count . "${S}/ntfy.log"
check_not "limit: no rebuild after giving up" test -e "${REQ}"
sup once
check_not "limit: give-up cleared when the gateway is back" test -e "${S}/state/gw-gave-up"
check_eq "limit: then L-OK" 2 count . "${S}/ntfy.log"
check "limit: L-OK text" grep -qxF 'NOS Linux runners: fixed. Runners start again.' "${S}/ntfy.msg"

echo "-- stop_removes_the_rebuild_request"
reset
bg_run
wait_runs 2
mkdir -p "${S}/net"
printf 'id=1700000000\nphase=start\nat=%s\nbeat=1\n' "$(date +%s)" >"${REQ}"
end_pid TERM
check_not "stop: request removed on SIGTERM" test -e "${REQ}"
check "stop: logged" grep -q 'ordered rebuild request removed, so the macOS runner goes on' "${S}/sup.err"
check "stop: the RM_BIN stub removed it" grep -qF "${REQ}" "${S}/rm.argv"

# --- Canary (the holder's view).
# canary_due: make the holder and the last canary look old, so the next pass runs the canary.
canary_due() {
  local old
  old="$(($(date +%s) - 600))"
  sed "s/^started=.*/started=${old}/" "${S}/state/holder" >"${S}/state/holder.new" && cat "${S}/state/holder.new" >"${S}/state/holder"
  if [[ -f "${S}/state/canary" ]]; then
    sed "s/^at=.*/at=${old}/" "${S}/state/canary" >"${S}/state/canary.new" && cat "${S}/state/canary.new" >"${S}/state/canary"
  fi
}
canary() { sed -n "s/^$1=//p" "${S}/state/canary" 2>/dev/null; }
DEAD="canary gw=fail dns=fail gh=fail"

echo "-- canary_waits_for_the_holder_and_its_interval"
reset
sup once
sup once
check_not "canary: not run on a young holder" test -e "${S}/exec.names"
canary_due
sup once
check_eq "canary: run in the holder" nos-net-holder cat "${S}/exec.names"
check "canary: result ok" test "$(canary result)" = ok
check_eq "canary: gh ok" ok canary gh
check_not "canary: no host probe when the canary is ok" test -e "${S}/host-probe.log"
sup once
check_eq "canary: not again inside its interval" 1 count . "${S}/exec.names"
reset
sup once
canary_due
NOS_CANARY_EVERY_S=0 sup once
check_not "canary off: no exec" test -e "${S}/exec.names"

echo "-- canary_fail_host_ok: a VM network fault -> jobs to GitHub-hosted runners and an ordered rebuild after 3 checks"
# canary_fail N: N passes, each with a due canary that fails inside the holder while the host reaches GitHub.
canary_fail() {
  local i
  for ((i = 0; i < $1; i += 1)); do
    canary_due
    STUB_CANARY="${DEAD}" sup once || true
  done
}
# finish_rebuild: the macOS runner answers; one pass starts the Linux VMs, the next sees the gateway and ends the request.
finish_rebuild() {
  ack_released
  sup once || true
  sup once || true
}
reset
sup once
canary_fail 2
check_eq "canary fault: two failed checks counted" 2 cat "${S}/state/canary-miss"
check_eq "canary fault: result fault" fault canary result
check_eq "canary fault: host ok" ok canary host
check_eq "canary fault: NOS_RUNNER kept before the third" mimolette cat "${S}/var.value"
check_not "canary fault: no incident before the third" test -e "${S}/state/incident"
check_not "canary fault: no rebuild before the third" test -e "${REQ}"
canary_fail 1
check_eq "canary fault: jobs moved to GitHub-hosted runners" ubuntu-latest cat "${S}/var.value"
check "canary fault: logged" grep -q 'canary: inside nos-net-holder gw=fail dns=fail gh=fail while the host reaches GitHub (failed check 3 of 3)' "${S}/sup.err"
check_eq "canary fault: rebuild ordered" drain req phase
check "canary fault: rebuild cause logged" grep -q 'ordered rebuild [0-9]* (try 1 of 2): stopping the Linux VMs and the holder; cause: the holder VM cannot reach GitHub' "${S}/sup.err"
check "canary fault: cause gw-repair, which never pages" grep -qx 'cause=gw-repair' "${S}/state/incident"
check_eq "canary fault: both runner VMs stopped" 2 stops
check_eq "canary fault: holder stopped" 1 holder_stops
check_not "canary fault: count reset for the new holder" test -e "${S}/state/canary-miss"
finish_rebuild
check_not "canary rebuild: request ended" test -e "${REQ}"
check "canary rebuild: proof still pending" test -e "${S}/state/canary-rebuild"
check "canary rebuild: still cause gw-repair until a check" grep -qx 'cause=gw-repair' "${S}/state/incident"
age_incident 7200
sup once || true
check_eq "canary rebuild: no page while the proof is pending" 0 count . "${S}/ntfy.log"
canary_due
sup once
check_not "canary rebuild fixed it: mark cleared" test -e "${S}/state/canary-rebuild"
check "canary rebuild fixed it: logged" grep -q 'canary: ok after the ordered rebuild; the rebuild fixed the fault' "${S}/sup.err"
check_not "canary rebuild fixed it: incident ended" test -e "${S}/state/incident"
check_eq "canary rebuild fixed it: no page at all" 0 count . "${S}/ntfy.log"
# As for every cause, the supervisor never writes mimolette back; the watchdog does after healthy checks (runbook section 6).
check_eq "canary rebuild fixed it: NOS_RUNNER left for the watchdog" ubuntu-latest cat "${S}/var.value"
# A canary rebuild that no check proves within NOS_PAGE_AFTER_S turns into cause canary, so it can still page.
reset
sup once
canary_fail 3
finish_rebuild
printf 'at=%s\n' "$(($(date +%s) - 3700))" >"${S}/state/canary-rebuild"
STUB_CANARY_NONE=1 sup once || true
check "canary rebuild unproven for an hour: cause canary" grep -qx 'cause=canary' "${S}/state/incident"
: >"${S}/state/canary-rebuild"
STUB_CANARY_NONE=1 sup once || true
check "canary rebuild mark with no time: its hour starts now" grep -qx 'cause=gw-repair' "${S}/state/incident"
check "canary rebuild mark with no time: stamped" grep -qE '^at=[0-9]+$' "${S}/state/canary-rebuild"

echo "-- canary_rebuild_does_not_fix: second rebuild, then give up and page L-CANARY"
reset
sup once
canary_fail 3
finish_rebuild
canary_fail 3
check_eq "canary not fixed: second rebuild ordered" drain req phase
check "canary not fixed: try 2 logged" grep -q 'ordered rebuild [0-9]* (try 2 of 2)' "${S}/sup.err"
finish_rebuild
canary_fail 3
check_not "canary not fixed: no third rebuild" test -e "${REQ}"
check "canary not fixed: give-up logged" grep -q 'canary fault after 2 ordered rebuilds in 86400 s; no rebuild left' "${S}/sup.err"
check "canary not fixed: give-up mark" test -e "${S}/state/canary-gave-up"
check "canary not fixed: cause canary" grep -qx 'cause=canary' "${S}/state/incident"
age_incident 3700
STUB_CANARY="${DEAD}" sup once || true
check_eq "canary not fixed: one page after the hour" 1 count . "${S}/ntfy.log"
check "canary not fixed: L-CANARY text (approved)" grep -qxF -- "${L_CANARY}" "${S}/ntfy.msg"
check_eq "canary not fixed: link" "${GL}" cat "${S}/ntfy.click"
check "canary not fixed: ALERT log line" grep -q 'supervisor: ALERT class=page pool=nos kind=L-CANARY$' "${S}/sup.err"
STUB_CANARY="${DEAD}" sup once || true
check_eq "canary not fixed: no second page" 1 count . "${S}/ntfy.log"
canary_due
sup once
check_not "canary ok: give-up cleared" test -e "${S}/state/canary-gave-up"
check_not "canary ok: incident ended" test -e "${S}/state/incident"
check_eq "canary ok: then L-OK" 2 count . "${S}/ntfy.log"
# The 24-hour rebuild budget is shared with gateway faults: two gateway rebuilds leave none for the canary.
reset
sup once
printf '%s\n%s\n' "$(date +%s)" "$(date +%s)" >"${S}/state/gw-attempts"
canary_fail 3
check_not "shared budget: no rebuild when none is left" test -e "${REQ}"
check "shared budget: cause canary at once" grep -qx 'cause=canary' "${S}/state/incident"

echo "-- canary_fail_host_fail: a GitHub or internet outage is not a VM fault"
reset
sup once
for i in 1 2 3 4; do
  canary_due
  STUB_CANARY="${DEAD}" STUB_HOST_DOWN=1 sup once
done
check_eq "outage: result outage" outage canary result
check_eq "outage: host fail" fail canary host
check_not "outage: nothing counted" test -e "${S}/state/canary-miss"
check_eq "outage: NOS_RUNNER untouched" mimolette cat "${S}/var.value"
check_not "outage: no incident" test -e "${S}/state/incident"
check_eq "outage: logged once" 1 count 'and the host cannot reach GitHub either' "${S}/sup.err"

echo "-- canary_no_result: an exec failure or garbled line counts neither way"
reset
sup once
canary_due
STUB_CANARY_NONE=1 sup once
check_eq "no result: unknown" unknown canary result
check_not "no result: nothing counted" test -e "${S}/state/canary-miss"
check_not "no result: no host probe" test -e "${S}/host-probe.log"
canary_due
STUB_CANARY="canary gw=maybe" sup once
check_eq "garbled: unknown" unknown canary result
canary_due
STUB_CANARY="canary gw=fail dns=ok gh=ok" sup once
check_eq "gateway entry missing but DNS and GitHub fine: ok" ok canary result

echo "-- canary_bad_settings: a garbled holder start time or fail count is logged, not silent"
reset
sup once
printf 'started=garbage\n' >"${S}/state/holder"
sup once
check "bad start time: logged" grep -q 'has no start time; reset to now' "${S}/sup.err"
check "bad start time: reset" grep -qE '^started=[0-9]+$' "${S}/state/holder"
canary_due
NOS_CANARY_FAIL_PASSES=0 sup once
check "bad fail count: logged" grep -q "NOS_CANARY_FAIL_PASSES='0' is not a whole number above 0; using 3" "${S}/sup.err"
check_eq "bad fail count: an ok canary moves nothing" mimolette cat "${S}/var.value"

# --- A8: the supervisor reloads the updater's job when install.sh (run by the updater) leaves the marker.
UPD_MARK_REL="state/pending/load-com.nightowlstudio.nos-runner-update"
UID_NOW="$(id -u)"
mark_updater() { mkdir -p "${S}/state/pending" && : >"${S}/${UPD_MARK_REL}"; }

echo "-- reload_updater_on_marker"
reset
mark_updater
STUB_LC_LOADED_PRINTS=3 sup once
check "reload_updater_on_marker: bootout of the updater" grep -qx "bootout gui/${UID_NOW}/com.nightowlstudio.nos-runner-update" "${S}/launchctl.argv"
check_eq "reload_updater_on_marker: polled until gone" 4 count '^print gui/[0-9]+/com.nightowlstudio.nos-runner-update$' "${S}/launchctl.argv"
check_eq "reload_updater_on_marker: slept between polls" 3 count . "${S}/sleep.argv"
check "reload_updater_on_marker: bootstrap of the updater plist" \
  grep -qx "bootstrap gui/${UID_NOW} ${HOME}/Library/LaunchAgents/com.nightowlstudio.nos-runner-update.plist" "${S}/launchctl.argv"
check_eq "reload_updater_on_marker: bootstrap is last" bootstrap sh -c "tail -n 1 '${S}/launchctl.argv' | cut -d' ' -f1"
check_not "reload_updater_on_marker: marker removed" test -e "${S}/${UPD_MARK_REL}"
check_not "reload_updater_on_marker: never its own job" grep -qE 'com\.nightowlstudio\.nos-runner( |$)' "${S}/launchctl.argv"
check_eq "reload_updater_on_marker: no push" 0 count . "${S}/ntfy.log"
check_eq "reload_updater_on_marker: slots still tended" 2 runs
check_not "reload_updater_on_marker: a good pass" test -e "${S}/state/incident"
: >"${S}/launchctl.argv"
sup once
check_not "reload_updater_on_marker: no marker, no launchctl call" test -s "${S}/launchctl.argv"

echo "-- reload_updater_failure_counts_for_the_clock"
reset
mark_updater
STUB_LC_BOOTSTRAP_FAIL=1 sup once || true
check "reload failure: marker kept" test -e "${S}/${UPD_MARK_REL}"
check "reload failure: logged" grep -q 'cannot reload com.nightowlstudio.nos-runner-update' "${S}/sup.err"
check "reload failure: a failed pass with cause start" grep -qx 'cause=start' "${S}/state/incident"
check_eq "reload failure: slots still tended" 2 runs
check_eq "reload failure: no push inside the hour" 0 count . "${S}/ntfy.log"
age_incident 3700
STUB_LC_BOOTSTRAP_FAIL=1 sup once || true
check_eq "reload failure: one page after the hour" 1 count . "${S}/ntfy.log"
check "reload failure: L-START text" grep -qxF -- \
  "NOS Linux runners: new runners keep failing to start. Jobs move to GitHub-hosted runners. Read the log: tail -n 100 ~/Library/Logs/nos-runner.log" \
  "${S}/ntfy.msg"
sup once
check_not "reload failure: a good reload removes the marker" test -e "${S}/${UPD_MARK_REL}"
check_eq "reload failure: then L-OK" 2 count . "${S}/ntfy.log"
check_not "reload failure: never its own job" grep -qE 'com\.nightowlstudio\.nos-runner( |$)' "${S}/launchctl.argv"

echo "-- reload_wait_is_bounded"
reset
mark_updater
STUB_LC_LOADED_PRINTS=100000 NOS_RELOAD_WAIT_S=5 sup once
check_eq "reload_wait_is_bounded: at most NOS_RELOAD_WAIT_S polls" 5 count '^print ' "${S}/launchctl.argv"
check "reload_wait_is_bounded: still tries bootstrap" grep -q '^bootstrap ' "${S}/launchctl.argv"

exit "${fail}"
