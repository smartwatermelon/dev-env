#!/usr/bin/env bash
# supervisor.sh under /bin/bash, stub tart, curl, security, openssl, df, rm, kill, build, launchctl, id, date, ifconfig.
set -uo pipefail
unset CDPATH
unset BASH_ENV GH_TOKEN NOS_TOKEN NOS_API_STATUS_FILE GITHUB_API_URL TART_HOME NTFY_BASE NTFY_TOPIC JQ_BIN
unset GH_APP_KEY_SERVICE GH_APP_KEY_ACCOUNT TART_BIN CURL_BIN DF_BIN RM_BIN KILL_BIN LAUNCHCTL_BIN ID_BIN IFCONFIG_BIN
for v in $(env | sed -n 's/^\(SWM_[A-Za-z0-9_]*\)=.*/\1/p'); do unset "${v}"; done

HERE="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${HERE}/../supervisor.sh"
# shellcheck source=links.sh
. "${HERE}/links.sh"
WORK="${TMPDIR:-/tmp}/swm-sup-test-$$"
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
# check_is NAME WANT GOT: pass when GOT equals WANT.
check_is() {
  if [[ "$3" == "$2" ]]; then _pass "$1"; else _fail "$1 (got '$3', want '$2')"; fi
}
# count PATTERN FILE: matching lines (0 when the file is missing).
count() {
  if [[ ! -f "$2" ]]; then
    echo 0
    return
  fi
  grep -c -E -e "$1" "$2" || true
}
slot() { sed -n "s/^$1=//p" "${S}/state/slot" 2>/dev/null; }

GB=1048576
IMG=swm-macos-runner-2.338.2-aaaaaaaaaaaa

# tart stub: env STUB_* picks behavior; run stays up until stop removes its up-NAME file.
cat >"${BIN}/tart" <<'STUB'
#!/usr/bin/env bash
S="${STUB_S}"
printf '%s\n' "$*" >>"${S}/tart.argv"
echo "$$" >>"${S}/pids"
hang() {
  local i=0
  while [[ "${i}" -lt 300 ]]; do
    sleep 0.1
    i=$((i + 1))
  done
}
cmd="$1"
shift
case "${cmd}" in
  list)
    echo "tart list" >>"${S}/order.log"
    [[ -z "${STUB_LIST_HANG:-}" ]] || hang
    [[ -z "${STUB_LIST_FAIL:-}" ]] || exit 1
    cat "${S}/vms" ;;
  clone)
    echo "tart clone" >>"${S}/order.log"
    [[ -z "${STUB_CLONE_HANG:-}" ]] || hang
    echo "$2" >>"${S}/vms" ;;
  run)
    for a in "$@"; do name="${a}"; done
    echo run >>"${S}/net-order.log"
    : >"${S}/up-${name}"
    echo "$$" >"${S}/run-pid"
    while [[ -f "${S}/up-${name}" || -n "${STUB_RUN_STUCK:-}" ]]; do sleep 0.1; done ;;
  ip)
    echo "tart ip" >>"${S}/order.log"
    [[ -z "${STUB_NO_IP:-}" ]] || exit 1
    echo "${STUB_IP:-192.168.65.2}" ;;
  exec)
    if [[ "$1" == -i ]]; then
      echo "tart exec-i" >>"${S}/order.log"
      cat >>"${S}/exec-stdin"
      echo >>"${S}/exec-stdin"
      cat "${S}/state/slot" >"${S}/slot-during-job"
      # One line, so wait_for (which counts lines) sees it at once.
      echo in >"${S}/in-job"
      [[ -z "${STUB_JOB_HANG:-}" ]] || hang
      [[ -z "${STUB_JOB_FAIL:-}" ]] || exit 1
    else
      echo "tart exec" >>"${S}/order.log"
      [[ -z "${STUB_READY_HANG:-}" ]] || hang
      [[ -z "${STUB_NOT_READY:-}" ]] || exit 1
    fi ;;
  stop)
    echo "tart stop" >>"${S}/order.log"
    [[ -z "${STUB_STOP_FAIL:-}" ]] || exit 1
    /bin/rm -f "${S}/up-$1" ;;
  delete)
    echo "tart delete" >>"${S}/order.log"
    grep -vxF -- "$1" "${S}/vms" >"${S}/vms.new"
    cat "${S}/vms.new" >"${S}/vms" ;;
esac
exit 0
STUB

# curl stub: ntfy goes to ntfy.log (and one log for the whole file); GitHub calls route by method and URL.
cat >"${BIN}/curl" <<'STUB'
#!/usr/bin/env bash
S="${STUB_S}"
printf '%s\n' "$*" >>"${S}/curl.argv"
method=GET
data=""
url=""
hdr=0
prio=""
click=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -X) method="$2"; shift 2 ;;
    -d | --data) data="$2"; shift 2 ;;
    -H) [[ "$2" == @- ]] && hdr=1; [[ "$2" != "Priority: "* ]] || prio="${2#Priority: }"
      [[ "$2" != "Click: "* ]] || click="${2#Click: }"; shift 2 ;;
    -K) url="$(sed -n 's/^url = "\(.*\)"$/\1/p')"; shift 2 ;;
    -w | --max-time) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
if [[ "${hdr}" -eq 1 ]]; then cat >>"${S}/curl.stdin"; fi
case "${url}" in
  http://ntfy.stub/*)
    printf '%s\n' "${data}" >>"${S}/ntfy.log"
    printf '%s\n' "${data}" >>"${STUB_NTFY_ALL}"
    printf '%s\n' "${prio}" >>"${S}/ntfy.prio"
    printf '%s\n' "${prio}" >>"${STUB_NTFY_ALL}.prio"
    printf '%s\n' "${click}" >>"${S}/ntfy.click"
    printf '%s\t%s\n' "${click}" "${data}" >>"${STUB_NTFY_ALL}.click"
    [[ -z "${STUB_NTFY_FAIL:-}" ]] || exit 22
    exit 0 ;;
esac
printf '%s %s %s\n' "${method}" "${url}" "${data}" >>"${S}/requests.log"
printf '%s %s %s\n' "${method}" "${url}" "${data}" >>"${STUB_REQ_ALL}"
echo "curl ${method} ${url##*/}" >>"${S}/order.log"
reply() { printf '%s\n%s' "$1" "$2"; }
case "${method} ${url}" in
  "POST "*/app/installations/*/access_tokens)
    if [[ -n "${STUB_TOKEN_FAIL:-}" ]]; then reply '{"message":"boom"}' 500; else reply '{"token":"ghs_stubtok"}' 201; fi ;;
  "POST "*/actions/runners/generate-jitconfig)
    reply '{"runner":{"id":4242,"name":"x"},"encoded_jit_config":"JITSECRET-4242"}' 201 ;;
  "DELETE "*/actions/runners/*)
    if [[ -n "${STUB_DELETE_FAIL:-}" ]]; then reply '{"message":"boom"}' 500
    elif [[ -n "${STUB_DELETE_BUSY:-}" ]]; then reply '{"message":"Bad request - Runner \"x\" is still running a job\""}' 422
    elif [[ -n "${STUB_DELETE_GONE:-}" ]]; then reply '{"message":"Not Found"}' 404
    else reply '' 204; fi ;;
  *) reply '{"message":"unexpected"}' 500 ;;
esac
STUB

cat >"${BIN}/df" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${STUB_S}/df.argv"
if [[ -n "${STUB_DF_HANG:-}" ]]; then
  i=0
  while [[ "${i}" -lt 300 ]]; do sleep 0.1; i=$((i + 1)); done
fi
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/disk5s1 2000000000 1 ${STUB_DF_AVAIL_KB:-104857600} 10% /Volumes/extra-vieille"
STUB

# rm stub: logs; deletes only files inside this test's state.
cat >"${BIN}/rm" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${STUB_S}/rm.argv"
for a in "$@"; do
  case "${a}" in "${STUB_S}"/*) [[ -f "${a}" ]] && /bin/rm -f -- "${a}" ;; esac
done
exit 0
STUB

# kill stub: logs; signals only pids the stub tart recorded.
cat >"${BIN}/kill" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${STUB_S}/kill.argv"
for a in "$@"; do
  case "${a}" in -*) continue ;; esac
  if grep -qx -- "${a}" "${STUB_S}/pids" 2>/dev/null; then kill -9 "${a}" 2>/dev/null; fi
done
exit 0
STUB

cat >"${BIN}/build" <<'STUB'
#!/usr/bin/env bash
echo "build ${SWM_IMAGE:-} ${TART_BIN:-}" >>"${STUB_S}/build.log"
echo "build" >>"${STUB_S}/order.log"
echo build >>"${STUB_S}/net-order.log"
[[ -z "${STUB_BUILD_FAIL:-}" ]] || exit 1
echo "${SWM_IMAGE}" >>"${STUB_S}/vms"
STUB

# launchctl stub: logs; the job is loaded while lc-loaded exists; STUB_LC_RUNNING shows it running; bootstrap can fail.
cat >"${BIN}/launchctl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${STUB_S}/launchctl.argv"
printf '%s\n' "$*" >>"${STUB_LC_ALL}"
case "$1" in
  print)
    [[ -e "${STUB_S}/lc-loaded" ]] || exit 113
    if [[ -n "${STUB_LC_RUNNING:-}" ]]; then printf '\tstate = running\n'; else printf '\tstate = not running\n'; fi ;;
  bootout) /bin/rm -f "${STUB_S}/lc-loaded" ;;
  bootstrap)
    [[ -z "${STUB_LC_BOOTSTRAP_FAIL:-}" ]] || exit 5
    : >"${STUB_S}/lc-loaded" ;;
esac
exit 0
STUB
cat >"${BIN}/id" <<'STUB'
#!/usr/bin/env bash
echo 501
STUB
# date stub: +%s is the real epoch plus STUB_DATE_OFFSET (time passing); any other form is the real date.
cat >"${BIN}/date" <<'STUB'
#!/usr/bin/env bash
if [[ "$*" == +%s ]]; then echo $(($(/bin/date +%s) + ${STUB_DATE_OFFSET:-0})); else exec /bin/date "$@"; fi
STUB
cat >"${BIN}/security" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${STUB_S}/security.argv"
printf '%s' 'STUBKEY' | base64
STUB
cat >"${BIN}/openssl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${STUB_S}/openssl.argv"
if [[ "$1" == base64 ]]; then base64 | tr -d '\n'; exit 0; fi
printf 'SIGNATURE'
STUB
# ifconfig stub: the Linux gateway 192.168.64.1 is listed unless STUB_NO_GW, or for the first STUB_GW_AFTER calls.

# Without it, a decoy 192.168.64.10 is listed: it must not count. Each call logs "ifconfig yes|no" to net-order.log.
cat >"${BIN}/ifconfig" <<'STUB'
#!/usr/bin/env bash
S="${STUB_S}"
n=$(($(cat "${S}/ifconfig.n" 2>/dev/null || echo 0) + 1))
echo "${n}" >"${S}/ifconfig.n"
[[ -z "${STUB_IFCONFIG_FAIL:-}" ]] || exit 1
gw=yes
[[ -z "${STUB_NO_GW:-}" ]] || gw=no
if [[ -n "${STUB_GW_AFTER:-}" && "${n}" -le "${STUB_GW_AFTER}" ]]; then gw=no; fi
echo "ifconfig ${gw}" >>"${S}/net-order.log"
printf 'lo0: flags=8049<UP,LOOPBACK,RUNNING,MULTICAST> mtu 16384\n\tinet 127.0.0.1 netmask 0xff000000\n'
if [[ "${gw}" == yes ]]; then
  printf 'bridge100: flags=8a63<UP> mtu 1500\n\tinet 192.168.64.1 netmask 0xffffff00 broadcast 192.168.64.255\n'
else
  printf 'en9: flags=8863<UP> mtu 1500\n\tinet 192.168.64.10 netmask 0xffffff00 broadcast 192.168.64.255\n'
fi
# This runner's own gateway 192.168.65.1, unless S/no-mac-gw exists (a file, so a test can flip it during a job).
if [[ ! -e "${S}/no-mac-gw" ]]; then
  printf 'bridge101: flags=8a63<UP> mtu 1500\n\tinet 192.168.65.1 netmask 0xffffff00 broadcast 192.168.65.255\n'
fi
STUB
chmod +x "${BIN}"/*

export PATH="${BIN}:${PATH}"
export STUB_S="${S}" STUB_NTFY_ALL="${WORK}/ntfy-all.log" STUB_REQ_ALL="${WORK}/requests-all.log" STUB_LC_ALL="${WORK}/launchctl-all.log"
export TART_BIN="${BIN}/tart" CURL_BIN="${BIN}/curl" DF_BIN="${BIN}/df" RM_BIN="${BIN}/rm" KILL_BIN="${BIN}/kill"
export LAUNCHCTL_BIN="${BIN}/launchctl" ID_BIN="${BIN}/id" SWM_UPD_PLIST="${WORK}/upd.plist" SWM_RELOAD_WAIT_S=2
export SECURITY_BIN="${BIN}/security" OPENSSL_BIN="${BIN}/openssl" SWM_BUILD_BIN="${BIN}/build"
export SWM_STATE_DIR="${S}/state" SWM_PF_OK_FILE="${S}/pf.ok" SWM_PF_OK_FILE_V6="${S}/pf6.ok" TART_HOME="${S}/tart"
export SWM_IMAGE="${IMG}" NTFY_TOPIC=stubtopic NTFY_BASE=http://ntfy.stub GITHUB_API_URL=https://api.stub
export SWM_CLONE_LIMIT_S=2 SWM_IP_LIMIT_S=1 SWM_EXEC_LIMIT_S=2 SWM_STOP_LIMIT_S=2 SWM_DELETE_LIMIT_S=2 SWM_LIST_LIMIT_S=2
export SWM_DF_LIMIT_S=1 SWM_READY_LIMIT_S=1 SWM_READY_STEP_S=0.2 SWM_V6_LIMIT_S=1 SWM_V6_STEP_S=0.2
export SWM_JOB_MAX_S=20 SWM_BUILD_LIMIT_S=5 SWM_INTERVAL_S=0.2 SWM_BACKOFF_S=30
export IFCONFIG_BIN="${BIN}/ifconfig" SWM_NET_DIR="${S}/net" SWM_NET_POLL_S=0.2
# The wait is off by default; these gate tests set it on. gate_default_off tests the default.
export SWM_LINUX_GW_WAIT_S=600

# reset: fresh state; both ok files fresh (v6 dated in the future, so newer than any VM start); image present.
reset() {
  /bin/rm -rf "${S}"
  mkdir -p "${S}/tart"
  touch "${S}/pf.ok"
  touch -t 209901010000 "${S}/pf6.ok"
  printf '%s\nother-vm\n' "${IMG}" >"${S}/vms"
}
sup() { /bin/bash "${SCRIPT}" "$@" 2>>"${S}/sup.err"; }
# order: the call sequence, one token per call (tart run is async, so it is not in order.log).
order() { tr '\n' '|' <"${S}/order.log"; }
clones() { count '^clone ' "${S}/tart.argv"; }
jits() { count 'generate-jitconfig' "${S}/requests.log"; }
mints() { count 'access_tokens' "${S}/requests.log"; }
alerts() { count "$1" "${S}/ntfy.log"; }
# prios: the Priority header of each ntfy push so far, space separated.
prios() { tr '\n' ' ' <"${S}/ntfy.prio" 2>/dev/null | sed 's/ $//'; }
pushes() { count . "${S}/ntfy.log"; }
# at OFFSET ENV=VAL...: one `supervisor.sh once` with the clock OFFSET seconds ahead.
at() {
  local off="$1"
  shift
  env STUB_DATE_OFFSET="${off}" "$@" /bin/bash "${SCRIPT}" once 2>>"${S}/sup.err"
}
# wait_lines PATTERN FILE N: poll up to 10 s until FILE has N lines matching PATTERN.
wait_lines() {
  local i=0
  while [[ "$(count "$1" "$2")" -lt "$3" && "${i}" -lt 100 ]]; do
    sleep 0.1
    i=$((i + 1))
  done
}
vm_name() { sed -n 's/^clone [^ ]* \(mimolette-macos-[0-9]*\)$/\1/p' "${S}/tart.argv" | tail -n 1; }

# bg_run [ENV=VAL...]: start `supervisor.sh run` in the background; sets pid.
bg_run() {
  env "$@" /bin/bash "${SCRIPT}" run 2>>"${S}/sup.err" &
  pid=$!
}
# wait_for FILE [LINES]: poll up to 10 s until FILE has at least LINES lines (default 1).
wait_for() {
  local i=0
  while [[ "$(count . "$1")" -lt "${2:-1}" && "${i}" -lt 100 ]]; do
    sleep 0.1
    i=$((i + 1))
  done
}
# end_pid SIG: send SIG, wait up to 10 s, kill -9 after; sets exited (0 = in time) and rc.
end_pid() {
  local i=0
  kill "-$1" "${pid}" 2>/dev/null
  while kill -0 "${pid}" 2>/dev/null && [[ "${i}" -lt 100 ]]; do
    sleep 0.1
    i=$((i + 1))
  done
  exited=0
  if kill -0 "${pid}" 2>/dev/null; then
    kill -9 "${pid}" 2>/dev/null
    exited=1
  fi
  rc=0
  wait "${pid}" 2>/dev/null || rc=$?
}

echo "-- happy path order"
reset
sup once
rc=$?
check "happy: exit 0" test "${rc}" -eq 0
vm="$(vm_name)"
check "happy: VM name is mimolette-macos-<epoch>" grep -qE '^mimolette-macos-[0-9]{10,}$' <<<"${vm}"
check_is "happy: call order" \
  "tart list|tart clone|tart ip|tart exec|curl POST access_tokens|curl POST generate-jitconfig|tart exec-i|tart stop|tart delete|curl DELETE 4242|" "$(order)"
check "happy: clone from SWM_IMAGE" grep -qx "clone ${IMG} ${vm}" "${S}/tart.argv"
check "happy: run headless" grep -qx "run --no-graphics ${vm}" "${S}/tart.argv"
check "happy: ip wait" grep -qx "ip --wait 1 ${vm}" "${S}/tart.argv"
check "happy: readiness exec" grep -qx "exec ${vm} /usr/bin/true" "${S}/tart.argv"
check "happy: job exec" grep -qx "exec -i ${vm} /bin/bash /usr/local/libexec/swm-runner/run-job.sh" "${S}/tart.argv"
check "happy: JIT request body" grep -qxF \
  "POST https://api.stub/orgs/smartwatermelon/actions/runners/generate-jitconfig {\"name\":\"${vm}\",\"runner_group_id\":1,\"labels\":[\"mimolette-macos\"],\"work_folder\":\"_work\"}" \
  "${S}/requests.log"
check "happy: token for installation 183107042" grep -q '^POST https://api.stub/app/installations/183107042/access_tokens ' "${S}/requests.log"
check "happy: swm-runner Keychain item" grep -q -- '-s swm-runner-app-key -a smartwatermelon -w' "${S}/security.argv"
check "happy: VM deleted" grep -qx "delete ${vm}" "${S}/tart.argv"
check "happy: runner deleted" grep -q '^DELETE https://api.stub/orgs/smartwatermelon/actions/runners/4242 ' "${S}/requests.log"
check_is "happy: guest got the JIT on stdin" JITSECRET-4242 "$(cat "${S}/exec-stdin")"
check "happy: job=1 during the job" grep -qx 'job=1' "${S}/slot-during-job"
check "happy: id= recorded during the job" grep -qx 'id=4242' "${S}/slot-during-job"
check "happy: name= recorded during the job" grep -qx "name=${vm}" "${S}/slot-during-job"
check_is "happy: slot cleared" "///0/0" "$(slot name)/$(slot id)/$(slot alert)/$(slot job)/$(slot fails)"
check_is "happy: no alert" 0 "$(count . "${S}/ntfy.log")"
check_is "happy: df checked on TART_HOME" 1 "$(count "${S}/tart" "${S}/df.argv")"
check_not "happy: no build when the image is listed" test -e "${S}/build.log"

echo "-- JIT string absent from tart argv log and supervisor log"
check_not "secret: JIT not in tart argv" grep -q JITSECRET "${S}/tart.argv"
check_not "secret: JIT not in supervisor log" grep -q JITSECRET "${S}/sup.err"
check_not "secret: JIT not in any argv log" grep -q JITSECRET "${S}"/*.argv
check_not "secret: JIT not in any state file" grep -rq JITSECRET "${S}/state"
check_not "secret: token not in any argv log" grep -q ghs_stubtok "${S}"/*.argv
check_not "secret: token not in supervisor log" grep -q ghs_stubtok "${S}/sup.err"
check "secret: token went to curl on stdin" grep -qx 'Authorization: Bearer ghs_stubtok' "${S}/curl.stdin"

echo "-- orphan VM and recorded id swept first"
reset
printf 'mimolette-macos-1111111111\n' >>"${S}/vms"
mkdir -p "${S}/state"
printf 'name=mimolette-macos-1111111111\nid=999\nfails=0\nalert=\njob=1\n' >"${S}/state/slot"
sup once
check_is "orphan: sweep runs before the clone" \
  "tart list|tart stop|tart delete|curl POST access_tokens|curl DELETE 999|tart clone|" "$(sed -n 1,6p "${S}/order.log" | tr '\n' '|')"
check "orphan: orphan stopped" grep -qx 'stop mimolette-macos-1111111111' "${S}/tart.argv"
check "orphan: orphan deleted" grep -qx 'delete mimolette-macos-1111111111' "${S}/tart.argv"
check_is "orphan: one token minted" 1 "$(mints)"
check_is "orphan: slot ran after the sweep" 1 "$(jits)"
reset
mkdir -p "${S}/state"
printf 'name=\nid=999\nfails=0\nalert=\njob=0\n' >"${S}/state/slot"
STUB_DELETE_FAIL=1 sup once
rc=$?
check "orphan: failed runner DELETE fails the pass" test "${rc}" -ne 0
check_is "orphan: no clone while id= is still registered" 0 "$(clones)"
check_is "orphan: id= kept for retry" 999 "$(slot id)"
check_is "orphan: fails=1" 1 "$(slot fails)"

echo "-- a non-numeric id= in the state file is never put in a URL"
reset
mkdir -p "${S}/state"
printf 'name=\nid=../x\nfails=0\nalert=\njob=0\n' >"${S}/state/slot"
sup once
check_not "bad id: no request URL contains ../x" grep -qF -- '../x' "${S}/requests.log"
check "bad id: log names the bad id" grep -qF -- '../x' "${S}/sup.err"

echo "-- pf ok stale -> no mint, firewall cause, no page inside the hour"
reset
touch -t 200001010000 "${S}/pf.ok"
sup once
rc=$?
sup once
check "pf: exit non-zero" test "${rc}" -ne 0
check_is "pf: no mint" 0 "$(mints)"
check_is "pf: no clone" 0 "$(clones)"
check_is "pf: no page (A3: the guard waits the hour too)" 0 "$(pushes)"
check_is "pf: fails=2" 2 "$(slot fails)"
check_is "pf: cause=firewall" firewall "$(slot cause)"
check "pf: since= set" grep -qE '^since=[0-9]{10,}$' "${S}/state/slot"
check_is "pf: alert= empty" "" "$(slot alert)"
reset
/bin/rm -f "${S}/pf.ok"
sup once
check_is "pf: missing ok file is the firewall cause" firewall "$(slot cause)"

echo "-- df hang -> disk cause, no mint"
reset
SECONDS=0
STUB_DF_HANG=1 sup once
took="${SECONDS}"
check "df: pass ended within the bound" test "${took}" -lt 8
check_is "df: one failed pass sends no page" 0 "$(count . "${S}/ntfy.log")"
check_is "df: no mint" 0 "$(mints)"
check_is "df: no clone" 0 "$(clones)"
check_is "df: cause=disk" disk "$(slot cause)"
reset
STUB_DF_AVAIL_KB=$((59 * GB)) sup once
check_is "df: 59 GB free is one failed pass, no alert yet" 0 "$(count . "${S}/ntfy.log")"
check_is "df: 59 GB free, fails=1" 1 "$(slot fails)"
check_is "df: 59 GB free, no clone" 0 "$(clones)"

echo "-- image missing -> build runs; a failed build is the start cause"
reset
printf 'other-vm\n' >"${S}/vms"
sup once
rc=$?
check "build: exit 0 after a good build" test "${rc}" -eq 0
check "build: build got SWM_IMAGE and TART_BIN" grep -qx "build ${IMG} ${BIN}/tart" "${S}/build.log"
check "build: build ran before the clone" test "$(grep -n '^build' "${S}/order.log" | cut -d: -f1)" -lt "$(grep -n '^tart clone' "${S}/order.log" | cut -d: -f1)"
check_is "build: slot ran" 1 "$(jits)"
reset
printf 'other-vm\n' >"${S}/vms"
STUB_BUILD_FAIL=1 sup once
check_is "build: one failed build sends no page" 0 "$(count . "${S}/ntfy.log")"
check_is "build: a failed build is the start cause (M-START)" start "$(slot cause)"
check_is "build: failed build, no clone" 0 "$(clones)"
check_is "build: failed build, no mint" 0 "$(mints)"

echo "-- clone hangs -> hung cause, no JIT request, no page inside the hour"
reset
STUB_CLONE_HANG=1 sup once
STUB_CLONE_HANG=1 sup once
check_is "clone hang: no page over two passes (A3)" 0 "$(pushes)"
check_is "clone hang: cause=hung" hung "$(slot cause)"
check_is "clone hang: no mint" 0 "$(mints)"
check_is "clone hang: no JIT request" 0 "$(jits)"
check "clone hang: half-cloned VM deleted" grep -qE '^delete mimolette-macos-[0-9]+$' "${S}/tart.argv"
check_is "clone hang: fails=2" 2 "$(slot fails)"

echo "-- no IP within limit -> VM deleted, no JIT request, fails=1"
reset
STUB_NO_IP=1 sup once
vm="$(vm_name)"
check "no ip: VM stopped" grep -qx "stop ${vm}" "${S}/tart.argv"
check "no ip: VM deleted" grep -qx "delete ${vm}" "${S}/tart.argv"
check_is "no ip: no JIT request" 0 "$(jits)"
check_is "no ip: no mint" 0 "$(mints)"
check_is "no ip: fails=1" 1 "$(slot fails)"
check_is "no ip: no page" 0 "$(count . "${S}/ntfy.log")"
check_is "no ip: name= cleared" "" "$(slot name)"

echo "-- VM off the Tart subnet -> no handoff, VM deleted, network cause"
reset
STUB_IP=192.168.66.5 sup once
rc=$?
vm="$(vm_name)"
check "subnet: exit non-zero" test "${rc}" -ne 0
check_is "subnet: no mint" 0 "$(mints)"
check_is "subnet: no JIT request" 0 "$(jits)"
check "subnet: VM deleted" grep -qx "delete ${vm}" "${S}/tart.argv"
check "subnet: logged with the address" grep -q '192.168.66.5' "${S}/sup.err"
check_is "subnet: fails=1" 1 "$(slot fails)"
check_is "subnet: no page inside the hour" 0 "$(pushes)"
check_is "subnet: cause=network, not firewall" network "$(slot cause)"
reset
STUB_IP=10.0.0.5 sup once
check_is "subnet: 10.0.0.5 refused" 0 "$(jits)"
reset
STUB_IP=192.168.65.77 sup once
check_is "subnet: .65.x gets the handoff" 1 "$(jits)"

echo "-- update pending -> the pass waits before the clone"
PEND="${S}/state/update-pending"
reset
mkdir -p "${S}/state"
: >"${PEND}"
SWM_UPDATE_POLL_S=0.1 SWM_UPDATE_WAIT_S=30 sup once &
pid=$!
wait_for "${S}/order.log"
sleep 0.6
check_is "pending: swept first, then no clone while the marker exists" "tart list|" "$(order)"
check_is "pending: no mint while waiting" 0 "$(mints)"
check_is "pending: job=0 while waiting" 0 "$(slot job)"
/bin/rm -f "${PEND}"
wait "${pid}"
rc=$?
check "pending: pass runs once the marker is gone" test "${rc}" -eq 0
check_is "pending: JIT handed over after the wait" 1 "$(jits)"
check "pending: wait logged" grep -q 'update pending' "${S}/sup.err"
check "pending: end of wait logged" grep -q 'update installed or withdrawn' "${S}/sup.err"
reset
mkdir -p "${S}/state"
: >"${PEND}"
SECONDS=0
SWM_UPDATE_POLL_S=0.1 SWM_UPDATE_WAIT_S=1 sup once
rc=$?
check "pending bound: pass continues after the bound" test "${rc}" -eq 0
check "pending bound: did not wait forever" test "${SECONDS}" -lt 8
check_is "pending bound: JIT handed over" 1 "$(jits)"
check "pending bound: give-up logged" grep -q 'still pending after' "${S}/sup.err"
reset
mkdir -p "${S}/state"
: >"${PEND}"
bg_run SWM_UPDATE_POLL_S=0.1 SWM_UPDATE_WAIT_S=60
wait_for "${S}/order.log"
sleep 0.5
SECONDS=0
end_pid TERM
check "pending sigterm: exited within 10 s, exit 0" test "${exited}${rc}" = 00
check "pending sigterm: ended the wait at once" test "${SECONDS}" -lt 5
check_is "pending sigterm: no clone" 0 "$(clones)"
check_is "pending sigterm: no JIT request" 0 "$(jits)"
check_is "pending sigterm: not a failure" 0 "$(slot fails)"
reset
sup once
check_not "no marker: no wait logged" grep -q 'update pending' "${S}/sup.err"

echo "-- update pending while the runner idles -> runner DELETEd, VM ended, next pass waits"
dels() { count '^DELETE .*/actions/runners/4242 ' "${S}/requests.log"; }
reset
SECONDS=0
STUB_JOB_HANG=1 SWM_UPDATE_IDLE_CHECK_S=1 sup once &
pid=$!
wait_for "${S}/in-job"
: >"${PEND}"
wait "${pid}"
rc=$?
took="${SECONDS}"
vm="$(vm_name)"
check "idle end: exit 0" test "${rc}" -eq 0
check "idle end: ended long before SWM_JOB_MAX_S" test "${took}" -lt 10
check_is "idle end: runner DELETEd before the VM stop" "tart exec-i|curl DELETE 4242|tart stop|tart delete|" \
  "$(sed -n '/exec-i/,$p' "${S}/order.log" | tr '\n' '|')"
check "idle end: VM deleted" grep -qx "delete ${vm}" "${S}/tart.argv"
check "idle end: logged" grep -q 'update pending and runner 4242 idle (DELETE: HTTP 204)' "${S}/sup.err"
check "idle end: not counted logged" grep -q 'ended idle for the pending update' "${S}/sup.err"
check_not "idle end: did not reach SWM_JOB_MAX_S" grep -q 'reached SWM_JOB_MAX_S' "${S}/sup.err"
check_is "idle end: slot cleared, not a failure" "//0/0" "$(slot name)/$(slot id)/$(slot job)/$(slot fails)"
check_is "idle end: no alert" 0 "$(count . "${S}/ntfy.log")"
/bin/rm -f "${S}/order.log"
SWM_UPDATE_POLL_S=0.1 SWM_UPDATE_WAIT_S=30 sup once &
pid=$!
wait_for "${S}/order.log"
sleep 0.6
check_is "idle end: next pass waits for the update before a clone" "tart list|" "$(order)"
/bin/rm -f "${PEND}"
wait "${pid}"
check "idle end: next pass runs once the update is in" grep -q 'update installed or withdrawn' "${S}/sup.err"

echo "-- update pending but GitHub refuses the DELETE (busy) -> job keeps running"
reset
STUB_JOB_HANG=1 STUB_DELETE_BUSY=1 SWM_UPDATE_IDLE_CHECK_S=1 SWM_JOB_MAX_S=4 sup once &
pid=$!
wait_for "${S}/in-job"
: >"${PEND}"
wait "${pid}"
check "busy: job ran to SWM_JOB_MAX_S" grep -q 'reached SWM_JOB_MAX_S' "${S}/sup.err"
check_not "busy: not ended idle" grep -q 'ended idle for the pending update' "${S}/sup.err"
check "busy: DELETE tried more than once during the job" test "$(dels)" -ge 3
check "busy: refusal logged" grep -q 'runner 4242 not deleted (HTTP 422' "${S}/sup.err"
check_is "busy: VM stopped only after the job exec ended" "tart stop" \
  "$(sed -n '/exec-i/,$p' "${S}/order.log" | grep -v 'curl DELETE' | sed -n 2p)"
check_is "busy: id= kept for the next sweep" 4242 "$(slot id)"

echo "-- update pending and DELETE answers 404 -> not proof of idle, job wait goes on"
reset
STUB_JOB_HANG=1 STUB_DELETE_GONE=1 SWM_UPDATE_IDLE_CHECK_S=1 SWM_JOB_MAX_S=3 sup once &
pid=$!
wait_for "${S}/in-job"
: >"${PEND}"
wait "${pid}"
check "404: job ran to SWM_JOB_MAX_S" grep -q 'reached SWM_JOB_MAX_S' "${S}/sup.err"
check_not "404: not ended idle" grep -q 'ended idle for the pending update' "${S}/sup.err"
check "404: logged as not deleted" grep -q 'runner 4242 not deleted (HTTP 404' "${S}/sup.err"
check_is "404: id= cleared by teardown" "" "$(slot id)"

echo "-- no update pending -> no DELETE during the job"
reset
STUB_JOB_HANG=1 SWM_UPDATE_IDLE_CHECK_S=1 SWM_JOB_MAX_S=3 sup once
check "no pending: job ran to SWM_JOB_MAX_S" grep -q 'reached SWM_JOB_MAX_S' "${S}/sup.err"
check_is "no pending: only the teardown DELETE" 1 "$(dels)"

echo "-- update_wait gave up this pass -> the stuck update ends no runner"
reset
mkdir -p "${S}/state"
: >"${PEND}"
STUB_JOB_HANG=1 SWM_UPDATE_POLL_S=0.1 SWM_UPDATE_WAIT_S=1 SWM_UPDATE_IDLE_CHECK_S=1 SWM_JOB_MAX_S=3 sup once
check "gave up: job ran to SWM_JOB_MAX_S" grep -q 'reached SWM_JOB_MAX_S' "${S}/sup.err"
check_not "gave up: not ended idle" grep -q 'ended idle for the pending update' "${S}/sup.err"
check_is "gave up: only the teardown DELETE" 1 "$(dels)"

echo "-- idle_max_ends_idle_runner: idle past SWM_IDLE_MAX_S -> runner DELETEd, VM ended"
reset
SECONDS=0
STUB_JOB_HANG=1 SWM_UPDATE_IDLE_CHECK_S=1 SWM_IDLE_MAX_S=1 sup once
rc=$?
took="${SECONDS}"
vm="$(vm_name)"
check "idle max: exit 0" test "${rc}" -eq 0
check "idle max: ended long before SWM_JOB_MAX_S" test "${took}" -lt 10
check_is "idle max: runner DELETEd before the VM stop" "tart exec-i|curl DELETE 4242|tart stop|tart delete|" \
  "$(sed -n '/exec-i/,$p' "${S}/order.log" | tr '\n' '|')"
check "idle max: VM stopped" grep -qx "stop ${vm}" "${S}/tart.argv"
check "idle max: VM deleted" grep -qx "delete ${vm}" "${S}/tart.argv"
check "idle max: logged" grep -qE "runner 4242 idle for [0-9]+ s \(limit 1 s\); ending VM ${vm}\$" "${S}/sup.err"
check "idle max: not counted logged" grep -q "runner ${vm} ended idle after SWM_IDLE_MAX_S; not counted" "${S}/sup.err"
check_not "idle max: not the update message" grep -q 'ended idle for the pending update' "${S}/sup.err"
check_not "idle max: did not reach SWM_JOB_MAX_S" grep -q 'reached SWM_JOB_MAX_S' "${S}/sup.err"
check_is "idle max: slot cleared" "//0" "$(slot name)/$(slot id)/$(slot job)"

echo "-- idle_max_not_a_fail: the runner was up, so the incident ends; no page"
reset
mkdir -p "${S}/state"
printf 'name=\nid=\nfails=2\nalert=\njob=0\nsince=1\ncause=disk\n' >"${S}/state/slot"
STUB_JOB_HANG=1 SWM_UPDATE_IDLE_CHECK_S=1 SWM_IDLE_MAX_S=1 sup once
check "not a fail: ended idle" grep -q 'ended idle after SWM_IDLE_MAX_S' "${S}/sup.err"
check_is "not a fail: fails reset" 0 "$(slot fails)"
check_is "not a fail: since reset" 0 "$(slot since)"
check_is "not a fail: no push (no page was sent)" 0 "$(pushes)"

echo "-- idle_max_delete_422_keeps_vm: busy runner past SWM_IDLE_MAX_S keeps its VM"
reset
STUB_JOB_HANG=1 STUB_DELETE_BUSY=1 SWM_UPDATE_IDLE_CHECK_S=1 SWM_IDLE_MAX_S=1 SWM_JOB_MAX_S=4 sup once
check "idle 422: job ran to SWM_JOB_MAX_S" grep -q 'reached SWM_JOB_MAX_S' "${S}/sup.err"
check_not "idle 422: not ended idle" grep -q 'ended idle after SWM_IDLE_MAX_S' "${S}/sup.err"
check "idle 422: DELETE tried more than once during the job" test "$(dels)" -ge 3
check_is "idle 422: refusal logged once per runner" 1 "$(count 'idle past SWM_IDLE_MAX_S but runner 4242 not deleted \(HTTP 422' "${S}/sup.err")"
check_is "idle 422: VM stopped only after the job exec ended" "tart stop" \
  "$(sed -n '/exec-i/,$p' "${S}/order.log" | grep -v 'curl DELETE' | sed -n 2p)"
check_is "idle 422: id= kept for the next sweep" 4242 "$(slot id)"
check_is "idle 422: not a failure" 0 "$(slot fails)"

echo "-- idle_max_404_keeps_vm: DELETE 404 is not proof of idle"
reset
STUB_JOB_HANG=1 STUB_DELETE_GONE=1 SWM_UPDATE_IDLE_CHECK_S=1 SWM_IDLE_MAX_S=1 SWM_JOB_MAX_S=3 sup once
check "idle 404: job ran to SWM_JOB_MAX_S" grep -q 'reached SWM_JOB_MAX_S' "${S}/sup.err"
check_not "idle 404: not ended idle" grep -q 'ended idle after SWM_IDLE_MAX_S' "${S}/sup.err"
check "idle 404: logged as not deleted" grep -q 'runner 4242 not deleted (HTTP 404' "${S}/sup.err"

echo "-- idle_max_disabled_at_zero: SWM_IDLE_MAX_S=0 ends no runner"
reset
STUB_JOB_HANG=1 SWM_UPDATE_IDLE_CHECK_S=1 SWM_IDLE_MAX_S=0 SWM_JOB_MAX_S=3 sup once
check "idle 0: job ran to SWM_JOB_MAX_S" grep -q 'reached SWM_JOB_MAX_S' "${S}/sup.err"
check_not "idle 0: not ended idle" grep -q 'ended idle after SWM_IDLE_MAX_S' "${S}/sup.err"
check_is "idle 0: only the teardown DELETE" 1 "$(dels)"

echo "-- idle_max_update_path_unchanged: with an update pending, the update path and its log win"
reset
# Limit 3 s: the first check (1 s) sees only the update; integer seconds can read 1.0 s as 2.
STUB_JOB_HANG=1 SWM_UPDATE_IDLE_CHECK_S=1 SWM_IDLE_MAX_S=3 sup once &
pid=$!
wait_for "${S}/in-job"
: >"${PEND}"
wait "${pid}"
check "idle+update: update message logged" grep -q 'update pending and runner 4242 idle (DELETE: HTTP 204)' "${S}/sup.err"
check "idle+update: ended for the update" grep -q 'ended idle for the pending update' "${S}/sup.err"
check_not "idle+update: no idle-max message" grep -q 'ended idle after SWM_IDLE_MAX_S' "${S}/sup.err"
/bin/rm -f "${PEND}"

echo "-- idle_max_non_numeric_logged: a bad SWM_IDLE_MAX_S is logged, never silent"
reset
STUB_JOB_HANG=1 SWM_UPDATE_IDLE_CHECK_S=1 SWM_IDLE_MAX_S=1h SWM_JOB_MAX_S=2 sup once
check "idle bad: logged" grep -q "SWM_IDLE_MAX_S='1h' is not whole seconds" "${S}/sup.err"
check_not "idle bad: not ended idle" grep -q 'ended idle after SWM_IDLE_MAX_S' "${S}/sup.err"

echo "-- idle_max_young_runner_untouched: a runner younger than SWM_IDLE_MAX_S is left alone"
reset
STUB_JOB_HANG=1 SWM_UPDATE_IDLE_CHECK_S=1 SWM_IDLE_MAX_S=60 SWM_JOB_MAX_S=3 sup once
check "idle young: job ran to SWM_JOB_MAX_S" grep -q 'reached SWM_JOB_MAX_S' "${S}/sup.err"
check_not "idle young: not ended idle" grep -q 'ended idle after SWM_IDLE_MAX_S' "${S}/sup.err"
check_is "idle young: only the teardown DELETE" 1 "$(dels)"

echo "-- exec not ready in time -> VM deleted, no JIT request"
reset
# 2 s, not 1: the deadline has 1 s granularity, so 1 s can allow a single try.
STUB_NOT_READY=1 SWM_READY_LIMIT_S=2 sup once
vm="$(vm_name)"
check "not ready: exec retried" test "$(count "^exec ${vm} /usr/bin/true$" "${S}/tart.argv")" -ge 2
check "not ready: VM deleted" grep -qx "delete ${vm}" "${S}/tart.argv"
check_is "not ready: no JIT request" 0 "$(jits)"
check_is "not ready: fails=1" 1 "$(slot fails)"

echo "-- v6 ok not fresh in time -> VM deleted, no JIT request"
reset
touch -t 200001010000 "${S}/pf6.ok"
sup once
vm="$(vm_name)"
check "v6: VM deleted" grep -qx "delete ${vm}" "${S}/tart.argv"
check_is "v6: no JIT request" 0 "$(jits)"
check_is "v6: no mint" 0 "$(mints)"
check_is "v6: fails=1" 1 "$(slot fails)"
check_is "v6: cause=firewall" firewall "$(slot cause)"
check_is "v6: no page" 0 "$(pushes)"

echo "-- exec fails after mint -> runner DELETEd, VM deleted, fails=1"
reset
STUB_JOB_FAIL=1 sup once
rc=$?
vm="$(vm_name)"
check "job fail: exit non-zero" test "${rc}" -ne 0
check "job fail: runner deleted" grep -q '^DELETE .*/actions/runners/4242 ' "${S}/requests.log"
check "job fail: VM deleted" grep -qx "delete ${vm}" "${S}/tart.argv"
check_is "job fail: fails=1" 1 "$(slot fails)"
check_is "job fail: job=0" 0 "$(slot job)"
check_is "job fail: id= cleared" "" "$(slot id)"

echo "-- 3 failed jobs -> no page, backoff; a runner that exits at once never resets the clock"
reset
bg_run STUB_JOB_FAIL=1 SWM_INTERVAL_S=0
wait_lines 'fails in a row; next pass' "${S}/sup.err" 1
sleep 1.5
check_is "job backoff: three passes, then the backoff holds the fourth" 3 "$(count '^list' "${S}/tart.argv")"
check_is "job backoff: three runners handed a JIT" 3 "$(jits)"
check_is "job backoff: no push" 0 "$(pushes)"
check "job backoff: since= kept from the first fail" grep -qE '^since=[0-9]{10,}$' "${S}/state/slot"
check_is "job backoff: fails=3" 3 "$(slot fails)"
end_pid TERM
check "job backoff: SIGTERM ends the backoff" test "${exited}${rc}" = 00

echo "-- old slot (alert=pf, no since=): a failed job keeps the page sent, no second page"
reset
mkdir -p "${S}/state"
printf 'name=\nid=\nfails=1\nalert=pf\njob=0\n' >"${S}/state/slot"
STUB_JOB_FAIL=1 sup once
check_is "old slot: no push" 0 "$(pushes)"
check_is "old slot: alert= kept (counts as paged)" pf "$(slot alert)"
check_is "old slot: fails=2" 2 "$(slot fails)"
check "old slot: clock started" grep -qE '^since=[0-9]{10,}$' "${S}/state/slot"
at 4000 STUB_JOB_FAIL=1
check_is "old slot: no second page past the hour" 0 "$(pushes)"
check "old slot: non-send logged with its class" grep -q 'ALERT class=none pool=macos kind=start' "${S}/sup.err"
sup once
check_is "old slot: a runner up sends one fixed notice" "2" "$(prios)"

echo "-- job exec hits SWM_JOB_MAX_S -> the runner was up: clock reset, one fixed notice"
reset
mkdir -p "${S}/state"
printf 'name=\nid=\nfails=2\nalert=firewall\njob=0\nsince=1\ncause=firewall\n' >"${S}/state/slot"
STUB_JOB_HANG=1 SWM_JOB_MAX_S=1 sup once
vm="$(vm_name)"
check_is "job max: fails reset" 0 "$(slot fails)"
check_is "job max: since reset" 0 "$(slot since)"
check_is "job max: alert= cleared" "" "$(slot alert)"
check_is "job max: one quiet fixed notice" "2" "$(prios)"
check "job max: logged" grep -q 'reached SWM_JOB_MAX_S' "${S}/sup.err"
check "job max: VM deleted" grep -qx "delete ${vm}" "${S}/tart.argv"
check "job max: runner deleted" grep -q '^DELETE .*/actions/runners/4242 ' "${S}/requests.log"
check_is "job max: job=0" 0 "$(slot job)"

echo "-- 3 fails -> backoff, no page"
reset
bg_run STUB_NO_IP=1 SWM_INTERVAL_S=0
wait_lines 'fails in a row; next pass' "${S}/sup.err" 1
sleep 1.5
passes="$(count '^list' "${S}/tart.argv")"
check_is "backoff: three passes, then the backoff holds the fourth" 3 "${passes}"
check_is "backoff: no push" 0 "$(pushes)"
check_is "backoff: fails=3" 3 "$(slot fails)"
SECONDS=0
end_pid TERM
check "backoff: SIGTERM ends the backoff sleep" test "${exited}${rc}" = 00
check "backoff: exit within 5 s" test "${SECONDS}" -lt 5

echo "-- success after fails with no page -> no push, clock reset"
sup once
check_is "no page, then up: no push" 0 "$(pushes)"
check_is "no page, then up: fails=0" 0 "$(slot fails)"
check_is "no page, then up: since=0" 0 "$(slot since)"
check_is "no page, then up: cause= empty" "" "$(slot cause)"

echo "-- SIGTERM mid-job -> VM stopped and deleted, runner DELETEd"
reset
bg_run STUB_JOB_HANG=1
wait_for "${S}/in-job"
end_pid TERM
vm="$(vm_name)"
check "sigterm: exited within 10 s, exit 0" test "${exited}${rc}" = 00
check "sigterm: job exec killed through KILL_BIN" grep -qE '^-9 [0-9]+$' "${S}/kill.argv"
check "sigterm: VM stopped" grep -qx "stop ${vm}" "${S}/tart.argv"
check "sigterm: VM deleted" grep -qx "delete ${vm}" "${S}/tart.argv"
check "sigterm: runner deleted" grep -q '^DELETE .*/actions/runners/4242 ' "${S}/requests.log"
check_is "sigterm: no second VM" 1 "$(clones)"
check_is "sigterm: job=0" 0 "$(slot job)"
check_is "sigterm: shutdown is not a failure" 0 "$(slot fails)"
check_is "sigterm: no alert" 0 "$(count . "${S}/ntfy.log")"

echo "-- SIGTERM during a hung clone -> exits at once, VM deleted"
reset
bg_run STUB_CLONE_HANG=1 SWM_CLONE_LIMIT_S=60
wait_for "${S}/order.log" 2
SECONDS=0
end_pid TERM
check "sigterm clone: exited within 10 s, exit 0" test "${exited}${rc}" = 00
check "sigterm clone: did not wait for the clone limit" test "${SECONDS}" -lt 10
check "sigterm clone: half-cloned VM deleted" grep -qE '^delete mimolette-macos-[0-9]+$' "${S}/tart.argv"
check_is "sigterm clone: no JIT request" 0 "$(jits)"

echo "-- readiness exec that times out is a start failure, not hung"
reset
STUB_READY_HANG=1 SWM_EXEC_LIMIT_S=1 sup once
check_is "ready hang: no page on the first fail" 0 "$(count . "${S}/ntfy.log")"
check_is "ready hang: cause=start" start "$(slot cause)"
check_is "ready hang: fails=1" 1 "$(slot fails)"
check_is "ready hang: no JIT request" 0 "$(jits)"

echo "-- tart run that ignores stop is killed"
reset
STUB_RUN_STUCK=1 sup once
check "stuck run: run pid killed through KILL_BIN" grep -qx -- "-9 $(cat "${S}/run-pid")" "${S}/kill.argv"
check "stuck run: logged" grep -q 'tart run did not exit' "${S}/sup.err"

echo "-- never deletes a VM outside mimolette-macos-*"
reset
printf '%s\n' swm-macos-runner-2.0.0-bbbbbbbbbbbb mimolette-1-1700000000 mimolette-macos-abc xmimolette-macos-1 \
  mimolette-macos-1-x mimolette-macos-2222222222 >>"${S}/vms"
sup once
STUB_CLONE_HANG=1 sup once
STUB_NO_IP=1 sup once
STUB_JOB_FAIL=1 sup once
bad="$(awk '($1 == "delete" || $1 == "stop") && $2 !~ /^mimolette-macos-[0-9]+$/' "${S}/tart.argv")"
check_is "outside: every stop and delete names mimolette-macos-<digits>" "" "${bad}"
for keep in "${IMG}" other-vm swm-macos-runner-2.0.0-bbbbbbbbbbbb mimolette-1-1700000000 mimolette-macos-abc \
  xmimolette-macos-1 mimolette-macos-1-x; do
  check "outside: ${keep} kept" grep -qxF -- "${keep}" "${S}/vms"
done
check_not "outside: the orphan mimolette-macos-2222222222 deleted" grep -qx mimolette-macos-2222222222 "${S}/vms"

echo "-- alert policy v2: each cause pages once after 1 hour, with its text and link, at Priority 4"
RB=https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/swm-macos-runner.md
P="SWM macOS runners:"
J="Jobs move to GitHub-hosted runners."
LOWDF=$((59 * GB))
# page_case NAME TEXT ANCHOR SETUP ENV...: a failure at 0 s and at 3601 s; expect one page with TEXT and ANCHOR.
page_case() {
  local name="$1" text="$2" anchor="$3" setup="$4"
  shift 4
  reset
  setup_for "${setup}"
  at 0 "$@"
  check_is "${name}: no page at 0 s" 0 "$(pushes)"
  setup_for "${setup}"
  at 3601 "$@"
  check_is "${name}: one page past 1 hour" 1 "$(pushes)"
  check_is "${name}: Priority 4" 4 "$(prios)"
  check_is "${name}: text" "${text}" "$(cat "${S}/ntfy.log")"
  check_is "${name}: Click link" "${RB}#${anchor}" "$(cat "${S}/ntfy.click")"
  setup_for "${setup}"
  at 3700 "$@"
  check_is "${name}: one page per incident" 1 "$(pushes)"
}
# setup_for NAME: the state a page case needs before each pass (":" for none).
setup_for() {
  case "$1" in
    stale_pf) stale_pf ;;
    no_image) no_image ;;
    old_id) old_id ;;
    *) ;;
  esac
}
stale_pf() { touch -t 200001010000 "${S}/pf.ok"; }
no_image() { printf 'other-vm\n' >"${S}/vms"; }
old_id() {
  mkdir -p "${S}/state"
  sed -i.bak 's/^id=.*/id=999/' "${S}/state/slot" 2>/dev/null || printf 'name=\nid=999\nfails=0\nalert=\njob=0\n' >"${S}/state/slot"
}
page_case "M-FIREWALL" "${P} the firewall guard that keeps job VMs off the home network is not confirmed, so no runner starts. ${J} Read the guard log." \
  7-alerts-and-logs stale_pf
page_case "M-NETWORK" "${P} a job VM got an address outside the guarded network, so no runner starts. ${J} On MIMOLETTE run: container system start" \
  11-a-job-vm-is-on-the-wrong-network : STUB_IP=192.168.64.3
page_case "M-DISK" "${P} the macOS VM disk is below 60 GB free or did not answer, so no runner starts. ${J} Free disk space." \
  12-disk-low-on-the-macos-vm-disk : STUB_DF_AVAIL_KB="${LOWDF}"
page_case "M-HUNG" "${P} Tart is stuck waiting for a permission click, so no runner starts. ${J} On MIMOLETTE's screen, click Allow." \
  5-the-tcc-allow-and-how-a-hang-shows-up : STUB_CLONE_HANG=1
page_case "M-KEY" "${P} the supervisor cannot sign in to GitHub, so no runner starts. ${J} Check its key in the Keychain." \
  1-credentials : STUB_TOKEN_FAIL=1
page_case "M-KEY in the sweep" "${P} the supervisor cannot sign in to GitHub, so no runner starts. ${J} Check its key in the Keychain." \
  1-credentials old_id STUB_TOKEN_FAIL=1
check_is "M-KEY in the sweep: no clone while the old runner stays registered" 0 "$(clones)"
page_case "M-START" "${P} runners keep failing to start. ${J} Read the log: tail -f ~/Library/Logs/swm-macos-runner.log" \
  7-alerts-and-logs : STUB_NO_IP=1
page_case "M-START (image build)" "${P} runners keep failing to start. ${J} Read the log: tail -f ~/Library/Logs/swm-macos-runner.log" \
  7-alerts-and-logs no_image STUB_BUILD_FAIL=1
check "pages: ALERT page line logged" grep -q 'ALERT class=page pool=macos kind=start' "${S}/sup.err"

echo "-- replay 2026-12-01 (1): 422 three times, wrong network, good start, inside 25 min -> zero pushes"
reset
mkdir -p "${S}/state"
printf 'name=\nid=227\nfails=0\nalert=\njob=0\n' >"${S}/state/slot"
at 0 STUB_DELETE_BUSY=1
at 60 STUB_DELETE_BUSY=1
at 120 STUB_DELETE_BUSY=1
check_is "replay 1: the 422 sweep is the start cause" start "$(slot cause)"
check_is "replay 1: no clone while runner 227 is registered" 0 "$(clones)"
at 720 STUB_IP=192.168.64.3
check_is "replay 1: then the network cause" network "$(slot cause)"
at 1260
check_is "replay 1: good start" 1 "$(jits)"
check_is "replay 1: zero pushes" 0 "$(pushes)"
check_is "replay 1: clock reset" 0 "$(slot since)"
check_is "replay 1: fails reset" 0 "$(slot fails)"

echo "-- replay 2026-12-01 (2): wrong network for 61 minutes -> one M-NETWORK page, then one M-OK"
reset
at 0 STUB_IP=192.168.64.3
since0="$(slot since)"
at 600 STUB_IP=192.168.64.3
at 1800 STUB_IP=192.168.64.3
at 3000 STUB_IP=192.168.64.3
check_is "replay 2: nothing in the first 50 min" 0 "$(pushes)"
check_is "replay 2: the clock kept its start" "${since0}" "$(slot since)"
at 3660 STUB_IP=192.168.64.3
at 3720 STUB_IP=192.168.64.3
check_is "replay 2: exactly one push after 61 min" 1 "$(pushes)"
check "replay 2: M-NETWORK text" grep -qxF "${P} a job VM got an address outside the guarded network, so no runner starts. ${J} On MIMOLETTE run: container system start" "${S}/ntfy.log"
check_is "replay 2: Click link" "${RB}#11-a-job-vm-is-on-the-wrong-network" "$(cat "${S}/ntfy.click")"
check_is "replay 2: Priority 4" 4 "$(prios)"
at 3780
at 3840
check_is "replay 2: then exactly one M-OK at Priority 2" "4 2" "$(prios)"
check_is "replay 2: M-OK text" "${P} fixed. A runner is up again." "$(sed -n 2p "${S}/ntfy.log")"
check_is "replay 2: M-OK has no Click" "" "$(sed -n 2p "${S}/ntfy.click")"
check "replay 2: ALERT quiet line logged" grep -q 'ALERT class=quiet pool=macos kind=ok' "${S}/sup.err"
check_is "replay 2: alert= cleared" "" "$(slot alert)"

echo "-- replay 2026-12-01 (3): a supervisor restart mid-hour does not restart the clock"
reset
at 0 STUB_IP=192.168.64.3
since0="$(slot since)"
bg_run STUB_DATE_OFFSET=1800 STUB_IP=192.168.64.3 SWM_INTERVAL_S=30
wait_lines 'pass failed' "${S}/sup.err" 2
end_pid TERM
check "restart: run stopped on SIGTERM" test "${exited}${rc}" = 00
check_is "restart: since= survives the restart" "${since0}" "$(slot since)"
check_is "restart: fails counted across processes" 2 "$(slot fails)"
check_is "restart: no page at 30 min" 0 "$(pushes)"
at 3601 STUB_IP=192.168.64.3
check_is "restart: the page comes 1 hour after the first fail" 1 "$(pushes)"

echo "-- the page is sent on time while the backoff sleeps"
reset
mkdir -p "${S}/state"
printf 'name=\nid=\nfails=3\nalert=\njob=0\nsince=%s\ncause=firewall\n' "$(($(date +%s) - 3595))" >"${S}/state/slot"
stale_pf
SECONDS=0
bg_run SWM_BACKOFF_S=30
wait_for "${S}/ntfy.log"
took="${SECONDS}"
check "on time: page within 15 s, not after the 30 s backoff" test "${took}" -lt 15
check "on time: the sleep was cut to the deadline" grep -q 'page due in [0-9]* s' "${S}/sup.err"
check_is "on time: one pass only" 1 "$(count 'swm-macos-runner: pass failed' "${S}/sup.err")"
check_is "on time: M-FIREWALL" 1 "$(alerts 'firewall guard')"
end_pid TERM

echo "-- overdue page that ntfy refuses: normal pause, no spin, retried later"
reset
mkdir -p "${S}/state"
printf 'name=\nid=\nfails=3\nalert=\njob=0\nsince=%s\ncause=disk\n' "$(($(date +%s) - 4000))" >"${S}/state/slot"
bg_run STUB_NTFY_FAIL=1 STUB_DF_AVAIL_KB="${LOWDF}" SWM_BACKOFF_S=30
wait_for "${S}/ntfy.log"
sleep 2
check_is "refused overdue: one try, then the backoff" 1 "$(pushes)"
check_is "refused overdue: alert= stays empty" "" "$(slot alert)"
end_pid TERM
STUB_DF_AVAIL_KB="${LOWDF}" sup once
check_is "refused overdue: the next pass sends it" 2 "$(pushes)"
check_is "refused overdue: alert=disk once delivered" disk "$(slot alert)"

echo "-- a cause change does not reset the clock; the page names the latest cause"
reset
stale_pf
at 0
touch "${S}/pf.ok"
at 1200 STUB_DF_AVAIL_KB="${LOWDF}"
at 2400 STUB_CLONE_HANG=1
check_is "cause change: no page yet" 0 "$(pushes)"
at 3650 STUB_DF_AVAIL_KB="${LOWDF}"
check_is "cause change: one page" 1 "$(pushes)"
check "cause change: names the latest cause (disk)" grep -q 'macOS VM disk is below 60 GB' "${S}/ntfy.log"
check_is "cause change: fails counts every kind" 4 "$(slot fails)"
check_is "cause change: alert=disk" disk "$(slot alert)"

echo "-- a fixed notice that ntfy refused is retried by the next runner up"
reset
mkdir -p "${S}/state"
printf 'name=\nid=\nfails=4\nalert=firewall\njob=0\nsince=1\ncause=firewall\n' >"${S}/state/slot"
STUB_NTFY_FAIL=1 sup once
check_is "refused ok: alert= stays set" firewall "$(slot alert)"
check_is "refused ok: but the clock is reset" 0 "$(slot since)"
sup once
check_is "refused ok: next runner up sends it" 2 "$(alerts 'fixed. A runner is up again')"
check_is "refused ok: alert= cleared" "" "$(slot alert)"
sup once
check_is "refused ok: no third send" 2 "$(alerts 'fixed')"
echo "-- an undelivered fixed notice is dropped when a new incident starts, so the new one can page"
reset
mkdir -p "${S}/state"
printf 'name=\nid=\nfails=0\nalert=firewall\njob=0\nsince=0\ncause=\n' >"${S}/state/slot"
at 0 STUB_NO_IP=1
check_is "new incident: alert= dropped" "" "$(slot alert)"
at 3601 STUB_NO_IP=1
check_is "new incident: pages" 1 "$(alerts 'runners keep failing to start')"

echo "-- a runner that dies at once is not up: the clock runs on and pages"
reset
at 0 STUB_JOB_FAIL=1
at 3601 STUB_JOB_FAIL=1
check_is "dies at once: one M-START page" 1 "$(alerts 'runners keep failing to start')"

echo "-- a runner still up at the first idle check ends the incident while its job runs"
reset
mkdir -p "${S}/state"
printf 'name=\nid=\nfails=5\nalert=start\njob=0\nsince=1\ncause=start\n' >"${S}/state/slot"
STUB_JOB_HANG=1 SWM_UPDATE_IDLE_CHECK_S=1 SWM_JOB_MAX_S=6 sup once &
pid=$!
wait_for "${S}/ntfy.log"
check "up at tick: the fixed notice comes while the job runs" test -e "${S}/up-$(vm_name)"
check_is "up at tick: since reset during the job" 0 "$(slot since)"
wait "${pid}"
check_is "up at tick: one fixed notice in all" 1 "$(pushes)"

echo "-- updater reload (A8): the marker makes the supervisor reload the updater's job"
UPD=com.smartwatermelon.swm-macos-runner-update
reset
mkdir -p "${S}/state"
: >"${S}/state/updater-reload"
: >"${S}/lc-loaded"
sup once
rc=$?
check "reload: pass still runs" test "${rc}" -eq 0
check_is "reload: launchctl calls" "print gui/501/${UPD}|bootout gui/501/${UPD}|print gui/501/${UPD}|bootstrap gui/501 ${WORK}/upd.plist|" \
  "$(tr '\n' '|' <"${S}/launchctl.argv")"
check_not "reload: marker removed after success" test -e "${S}/state/updater-reload"
check "reload: logged" grep -q "reloaded ${UPD} because its plist changed" "${S}/sup.err"
check "reload: before the sweep" test "$(grep -n '^tart list' "${S}/order.log" | head -1 | cut -d: -f1)" -eq 1
reset
mkdir -p "${S}/state"
: >"${S}/state/updater-reload"
sup once
check_is "reload, not loaded: bootstrap only" "print gui/501/${UPD}|bootstrap gui/501 ${WORK}/upd.plist|" "$(tr '\n' '|' <"${S}/launchctl.argv")"
reset
mkdir -p "${S}/state"
: >"${S}/state/updater-reload"
: >"${S}/lc-loaded"
STUB_LC_RUNNING=1 sup once
rc=$?
check_is "reload while the updater runs: print only, no bootout" "" "$(grep -v "^print gui/501/${UPD}\$" "${S}/launchctl.argv")"
check "reload while the updater runs: checked again before deferring" test "$(count . "${S}/launchctl.argv")" -ge 2
check "reload while the updater runs: marker kept" test -e "${S}/state/updater-reload"
check "reload while the updater runs: the pass goes on" test "${rc}" -eq 0
reset
mkdir -p "${S}/state"
: >"${S}/state/updater-reload"
at 0 STUB_LC_BOOTSTRAP_FAIL=1
rc=$?
check "reload fails: the pass fails" test "${rc}" -ne 0
check "reload fails: marker kept" test -e "${S}/state/updater-reload"
check_is "reload fails: no clone" 0 "$(clones)"
check_is "reload fails: cause=start" start "$(slot cause)"
check "reload fails: logged" grep -q "could not bootstrap ${UPD}" "${S}/sup.err"
at 3601 STUB_LC_BOOTSTRAP_FAIL=1
check_is "reload fails for 1 hour: one M-START page" 1 "$(alerts 'runners keep failing to start')"
at 3700
check_not "reload works again: marker removed" test -e "${S}/state/updater-reload"
check_is "reload works again: fixed notice" "4 2" "$(prios)"
reset
sup once
check_not "no marker: no launchctl call" test -e "${S}/launchctl.argv"

# --- Start order (incident 2026-12-02): the Linux runners' network first, and the ordered rebuild hand-off.
GWLOG="${S}/net-order.log"
REQ="${S}/net/rebuild-request"
ACK="${S}/net/macos-ack"
netorder() { tr '\n' '|' <"${GWLOG}" 2>/dev/null; }
booted() { count '^run --no-graphics ' "${S}/tart.argv"; }
# req_put BEAT_AGE: a rebuild request from the Linux supervisor whose last beat is BEAT_AGE seconds old.
req_put() {
  local t
  t="$(date +%s)"
  mkdir -p "${S}/net"
  printf 'id=1700000000\nphase=drain\nat=%s\nbeat=%s\n' "${t}" "$((t - $1))" >"${REQ}"
}

echo "-- gate_waits_for_linux_gateway: no macOS VM boots until a host interface holds 192.168.64.1"
reset
STUB_GW_AFTER=3 sup once
rc=$?
check "gate: exit 0" test "${rc}" -eq 0
check_is "gate: three misses, then the gateway, then tart run" "ifconfig no|ifconfig no|ifconfig no|ifconfig yes|run|" "$(netorder)"
check "gate: the clone came before the wait" grep -q '^clone ' "${S}/tart.argv"
check "gate: wait logged" grep -q "gateway 192.168.64.1 is on no host interface; waiting up to 600 s" "${S}/sup.err"
check "gate: gateway seen logged" grep -q "gateway 192.168.64.1 is on a host interface; going on" "${S}/sup.err"
check_not "gate: no gave-up marker" test -e "${S}/state/linux-gw-gave-up"
check_is "gate: a good pass, no fail counted" 0 "$(slot fails)"
check_is "gate: no push" 0 "$(pushes)"

echo "-- gate_present_no_wait: with the gateway there, one check and no wait"
reset
sup once
check_is "present: one check, then tart run" "ifconfig yes|run|" "$(netorder)"
check_not "present: no wait logged" grep -q 'waiting up to' "${S}/sup.err"

echo "-- gate_wait_bounded: the gateway never comes; start anyway once, then no wait until it is back"
reset
SECONDS=0
STUB_NO_GW=1 SWM_LINUX_GW_WAIT_S=1 sup once
rc=$?
took="${SECONDS}"
check "bounded: exit 0" test "${rc}" -eq 0
check "bounded: ended within the bound" test "${took}" -lt 8
check_is "bounded: the VM booted" 1 "$(booted)"
check "bounded: decoy 192.168.64.10 did not count" grep -q 'did not come within 1 s; starting the macOS VM anyway' "${S}/sup.err"
check "bounded: gave-up marker" test -e "${S}/state/linux-gw-gave-up"
check_is "bounded: not a failed pass" 0 "$(slot fails)"
/bin/rm -f "${GWLOG}"
SECONDS=0
STUB_NO_GW=1 SWM_LINUX_GW_WAIT_S=100 sup once
took="${SECONDS}"
check "bounded: the next pass does not wait again" test "${took}" -lt 8
check_is "bounded: next pass checks once and boots" "ifconfig no|run|" "$(netorder)"
check "bounded: not waiting again logged" grep -q 'not waiting again until it is back' "${S}/sup.err"
sup once
check_not "bounded: marker removed once the gateway is back" test -e "${S}/state/linux-gw-gave-up"

echo "-- gate_default_off: with SWM_LINUX_GW_WAIT_S unset, no wait happens and the VM boots with no Linux gateway"
reset
STUB_NO_GW=1 env -u SWM_LINUX_GW_WAIT_S /bin/bash "${SCRIPT}" once 2>>"${S}/sup.err"
rc=$?
check "default off: exit 0" test "${rc}" -eq 0
check_is "default off: no ifconfig call, the VM boots" "run|" "$(netorder)"
check_is "default off: the VM booted" 1 "$(booted)"
check_not "default off: no wait logged" grep -q 'waiting up to' "${S}/sup.err"
check_not "default off: no gave-up marker" test -e "${S}/state/linux-gw-gave-up"
check_is "default off: not a failed pass" 0 "$(slot fails)"

echo "-- gate_switch_off: SWM_LINUX_GW_WAIT_S=0 or an empty SWM_LINUX_GW turns the wait off"
reset
STUB_NO_GW=1 SWM_LINUX_GW_WAIT_S=0 sup once
check_is "off by 0: no ifconfig call, the VM boots" "run|" "$(netorder)"
check_not "off by 0: no wait logged" grep -q 'Linux runners. gateway' "${S}/sup.err"
reset
STUB_NO_GW=1 SWM_LINUX_GW='' sup once
check_is "off by empty address: no ifconfig call, the VM boots" "run|" "$(netorder)"

echo "-- gate_ifconfig_fails: an unreadable interface list is not a missing gateway"
reset
STUB_IFCONFIG_FAIL=1 sup once
check_is "ifconfig fails: the VM boots" 1 "$(booted)"
check "ifconfig fails: logged" grep -q 'ifconfig failed; cannot check' "${S}/sup.err"

echo "-- rebuild_hold: a live request -> answer released, no tart run until the request ends"
reset
req_put 0
sup once &
pid=$!
wait_for "${ACK}"
sleep 0.6
check_is "hold: no VM booted while the request lives" 0 "$(booted)"
check "hold: answer names the request" grep -qx 'req=1700000000' "${ACK}"
check "hold: answer says released" grep -qx 'state=released' "${ACK}"
check "hold: logged" grep -q 'asked for an ordered network rebuild (request 1700000000)' "${S}/sup.err"
/bin/rm -f "${REQ}"
wait "${pid}"
rc=$?
check "hold: exit 0" test "${rc}" -eq 0
check_is "hold: the VM booted after the request ended" 1 "$(booted)"
check "hold: end logged" grep -q 'rebuild request 1700000000 ended' "${S}/sup.err"
check_is "hold: not a failed pass" 0 "$(slot fails)"

echo "-- rebuild_hold_image_build: a missing image is not built while the request lives"
reset
printf 'other-vm\n' >"${S}/vms"
req_put 0
sup once &
pid=$!
wait_for "${ACK}"
sleep 0.4
check_not "hold build: no build while the request lives" test -e "${S}/build.log"
/bin/rm -f "${REQ}"
wait "${pid}"
check "hold build: built after the request ended" test -e "${S}/build.log"

echo "-- rebuild_stale: a request with no Linux beat for SWM_NET_STALE_S is ignored"
reset
req_put 5000
SECONDS=0
sup once
took="${SECONDS}"
check "stale: no hold" test "${took}" -lt 8
check_is "stale: the VM booted" 1 "$(booted)"
check_not "stale: no answer written" test -e "${ACK}"
check "stale: logged" grep -q 'rebuild request 1700000000 has had no beat for 1200 s or more; ignored' "${S}/sup.err"

echo "-- rebuild_hold_bounded: SWM_NET_HOLD_MAX_S caps the hold"
reset
req_put 0
SECONDS=0
# 2 s, not 1: with a 1-second clock, a cap of 1 can already be over at the first check, and the hold never starts.
SWM_NET_HOLD_MAX_S=2 sup once
took="${SECONDS}"
check "hold cap: ended within the bound" test "${took}" -lt 8
check_is "hold cap: the VM booted" 1 "$(booted)"
check "hold cap: logged" grep -q 'rebuild request 1700000000 still open after 2 s; going on' "${S}/sup.err"

check "hold cap: request id remembered" grep -qx 1700000000 "${S}/state/rebuild-capped"
check "hold cap: released answer withdrawn" grep -qx 'state=capped' "${ACK}"
/bin/rm -f "${GWLOG}"
# SWM_GW empty: the in-job gateway checks would add their own ifconfig lines to the gate's log.
STUB_JOB_HANG=1 SWM_UPDATE_IDLE_CHECK_S=1 SWM_JOB_MAX_S=3 SWM_NET_HOLD_MAX_S=1 SWM_GW='' sup once
check_is "hold cap: the same request holds no later VM start" "ifconfig yes|run|" "$(netorder)"
check_not "hold cap: the same request ends no later runner" grep -q 'network rebuild requested and runner' "${S}/sup.err"
check "hold cap: job ran to SWM_JOB_MAX_S" grep -q 'reached SWM_JOB_MAX_S' "${S}/sup.err"

echo "-- gate_bad_wait_value: a typo in SWM_LINUX_GW_WAIT_S falls back to the default (0, off)"
reset
STUB_NO_GW=1 SWM_LINUX_GW_WAIT_S=10m sup once
check "bad value: logged" grep -q "SWM_LINUX_GW_WAIT_S='10m' is not whole seconds; using 0" "${S}/sup.err"
check_is "bad value: no wait, the VM boots" "run|" "$(netorder)"
check_not "bad value: no wait logged" grep -q 'waiting up to' "${S}/sup.err"
reset
STUB_NO_GW=1 SWM_LINUX_GW_WAIT_S=08 sup once
check_not "leading zero: no arithmetic error" grep -q 'value too great for base' "${S}/sup.err"
check "leading zero: 08 is 8 s" grep -q 'waiting up to 8 s' "${S}/sup.err"

echo "-- rebuild_idle_runner: a request while the runner idles -> runner DELETEd, VM ended"
reset
STUB_JOB_HANG=1 SWM_UPDATE_IDLE_CHECK_S=1 sup once &
pid=$!
wait_for "${S}/in-job"
req_put 0
wait "${pid}"
rc=$?
check "rebuild idle: exit 0" test "${rc}" -eq 0
check_is "rebuild idle: runner DELETEd before the VM stop" "tart exec-i|curl DELETE 4242|tart stop|tart delete|" \
  "$(sed -n '/exec-i/,$p' "${S}/order.log" | tr '\n' '|')"
check "rebuild idle: logged" grep -q 'network rebuild requested and runner 4242 idle (DELETE: HTTP 204)' "${S}/sup.err"
check "rebuild idle: not counted" grep -q 'ended idle for the Linux network rebuild; not counted' "${S}/sup.err"
check_is "rebuild idle: slot cleared, not a failure" "//0/0" "$(slot name)/$(slot id)/$(slot job)/$(slot fails)"
check_is "rebuild idle: no push" 0 "$(pushes)"

echo "-- rebuild_busy_runner: a request while the runner runs a job -> the job is never cut short"
reset
STUB_JOB_HANG=1 STUB_DELETE_BUSY=1 SWM_UPDATE_IDLE_CHECK_S=1 SWM_JOB_MAX_S=4 sup once &
pid=$!
wait_for "${S}/in-job"
req_put 0
wait "${pid}"
check "rebuild busy: job ran to SWM_JOB_MAX_S" grep -q 'reached SWM_JOB_MAX_S' "${S}/sup.err"
check "rebuild busy: refusal logged" grep -q 'network rebuild requested but runner 4242 not deleted (HTTP 422' "${S}/sup.err"
check_not "rebuild busy: not ended idle" grep -q 'ended idle for the Linux network rebuild' "${S}/sup.err"

echo "-- defect_1_request_seen_fast: a request during a job is read every SWM_NET_CHECK_S, not every 300 s"
# Drill 12:14:58: the Linux side's rebuild request lived about 80 s; the 300 s check never saw it, so the VM ran on.
reset
SECONDS=0
STUB_JOB_HANG=1 SWM_NET_CHECK_S=1 SWM_UPDATE_IDLE_CHECK_S=300 sup once &
pid=$!
wait_for "${S}/in-job"
req_put 0
wait "${pid}"
took="${SECONDS}"
check "fast request: ended long before SWM_JOB_MAX_S" test "${took}" -lt 12
check "fast request: logged" grep -q 'network rebuild requested and runner 4242 idle (DELETE: HTTP 204)' "${S}/sup.err"
check_not "fast request: did not reach SWM_JOB_MAX_S" grep -q 'reached SWM_JOB_MAX_S' "${S}/sup.err"
check "fast request: VM deleted" grep -q '^delete mimolette-macos-' "${S}/tart.argv"

echo "-- rebuild_busy_delete_paced: the first DELETE at once, then only every SWM_UPDATE_IDLE_CHECK_S"
reset
STUB_JOB_HANG=1 STUB_DELETE_BUSY=1 SWM_NET_CHECK_S=1 SWM_UPDATE_IDLE_CHECK_S=300 SWM_JOB_MAX_S=5 sup once &
pid=$!
wait_for "${S}/in-job"
req_put 0
wait "${pid}"
# One paced DELETE during the job, plus teardown's after it (unpaced, one per second, it would be about 6).
check_is "paced: one DELETE in a 5 s job, plus teardown's" 2 "$(count '^DELETE .*/actions/runners/4242 ' "${S}/requests.log")"
check "paced: job ran to SWM_JOB_MAX_S" grep -q 'reached SWM_JOB_MAX_S' "${S}/sup.err"

echo "-- rebuild_delete_error_not_paced: a failure other than 422 is retried at the next SWM_NET_CHECK_S"
reset
STUB_JOB_HANG=1 STUB_DELETE_FAIL=1 SWM_NET_CHECK_S=1 SWM_UPDATE_IDLE_CHECK_S=300 SWM_JOB_MAX_S=5 sup once &
pid=$!
wait_for "${S}/in-job"
req_put 0
wait "${pid}"
n="$(count '^DELETE .*/actions/runners/4242 ' "${S}/requests.log")"
check "not paced: a 500 is retried on each check (${n} DELETEs in a 5 s job)" test "${n}" -ge 3

echo "-- defect_2_own_gateway_missing: while the VM runs and no host interface holds 192.168.65.1, report it"
# Drill 10:55:30: the Linux VMs took the shared bridge; the macOS VM ran on with no gateway, and nothing saw it.
FAULT="${S}/net/macos-gw-missing"
reset
STUB_JOB_HANG=1 SWM_NET_CHECK_S=1 SWM_JOB_MAX_S=10 sup once &
pid=$!
wait_for "${S}/in-job"
: >"${S}/no-mac-gw"
wait_for "${FAULT}"
check "own gateway: report written" grep -qx 'state=missing' "${FAULT}"
check "own gateway: report names the VM" grep -qE '^vm=mimolette-macos-[0-9]+$' "${FAULT}"
b1="$(sed -n 's/^beat=//p' "${FAULT}")"
sleep 2.5
b2="$(sed -n 's/^beat=//p' "${FAULT}")"
check "own gateway: beat renewed while it lasts" test "${b2}" -gt "${b1}"
/bin/rm -f "${S}/no-mac-gw"
wait "${pid}"
check_not "own gateway: report removed once the gateway is back" test -e "${FAULT}"
check_is "own gateway: missing logged once" 1 "$(count 'gateway 192.168.65.1 is on no host interface while VM' "${S}/sup.err")"
check "own gateway: back logged" grep -q 'gateway 192.168.65.1 is on a host interface again; fault report removed' "${S}/sup.err"
check_not "own gateway: the job was not ended for it" grep -q 'ended idle' "${S}/sup.err"
check_is "own gateway: no push" 0 "$(pushes)"
reset
: >"${S}/no-mac-gw"
STUB_JOB_HANG=1 SWM_NET_CHECK_S=1 SWM_JOB_MAX_S=2 SWM_GW='' sup once
check_not "own gateway off: no report with SWM_GW empty" test -e "${FAULT}"
reset
mkdir -p "${S}/net"
printf 'state=missing\nvm=mimolette-macos-1\nbeat=%s\n' "$(date +%s)" >"${FAULT}"
STUB_JOB_HANG=1 SWM_NET_CHECK_S=1 SWM_JOB_MAX_S=2 SWM_GW='' sup once
check_not "own gateway off: a report left from before is removed" test -e "${FAULT}"
reset
STUB_JOB_HANG=1 SWM_NET_CHECK_S=1 SWM_JOB_MAX_S=2 sup once
check_not "own gateway present: no report" test -e "${FAULT}"

echo "-- no_ip_with_own_gateway_missing: a VM that ran with no IP and no gateway is reported too (2026-12-02 15:34)"
reset
: >"${S}/no-mac-gw"
STUB_NO_IP=1 sup once
check "no IP, gateway missing: report written" grep -qx 'state=missing' "${FAULT}"
check_is "no IP, gateway missing: still a failed start" 1 "$(slot fails)"
reset
STUB_NO_IP=1 sup once
check_not "no IP, gateway present: no report" test -e "${FAULT}"

echo "-- answers_running_and_stopped: run mode tells the Linux supervisor it may start a VM, and that it stopped"
reset
mkdir -p "${S}/net"
printf 'req=\nstate=stopped\nbeat=1\n' >"${ACK}"
bg_run
wait_for "${S}/in-job"
check "answers: running while it runs" grep -qx 'state=running' "${ACK}"
end_pid TERM
check "answers: exited" test "${exited}${rc}" = 00
check "answers: stopped after SIGTERM" grep -qx 'state=stopped' "${ACK}"
check "answers: logged" grep -q 'answered stopped to the Linux supervisor' "${S}/sup.err"

echo "-- test-alert forms"
reset
printf 'NTFY_TOPIC=stubtopic\n' >"${S}/env"
NTFY_TOPIC='' SWM_ENV_FILE="${S}/env" sup test-alert
check_is "test-alert: quiet form is Priority 2" 2 "$(prios)"
check "test-alert: drill text" grep -qE '^SWM macOS runners drill: supervisor alert path \([0-9]{2}:[0-9]{2}\)\. No action needed\.$' "${S}/ntfy.log"
NTFY_TOPIC='' SWM_ENV_FILE="${S}/env" sup test-alert page
check_is "test-alert page: Priority 4 after the quiet one" "2 4" "$(prios)"
check "test-alert page: text" grep -qE '^SWM macOS runners drill: supervisor alert path \([0-9]{2}:[0-9]{2}\)\. Page-priority test: this one should make a sound\.$' "${S}/ntfy.log"
NTFY_TOPIC='' SWM_ENV_FILE="${S}/env" sup test-alert bogus
rc=$?
check "test-alert bogus: exit non-zero" test "${rc}" -ne 0
check_is "test-alert bogus: nothing sent" 2 "$(count . "${S}/ntfy.log")"
check_is "test-alert: no Click on a drill" "" "$(tr -d '\n' <"${S}/ntfy.click")"

echo "-- test-alert"
reset
printf 'NTFY_TOPIC=stubtopic\n' >"${S}/env"
NTFY_TOPIC='' SWM_ENV_FILE="${S}/env" sup test-alert
rc=$?
check "test-alert: exit 0" test "${rc}" -eq 0
check_is "test-alert: one alert" 1 "$(count . "${S}/ntfy.log")"
check_is "test-alert: touches no VM" 0 "$(count . "${S}/tart.argv")"
NTFY_TOPIC='' SWM_ENV_FILE="${S}/env" STUB_NTFY_FAIL=1 sup test-alert
rc=$?
check "test-alert: exit non-zero when ntfy fails" test "${rc}" -ne 0

echo "-- every push names the pool; every page link opens a runbook heading (A6); never writes a variable"
check "alerts: some were sent" test "$(count . "${STUB_NTFY_ALL}")" -gt 5
check_is "alerts: all start 'SWM macOS runners'" "$(count . "${STUB_NTFY_ALL}")" "$(count '^SWM macOS runners' "${STUB_NTFY_ALL}")"
links="$(cut -f1 "${STUB_NTFY_ALL}.click" | grep . | sort -u)"
check_is "links: five distinct page links seen" 5 "$(grep -c . <<<"${links}")"
while IFS= read -r l; do check "link opens a heading: ${l##*#}" link_ok "${l}"; done <<<"${links}"
check_not "links: a wrong anchor fails the check" link_ok "${RB}#7-alerts-and-log"
check_not "links: a wrong file fails the check" link_ok "${RB%.md}-x.md#7-alerts-and-logs"
check_is "launchctl: never names the supervisor's own job" 0 "$(count 'com\.smartwatermelon\.swm-macos-runner( |$)' "${STUB_LC_ALL}")"
check "launchctl: the reload tests did call it" test "$(count . "${STUB_LC_ALL}")" -gt 3
check_is "variables: no /actions/variables request in any case" 0 "$(count '/actions/variables' "${STUB_REQ_ALL}")"

exit "${fail}"
