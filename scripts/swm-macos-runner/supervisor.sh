#!/bin/bash
# macOS runner supervisor (launchd, gui/501): one Tart VM per job, one slot. Never writes SWM_MACOS_RUNNER.

# Usage: supervisor.sh run (loop until SIGTERM) | once (one pass, for tests) | test-alert (one drill alert).
set -uo pipefail
unset CDPATH

HERE="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=config.sh
. "${HERE}/config.sh"
# shellcheck source=lib.sh
. "${HERE}/lib.sh"
# install.sh copies github-app.sh next to this script; in the repo it lives in nos-runner/.
_gh_app="${HERE}/github-app.sh"
[[ -f "${_gh_app}" ]] || _gh_app="${HERE}/../nos-runner/github-app.sh"
# shellcheck source=../nos-runner/github-app.sh
. "${_gh_app}"

# launchd PATH is minimal, so prefer the Homebrew binary when it exists.
_default_bin() {
  if [[ -x "/opt/homebrew/bin/$1" ]]; then echo "/opt/homebrew/bin/$1"; else echo "$1"; fi
}
: "${TART_BIN:=$(_default_bin tart)}"
: "${DF_BIN:=df}"
: "${JQ_BIN:=$(_default_jq)}"
: "${SWM_BUILD_BIN:=${HERE}/image/build-image.sh}"
: "${LAUNCHCTL_BIN:=launchctl}"
: "${ID_BIN:=id}"
: "${RM_BIN:=rm}"
# Read only: the host's interface addresses (the Linux runners' gateway).
: "${IFCONFIG_BIN:=/sbin/ifconfig}"
# Page after this long of continuous failure (A2); the clock is SL_SINCE in the slot file, so a restart keeps it.
: "${SWM_PAGE_AFTER_S:=3600}"
# build-image.sh reads these from the environment.
export TART_BIN KILL_BIN SWM_IMAGE
# github-app.sh: the swm-runner key, never the NOS one.
GH_APP_KEY_SERVICE=swm-runner-app-key
GH_APP_KEY_ACCOUNT=smartwatermelon
export GH_APP_KEY_SERVICE GH_APP_KEY_ACCOUNT

GUEST_JOB=/usr/local/libexec/swm-runner/run-job.sh
VM_RE='^mimolette-macos-[0-9]+$'
SLOT_FILE="${SWM_STATE_DIR}/slot"
NOS_API_STATUS_FILE="${SWM_STATE_DIR}/api.status"
OUT_FILE="${SWM_STATE_DIR}/tart.out"
START_MARK="${SWM_STATE_DIR}/vm-start"
# update.sh writes this while it holds a new version back for a busy slot.
UPDATE_PENDING="${SWM_STATE_DIR}/update-pending"
# install.sh, run by update.sh, leaves this when the updater's plist changed; this job reloads the updater (A8).
RELOAD_MARK="${SWM_STATE_DIR}/updater-reload"
UPD_LABEL=com.smartwatermelon.swm-macos-runner-update
: "${SWM_UPD_PLIST:=${HOME}/Library/LaunchAgents/${UPD_LABEL}.plist}"
: "${SWM_RELOAD_WAIT_S:=30}"
RUNBOOK=https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/swm-macos-runner.md
# The Linux supervisor writes NET_REQ (id=, phase=, at=, beat=) while it rebuilds; this job answers in NET_ACK.
NET_REQ="${SWM_NET_DIR}/rebuild-request"
NET_ACK="${SWM_NET_DIR}/macos-ack"
# This job writes it while its VM runs and no host interface holds SWM_GW; the Linux supervisor counts each new beat.
NET_FAULT="${SWM_NET_DIR}/macos-gw-missing"
# Set once a gateway wait ran out; no later pass waits again until the gateway is seen.
GW_GAVE_UP="${SWM_STATE_DIR}/linux-gw-gave-up"
# The id of a request that outlived SWM_NET_HOLD_MAX_S: it holds no later VM and ends no later runner.
REQ_CAPPED="${SWM_STATE_DIR}/rebuild-capped"
REQ_ID=""
STALE_LOGGED=""
# Per job: GW_DOWN=1 while SWM_GW is missing; the request whose DELETE was last sent, and when; the last slow check.
GW_DOWN=0
GW_LOGGED=""
REB_REQ=""
REB_AT=0
SLOW_AT=0
# Check steps for the job in progress (whole seconds, checked in run_job).
UI_S=300
NOS_TOKEN=""
TOKEN_AT=0
SL_NAME=""
SL_ID=""
SL_FAILS=0
SL_ALERT=""
SL_JOB=0
SL_SINCE=0
SL_CAUSE=""
KIND=""
REASON=""
HUNG=0
TOKEN_FAIL=0
UP_SEEN=0
VM=""
STOP=0
ABORT_OK=0
SLEEP_PID=""
API_CODE=000
# 1 once this pass's update_wait gave up: the update is stuck, so do not end idle runners for it.
UPDATE_GAVE_UP=0
# 1 when bounded_check ended an idle runner; IDLE_WHY says why (update or idle-max).
IDLE_ENDED=0
IDLE_WHY=""
# When this runner got its JIT config, and whether its SWM_IDLE_MAX_S refusal is already logged.
JIT_AT=0
IDLE_REFUSAL_LOGGED=0

running() { [[ "${STOP}" -eq 0 ]]; }
now() { date +%s; }
api_code() { API_CODE="$(cat "${NOS_API_STATUS_FILE}" 2>/dev/null)" || API_CODE=000; }

# Slot: name= VM, id= runner, fails=, alert= KIND paged, job= 1 in a job, since= incident start epoch, cause= last fail KIND.
slot_save() {
  printf 'name=%s\nid=%s\nfails=%s\nalert=%s\njob=%s\nsince=%s\ncause=%s\n' \
    "${SL_NAME}" "${SL_ID}" "${SL_FAILS}" "${SL_ALERT}" "${SL_JOB}" "${SL_SINCE}" "${SL_CAUSE}" >"${SLOT_FILE}"
}
slot_load() {
  local k v
  SL_NAME=""
  SL_ID=""
  SL_FAILS=0
  SL_ALERT=""
  SL_JOB=0
  SL_SINCE=0
  SL_CAUSE=""
  [[ -f "${SLOT_FILE}" ]] || return 0
  while IFS='=' read -r k v; do
    case "${k}" in
      name) SL_NAME="${v}" ;;
      id)
        if [[ -z "${v}" || "${v}" =~ ^[0-9]+$ ]]; then
          SL_ID="${v}"
        else
          log "ignoring non-numeric runner id '${v}' in ${SLOT_FILE}"
        fi
        ;;
      fails) [[ "${v}" =~ ^[0-9]+$ ]] && SL_FAILS="${v}" ;;
      alert) SL_ALERT="${v}" ;;
      job) SL_JOB="${v:-0}" ;;
      since) [[ "${v}" =~ ^[0-9]+$ ]] && SL_SINCE="${v}" ;;
      cause) SL_CAUSE="${v}" ;;
      *) ;;
    esac
  done <"${SLOT_FILE}"
}

# tt LIMIT ARGS...: one bounded tart call; a time-out sets HUNG (the removable-volume TCC hang shows this way).
tt() {
  local lim="$1" rc=0
  shift
  bounded "${lim}" "${TART_BIN}" "$@" || rc=$?
  if [[ "${rc}" -eq 124 ]]; then HUNG=1; fi
  return "${rc}"
}
# set_fail KIND REASON: record why the pass failed; returns 1 so callers can end with it.
set_fail() {
  KIND="$1"
  REASON="$2"
  return 1
}

# Installation tokens last 60 min and a job may last 6 h: mint again after 50 min.
ensure_token() {
  local t
  t="$(now)"
  if [[ -n "${NOS_TOKEN}" && $((t - TOKEN_AT)) -lt 3000 ]]; then return 0; fi
  if ! NOS_TOKEN="$(app_token "${SWM_APP_ID}" "${SWM_INSTALLATION_ID}")"; then
    NOS_TOKEN=""
    TOKEN_FAIL=1
    log "cannot mint a swm-runner installation token"
    return 1
  fi
  TOKEN_AT="${t}"
}
# delete_runner ID: 0 when deleted (2xx) or already gone (404).
delete_runner() {
  [[ -n "$1" ]] || return 0
  ensure_token || return 1
  gh_api DELETE "/orgs/${SWM_ORG}/actions/runners/$1" >/dev/null 2>&1
  api_code
  [[ "${API_CODE}" =~ ^(2[0-9][0-9]|404)$ ]] && return 0
  log "runner $1: delete failed (HTTP ${API_CODE}); will retry"
  return 1
}

# destroy_vm NAME: stop, then delete. Refuses any name that is not one of ours.
destroy_vm() {
  if [[ ! "$1" =~ ${VM_RE} ]]; then
    log "refusing to delete VM '$1': not mimolette-macos-<epoch>"
    return 1
  fi
  tt "${SWM_STOP_LIMIT_S}" stop "$1" || true
  if [[ -n "${RUN_PID}" && "$1" == "${VM}" ]]; then wait_run || true; fi
  if ! tt "${SWM_DELETE_LIMIT_S}" delete "$1"; then
    log "could not delete VM $1"
    return 1
  fi
  log "deleted VM $1"
}

# list_vms: local VM names into VMS.
list_vms() {
  VMS=""
  SWM_OUT="${OUT_FILE}" tt "${SWM_LIST_LIMIT_S}" list --source local --quiet || return 1
  VMS="$(cat "${OUT_FILE}")"
}

# sweep: delete every mimolette-macos-* VM and deregister the recorded runner. No slot starts until both are gone.
sweep() {
  local v left=0
  SL_JOB=0
  slot_save
  list_vms || set_fail start "tart list failed" || return 1
  while IFS= read -r v; do
    [[ "${v}" =~ ${VM_RE} ]] || continue
    log "sweep: removing leftover VM ${v}"
    destroy_vm "${v}" || left=1
  done <<<"${VMS}"
  if [[ "${left}" -eq 1 ]]; then set_fail start "a leftover mimolette-macos VM could not be deleted" || return 1; fi
  SL_NAME=""
  if [[ -n "${SL_ID}" ]]; then
    delete_runner "${SL_ID}" || {
      slot_save
      if [[ "${TOKEN_FAIL}" -eq 1 ]]; then set_fail key "cannot mint a swm-runner token" || return 1; fi
      set_fail start "runner ${SL_ID} from the last slot is still registered" || return 1
    }
    SL_ID=""
  fi
  slot_save
}

# update_wait: wait up to SWM_UPDATE_WAIT_S for update.sh to install; SIGTERM ends it.
update_wait() {
  local deadline t
  [[ -e "${UPDATE_PENDING}" ]] || return 0
  t="$(now)"
  deadline=$((t + SWM_UPDATE_WAIT_S))
  log "update pending; waiting up to ${SWM_UPDATE_WAIT_S} s for update.sh to install it"
  while running; do
    if [[ ! -e "${UPDATE_PENDING}" ]]; then
      log "update installed or withdrawn; continuing"
      return 0
    fi
    t="$(now)"
    if [[ "${t}" -ge "${deadline}" ]]; then
      log "update still pending after ${SWM_UPDATE_WAIT_S} s; continuing"
      UPDATE_GAVE_UP=1
      return 0
    fi
    sleep "${SWM_UPDATE_POLL_S}" &
    SLEEP_PID=$!
    wait "${SLEEP_PID}" 2>/dev/null
    SLEEP_PID=""
  done
  return 1
}

# host_has ADDR: 0 when a host interface holds IPv4 ADDR, 1 when none does, 2 when ifconfig fails. Names no interface.
host_has() {
  local out
  out="$("${IFCONFIG_BIN}" 2>/dev/null)" || return 2
  awk -v a="$1" '$1 == "inet" && $2 == a { f = 1 } END { exit !f }' <<<"${out}"
}

# req_live: true when the Linux supervisor's rebuild request exists and its beat is under SWM_NET_STALE_S old. Sets REQ_ID.
req_live() {
  local k v beat=""
  REQ_ID=""
  [[ -f "${NET_REQ}" ]] || return 1
  while IFS='=' read -r k v; do
    case "${k}" in
      id) REQ_ID="${v}" ;;
      beat) beat="${v}" ;;
      *) ;;
    esac
  done <"${NET_REQ}"
  if [[ ! "${REQ_ID}" =~ ^[0-9]+$ || ! "${beat}" =~ ^[0-9]+$ ]]; then
    if [[ "${STALE_LOGGED}" != garbled ]]; then log "ignoring ${NET_REQ}: no numeric id= or beat="; fi
    STALE_LOGGED=garbled
    return 1
  fi
  if (($(now) - beat >= SWM_NET_STALE_S)); then
    # A crashed or stopped Linux supervisor stops the beat; the macOS runner then goes on alone.
    if [[ "${STALE_LOGGED}" != "${REQ_ID}" ]]; then
      log "rebuild request ${REQ_ID} has had no beat for ${SWM_NET_STALE_S} s or more; ignored"
    fi
    STALE_LOGGED="${REQ_ID}"
    return 1
  fi
  if [[ "$(cat "${REQ_CAPPED}" 2>/dev/null || true)" == "${REQ_ID}" ]]; then
    if [[ "${STALE_LOGGED}" != "capped-${REQ_ID}" ]]; then log "rebuild request ${REQ_ID} already held a VM start for ${SWM_NET_HOLD_MAX_S} s; ignored"; fi
    STALE_LOGGED="capped-${REQ_ID}"
    return 1
  fi
}

# psleep SECS: a sleep that SIGTERM ends at once.
psleep() {
  sleep "$1" &
  SLEEP_PID=$!
  if running; then wait "${SLEEP_PID}" 2>/dev/null; else kill "${SLEEP_PID}" 2>/dev/null; fi
  SLEEP_PID=""
}

# net_gate: run just before a Tart VM boots (job VM or image build). Never fails the pass; returns 1 only on SIGTERM.

# 1. A live rebuild request: answer "released" and hold (at most SWM_NET_HOLD_MAX_S), so the Linux network starts first.

# 2. Wait up to SWM_LINUX_GW_WAIT_S for a host interface with SWM_LINUX_GW. When it runs out, start anyway, once.

#    Off by default (SWM_LINUX_GW_WAIT_S=0, since 2026-12-15); 600 turns it on.
net_gate() {
  local t t0 held="" gw_dl=0 rc wait_s="${SWM_LINUX_GW_WAIT_S}"
  # Anything but whole seconds uses the default (now 0, rule off), so a typo changes nothing.
  if [[ ! "${wait_s}" =~ ^[0-9]+$ ]]; then
    log "SWM_LINUX_GW_WAIT_S='${wait_s}' is not whole seconds; using 0"
    wait_s=0
  fi
  # Base 10: bash reads 010 as octal and refuses 08.
  wait_s=$((10#${wait_s}))
  t0="$(now)"
  while running; do
    t="$(now)"
    if req_live && ((t - t0 < SWM_NET_HOLD_MAX_S)); then
      if [[ "${held}" != "${REQ_ID}" ]]; then
        log "the Linux runners asked for an ordered network rebuild (request ${REQ_ID}); no macOS VM starts until it ends"
      fi
      held="${REQ_ID}"
      printf 'req=%s\nstate=released\nbeat=%s\n' "${REQ_ID}" "${t}" >"${NET_ACK}" || log "cannot write ${NET_ACK}"
      psleep "${SWM_NET_POLL_S}"
      continue
    fi
    if [[ -n "${held}" ]]; then
      if req_live; then
        log "rebuild request ${held} still open after ${SWM_NET_HOLD_MAX_S} s; going on, and ignoring it from now on"
        printf '%s\n' "${held}" >"${REQ_CAPPED}" || log "cannot write ${REQ_CAPPED}"
        # Withdraw "released": the Linux side must not start on it while this VM boots.
        printf 'req=%s\nstate=capped\nbeat=%s\n' "${held}" "${t}" >"${NET_ACK}" || log "cannot write ${NET_ACK}"
      else
        log "rebuild request ${held} ended"
      fi
      held=""
    fi
    [[ -n "${SWM_LINUX_GW}" && "${wait_s}" -gt 0 ]] || return 0
    host_has "${SWM_LINUX_GW}"
    rc=$?
    if [[ "${rc}" -eq 0 ]]; then
      if [[ -e "${GW_GAVE_UP}" || "${gw_dl}" -gt 0 ]]; then log "the Linux runners' gateway ${SWM_LINUX_GW} is on a host interface; going on"; fi
      if [[ -e "${GW_GAVE_UP}" ]]; then "${RM_BIN}" -f "${GW_GAVE_UP}"; fi
      return 0
    fi
    if [[ "${rc}" -eq 2 ]]; then
      log "ifconfig failed; cannot check for the Linux runners' gateway, so not waiting"
      return 0
    fi
    if [[ -e "${GW_GAVE_UP}" ]]; then
      log "the Linux runners' gateway ${SWM_LINUX_GW} is still on no host interface; not waiting again until it is back"
      return 0
    fi
    if [[ "${gw_dl}" -eq 0 ]]; then
      gw_dl=$((t + wait_s))
      log "the Linux runners' gateway ${SWM_LINUX_GW} is on no host interface; waiting up to ${wait_s} s so their network starts first"
    fi
    if [[ "${t}" -ge "${gw_dl}" ]]; then
      log "the Linux runners' gateway ${SWM_LINUX_GW} did not come within ${wait_s} s; starting the macOS VM anyway"
      : >"${GW_GAVE_UP}" || log "cannot write ${GW_GAVE_UP}"
      return 0
    fi
    psleep "${SWM_NET_POLL_S}"
  done
  return 1
}

pf_ok_fresh() {
  local hit
  [[ -f "${SWM_PF_OK_FILE}" ]] || return 1
  hit="$(find "${SWM_PF_OK_FILE}" -mmin -10 2>/dev/null)" || return 1
  [[ -n "${hit}" ]]
}
# self_checks: pf, then disk, then the image (built here when missing).
self_checks() {
  local gb
  pf_ok_fresh || set_fail firewall "ok file ${SWM_PF_OK_FILE} is missing or older than 10 min" || return 1
  gb=""
  if SWM_OUT="${OUT_FILE}" bounded "${SWM_DF_LIMIT_S}" "${DF_BIN}" -Pk "${SWM_DISK_PATH}"; then
    gb="$(awk 'NR == 2 { print int($4 / 1048576) }' "${OUT_FILE}")"
  fi
  if [[ ! "${gb}" =~ ^[0-9]+$ ]]; then set_fail disk "df on ${SWM_DISK_PATH} failed or timed out" || return 1; fi
  if [[ "${gb}" -lt "${SWM_MIN_FREE_GB}" ]]; then
    set_fail disk "${gb} GB free on ${SWM_DISK_PATH}, below ${SWM_MIN_FREE_GB} GB" || return 1
  fi
  if [[ -n "${SWM_IMAGE}" ]] && grep -qxF -- "${SWM_IMAGE}" <<<"${VMS}"; then return 0; fi
  running || return 1
  # The build boots a Tart VM too, so it waits at the same gate as a job VM.
  net_gate || return 1
  log "image ${SWM_IMAGE:-<unset>} is missing; building it"
  ABORT_OK=1
  bounded "${SWM_BUILD_LIMIT_S}" /bin/bash "${SWM_BUILD_BIN}" || {
    ABORT_OK=0
    set_fail start "image ${SWM_IMAGE:-<unset>} could not be built" || return 1
  }
  ABORT_OK=0
}

# probe ready|v6: the guest agent answers | the IPv6 ok file is newer than this VM's start.
probe() {
  case "$1" in
    # Not tt: an exec time-out while the guest boots is a slow start, not a hung tart.
    ready) bounded "${SWM_EXEC_LIMIT_S}" "${TART_BIN}" exec "${VM}" /usr/bin/true ;;
    v6) [[ -f "${SWM_PF_OK_FILE_V6}" && "${SWM_PF_OK_FILE_V6}" -nt "${START_MARK}" ]] ;;
    *) return 1 ;;
  esac
}
# wait_until LIMIT STEP PROBE: retry probe PROBE every STEP s until it succeeds or LIMIT s pass.
wait_until() {
  local deadline t
  t="$(now)"
  deadline=$((t + $1))
  while running; do
    probe "$3" && return 0
    t="$(now)"
    [[ "${t}" -lt "${deadline}" ]] || return 1
    sleep "$2"
  done
  return 1
}

# start_vm: clone and boot VM, wait for its IP, its guest agent and the IPv6 block.
start_vm() {
  local ip
  running || return 1
  # From here to the end of the job, SIGTERM ends the tart call in progress; teardown then runs.
  ABORT_OK=1
  VM="mimolette-macos-$(now)"
  SL_NAME="${VM}"
  slot_save
  tt "${SWM_CLONE_LIMIT_S}" clone "${SWM_IMAGE}" "${VM}" || set_fail start "tart clone failed" || return 1
  running || return 1
  # Checked here, not before the clone (up to 600 s): the VM network comes up with tart run.
  net_gate || return 1
  : >"${START_MARK}"
  # run stays up until the VM stops: the ip wait bounds its start, wait_run its end.
  "${TART_BIN}" run --no-graphics "${VM}" </dev/null >/dev/null 2>&1 &
  RUN_PID=$!
  # A few seconds over the --wait, so tart's own limit fires first.
  if ! SWM_OUT="${OUT_FILE}" tt $((SWM_IP_LIMIT_S + 10)) ip --wait "${SWM_IP_LIMIT_S}" "${VM}"; then
    # The 2026-12-02 15:34 case: the VM ran with no gateway. Report it only while tart run is alive.
    if [[ -n "${RUN_PID}" ]] && kill -0 "${RUN_PID}" 2>/dev/null; then gw_watch; fi
    set_fail start "no IP within ${SWM_IP_LIMIT_S} s" || return 1
  fi
  # The pf rules cover only this subnet: any other address means the LAN block may not apply to this VM.
  ip="$(tr -d '[:space:]' <"${OUT_FILE}")"
  if [[ ! "${ip}" =~ ^192\.168\.65\.[0-9]+$ ]]; then
    log "VM ${VM} has IP '${ip}', outside 192.168.65.0/24"
    set_fail network "VM ${VM} has IP '${ip}', not on the guarded 192.168.65.0/24" || return 1
  fi
  wait_until "${SWM_READY_LIMIT_S}" "${SWM_READY_STEP_S}" ready ||
    set_fail start "tart exec not ready within ${SWM_READY_LIMIT_S} s" || return 1
  wait_until "${SWM_V6_LIMIT_S}" "${SWM_V6_STEP_S}" v6 ||
    set_fail firewall "IPv6 ok file ${SWM_PF_OK_FILE_V6} not renewed within ${SWM_V6_LIMIT_S} s of the VM start" || return 1
}

# gw_watch: during a job, check this runner's own gateway. Missing: write NET_FAULT with a new beat. Present: remove it.

# The Linux supervisor counts each new beat toward the ordered rebuild (it owns the request and its 2-in-24-h limit).
gw_watch() {
  local rc t
  GW_DOWN=0
  if [[ -z "${SWM_GW}" ]]; then
    # Turned off: a report left from before must not keep the Linux side's fault (and start freeze) alive.
    if [[ -e "${NET_FAULT}" ]]; then "${RM_BIN}" -f "${NET_FAULT}"; fi
    return 0
  fi
  host_has "${SWM_GW}"
  rc=$?
  if [[ "${rc}" -eq 1 ]]; then
    GW_DOWN=1
    t="$(now)"
    printf 'state=missing\nvm=%s\nbeat=%s\n' "${VM}" "${t}" >"${NET_FAULT}" || log "cannot write ${NET_FAULT}"
    if [[ "${GW_LOGGED}" != "${VM}" ]]; then
      log "gateway ${SWM_GW} is on no host interface while VM ${VM} runs; reported to the Linux supervisor for an ordered rebuild"
      GW_LOGGED="${VM}"
    fi
  elif [[ "${rc}" -eq 0 && -e "${NET_FAULT}" ]]; then
    "${RM_BIN}" -f "${NET_FAULT}"
    log "gateway ${SWM_GW} is on a host interface again; fault report removed"
    GW_LOGGED=""
  fi
}

# bounded_check: runs every BOUNDED_CHECK_S during a job (the smaller of SWM_NET_CHECK_S and SWM_UPDATE_IDLE_CHECK_S).

# Fast, on every call: the own gateway (gw_watch) and the rebuild request (a file).

# Slow, every SWM_UPDATE_IDLE_CHECK_S: an update is pending, or SWM_IDLE_MAX_S has passed.

# Either way it DELETEs the runner (422 if busy); 0 = 2xx: end the VM.

# Before 2026-12-03 the request was read only every 300 s, and the Linux side's rebuild lived about 80 s.
bounded_check() {
  local why age=0 t
  t="$(now)"
  gw_watch
  # runner_up acts once per runner (UP_SEEN) and makes no GitHub call, so the 15 s tick adds no API calls.

  # SWM_UPDATE_IDLE_CHECK_S after the handoff, a runner whose VM still has its gateway counts as up: the incident ends.
  if [[ "${GW_DOWN}" -eq 0 ]] && ((t - JIT_AT >= UI_S)); then runner_up; fi
  [[ -n "${SL_ID}" ]] || return 1
  if req_live; then
    # The Linux runners wait for this VM to go; a job is never cut short (GitHub refuses the DELETE with 422).

    # The first DELETE for a request goes at once; after a 422, again every SWM_UPDATE_IDLE_CHECK_S.
    if [[ "${REB_REQ}" == "${REQ_ID}" ]] && ((t - REB_AT < UI_S)); then return 1; fi
    why=rebuild
  else
    ((t - SLOW_AT >= UI_S)) || return 1
    SLOW_AT="${t}"
    if [[ -e "${UPDATE_PENDING}" && "${UPDATE_GAVE_UP}" -eq 0 ]]; then
      why=update
    else
      [[ "${SWM_IDLE_MAX_S}" =~ ^[0-9]+$ && "${SWM_IDLE_MAX_S}" -gt 0 && "${JIT_AT}" -gt 0 ]] || return 1
      age=$((t - JIT_AT))
      [[ "${age}" -ge "${SWM_IDLE_MAX_S}" ]] || return 1
      why=idle-max
    fi
  fi
  running || return 1
  API_CODE=000
  # 404 can mean no access, so it is not proof of idle. One slot: no others_up guard as in nos-runner.
  if delete_runner "${SL_ID}" && [[ "${API_CODE}" != 404 ]]; then
    if [[ "${why}" == rebuild ]]; then
      log "network rebuild requested and runner ${SL_ID} idle (DELETE: HTTP ${API_CODE}); ending VM ${VM} so the Linux network starts first"
    elif [[ "${why}" == update ]]; then
      log "update pending and runner ${SL_ID} idle (DELETE: HTTP ${API_CODE}); ending VM ${VM} so the update installs"
    else
      log "runner ${SL_ID} idle for ${age} s (limit ${SWM_IDLE_MAX_S} s); ending VM ${VM}"
    fi
    SL_ID=""
    slot_save
    IDLE_ENDED=1
    IDLE_WHY="${why}"
    return 0
  fi
  if [[ "${why}" == rebuild ]]; then
    # Paced only after a 422 (a job runs): any other failure (5xx, timeout) is retried at the next check.
    if [[ "${API_CODE}" == 422 ]]; then
      REB_REQ="${REQ_ID}"
      REB_AT="${t}"
    fi
    log "network rebuild requested but runner ${SL_ID} not deleted (HTTP ${API_CODE}; 422 = it runs a job); waiting for the job"
  elif [[ "${why}" == update ]]; then
    log "update pending but runner ${SL_ID} not deleted (HTTP ${API_CODE}; 422 = it runs a job); waiting for the job"
  elif [[ "${IDLE_REFUSAL_LOGGED}" -eq 0 ]]; then
    # Log once per runner: a busy runner refuses every SWM_UPDATE_IDLE_CHECK_S until its job ends.
    log "idle past SWM_IDLE_MAX_S but runner ${SL_ID} not deleted (HTTP ${API_CODE}; 422 = it runs a job); waiting for the job"
    IDLE_REFUSAL_LOGGED=1
  fi
  return 1
}

# run_job: mint last, so a VM that never boots leaves no registration behind. The JIT reaches tart on fd 3 (a pipe).
run_job() {
  local body resp jit id rc=0 nc_s
  running || return 1
  ensure_token || set_fail key "cannot mint a swm-runner token" || return 1
  body="$(printf '{"name":"%s","runner_group_id":1,"labels":["%s"],"work_folder":"_work"}' "${VM}" "${SWM_LABEL}")"
  if ! resp="$(gh_api POST "/orgs/${SWM_ORG}/actions/runners/generate-jitconfig" "${body}" 2>/dev/null)"; then
    api_code
    set_fail start "generate-jitconfig failed (HTTP ${API_CODE})" || return 1
  fi
  id="$(printf '%s' "${resp}" | "${JQ_BIN}" -er '.runner.id' 2>/dev/null)" || id=""
  jit="$(printf '%s' "${resp}" | "${JQ_BIN}" -er '.encoded_jit_config' 2>/dev/null)" || jit=""
  resp=""
  SL_ID="${id}"
  slot_save
  if [[ -z "${id}" || -z "${jit}" ]]; then
    jit=""
    set_fail start "generate-jitconfig reply lacks runner.id or encoded_jit_config" || return 1
  fi
  SL_JOB=1
  slot_save
  log "runner ${VM} (id ${id}) handed its JIT config"
  exec 3< <(printf '%s' "${jit}")
  jit=""
  ABORT_OK=1
  IDLE_ENDED=0
  IDLE_WHY=""
  IDLE_REFUSAL_LOGGED=0
  UP_SEEN=0
  JIT_AT="$(now)"
  SLOW_AT="${JIT_AT}"
  REB_REQ=""
  REB_AT=0
  GW_DOWN=0
  if [[ ! "${SWM_IDLE_MAX_S}" =~ ^[0-9]+$ ]]; then
    log "SWM_IDLE_MAX_S='${SWM_IDLE_MAX_S}' is not whole seconds; no idle limit for runner ${VM}"
  fi
  # Whole seconds, at least 1, or the default: a typo must not switch the checks off.
  UI_S=300
  if [[ "${SWM_UPDATE_IDLE_CHECK_S}" =~ ^[1-9][0-9]*$ ]]; then UI_S="${SWM_UPDATE_IDLE_CHECK_S}"; fi
  nc_s=15
  if [[ "${SWM_NET_CHECK_S}" =~ ^[1-9][0-9]*$ ]]; then nc_s="${SWM_NET_CHECK_S}"; fi
  if [[ "${nc_s}" -gt "${UI_S}" ]]; then nc_s="${UI_S}"; fi
  running && BOUNDED_CHECK_S="${nc_s}" SWM_IN=/dev/fd/3 \
    bounded "${SWM_JOB_MAX_S}" "${TART_BIN}" exec -i "${VM}" /bin/bash "${GUEST_JOB}" || rc=$?
  ABORT_OK=0
  exec 3<&-
  JIT_AT=0
  SL_JOB=0
  slot_save
  if [[ "${STOP}" -eq 1 ]]; then return 1; fi
  # Ended idle (pending update or SWM_IDLE_MAX_S): neutral, like the SWM_JOB_MAX_S case below.
  if [[ "${IDLE_ENDED}" -eq 1 ]]; then
    runner_up
    if [[ "${IDLE_WHY}" == rebuild ]]; then
      log "runner ${VM} ended idle for the Linux network rebuild; not counted"
    elif [[ "${IDLE_WHY}" == update ]]; then
      log "runner ${VM} ended idle for the pending update; not counted"
    else
      log "runner ${VM} ended idle after SWM_IDLE_MAX_S; not counted"
    fi
    return 0
  fi
  # An idle JIT runner reaches SWM_JOB_MAX_S every 6 h: neutral, so it never counts as a fail or a recovery.
  if [[ "${rc}" -eq 124 ]]; then
    runner_up
    log "runner ${VM} reached SWM_JOB_MAX_S (${SWM_JOB_MAX_S} s); not counted"
    return 0
  fi
  [[ "${rc}" -eq 0 ]] || set_fail start "runner exited with status ${rc}" || return 1
  runner_up
  log "runner ${VM} finished its job"
}

# teardown: stop and delete the VM, deregister the runner; a failed DELETE keeps id= for the next sweep.
teardown() {
  ABORT_OK=0
  if [[ -n "${VM}" ]]; then
    if destroy_vm "${VM}"; then SL_NAME=""; fi
    VM=""
  fi
  RUN_PID=""
  if [[ -n "${SL_ID}" ]] && delete_runner "${SL_ID}"; then SL_ID=""; fi
  SL_JOB=0
  slot_save
}

# page_text KIND: the page for the cause KIND (spec v2 table, word for word).
page_text() {
  local p="SWM macOS runners:" j="Jobs move to GitHub-hosted runners."
  case "$1" in
    firewall) echo "${p} the firewall guard that keeps job VMs off the home network is not confirmed, so no runner starts. ${j} Read the guard log." ;;
    network) echo "${p} a job VM got an address outside the guarded network, so no runner starts. ${j} On MIMOLETTE run: container system start" ;;
    disk) echo "${p} the macOS VM disk is below 60 GB free or did not answer, so no runner starts. ${j} Free disk space." ;;
    hung) echo "${p} Tart is stuck waiting for a permission click, so no runner starts. ${j} On MIMOLETTE's screen, click Allow." ;;
    key) echo "${p} the supervisor cannot sign in to GitHub, so no runner starts. ${j} Check its key in the Keychain." ;;
    *) echo "${p} runners keep failing to start. ${j} Read the log: tail -f ~/Library/Logs/swm-macos-runner.log" ;;
  esac
}
# page_link KIND: the runbook section the page opens (ntfy Click).
page_link() {
  case "$1" in
    network) echo "${RUNBOOK}#11-a-job-vm-is-on-the-wrong-network" ;;
    disk) echo "${RUNBOOK}#12-disk-low-on-the-macos-vm-disk" ;;
    hung) echo "${RUNBOOK}#5-the-tcc-allow-and-how-a-hang-shows-up" ;;
    key) echo "${RUNBOOK}#1-credentials" ;;
    *) echo "${RUNBOOK}#7-alerts-and-logs" ;;
  esac
}

# page_due: one page per incident once the failure has lasted SWM_PAGE_AFTER_S; it names the cause of the latest failed pass.
page_due() {
  local age
  [[ "${SL_SINCE}" -gt 0 && -z "${SL_ALERT}" ]] || return 0
  age=$(($(now) - SL_SINCE))
  [[ "${age}" -ge "${SWM_PAGE_AFTER_S}" ]] || return 0
  notify 4 "${SL_CAUSE:-start}" "$(page_text "${SL_CAUSE}")" "$(page_link "${SL_CAUSE}")"
  # Set only when ntfy took it, so the next failed pass or wake-up retries the page.
  if notify_ok; then SL_ALERT="${SL_CAUSE:-start}"; fi
  slot_save
}

# runner_up: a runner is up and waiting for (or running) a job, the only thing that ends an incident (spec v2, the 1-hour clock).
runner_up() {
  [[ "${UP_SEEN}" -eq 0 ]] || return 0
  UP_SEEN=1
  if [[ "${SL_SINCE}" -gt 0 ]]; then log "runner ${VM} is up; failing since $((($(now) - SL_SINCE) / 60)) min, clock reset"; fi
  SL_FAILS=0
  SL_SINCE=0
  SL_CAUSE=""
  if [[ -n "${SL_ALERT}" ]]; then
    notify 2 ok "SWM macOS runners: fixed. A runner is up again."
    # Clear only when ntfy took it, so the next runner up retries the quiet message.
    if notify_ok; then SL_ALERT=""; fi
  fi
  slot_save
}

# fail_pass: count the fail and start the clock on the first one; any later cause keeps the clock running.
fail_pass() {
  local age
  # A time-out anywhere in the pass beats the generic start KIND, so a hang does not flap between the two.
  if [[ "${KIND}" == start && "${HUNG}" -eq 1 ]]; then KIND=hung; fi
  if [[ "${SL_SINCE}" -eq 0 ]]; then
    # fails=0 with alert= set: the last incident ended but its fixed notice failed. fails>0: state from before since=.
    if [[ -n "${SL_ALERT}" && "${SL_FAILS}" -eq 0 ]]; then
      log "the fixed notice for the last incident (${SL_ALERT}) never reached ntfy; dropped for this new incident"
      SL_ALERT=""
    fi
    SL_SINCE="$(now)"
  fi
  SL_FAILS=$((SL_FAILS + 1))
  SL_CAUSE="${KIND}"
  age=$(($(now) - SL_SINCE))
  log "pass failed (${KIND}, try ${SL_FAILS}, failing for ${age} s): ${REASON}"
  if [[ -n "${SL_ALERT}" ]]; then
    log "ALERT class=none pool=macos kind=${KIND} (paged for this incident: ${SL_ALERT})"
  fi
  slot_save
  page_due
}

# reload_updater: RELOAD_MARK says the updater's plist changed; boot that job out and in. Never this job's own label.
reload_updater() {
  local uid out i
  [[ -e "${RELOAD_MARK}" ]] || return 0
  uid="$("${ID_BIN}" -u)" || set_fail start "cannot read the uid to reload ${UPD_LABEL}" || return 1
  if out="$("${LAUNCHCTL_BIN}" print "gui/${uid}/${UPD_LABEL}" 2>/dev/null)"; then
    # A bootout now could cut install.sh short in the updater run that left the marker: wait a little, then defer to a later pass.
    for ((i = 0; i < SWM_RELOAD_WAIT_S; i += 1)); do
      grep -qE '^[[:space:]]*state = running$' <<<"${out}" || break
      sleep 1
      out="$("${LAUNCHCTL_BIN}" print "gui/${uid}/${UPD_LABEL}" 2>/dev/null)" || out=""
    done
    if grep -qE '^[[:space:]]*state = running$' <<<"${out}"; then
      log "updater plist changed but ${UPD_LABEL} is running; reload waits for a later pass"
      return 0
    fi
    "${LAUNCHCTL_BIN}" bootout "gui/${uid}/${UPD_LABEL}" >/dev/null 2>&1 || true
    for ((i = 0; i < SWM_RELOAD_WAIT_S; i += 1)); do
      "${LAUNCHCTL_BIN}" print "gui/${uid}/${UPD_LABEL}" >/dev/null 2>&1 || break
      sleep 1
    done
  fi
  if ! "${LAUNCHCTL_BIN}" bootstrap "gui/${uid}" "${SWM_UPD_PLIST}" >/dev/null 2>&1; then
    log "could not bootstrap ${UPD_LABEL} from ${SWM_UPD_PLIST}; ${RELOAD_MARK} kept for the next pass"
    set_fail start "could not reload the updater's launchd job ${UPD_LABEL}" || return 1
  fi
  "${RM_BIN}" -f "${RELOAD_MARK}"
  log "reloaded ${UPD_LABEL} because its plist changed"
}

cmd_once() {
  local ok=1
  (umask 077 && mkdir -p "${SWM_STATE_DIR}") || {
    log "cannot create ${SWM_STATE_DIR}"
    return 1
  }
  (umask 077 && mkdir -p "${SWM_NET_DIR}") || log "cannot create ${SWM_NET_DIR}; the rebuild answer cannot be written"
  KIND=""
  REASON=""
  HUNG=0
  TOKEN_FAIL=0
  VM=""
  UPDATE_GAVE_UP=0
  slot_load
  # Between passes no job VM runs (one slot), so the updater reload cannot cut a job short.
  if reload_updater && sweep && running && update_wait && self_checks && start_vm && run_job; then ok=0; fi
  teardown
  if [[ "${STOP}" -eq 1 ]]; then
    log "stopped mid-pass; slot cleaned up"
    return 1
  fi
  if [[ "${ok}" -ne 0 ]]; then
    fail_pass
    return 1
  fi
  return 0
}

# ack_state STATE: this supervisor's answer outside a hold: running (it may start a VM) or stopped (it exited, VM gone).
ack_state() {
  local t
  t="$(now)"
  (umask 077 && mkdir -p "${SWM_NET_DIR}") || true
  printf 'req=\nstate=%s\nbeat=%s\n' "$1" "${t}" >"${NET_ACK}" || log "cannot write ${NET_ACK}"
}

# On SIGTERM: end the abortable tart call or build at once; the pass then tears the slot down.
cmd_run() {
  local pause left
  trap 'STOP=1
    [[ -z "${SLEEP_PID}" ]] || kill "${SLEEP_PID}" 2>/dev/null
    [[ "${ABORT_OK}" -ne 1 ]] || abort_bounded' TERM INT
  # An old "stopped" must not let the Linux side start while this runner may boot a VM.
  ack_state running
  while running; do
    cmd_once || true
    running || break
    slot_load
    pause="${SWM_INTERVAL_S}"
    if [[ "${SL_FAILS}" -ge 3 ]]; then
      pause="${SWM_BACKOFF_S}"
      log "${SL_FAILS} fails in a row; next pass in ${pause} s"
    fi
    # Wake at the page deadline, not up to SWM_BACKOFF_S after it. Overdue (ntfy refused): keep the pause, no spin.
    if [[ "${SL_SINCE}" -gt 0 && -z "${SL_ALERT}" && "${pause}" =~ ^[0-9]+$ ]]; then
      left=$((SL_SINCE + SWM_PAGE_AFTER_S - $(now)))
      if [[ "${left}" -gt 0 && "${left}" -lt "${pause}" ]]; then
        pause="${left}"
        log "page due in ${pause} s; next check then"
      fi
    fi
    sleep "${pause}" &
    SLEEP_PID=$!
    # A TERM before SLEEP_PID was set only set STOP; end the sleep here, or the loop waits out the whole pause.
    if running; then wait "${SLEEP_PID}" 2>/dev/null; else kill "${SLEEP_PID}" 2>/dev/null; fi
    SLEEP_PID=""
    running || break
    slot_load
    page_due
  done
  # The pass ended with teardown, so no VM of this runner is left. The Linux supervisor still checks for tart run.
  ack_state stopped
  log "stopping on SIGTERM; answered stopped to the Linux supervisor"
  exit 0
}

# test-alert [page]: one drill alert, quiet unless "page"; touches no VM or slot. Exit 0 only when ntfy accepted it.
cmd_test_alert() {
  local f="${SWM_ENV_FILE:-${HOME}/.config/nos-runner/env}" at prio=2 note="No action needed."
  case "${1:-}" in
    "") ;;
    page)
      prio=4
      note="Page-priority test: this one should make a sound."
      ;;
    *)
      log "test-alert: unknown form '$1'; use no argument or page"
      return 2
      ;;
  esac
  if [[ -z "${NTFY_TOPIC:-}" && -f "${f}" ]]; then
    NTFY_TOPIC="$(sed -n 's/^NTFY_TOPIC=//p' "${f}" | sed -n 1p)"
  fi
  if [[ -z "${NTFY_TOPIC:-}" ]]; then
    log "test-alert: no NTFY_TOPIC in the environment or ${f}"
    return 1
  fi
  at="$(date '+%H:%M')" || at="?"
  notify "${prio}" drill "SWM macOS runners drill: supervisor alert path (${at}). ${note}"
  notify_ok || return 1
  log "test-alert: sent"
}

case "${1:-}" in
  run) cmd_run ;;
  once)
    cmd_once
    exit $?
    ;;
  test-alert)
    cmd_test_alert "${2:-}"
    exit $?
    ;;
  *)
    echo "usage: supervisor.sh run|once|test-alert [page]" >&2
    exit 2
    ;;
esac
