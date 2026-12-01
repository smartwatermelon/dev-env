#!/bin/bash
# NOS runner supervisor (launchd, gui/501): keeps ephemeral runner VMs up; a failed self-check sets NOS_RUNNER=ubuntu-latest.

# Usage: supervisor.sh run (loop until SIGTERM) | once (one pass, for tests) | test-alert (one drill alert).
set -uo pipefail
unset CDPATH

HERE="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=SCRIPTDIR/config.sh
source "${HERE}/config.sh"
# shellcheck source=SCRIPTDIR/github-app.sh
source "${HERE}/github-app.sh"

# launchd PATH is minimal, so prefer the Homebrew binary when it exists.
_default_bin() {
  if [[ -x "/opt/homebrew/bin/$1" ]]; then echo "/opt/homebrew/bin/$1"; else echo "$1"; fi
}
CONTAINER_BIN="${CONTAINER_BIN:-$(_default_bin container)}"
CURL_BIN="${CURL_BIN:-curl}"
DF_BIN="${DF_BIN:-df}"
RM_BIN="${RM_BIN:-rm}"
JQ_BIN="${JQ_BIN:-$(_default_jq)}"
LAUNCHCTL_BIN="${LAUNCHCTL_BIN:-launchctl}"
SLEEP_BIN="${SLEEP_BIN:-sleep}"
# The only job the supervisor ever reloads. Its own label is never passed to launchctl.
UPD_LABEL="com.nightowlstudio.nos-runner-update"

# The supervisor only ever writes this value. The Cloudflare Worker is the only writer of mimolette.
VAR_BODY='{"name":"NOS_RUNNER","value":"ubuntu-latest","visibility":"private"}'
VAR_PATH="/orgs/${NOS_ORG}/actions/variables/NOS_RUNNER"
NOS_API_STATUS_FILE="${NOS_STATE_DIR}/api.status"
CTR_OUT="${NOS_STATE_DIR}/container.out"
NOS_TOKEN=""
TOKEN_AT=0
HAVE_TOKEN=0
SL_NAME=""
SL_ID=""
SL_FAILS=0
SL_STARTED=0
RUNNING=""
LS_OK=0
KIND=""
REASON=""
# Per pass: CAUSE names the latest failure for the page; START_FAILED, GH_SIDE and RELOAD_FAILED feed cmd_once.
CAUSE=""
START_FAILED=0
GH_SIDE=0
RELOAD_FAILED=0
INCIDENT_FILE="${NOS_STATE_DIR}/incident"
STOP=0
RESTART=0
SLEEP_PID=""
API_CODE=000

# running: true until SIGTERM/SIGINT (STOP) or SIGHUP (RESTART). Both end a pass the same way: nothing new is minted or started.
running() { [[ "${STOP}" -eq 0 && "${RESTART}" -eq 0 ]]; }

log() {
  local ts
  ts="$(date '+%Y-%m-%dT%H:%M:%S%z')" || ts=unknown-time
  printf '%s supervisor: %s\n' "${ts}" "$*" >&2
}
now() { date +%s; }
# api_code: set API_CODE to the last HTTP status (000 when unknown).
api_code() { API_CODE="$(cat "${NOS_API_STATUS_FILE}" 2>/dev/null)" || API_CODE=000; }

# notify PRIORITY KIND MSG [CLICK]: 4 pages, 2 is quiet; CLICK is the ntfy tap-through link. Returns 0; NOTIFY_OK=1 when sent.
notify() {
  local prio="$1" kind="$2" msg="$3" click="${4:-}" class=quiet rc=0
  NOTIFY_OK=0
  if [[ "${prio}" -ge 4 ]]; then class=page; fi
  log "ALERT class=${class} pool=nos kind=${kind}"
  if [[ -z "${NTFY_TOPIC:-}" ]]; then
    log "warning: NTFY_TOPIC is unset; alert not sent: ${msg}"
    return 0
  fi
  if [[ ! "${NTFY_TOPIC}" =~ ^[A-Za-z0-9_.-]+$ ]]; then
    log "warning: NTFY_TOPIC has characters outside A-Za-z0-9_.-; alert not sent: ${msg}"
    return 0
  fi
  # The URL goes to curl on stdin so the topic never shows in ps.
  if [[ -n "${click}" ]]; then
    printf 'url = "%s/%s"\n' "${NTFY_BASE}" "${NTFY_TOPIC}" |
      "${CURL_BIN}" -fsS --max-time 20 -K - -H "Priority: ${prio}" -H "Click: ${click}" -d "${msg}" >/dev/null 2>&1 || rc=1
  else
    printf 'url = "%s/%s"\n' "${NTFY_BASE}" "${NTFY_TOPIC}" |
      "${CURL_BIN}" -fsS --max-time 20 -K - -H "Priority: ${prio}" -d "${msg}" >/dev/null 2>&1 || rc=1
  fi
  if [[ "${rc}" -eq 0 ]]; then
    NOTIFY_OK=1
  else
    log "ntfy delivery failed"
  fi
  return 0
}
# log_none KIND: an event that sends no push under alert rules v2 still logs its class.
log_none() { log "ALERT class=none pool=nos kind=$1"; }

# bounded SECS CMD...: run CMD in the background (stdout to CTR_OUT); kill it after SECS; return its status or 124.

# macOS bash 3.2 has no timeout(1). The 0.1 s poll lets a TERM trap run while CMD is still going.
bounded() {
  local secs="$1" pid ticks=0 rc=0
  shift
  "$@" >"${CTR_OUT}" 2>/dev/null &
  pid=$!
  while kill -0 "${pid}" 2>/dev/null; do
    if [[ "${ticks}" -ge $((secs * 10)) ]]; then
      kill -9 "${pid}" 2>/dev/null
      wait "${pid}" 2>/dev/null
      log "timed out after ${secs} s: ${1##*/} ${2:-}"
      return 124
    fi
    sleep 0.1
    ticks=$((ticks + 1))
  done
  wait "${pid}" 2>/dev/null || rc=$?
  return "${rc}"
}
ctr() { bounded "${NOS_CONTAINER_TIMEOUT}" "${CONTAINER_BIN}" "$@"; }

# Installation tokens last 60 min; mint a new one after 50. A failed mint is cause "key" for the 1-hour clock (cmd_once).
ensure_token() {
  local t
  t="$(now)"
  if [[ -n "${NOS_TOKEN}" && $((t - TOKEN_AT)) -lt 3000 ]]; then return 0; fi
  if ! NOS_TOKEN="$(app_token "${NOS_APP_ID}" "${NOS_INSTALLATION_ID}")"; then
    NOS_TOKEN=""
    log "cannot mint an installation token"
    return 1
  fi
  TOKEN_AT="${t}"
}

# Slot state, one file per slot: name= VM (empty: none), id= runner to deregister, fails=, started= epoch.

# slot_put N NAME ID FAILS STARTED
slot_put() { printf 'name=%s\nid=%s\nfails=%s\nstarted=%s\n' "$2" "$3" "$4" "$5" >"${NOS_STATE_DIR}/slot-$1"; }
# slot_load N: read the slot file into SL_NAME, SL_ID, SL_FAILS, SL_STARTED (no subshell).
slot_load() {
  local k v f="${NOS_STATE_DIR}/slot-$1"
  SL_NAME=""
  SL_ID=""
  SL_FAILS=0
  SL_STARTED=0
  [[ -f "${f}" ]] || return 0
  while IFS='=' read -r k v; do
    case "${k}" in
      name) SL_NAME="${v}" ;;
      id) SL_ID="${v}" ;;
      fails) SL_FAILS="${v:-0}" ;;
      started) SL_STARTED="${v:-0}" ;;
      *) ;;
    esac
  done <"${f}"
}

# Verified on container 1.7.1: `container ls` prints a header, then one VM per row with its name (--name) in column 1.
listed() { printf '%s\n' "${RUNNING}" | awk -v n="$1" 'NR > 1 && $1 == n { f = 1 } END { exit !f }'; }
listed_ours() { printf '%s\n' "${RUNNING}" | awk 'NR > 1 && $1 ~ /^mimolette-/ { print $1 }'; }
# refresh_ls: LS_OK=1 only when ls exits 0 and its output starts with the ID header; anything else is an apiserver fault.
refresh_ls() {
  local first="" rest
  LS_OK=0
  ctr ls || return 0
  read -r first rest <"${CTR_OUT}" || true
  if [[ "${first}" != ID ]]; then
    log "container ls printed no ID header; treating the apiserver as down"
    return 0
  fi
  RUNNING="$(cat "${CTR_OUT}")"
  LS_OK=1
}
free_gb() { "${DF_BIN}" -Pk "${NOS_DISK_PATH}" 2>/dev/null | awk 'NR == 2 { print int($4 / 1048576) }'; }
pf_ok_fresh() {
  local hit
  [[ -f "${NOS_PF_OK_FILE}" ]] || return 1
  hit="$(find "${NOS_PF_OK_FILE}" -mmin -10 2>/dev/null)" || return 1
  [[ -n "${hit}" ]]
}

# bad_vm_ip: print "NAME IP" for the first mimolette-* VM whose IPv4 (IP column) is outside 192.168.64.0/24.

# Verified IP form: 192.168.64.3/24. A row with no IPv4 there (no IP yet) is logged, not a failure. No IP column fails.
bad_vm_ip() {
  printf '%s\n' "${RUNNING}" | awk '
    NR == 1 { for (i = 1; i <= NF; i++) if ($i == "IP") c = i; if (!c) { print "header no-IP-column"; exit } next }
    $1 !~ /^mimolette-/ { next }
    $c !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/ { print $1 > "/dev/stderr"; next }
    $c !~ /^192\.168\.64\.[0-9]+(\/[0-9]+)?$/ { print $1 " " $c; exit }' 2>"${CTR_OUT}.noip"
  local noip=""
  if [[ -s "${CTR_OUT}.noip" ]]; then noip="$(tr '\n' ' ' <"${CTR_OUT}.noip")" || noip="?"; fi
  if [[ -n "${noip}" ]]; then log "VM with no IPv4 address in container ls yet: ${noip}"; fi
}
SUBNET_MARK="${NOS_STATE_DIR}/subnet-bad"

# local_check: no token needed. On failure set KIND (pf | apiserver | other), CAUSE (the page to send) and REASON.

# pf wins: it is the LAN guard. KIND drives the stop logic; CAUSE only picks the page text.
local_check() {
  local gb bad=""
  refresh_ls
  KIND=""
  if ! pf_ok_fresh; then
    KIND=pf
    CAUSE=firewall
    REASON="pf ok file ${NOS_PF_OK_FILE} is missing or older than 10 min"
  elif [[ "${LS_OK}" -ne 1 ]]; then
    KIND=apiserver
    CAUSE=container
    REASON="container apiserver does not answer (container ls failed or timed out)"
  elif [[ -f "${SUBNET_MARK}" ]] || {
    bad="$(bad_vm_ip)"
    [[ -n "${bad}" ]]
  }; then
    # Sticky: VMs started on the next pass would reach the LAN again. Remove the marker by hand once the network is fixed.
    if [[ -n "${bad}" ]]; then
      log_none subnet-marker
      printf '%s\n' "${bad}" >"${SUBNET_MARK}" || log "cannot write ${SUBNET_MARK}; the next pass may start VMs again"
    else
      bad="$(cat "${SUBNET_MARK}")" || bad="?"
    fi
    KIND=pf
    CAUSE=network
    REASON="VM ${bad} is outside 192.168.64.0/24, which the pf rules cover; remove ${SUBNET_MARK} once fixed"
    if [[ "${bad}" == "header no-IP-column" ]]; then REASON="container ls has no IP column; remove ${SUBNET_MARK} once checked"; fi
  elif ! running; then
    : # SIGTERM or SIGHUP: skip the slower checks; cmd_once returns next.
  elif [[ -z "${NOS_IMAGE}" ]] || ! ctr image inspect "${NOS_IMAGE}"; then
    KIND=other
    CAUSE=image
    REASON="image ${NOS_IMAGE:-<unset>} is missing"
  else
    gb="$(free_gb)"
    if [[ ! "${gb}" =~ ^[0-9]+$ ]] || [[ "${gb}" -lt "${NOS_MIN_FREE_GB}" ]]; then
      KIND=other
      CAUSE=disk
      REASON="free disk ${gb:-unknown} GB is below ${NOS_MIN_FREE_GB} GB"
    fi
  fi
  [[ -z "${KIND}" ]]
}

slots_ok() {
  local n
  for ((n = 1; n <= NOS_SLOTS; n += 1)); do
    slot_load "${n}"
    if [[ "${SL_FAILS}" -ge 3 ]]; then return 1; fi
  done
  return 0
}
reset_fails() {
  local n
  for ((n = 1; n <= NOS_SLOTS; n += 1)); do
    slot_load "${n}"
    slot_put "${n}" "${SL_NAME}" "${SL_ID}" 0 "${SL_STARTED}"
  done
}

# reconcile (needs a good ls): a gone VM gets an exited-N marker; deregister_pending judges the start from the DELETE result.

# An unnamed mimolette-* VM is stopped, so no more than NOS_SLOTS run.
reconcile() {
  local n name t known=" " c ours
  t="$(now)"
  for ((n = 1; n <= NOS_SLOTS; n += 1)); do
    slot_load "${n}"
    name="${SL_NAME}"
    [[ -n "${name}" ]] || continue
    if listed "${name}"; then
      known="${known}${name} "
      if [[ -f "${NOS_STATE_DIR}/dropped-${n}" ]] && stop_slot "${n}"; then
        "${RM_BIN}" -f "${NOS_STATE_DIR}/dropped-${n}"
        refresh_ls
      fi
      continue
    fi
    "${RM_BIN}" -f "${NOS_STATE_DIR}/dropped-${n}"
    log "slot ${n}: ${name} exited after $((t - SL_STARTED)) s"
    : >"${NOS_STATE_DIR}/exited-${n}"
    slot_put "${n}" "" "${SL_ID}" "${SL_FAILS}" "${SL_STARTED}"
  done
  ours="$(listed_ours)" || ours=""
  for c in ${ours}; do
    [[ "${known}" == *" ${c} "* ]] && continue
    log "stopping ${c}: running, but no slot names it"
    ctr stop "${c}" || log "container stop ${c} failed"
  done
}

# stop_slot N: clear name= only once the VM is gone (stop succeeded, or ls no longer lists it). id= stays to deregister.
stop_slot() {
  local n="$1" name
  slot_load "${n}"
  name="${SL_NAME}"
  [[ -n "${name}" ]] || return 0
  if ! ctr stop "${name}"; then
    refresh_ls
    if [[ "${LS_OK}" -ne 1 ]] || listed "${name}"; then
      log "slot ${n}: container stop ${name} failed; will retry"
      return 1
    fi
  fi
  log "slot ${n}: stopped ${name}"
  # The VM is gone, so a dropped-N marker would wrongly stop the next VM in this slot.
  "${RM_BIN}" -f "${NOS_STATE_DIR}/dropped-${n}"
  slot_load "${n}"
  slot_put "${n}" "" "${SL_ID}" "${SL_FAILS}" "${SL_STARTED}"
}

# runner_idle ID: true only when GitHub says busy=false, or the runner is gone (404). Unknown counts as busy.
runner_idle() {
  local resp busy
  [[ -n "$1" && "${HAVE_TOKEN}" -eq 1 ]] || return 1
  if ! resp="$(gh_api GET "/orgs/${NOS_ORG}/actions/runners/$1" 2>/dev/null)"; then
    api_code
    [[ "${API_CODE}" == 404 ]]
    return
  fi
  busy="$(printf '%s' "${resp}" | "${JQ_BIN}" -r '.busy' 2>/dev/null)" || return 1
  [[ "${busy}" == false ]]
}

stop_all_slots() {
  local n
  for ((n = 1; n <= NOS_SLOTS; n += 1)); do stop_slot "${n}" || true; done
}
# Busy VMs finish their job; the runner is ephemeral, so it exits after it.
stop_idle_slots() {
  local n name
  for ((n = 1; n <= NOS_SLOTS; n += 1)); do
    slot_load "${n}"
    name="${SL_NAME}"
    [[ -n "${name}" ]] || continue
    if runner_idle "${SL_ID}"; then
      # Cannot stop (apiserver down): delete the idle runner so the Worker sees it offline. A later good pass stops the VM.
      if ! stop_slot "${n}" && [[ "${HAVE_TOKEN}" -eq 1 ]] && delete_runner "${SL_ID}"; then
        : >"${NOS_STATE_DIR}/dropped-${n}"
        log "slot ${n}: ${name} could not be stopped; runner ${SL_ID} deleted, VM to stop on a later pass"
      fi
    else
      log "slot ${n}: ${name} is busy or unknown; left running"
    fi
  done
}

# delete_runner ID: 0 when deleted (API_CODE 2xx) or already gone (API_CODE 404).
delete_runner() {
  [[ -n "$1" ]] || return 0
  if [[ -z "${NOS_TOKEN:-}" ]]; then
    log "runner $1: delete skipped, no installation token; will retry"
    return 1
  fi
  gh_api DELETE "/orgs/${NOS_ORG}/actions/runners/$1" >/dev/null 2>&1
  api_code
  [[ "${API_CODE}" =~ ^(2[0-9][0-9]|404)$ ]] && return 0
  log "runner $1: delete failed (HTTP ${API_CODE}); will retry"
  return 1
}
# slot_up N: true when slot N has a VM and a registered runner and is not marked dropped. Clobbers SL_*.
slot_up() {
  slot_load "$1"
  [[ -n "${SL_NAME}" && -n "${SL_ID}" && ! -e "${NOS_STATE_DIR}/dropped-$1" ]]
}
# True when every slot except $1 is up. With NOS_SLOTS=1 there is no other slot, so the single slot may restart.
others_up() {
  local m
  for ((m = 1; m <= NOS_SLOTS; m += 1)); do
    [[ "${m}" -eq "$1" ]] || slot_up "${m}" || return 1
  done
  return 0
}
# Restart one stale slot per pass. Delete before stop: a job taken meanwhile gets HTTP 422 and keeps its VM.
# Remaining race: a job assigned before GitHub reports busy=true is lost (accepted 2026-11-18).
restart_stale_slots() {
  local n id name started age
  [[ "${NOS_IDLE_MAX_S}" -gt 0 ]] || return 0
  for ((n = 1; n <= NOS_SLOTS; n += 1)); do
    slot_load "${n}"
    name="${SL_NAME}"
    id="${SL_ID}"
    started="${SL_STARTED}"
    [[ -n "${name}" && -n "${id}" && "${started}" =~ ^[0-9]+$ ]] || continue
    age=$(($(now) - started))
    ((age >= NOS_IDLE_MAX_S)) || continue
    if ! others_up "${n}"; then
      # Log once per idle runner: passes run every ~30 s.
      if [[ "$(cat "${NOS_STATE_DIR}/deferred-${n}" 2>/dev/null || true)" != "${id}" ]]; then
        echo "${id}" >"${NOS_STATE_DIR}/deferred-${n}"
        log "slot ${n}: runner ${id} idle for ${age} s; restart deferred, another slot is down"
      fi
      return 0
    fi
    slot_load "${n}"
    runner_idle "${id}" || continue
    delete_runner "${id}" || continue
    "${RM_BIN}" -f "${NOS_STATE_DIR}/deferred-${n}"
    : >"${NOS_STATE_DIR}/dropped-${n}"
    log "slot ${n}: runner ${id} idle for ${age} s (limit ${NOS_IDLE_MAX_S} s); restarting"
    # refresh_ls keeps RUNNING accurate for later readers in this pass.
    if stop_slot "${n}"; then refresh_ls; fi
    return 0
  done
  return 0
}

# deregister_pending: delete runners whose VM is gone (name= empty, id= set). A failed DELETE keeps id= for retry.

# After a VM exit, the slot's fail count resets: 2xx and 404 both follow a finished job (see the comment inside).
deregister_pending() {
  local n id fails mark
  for ((n = 1; n <= NOS_SLOTS; n += 1)); do
    slot_load "${n}"
    id="${SL_ID}"
    [[ -n "${id}" && -z "${SL_NAME}" ]] || continue
    delete_runner "${id}" || continue
    fails="${SL_FAILS}"
    mark="${NOS_STATE_DIR}/exited-${n}"
    if [[ -f "${mark}" ]]; then
      # A JIT runner stays registered after its job, so 2xx is no sign it died first (2026-11-12 false failovers).
      fails=0
      if [[ "${API_CODE}" != 404 ]]; then log "slot ${n}: runner ${id} was still registered after its VM exited; deleted"; fi
      "${RM_BIN}" -f "${mark}"
    fi
    slot_put "${n}" "" "" "${fails}" "${SL_STARTED}"
  done
}

# set_ubuntu REASON: write ubuntu-latest only over mimolette or an unset/empty value; any other value is a manual hold.

# No push either way (alert rules v2 removed N3 and X1); both outcomes log their class. A failed GET (not 404) still writes.
set_ubuntu() {
  local resp cur=""
  ensure_token || return 1
  if resp="$(gh_api GET "${VAR_PATH}" 2>/dev/null)"; then
    cur="$(printf '%s' "${resp}" | "${JQ_BIN}" -r '.value // empty' 2>/dev/null)"
    if [[ "${cur}" == ubuntu-latest ]]; then return 0; fi
    if [[ -n "${cur}" && "${cur}" != mimolette ]]; then
      log "NOS_RUNNER held at ${cur}; not changed: $1"
      return 0
    fi
  else
    api_code
    [[ "${API_CODE}" == 404 ]] || log "GET NOS_RUNNER failed (HTTP ${API_CODE}); writing anyway"
  fi
  if ! gh_api PATCH "${VAR_PATH}" "${VAR_BODY}" >/dev/null 2>&1; then
    api_code
    if [[ "${API_CODE}" != 404 ]] ||
      ! gh_api POST "/orgs/${NOS_ORG}/actions/variables" "${VAR_BODY}" >/dev/null 2>&1; then
      api_code
      log "cannot set NOS_RUNNER=ubuntu-latest (HTTP ${API_CODE})"
      # Happens only while a check fails, so the 1-hour page names that cause. Blocked jobs are the watchdog's page.
      log_none variable-write
      return 1
    fi
  fi
  log "NOS_RUNNER set to ubuntu-latest (was ${cur:-unset}): $1"
  log_none failover
}

# remote_failover REASON: needs a token; later passes retry while the failure lasts. Returns 1 if NOS_RUNNER was not set.
remote_failover() {
  local rc=0
  [[ "${HAVE_TOKEN}" -eq 1 ]] || return 1
  set_ubuntu "$1" || rc=1
  deregister_pending
  return "${rc}"
}

# failover_idle REASON: set NOS_RUNNER first, then stop and deregister idle VMs. Returns 1 if NOS_RUNNER was not set.
failover_idle() {
  local rc=1
  if [[ "${HAVE_TOKEN}" -eq 1 ]] && set_ubuntu "$1"; then rc=0; fi
  stop_idle_slots
  if [[ "${HAVE_TOKEN}" -eq 1 ]]; then deregister_pending; fi
  return "${rc}"
}

# drop_minted N ID FAILS: deregister a runner minted for a VM that did not start. A failed delete keeps id= for retry.
drop_minted() {
  local id="$2"
  if delete_runner "${id}"; then id=""; fi
  slot_put "$1" "" "${id}" "$3" 0
}

# start_slot N: mint a JIT config and run one VM. The JIT goes in a 0600 env file, never argv; the file goes right after.
start_slot() {
  local n="$1" fails name body resp id jit envf t rc=0 stopped=0
  running || return 1
  slot_load "${n}"
  fails="${SL_FAILS}"
  t="$(now)"
  name="mimolette-${n}-${t}"
  body="$(printf '{"name":"%s","runner_group_id":1,"labels":["%s"],"work_folder":"_work"}' "${name}" "${NOS_LABEL}")"
  running || return 1
  if ! resp="$(gh_api POST "/orgs/${NOS_ORG}/actions/runners/generate-jitconfig" "${body}" 2>/dev/null)"; then
    api_code
    log "slot ${n}: generate-jitconfig failed (HTTP ${API_CODE})"
    # A GitHub-side error (5xx, 429, no reply) is not a failed start; the next pass retries. It neither starts nor ends an incident.
    case "${API_CODE}" in
      000 | 429 | 5[0-9][0-9]) GH_SIDE=1 ;;
      *)
        fails=$((fails + 1))
        START_FAILED=1
        ;;
    esac
    slot_put "${n}" "" "" "${fails}" 0
    return 1
  fi
  id="$(printf '%s' "${resp}" | "${JQ_BIN}" -er '.runner.id' 2>/dev/null)" || id=""
  jit="$(printf '%s' "${resp}" | "${JQ_BIN}" -er '.encoded_jit_config' 2>/dev/null)" || jit=""
  resp=""
  if ! running; then
    jit=""
    drop_minted "${n}" "${id}" "${fails}"
    return 1
  fi
  if [[ -z "${id}" || -z "${jit}" ]]; then
    log "slot ${n}: generate-jitconfig reply lacks runner.id or encoded_jit_config"
    START_FAILED=1
    drop_minted "${n}" "${id}" $((fails + 1))
    return 1
  fi
  envf="${NOS_STATE_DIR}/jit-${n}.env"
  "${RM_BIN}" -f "${envf}"
  if ! (umask 077 && printf 'NOS_JIT=%s\n' "${jit}" >"${envf}"); then
    rc=1
  elif ! running; then
    stopped=1
  else
    ctr run -d --rm --name "${name}" -c "${NOS_CPUS}" -m "${NOS_MEMORY}" --env-file "${envf}" "${NOS_IMAGE}" || rc=$?
  fi
  "${RM_BIN}" -f "${envf}"
  jit=""
  if [[ "${stopped}" -eq 1 ]]; then
    drop_minted "${n}" "${id}" "${fails}"
    return 1
  fi
  if [[ "${rc}" -ne 0 ]]; then
    # A timed-out run may still have booted the VM; the next reconcile stops it as unnamed.
    log "slot ${n}: container run failed (rc ${rc}, try $((fails + 1)))"
    START_FAILED=1
    drop_minted "${n}" "${id}" $((fails + 1))
    return 1
  fi
  # fails= stays until deregister_pending sees this runner take a job (see there).
  slot_put "${n}" "${name}" "${id}" "${fails}" "${t}"
  log "slot ${n}: started ${name} (runner ${id})"
}

tend_slots() {
  local n ours
  for ((n = 1; n <= NOS_SLOTS; n += 1)); do
    running || return 0
    slot_load "${n}"
    [[ -z "${SL_NAME}" ]] || continue
    # A start would overwrite id=; deregister_pending must delete the old runner first.
    if [[ -n "${SL_ID}" ]]; then
      log "slot ${n}: runner ${SL_ID} is still registered; not restarting until it is deleted"
      continue
    fi
    ours="$(listed_ours | grep -c . || true)"
    if [[ "${ours}" -ge "${NOS_SLOTS}" ]]; then
      log "slot ${n}: ${ours} mimolette VMs already listed; not starting another"
      continue
    fi
    if start_slot "${n}"; then
      slot_load "${n}"
      RUNNING="${RUNNING}"$'\n'"${SL_NAME}"
    fi
  done
}

# pass_body: one pass. Returns 1 on a failed self-check, token or slot check (CAUSE set), or when a signal cut it short.
pass_body() {
  local ok=1
  local_check || ok=0
  if [[ "${LS_OK}" -eq 1 ]]; then reconcile; fi
  # The LAN guard may be off: stop every VM now, before anything that needs the network or a token.
  if [[ "${ok}" -eq 0 && "${KIND}" == pf ]]; then stop_all_slots; fi
  running || return 1
  HAVE_TOKEN=0
  if ensure_token; then HAVE_TOKEN=1; fi
  running || return 1
  if [[ "${ok}" -eq 0 ]]; then
    log "self-check failed: ${REASON}"
    if [[ "${KIND}" == pf ]]; then
      remote_failover "${REASON}" || true
    else
      failover_idle "${REASON}" || true
    fi
    return 1
  fi
  running || return 1
  if [[ "${HAVE_TOKEN}" -ne 1 ]]; then
    log "no installation token; no new slots this pass"
    CAUSE=key
    return 1
  fi
  deregister_pending
  restart_stale_slots
  running || return 1
  if ! slots_ok; then
    log "self-check failed: a slot failed 3 starts in a row"
    CAUSE=start
    # Keep the counts until NOS_RUNNER is set, so the next pass retries the failover.
    if failover_idle "a slot failed 3 starts in a row"; then reset_fails; fi
    return 1
  fi
  tend_slots
  if ! slots_ok; then
    log "self-check failed: a slot failed 3 starts in a row"
    CAUSE=start
    # Keep the counts until NOS_RUNNER is set, so the next pass retries the failover.
    if failover_idle "a slot failed 3 starts in a row"; then reset_fails; fi
    return 1
  fi
  return 0
}

# The 1-hour clock (alert rules v2): incident file since= (epoch of the first failed pass), paged= (0|1), cause= (latest).

# Missing, old or garbled state loads as "no incident". The shutdown path never touches it, so a restart keeps the clock.
inc_load() {
  local k v
  INC_SINCE=0
  INC_PAGED=0
  [[ -f "${INCIDENT_FILE}" ]] || return 0
  while IFS='=' read -r k v; do
    case "${k}" in
      since) INC_SINCE="${v}" ;;
      paged) INC_PAGED="${v}" ;;
      *) ;;
    esac
  done <"${INCIDENT_FILE}"
  [[ "${INC_SINCE}" =~ ^[0-9]+$ ]] || INC_SINCE=0
  [[ "${INC_PAGED}" == 1 ]] || INC_PAGED=0
}

# page_text CAUSE: set PAGE_KIND, PAGE_MSG and PAGE_CLICK. Texts and links are the approved v2 table, word for word.
page_text() {
  case "$1" in
    firewall)
      PAGE_KIND=L-FIREWALL
      PAGE_CLICK="https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/nos-runner.md#9-logs"
      PAGE_MSG="NOS Linux runners: the firewall guard that keeps job VMs off the home network is not confirmed, so no runner starts. Jobs move to GitHub-hosted runners. Read the guard log."
      ;;
    container)
      PAGE_KIND=L-CONTAINER
      PAGE_CLICK="https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/nos-runner.md#10-the-container-service-does-not-answer"
      PAGE_MSG="NOS Linux runners: Apple's container service does not answer, so no runner starts. Jobs move to GitHub-hosted runners. On MIMOLETTE run: container system start"
      ;;
    network)
      PAGE_KIND=L-NETWORK
      PAGE_CLICK="https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/nos-runner.md#11-a-job-vm-is-on-the-wrong-network"
      PAGE_MSG="NOS Linux runners: a job VM got an address outside the guarded network, so starts are blocked until you clear it. Jobs move to GitHub-hosted runners. Follow the runbook."
      ;;
    image)
      PAGE_KIND=L-IMAGE
      PAGE_CLICK="https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/nos-runner.md#5-updates"
      PAGE_MSG="NOS Linux runners: the runner image is missing, so no runner starts. Jobs move to GitHub-hosted runners. On MIMOLETTE run: /bin/bash ~/.local/share/dev-env/scripts/nos-runner/install.sh"
      ;;
    disk)
      PAGE_KIND=L-DISK
      PAGE_CLICK="https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/nos-runner.md#12-disk-low"
      PAGE_MSG="NOS Linux runners: MIMOLETTE's disk is below 20 GB free or did not answer, so no runner starts. Jobs move to GitHub-hosted runners. Free disk space."
      ;;
    key)
      PAGE_KIND=L-KEY
      PAGE_CLICK="https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/nos-runner.md#2-store-the-supervisor-key-in-the-keychain"
      PAGE_MSG="NOS Linux runners: the supervisor cannot sign in to GitHub, so no runner starts. Jobs move to GitHub-hosted runners. Check its key in the Keychain."
      ;;
    *)
      PAGE_KIND=L-START
      PAGE_CLICK="https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/nos-runner.md#9-logs"
      PAGE_MSG="NOS Linux runners: new runners keep failing to start. Jobs move to GitHub-hosted runners. Read the log: tail -n 100 ~/Library/Logs/nos-runner.log"
      ;;
  esac
}

# incident_bad CAUSE: start the clock on the first failed pass; page once when it has run NOS_PAGE_AFTER_S.
incident_bad() {
  local t after="${NOS_PAGE_AFTER_S}"
  [[ "${after}" =~ ^[0-9]+$ ]] || after=3600
  t="$(now)"
  inc_load
  if [[ "${INC_SINCE}" -eq 0 ]]; then
    INC_SINCE="${t}"
    log "incident opened (cause ${1}); one page after ${after} s of failed passes"
  fi
  if [[ "${INC_PAGED}" -ne 1 ]] && ((t - INC_SINCE >= after)); then
    page_text "$1"
    notify 4 "${PAGE_KIND}" "${PAGE_MSG}" "${PAGE_CLICK}"
    # Only a page ntfy accepted counts. A refused or unsent page (no topic) leaves paged=0, so the next failed pass tries again.
    if [[ "${NOTIFY_OK}" -eq 1 ]]; then INC_PAGED=1; fi
  fi
  printf 'since=%s\npaged=%s\ncause=%s\n' "${INC_SINCE}" "${INC_PAGED}" "$1" >"${INCIDENT_FILE}" ||
    log "cannot write ${INCIDENT_FILE}; the 1-hour clock restarts"
}

# incident_good: a good pass ends the incident. L-OK goes out only when this incident paged.
incident_good() {
  local t
  [[ -f "${INCIDENT_FILE}" ]] || return 0
  inc_load
  t="$(now)"
  if [[ "${INC_PAGED}" -eq 1 ]]; then
    notify 2 L-OK "NOS Linux runners: fixed. Runners start again."
  else
    log "incident ended after $((t - INC_SINCE)) s; no page was delivered for it"
  fi
  "${RM_BIN}" -f "${INCIDENT_FILE}"
}

# reload_updater (A8): the updater cannot reload its own job, so install.sh leaves pending/load-<label> for us.

# The marker goes only after a good bootstrap; a hand-run of install.sh also consumes it.

# A bootout while install.sh still runs kills it; its pending markers and RunAtLoad rerun it, so that is safe.
reload_updater() {
  local marker="${NOS_STATE_DIR}/pending/load-${UPD_LABEL}" domain uid i
  [[ -e "${marker}" ]] || return 0
  uid="$(id -u)" || uid=""
  if [[ ! "${uid}" =~ ^[0-9]+$ ]]; then
    log "cannot read the user id; cannot reload ${UPD_LABEL}"
    RELOAD_FAILED=1
    return 0
  fi
  domain="gui/${uid}"
  log "updater plist changed: reloading ${UPD_LABEL}"
  "${LAUNCHCTL_BIN}" bootout "${domain}/${UPD_LABEL}" >/dev/null 2>&1 || true
  # bootout returns while the job drains; an early bootstrap fails with 5.
  for ((i = 0; i < NOS_RELOAD_WAIT_S; i += 1)); do
    "${LAUNCHCTL_BIN}" print "${domain}/${UPD_LABEL}" >/dev/null 2>&1 || break
    running || return 0
    "${SLEEP_BIN}" 1
  done
  running || return 0
  if "${LAUNCHCTL_BIN}" bootstrap "${domain}" "${HOME}/Library/LaunchAgents/${UPD_LABEL}.plist" >/dev/null 2>&1; then
    "${RM_BIN}" -f "${marker}"
    log "reloaded ${UPD_LABEL}"
  else
    log "cannot reload ${UPD_LABEL}: launchctl bootstrap failed; marker kept, the next pass retries"
    RELOAD_FAILED=1
  fi
}

# cmd_once: one pass, then judge it. Bad (a failed check, start or reload) runs the clock. Good (all true) ends it.

# Neutral (a signal, or only a GitHub-side error) leaves the clock alone.
cmd_once() {
  local rc=0
  (umask 077 && mkdir -p "${NOS_STATE_DIR}") || {
    log "cannot create ${NOS_STATE_DIR}"
    return 1
  }
  CAUSE=""
  START_FAILED=0
  GH_SIDE=0
  RELOAD_FAILED=0
  reload_updater
  running || return 1
  pass_body || rc=1
  running || return 1
  if [[ "${rc}" -ne 0 || "${START_FAILED}" -eq 1 || "${RELOAD_FAILED}" -eq 1 ]]; then
    # The v2 table has no reload text: A8 says a failed reload pages with the L-START text, so its cause is "start".
    if [[ -z "${CAUSE}" ]]; then CAUSE=start; fi
    incident_bad "${CAUSE}"
    return 1
  fi
  if [[ "${GH_SIDE}" -eq 1 ]]; then return 0; fi
  incident_good
  return 0
}

# planned_stop: 0 when install.sh marked this SIGTERM as a planned reload (marker within the shutdown window). Removes it.
planned_stop() {
  local f="${NOS_STATE_DIR}/planned-stop" at t
  [[ -f "${f}" ]] || return 1
  at="$(sed -n 1p "${f}")"
  "${RM_BIN}" -f "${f}"
  [[ "${at}" =~ ^[0-9]+$ ]] || return 1
  t="$(now)" || return 1
  ((t - at <= NOS_SHUTDOWN_MAX_S + 120))
}

# On SIGTERM: switch the fleet, then stop and deregister idle VMs. Busy VMs finish; the next start adopts them.
cmd_run() {
  trap 'STOP=1; [[ -z "${SLEEP_PID}" ]] || kill "${SLEEP_PID}" 2>/dev/null' TERM INT
  # SIGHUP (install.sh after a script change): leave without failover; slot state stays and KeepAlive respawns the new code.
  trap 'RESTART=1; [[ -z "${SLEEP_PID}" ]] || kill "${SLEEP_PID}" 2>/dev/null' HUP
  (umask 077 && mkdir -p "${NOS_STATE_DIR}") || exit 1
  # A SIGKILL mid-start can leave a JIT file behind. The three *-alerted marks are from before the incident file; nothing reads them.
  "${RM_BIN}" -f "${NOS_STATE_DIR}"/jit-*.env "${NOS_STATE_DIR}/token-alerted" "${NOS_STATE_DIR}/subnet-alerted" \
    "${NOS_STATE_DIR}/variable-write-alerted"
  while running; do
    cmd_once || true
    running || break
    sleep "${NOS_INTERVAL}" &
    SLEEP_PID=$!
    wait "${SLEEP_PID}" 2>/dev/null
    SLEEP_PID=""
  done
  if [[ "${STOP}" -eq 0 ]]; then
    log "restarting on SIGHUP: no failover, slot state kept"
    exit 0
  fi
  HAVE_TOKEN=0
  if ensure_token; then HAVE_TOKEN=1; fi
  # A plist reload by install.sh: the new supervisor starts at once, so keep NOS_RUNNER. The watchdog covers a failed bootstrap.
  if planned_stop; then
    log "stopping for a planned reload by install.sh: NOS_RUNNER kept"
  else
    log "stopping: switching NOS_RUNNER to ubuntu-latest"
    set_ubuntu "supervisor stopped" || log "could not set NOS_RUNNER on shutdown"
  fi
  refresh_ls
  stop_idle_slots
  deregister_pending
  exit 0
}

# test-alert [page]: one drill alert, quiet unless "page"; touches no VM, slot or variable. Exit 0 only when ntfy accepted it.

# By hand NTFY_TOPIC is not set, so read the env file install.sh writes.
cmd_test_alert() {
  local f="${NOS_ENV_FILE:-${HOME}/.config/nos-runner/env}" at page=0
  if [[ "${1:-}" == page ]]; then page=1; fi
  if [[ -z "${NTFY_TOPIC:-}" && -f "${f}" ]]; then
    NTFY_TOPIC="$(sed -n 's/^NTFY_TOPIC=//p' "${f}" | sed -n 1p)"
  fi
  if [[ -z "${NTFY_TOPIC:-}" ]]; then
    log "test-alert: no NTFY_TOPIC in the environment or ${f}"
    return 1
  fi

  at="$(date '+%H:%M')" || at="?"
  if [[ "${page}" -eq 1 ]]; then
    notify 4 drill-page "NOS Linux runners drill (page): supervisor alert path (${at}). Test of a page; no action needed."
  else
    notify 2 drill "NOS Linux runners drill: supervisor alert path (${at}). No action needed."
  fi
  if [[ "${NOTIFY_OK}" -ne 1 ]]; then return 1; fi
  log "test-alert: sent"
}

case "${1:-}" in
  run) cmd_run ;;
  test-alert)
    cmd_test_alert "${2:-}"
    exit $?
    ;;
  once)
    cmd_once
    exit $?
    ;;
  *)
    echo "usage: supervisor.sh run|once|test-alert [page]" >&2
    exit 2
    ;;
esac
