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
# Read only: the host's interface addresses (the VM gateways).
IFCONFIG_BIN="${IFCONFIG_BIN:-/sbin/ifconfig}"
# Read only: is a `tart run` (the macOS runner's VM) still alive? Exit 0 yes, 1 no, else unknown.
PGREP_BIN="${PGREP_BIN:-/usr/bin/pgrep}"
# Stops only the macOS runner's own VM (mimolette-macos-*), and only when its supervisor gave no answer (decision 7).
TART_BIN="${TART_BIN:-$(_default_bin tart)}"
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
# Gateway check and ordered rebuild: this job writes NET_REQ (id=, phase=, at=, beat=); the macOS supervisor answers in NET_ACK.
NET_REQ="${NOS_NET_DIR}/rebuild-request"
NET_ACK="${NOS_NET_DIR}/macos-ack"
# The macOS supervisor writes this (state=missing, beat=) while its VM runs and no host interface holds its gateway.
NET_MAC_FAULT="${NOS_NET_DIR}/macos-gw-missing"
# The beat of the last macOS report counted, so one report counts once.
PEER_SEEN_FILE="${NOS_STATE_DIR}/gw-peer-seen"
# One epoch per fault pass; only those in NOS_GW_MISS_WINDOW_S count.
GW_MISS_FILE="${NOS_STATE_DIR}/gw-miss"
# Holder VM: never a slot. Its name is outside mimolette-*, so reconcile, tend_slots and the idle rule never touch it.

# Two names, so a new image can start beside the old holder (decision 3). HOLDER is the current one (name= in HOLDER_FILE).
HOLDER_A=nos-net-holder
HOLDER_B=nos-net-holder-2
HOLDER="${HOLDER_A}"
HOLDER_FILE="${NOS_STATE_DIR}/holder"
# Set while a spare holder on a new image runs beside the current one: name=, image=, started=.
HOLDER_SWAP_FILE="${NOS_STATE_DIR}/holder-swap"
# The image of the last failed swap and when (image=, at=): no new try for it until NOS_HOLDER_SWAP_RETRY_S has passed.
HOLDER_SWAP_TRIED="${NOS_STATE_DIR}/holder-swap-tried"
# Failed holder tries in a row (a failed start, or an exit within 300 s of its start); cleared after 300 s of uptime.
HOLDER_TRIES_FILE="${NOS_STATE_DIR}/holder-tries"
# Set once the L-HOLDER page for the current run of failed tries was delivered.
HOLDER_PAGED_FILE="${NOS_STATE_DIR}/holder-paged"
HOLDER_FAILED_PASS=0
CANARY_FILE="${NOS_STATE_DIR}/canary"
CANARY_MISS_FILE="${NOS_STATE_DIR}/canary-miss"
GW_TRIES_FILE="${NOS_STATE_DIR}/gw-attempts"
GW_GAVE_UP="${NOS_STATE_DIR}/gw-gave-up"
# The request id whose macOS runner VM this supervisor stopped: one stop per request, so it never loops.
MAC_STOPPED_FILE="${NOS_STATE_DIR}/gw-mac-stopped"
# The request id the L-FOREIGN page went out for: one page per request.
FOREIGN_PAGED_FILE="${NOS_STATE_DIR}/gw-foreign-paged"
PEER_FOREIGN=0
# The request id the L-STUCK page went out for: one page per request.
STUCK_PAGED_FILE="${NOS_STATE_DIR}/gw-stuck-paged"
# When a foreign macOS VM last blocked the drain: the L-STUCK clock starts again after it.
FOREIGN_SEEN_FILE="${NOS_STATE_DIR}/gw-foreign-seen"
# Set when a canary fault ordered a rebuild; passes stay bad (cause gw-repair) until a good canary check proves the fix.
CANARY_REBUILD_FILE="${NOS_STATE_DIR}/canary-rebuild"
# Set when a canary fault found no rebuild try left; cleared by a good canary check.
CANARY_GAVE_UP="${NOS_STATE_DIR}/canary-gave-up"
GW_BAD=0
GW_WAIT_LOGGED=""
PEER_WHY=""
PEER_WAIT=""
PEER_NEW=0
REQ_ID=""
REQ_PHASE=""
REQ_AT=""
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
# listed_linux: every Linux VM on this network: the runner VMs and the holder.
listed_linux() {
  printf '%s\n' "${RUNNING}" | awk -v a="${HOLDER_A}" -v b="${HOLDER_B}" 'NR > 1 && ($1 ~ /^mimolette-/ || $1 == a || $1 == b) { print $1 }'
}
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

# bad_vm_ip: print "NAME IP" for the first mimolette-* or holder VM (either name) whose IPv4 is outside 192.168.64.0/24.

# Verified IP form: 192.168.64.3/24. A row with no IPv4 there (no IP yet) is logged, not a failure. No IP column fails.
bad_vm_ip() {
  printf '%s\n' "${RUNNING}" | awk -v a="${HOLDER_A}" -v b="${HOLDER_B}" '
    NR == 1 { for (i = 1; i <= NF; i++) if ($i == "IP") c = i; if (!c) { print "header no-IP-column"; exit } next }
    $1 !~ /^mimolette-/ && $1 != a && $1 != b { next }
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
# runner_online ID: true only when GitHub reports this exact runner ID online. Errors, 404 and bad replies count as not.
runner_online() {
  local resp got
  [[ -n "$1" && "${HAVE_TOKEN}" -eq 1 ]] || return 1
  resp="$(gh_api GET "/orgs/${NOS_ORG}/actions/runners/$1" 2>/dev/null)" || return 1
  got="$(printf '%s' "${resp}" | "${JQ_BIN}" -r '"\(.id) \(.status)"' 2>/dev/null)" || return 1
  [[ "${got}" == "$1 online" ]]
}
# True when every slot except $1 is up and its runner is online (dev-env#314). With NOS_SLOTS=1 the single slot may restart.
others_up() {
  local m
  for ((m = 1; m <= NOS_SLOTS; m += 1)); do
    [[ "${m}" -eq "$1" ]] && continue
    slot_up "${m}" || return 1
    runner_online "${SL_ID}" || return 1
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
        log "slot ${n}: runner ${id} idle for ${age} s; restart deferred, another slot is down or not yet online"
      fi
      # A later slot whose peers are all online may still restart this pass.
      continue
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

# --- Gateway check, holder VM, canary and ordered rebuild (incident 2026-12-02, drill 2026-12-03) ---

# A macOS VM network built while the Linux network has no VM shares one host bridge with it.

# Whichever side starts a VM last holds the gateway; the other side's VM runs on with a dead network.

# Any VM stop on either side can remove the bridge for both.

# The only proven repair: both sides at zero VMs at once, then Linux, then macOS.

# The holder VM keeps the Linux network from ever having zero VMs, so that layout cannot begin on this side.

# The gateway signals are the host's own addresses, so a GitHub or internet outage never counts.

# host_has ADDR: 0 when a host interface holds IPv4 ADDR, 1 when none does, 2 when ifconfig fails. Names no interface.
host_has() {
  local out
  out="$("${IFCONFIG_BIN}" 2>/dev/null)" || return 2
  awk -v a="$1" '$1 == "inet" && $2 == a { f = 1 } END { exit !f }' <<<"${out}"
}

# req_load: read NET_REQ into REQ_ID, REQ_PHASE (drain | start) and REQ_AT (when the phase began). 1 when there is none.
req_load() {
  local k v
  REQ_ID=""
  REQ_PHASE=""
  REQ_AT=""
  [[ -f "${NET_REQ}" ]] || return 1
  while IFS='=' read -r k v; do
    case "${k}" in
      id) REQ_ID="${v}" ;;
      phase) REQ_PHASE="${v}" ;;
      at) REQ_AT="${v}" ;;
      *) ;;
    esac
  done <"${NET_REQ}"
}
# req_put PHASE AT: write the request with beat= now. The macOS runner ignores a request whose beat is old (SWM_NET_STALE_S).
req_put() {
  REQ_PHASE="$1"
  REQ_AT="$2"
  printf 'id=%s\nphase=%s\nat=%s\nbeat=%s\n' "${REQ_ID}" "$1" "$2" "$(now)" >"${NET_REQ}" || log "cannot write ${NET_REQ}"
}
req_end() {
  "${RM_BIN}" -f "${NET_REQ}"
  GW_WAIT_LOGGED=""
}
# gw_beat: renew beat= on every pass, before any check or the token. The beat means "this supervisor still runs".
gw_beat() {
  req_load || return 0
  # Check and rebuild switched off: an old request must not hold the macOS runner on fresh beats.
  if [[ -z "${NOS_GW}" ]]; then
    log "gateway check is off (NOS_GW is empty); removing the old rebuild request"
    req_end
    return 0
  fi
  if [[ "${REQ_ID}" =~ ^[0-9]+$ && "${REQ_AT}" =~ ^[0-9]+$ ]]; then req_put "${REQ_PHASE}" "${REQ_AT}"; fi
}
# gw_tries: rebuilds started in the last NOS_GW_REPAIR_WINDOW_S (GW_TRIES_FILE holds one epoch per line).
gw_tries() {
  local t
  t="$(now)"
  if [[ ! -f "${GW_TRIES_FILE}" ]]; then
    echo 0
    return 0
  fi
  awk -v t="${t}" -v w="${NOS_GW_REPAIR_WINDOW_S}" '/^[0-9]+$/ && t - $1 < w { n++ } END { print n + 0 }' "${GW_TRIES_FILE}"
}
# gw_window: NOS_GW_MISS_WINDOW_S, made at least 2 x NOS_GW_MISS_PASSES x NOS_INTERVAL so the count can reach its limit.

# A bad value is logged and replaced by 900. Without the floor, slow passes would freeze VM starts for good.
gw_window() {
  local w="${NOS_GW_MISS_WINDOW_S}" floor=0
  # No leading zeros: bash arithmetic reads 08 as a bad octal number.
  if [[ ! "${w}" =~ ^(0|[1-9][0-9]*)$ ]]; then
    log "NOS_GW_MISS_WINDOW_S='${w}' is not whole seconds; using 900"
    w=900
  fi
  if [[ "${NOS_INTERVAL}" =~ ^[1-9][0-9]*$ && "${NOS_GW_MISS_PASSES}" =~ ^[1-9][0-9]*$ ]]; then
    floor=$((2 * NOS_GW_MISS_PASSES * NOS_INTERVAL))
  fi
  if ((w < floor)); then
    log "NOS_GW_MISS_WINDOW_S=${w} is shorter than 2 x ${NOS_GW_MISS_PASSES} passes x ${NOS_INTERVAL} s; using ${floor}"
    w="${floor}"
  fi
  echo "${w}"
}
# gw_miss_add: record one fault pass; print how many lie in NOS_GW_MISS_WINDOW_S. Older lines are dropped.

# A clean pass between two fault passes does not reset the count (defect 3 of the 2026-12-03 drill).
gw_miss_add() {
  local t w kept=""
  w="$(gw_window)"
  t="$(now)"
  if [[ -f "${GW_MISS_FILE}" ]]; then
    kept="$(awk -v t="${t}" -v w="${w}" '/^[0-9]+$/ && t - $1 < w' "${GW_MISS_FILE}")" || kept=""
  fi
  if [[ -n "${kept}" ]]; then
    printf '%s\n%s\n' "${kept}" "${t}" >"${GW_MISS_FILE}" || log "cannot write ${GW_MISS_FILE}"
  else
    printf '%s\n' "${t}" >"${GW_MISS_FILE}" || log "cannot write ${GW_MISS_FILE}"
  fi
  grep -c . "${GW_MISS_FILE}" 2>/dev/null || echo 1
}
# gw_wait_log MSG: log a rebuild wait once, not on every pass.
gw_wait_log() {
  [[ "${GW_WAIT_LOGGED}" != "$1" ]] || return 0
  GW_WAIT_LOGGED="$1"
  log "$1"
}

# peer_fault: 0 while a macOS report (beat= in the last 120 s) says its VM runs and no host interface holds its gateway.

# The macOS side renews it every SWM_NET_CHECK_S while the fault lasts and removes it once the gateway is back.

# Sets PEER_NEW=1 for a beat not counted before: each report counts once toward the rebuild.
peer_fault() {
  local k v st="" beat="" seen="" t
  PEER_NEW=0
  [[ -n "${NOS_PEER_GW}" && -f "${NET_MAC_FAULT}" ]] || return 1
  while IFS='=' read -r k v; do
    case "${k}" in
      state) st="${v}" ;;
      beat) beat="${v}" ;;
      *) ;;
    esac
  done <"${NET_MAC_FAULT}"
  [[ "${st}" == missing && "${beat}" =~ ^[0-9]+$ ]] || return 1
  t="$(now)"
  ((t - beat < 120)) || return 1
  seen="$(cat "${PEER_SEEN_FILE}" 2>/dev/null)" || seen=""
  if [[ "${seen}" != "${beat}" ]]; then
    # Counted only once its beat is on disk: an unwritable file must not count one report on every pass.
    if printf '%s\n' "${beat}" >"${PEER_SEEN_FILE}"; then PEER_NEW=1; else log "cannot write ${PEER_SEEN_FILE}; report not counted"; fi
  fi
  return 0
}
# gw_miss_now: fault passes recorded within NOS_GW_MISS_WINDOW_S, without adding one.
gw_miss_now() {
  local t w
  w="$(gw_window)"
  t="$(now)"
  if [[ ! -f "${GW_MISS_FILE}" ]]; then
    echo 0
    return 0
  fi
  awk -v t="${t}" -v w="${w}" '/^[0-9]+$/ && t - $1 < w { n++ } END { print n + 0 }' "${GW_MISS_FILE}"
}

# peer_released: proof that the macOS runner holds no VM network. Sets PEER_WHY, or PEER_WAIT (and PEER_FOREIGN).

# 1. Its supervisor answered "released" to this request in the last 120 s, or "stopped" (written as it exits).

# 2. No `tart run` process is left (pgrep). A pgrep error is "not proven". Any tart run that is not a runner VM blocks.

# A missing macOS gateway is NOT proof: on 2026-12-03 it vanished while the macOS VM ran on.

# Owner decision 2026-12-04: no answer NOS_PEER_ANSWER_S after the drain began, and only runner VMs: stop them, once.

# No answer and no tart run at all: the macOS supervisor is down or runs older code; the rebuild goes on.
peer_released() {
  local k v req="" st="" beat="" prc=0 t out="" line name runners="" foreign="" answered=0 wait_s="${NOS_PEER_ANSWER_S}"
  t="$(now)"
  PEER_FOREIGN=0
  if [[ -z "${NOS_PEER_GW}" ]]; then
    PEER_WHY="no macOS runner is set (NOS_PEER_GW is empty)"
    return 0
  fi
  if [[ -f "${NET_ACK}" ]]; then
    while IFS='=' read -r k v; do
      case "${k}" in
        req) req="${v}" ;;
        state) st="${v}" ;;
        beat) beat="${v}" ;;
        *) ;;
      esac
    done <"${NET_ACK}"
  fi
  if [[ "${st}" == stopped ]]; then
    PEER_WHY="the macOS supervisor answered stopped"
    answered=1
  elif [[ "${req}" == "${REQ_ID}" && "${st}" == released && "${beat}" =~ ^[0-9]+$ ]] && ((t - beat < 120)); then
    PEER_WHY="the macOS runner answered released"
    answered=1
  fi
  # Unproven live: BSD pgrep -lf prints "PID ARGS..." and matches this extended regex against the full argument list.
  out="$("${PGREP_BIN}" -lf '(^|/)tart run( |$)' 2>/dev/null)" || prc=$?
  if [[ "${prc}" -ne 0 && "${prc}" -ne 1 ]]; then
    PEER_WAIT="pgrep failed (exit ${prc}), so no macOS VM is not proven; waiting"
    return 1
  fi
  if [[ "${prc}" -eq 0 ]]; then
    while IFS= read -r line; do
      [[ -n "${line}" ]] || continue
      name="${line##* }"
      # The macOS runner names its VMs mimolette-macos-EPOCH and boots them as the last argument of tart run.
      if [[ "${name}" =~ ^mimolette-macos-[0-9]+$ ]]; then runners="${runners} ${name}"; else foreign="${line#* }"; fi
    done <<<"${out}"
    # pgrep found a process but printed nothing usable: not proven either way, so wait (L-STUCK pages after 10 min).
    if [[ -z "${runners}" && -z "${foreign}" ]]; then
      PEER_WAIT="pgrep found a tart run process but printed no usable line; waiting"
      return 1
    fi
  fi
  # Decision 8: never stopped; it blocks the rebuild until it ends.
  if [[ -n "${foreign}" ]]; then
    PEER_FOREIGN=1
    PEER_WAIT="another macOS VM is running (${foreign}); it is not the runner's, so it is not stopped; waiting for it to end"
    return 1
  fi
  if [[ "${answered}" -eq 1 ]]; then
    if [[ -z "${runners}" ]]; then
      PEER_WHY="${PEER_WHY} and no tart run process is left"
      return 0
    fi
    PEER_WAIT="${PEER_WHY}, but a tart run process is still alive; waiting"
    return 1
  fi
  if [[ ! "${wait_s}" =~ ^[1-9][0-9]*$ ]]; then
    log "NOS_PEER_ANSWER_S='${NOS_PEER_ANSWER_S}' is not a whole number above 0; using 120"
    wait_s=120
  fi
  if [[ ! "${REQ_AT}" =~ ^[0-9]+$ ]] || ((t - REQ_AT < wait_s)); then
    PEER_WAIT="waiting for the macOS runner to end its VM and answer released (it may be running a job)"
    return 1
  fi
  if [[ -z "${runners}" ]]; then
    PEER_WHY="the macOS supervisor gave no answer in ${wait_s} s and no tart run process is left (it is down or runs older code)"
    return 0
  fi
  if [[ "$(cat "${MAC_STOPPED_FILE}" 2>/dev/null)" == "${REQ_ID}" ]]; then
    # One stop per request: a VM that came back is not stopped again (a capped macOS hold, or a restart loop).
    PEER_WAIT="the macOS runner VM (${runners# }) runs again after this supervisor stopped it once for this request; waiting"
    return 1
  fi
  # The once-per-request guard must be on disk before the stop, or a later pass could stop the VM again.
  if ! printf '%s\n' "${REQ_ID}" >"${MAC_STOPPED_FILE}"; then
    PEER_WAIT="cannot write ${MAC_STOPPED_FILE}, so the macOS runner VM is not stopped; waiting"
    return 1
  fi
  for name in ${runners}; do
    log "ordered rebuild ${REQ_ID}: the macOS supervisor gave no answer in ${wait_s} s; stopping the macOS runner VM ${name} (a job on it is lost)"
    bounded 60 "${TART_BIN}" stop "${name}" || log "tart stop ${name} failed"
  done
  prc=0
  "${PGREP_BIN}" -lf '(^|/)tart run( |$)' >/dev/null 2>&1 || prc=$?
  if [[ "${prc}" -eq 1 ]]; then
    PEER_WHY="the macOS supervisor gave no answer in ${wait_s} s, this supervisor stopped the macOS runner VM (${runners# }), and no tart run process is left"
    return 0
  fi
  PEER_WAIT="stopped the macOS runner VM (${runners# }), but a tart run process is still alive (pgrep exit ${prc}); waiting"
  return 1
}
# foreign_alert: a foreign tart run blocks the rebuild. Jobs go to GitHub-hosted runners; one L-FOREIGN page per request.
foreign_alert() {
  now >"${FOREIGN_SEEN_FILE}" || log "cannot write ${FOREIGN_SEEN_FILE}"
  set_ubuntu "another macOS VM blocks the ordered rebuild" || true
  [[ "$(cat "${FOREIGN_PAGED_FILE}" 2>/dev/null)" != "${REQ_ID}" ]] || return 0
  # Text approved 2026-12-04.
  notify 4 L-FOREIGN "NOS Linux: rebuild blocked by another macOS VM. Jobs on GitHub runners." \
    "https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/nos-runner.md#13-the-job-vms-have-no-gateway"
  if [[ "${NOTIFY_OK}" -eq 1 ]]; then printf '%s\n' "${REQ_ID}" >"${FOREIGN_PAGED_FILE}" || log "cannot write ${FOREIGN_PAGED_FILE}"; fi
}
# stuck_alert T: a drain still waiting after NOS_GW_DRAIN_PAGE_S is stuck. Jobs move; one L-STUCK page per request.
stuck_alert() {
  local lim="${NOS_GW_DRAIN_PAGE_S}" from="${REQ_AT}" seen
  if [[ ! "${lim}" =~ ^[1-9][0-9]*$ ]]; then
    log "NOS_GW_DRAIN_PAGE_S='${NOS_GW_DRAIN_PAGE_S}' is not a whole number above 0; using 600"
    lim=600
  fi
  seen="$(cat "${FOREIGN_SEEN_FILE}" 2>/dev/null)" || seen=""
  if [[ "${seen}" =~ ^[1-9][0-9]*$ ]] && ((seen > from)); then from="${seen}"; fi
  (($1 - from >= lim)) || return 0
  set_ubuntu "the ordered rebuild is stuck in its drain" || true
  [[ "$(cat "${STUCK_PAGED_FILE}" 2>/dev/null)" != "${REQ_ID}" ]] || return 0
  # Text: owner asked for this page 2026-12-04 (no silent stall); short for phone screens.
  notify 4 L-STUCK "NOS Linux: rebuild stuck over 10 min. Jobs on GitHub runners." \
    "https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/nos-runner.md#13-the-job-vms-have-no-gateway"
  if [[ "${NOTIFY_OK}" -eq 1 ]]; then printf '%s\n' "${REQ_ID}" >"${STUCK_PAGED_FILE}" || log "cannot write ${STUCK_PAGED_FILE}"; fi
}
# slot_id_left: true (and prints the slot) while a slot still has a runner id to deregister. A start would skip it.
slot_id_left() {
  local n
  for ((n = 1; n <= NOS_SLOTS; n += 1)); do
    slot_load "${n}"
    if [[ -n "${SL_ID}" ]]; then
      echo "${n}"
      return 0
    fi
  done
  return 1
}

# --- Holder VM ---

# holder_stop WHY: stop the holder when it is listed. 0 once it is gone.
holder_stop() {
  local n rc=0 any=0
  for n in "${HOLDER_A}" "${HOLDER_B}"; do
    if listed "${n}"; then any=1; fi
    holder_stop_one "${n}" "$1" || rc=1
  done
  [[ "${rc}" -eq 0 ]] || return 1
  # As before decision 3: with no holder listed, the state stays (holder_tend reads started= to spot an early exit).
  [[ "${any}" -eq 1 ]] || return 0
  "${RM_BIN}" -f "${HOLDER_FILE}" "${HOLDER_SWAP_FILE}"
}
# holder_stop_one NAME WHY: stop one holder VM when it is listed. 0 once it is gone.
holder_stop_one() {
  listed "$1" || return 0
  log "holder: stopping $1: $2"
  if ! ctr stop "$1"; then
    refresh_ls
    if [[ "${LS_OK}" -ne 1 ]] || listed "$1"; then
      log "holder: container stop $1 failed; will retry"
      return 1
    fi
  fi
}
# holder_pick: HOLDER from name= in HOLDER_FILE; a missing or unknown name is HOLDER_A (state from before decision 3).
holder_pick() {
  local n
  n="$(sed -n 's/^name=//p' "${HOLDER_FILE}" 2>/dev/null)" || n=""
  if [[ "${n}" == "${HOLDER_B}" ]]; then HOLDER="${HOLDER_B}"; else HOLDER="${HOLDER_A}"; fi
}
# holder_other NAME: the other holder name.
holder_other() { if [[ "$1" == "${HOLDER_A}" ]]; then echo "${HOLDER_B}"; else echo "${HOLDER_A}"; fi; }
# holder_set NAME IMAGE STARTED: make NAME the holder (HOLDER_FILE first, so a crash leaves it named).
holder_set() {
  printf 'started=%s\nimage=%s\nname=%s\n' "$3" "$2" "$1" >"${HOLDER_FILE}" || log "cannot write ${HOLDER_FILE}"
  HOLDER="$1"
}
# holder_fix: settle a swap cut short (crash, signal) and never keep two holders without a swap in progress.

# Both listed with a swap file: the swap goes on. The spare alone: it becomes the holder. No spare: the swap is dropped.
holder_fix() {
  local k v sn="" si="" st="" other
  if [[ -f "${HOLDER_SWAP_FILE}" ]]; then
    while IFS='=' read -r k v; do
      case "${k}" in
        name) sn="${v}" ;;
        image) si="${v}" ;;
        started) st="${v}" ;;
        *) ;;
      esac
    done <"${HOLDER_SWAP_FILE}"
    if [[ "${sn}" != "${HOLDER_A}" && "${sn}" != "${HOLDER_B}" ]] || [[ "${sn}" == "${HOLDER}" ]]; then
      # Garbled, or the spare was already made the holder before the crash.
      "${RM_BIN}" -f "${HOLDER_SWAP_FILE}"
    elif ! listed "${sn}"; then
      log "holder: spare ${sn} is gone; image swap dropped, ${HOLDER} kept"
      "${RM_BIN}" -f "${HOLDER_SWAP_FILE}"
    elif ! listed "${HOLDER}"; then
      log "holder: ${HOLDER} is gone while spare ${sn} runs; ${sn} is now the holder"
      [[ "${st}" =~ ^[0-9]+$ ]] || st="$(now)"
      holder_set "${sn}" "${si:-unknown}" "${st}"
      "${RM_BIN}" -f "${HOLDER_SWAP_FILE}"
    else
      return 0
    fi
  fi
  other="$(holder_other "${HOLDER}")"
  listed "${other}" || return 0
  if listed "${HOLDER}"; then
    holder_stop_one "${other}" "a second holder with no swap in progress" || true
  else
    log "holder: ${other} runs and ${HOLDER} does not; ${other} is now the holder"
    holder_set "${other}" unknown "$(now)"
  fi
}
# holder_start: the runner image with sleep as its command. No env file, no JIT, no token: it is never a runner.

# Unproven live: --entrypoint /bin/sleep (smoke.sh uses the same flag with /bin/bash on this image).
holder_start() {
  local t rc=0
  running || return 1
  t="$(now)"
  ctr run -d --rm --name "${HOLDER}" -c "${NOS_HOLDER_CPUS}" -m "${NOS_HOLDER_MEMORY}" \
    --entrypoint /bin/sleep "${NOS_IMAGE}" infinity || rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    holder_fail holder-start "container run ${HOLDER} failed (rc ${rc})"
    return 1
  fi
  holder_set "${HOLDER}" "${NOS_IMAGE}" "${t}"
  RUNNING="${RUNNING}"$'\n'"${HOLDER}"
  log "holder: started ${HOLDER} (image ${NOS_IMAGE})"
}
# holder_limit: NOS_HOLDER_START_TRIES as a whole number above 0, else 3.
holder_limit() {
  if [[ "${NOS_HOLDER_START_TRIES}" =~ ^[1-9][0-9]*$ ]]; then echo "${NOS_HOLDER_START_TRIES}"; else echo 3; fi
}
# holder_tries: the failed tries counted in the current run (0 when none).
holder_tries() {
  local n
  n="$(cat "${HOLDER_TRIES_FILE}" 2>/dev/null)" || n=0
  [[ "${n}" =~ ^[0-9]+$ ]] || n=0
  echo "${n}"
}
# holder_fail KIND WHY: count one failed try (at most one per pass). At the limit: one L-HOLDER page per run.

# Owner decision 2026-12-04: retry every pass; runner VMs wait until the limit, then start without the holder.
holder_fail() {
  local n lim
  lim="$(holder_limit)"
  n="$(holder_tries)"
  if [[ "${HOLDER_FAILED_PASS}" -eq 0 ]]; then
    HOLDER_FAILED_PASS=1
    if [[ "${lim}" != "${NOS_HOLDER_START_TRIES}" ]]; then
      log "NOS_HOLDER_START_TRIES='${NOS_HOLDER_START_TRIES}' is not a whole number above 0; using 3"
    fi
    n=$((n + 1))
    echo "${n}" >"${HOLDER_TRIES_FILE}" || log "cannot write ${HOLDER_TRIES_FILE}"
    if [[ "${n}" -le "${lim}" ]]; then
      log "holder: $2 (failed try ${n} of ${lim}); trying again next pass"
      log_none "$1"
    fi
  fi
  [[ "${n}" -ge "${lim}" && ! -e "${HOLDER_PAGED_FILE}" ]] || return 0
  # Text approved 2026-12-04.
  notify 4 L-HOLDER "NOS Linux: network-keeper VM will not start. Runners started without it." \
    "https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/nos-runner.md#13-the-job-vms-have-no-gateway"
  # Only a page ntfy took counts; otherwise the next failed try sends it again.
  if [[ "${NOTIFY_OK}" -eq 1 ]]; then : >"${HOLDER_PAGED_FILE}" || log "cannot write ${HOLDER_PAGED_FILE}"; fi
  log "holder: ${n} failed tries; the runner VMs start without the holder, and every pass tries it again"
}
# holder_hold: 0 while the holder is down and its failed tries are under the limit: no runner VM starts this pass.
holder_hold() {
  local n
  [[ "${NOS_HOLDER}" == 1 ]] || return 1
  listed "${HOLDER}" && return 1
  n="$(holder_tries)"
  [[ "${n}" -gt 0 && "${n}" -lt "$(holder_limit)" ]] || return 1
  gw_wait_log "holder: no runner VM starts while ${HOLDER} is retried (${n} of $(holder_limit) failed tries)"
  return 0
}
# holder_tend: off: stop a listed holder. On: start one when none is listed.

# A listed holder is never replaced, not even for a new NOS_IMAGE; only a rebuild or its own exit starts a new one.
holder_tend() {
  local started="" t
  if [[ "${NOS_HOLDER}" != 1 ]]; then
    holder_stop "the holder is off (NOS_HOLDER=${NOS_HOLDER})" || true
    return 0
  fi
  holder_fix
  if listed "${HOLDER}"; then
    # Adopt a holder with no state file (state dir removed by hand): the canary waits a full interval from now.
    if [[ ! -f "${HOLDER_FILE}" ]]; then holder_set "${HOLDER}" unknown "$(now)"; fi
    # 300 s of uptime ends a run of failed tries: the next failure starts a new count and may page again.
    if [[ -e "${HOLDER_TRIES_FILE}" || -e "${HOLDER_PAGED_FILE}" ]]; then
      started="$(sed -n 's/^started=//p' "${HOLDER_FILE}" 2>/dev/null)" || started=""
      t="$(now)"
      if [[ "${started}" =~ ^[0-9]+$ ]] && ((t - started >= 300)); then
        log "holder: ${HOLDER} has run for 300 s; failed-try count cleared"
        "${RM_BIN}" -f "${HOLDER_TRIES_FILE}" "${HOLDER_PAGED_FILE}"
      fi
    fi
    return 0
  fi
  if [[ -f "${HOLDER_FILE}" ]]; then
    started="$(sed -n 's/^started=//p' "${HOLDER_FILE}")" || started=""
    t="$(now)"
    if [[ "${started}" =~ ^[0-9]+$ ]] && ((t - started < 300)); then
      # container run -d can return 0 and the VM still exit at once: that counts as a failed try.
      holder_fail holder-exit "${HOLDER} exited within 300 s of its start"
    else
      log "holder: ${HOLDER} is gone (started ${started:-?}); starting it again"
    fi
    "${RM_BIN}" -f "${HOLDER_FILE}"
  fi
  holder_start || true
}

# holder_swap: on a clean pass, move the holder to NOS_IMAGE with an overlap, so one holder runs at every moment.

# Pass 1 starts a spare under the other name. A later pass checks it (canary): good, the spare becomes the holder and

# the old one stops; bad, the spare stops and the old one stays. Owner decision 2026-12-04; no page for a failed swap.
holder_swap() {
  local t cur_img="" sn="" k v ti="" ta="" retry="${NOS_HOLDER_SWAP_RETRY_S}" old rc=0
  [[ "${NOS_HOLDER}" == 1 && -n "${NOS_IMAGE}" && "${NOS_CANARY_EVERY_S}" =~ ^[1-9][0-9]*$ ]] || return 0
  listed "${HOLDER}" || return 0
  # Never while a fault is counted, a give-up stands, a canary proof is pending or the holder is retried.
  [[ ! -e "${CANARY_MISS_FILE}" && ! -e "${CANARY_REBUILD_FILE}" && ! -e "${CANARY_GAVE_UP}" && ! -e "${GW_GAVE_UP}" ]] || return 0
  [[ "$(gw_miss_now)" == 0 && "$(holder_tries)" == 0 ]] || return 0
  t="$(now)"
  if [[ -f "${HOLDER_SWAP_FILE}" ]]; then
    sn="$(sed -n 's/^name=//p' "${HOLDER_SWAP_FILE}")" || sn=""
    # holder_fix ran this pass, so the spare is listed and is not the holder. Checked again: a wrong name stops the only one.
    if [[ "${sn}" == "${HOLDER}" ]] || ! listed "${sn}"; then return 0; fi
    canary_probe "${sn}"
    if [[ "${CP_VERDICT}" != ok ]]; then
      log "holder: spare ${sn} on ${NOS_IMAGE} failed its check (${CP_VERDICT}: gw=${CP_W:--} dns=${CP_D:--} gh=${CP_H:--}); ${HOLDER} kept"
      holder_stop_one "${sn}" "it failed its check" || true
      "${RM_BIN}" -f "${HOLDER_SWAP_FILE}"
      printf 'image=%s\nat=%s\n' "${NOS_IMAGE}" "${t}" >"${HOLDER_SWAP_TRIED}" || log "cannot write ${HOLDER_SWAP_TRIED}"
      return 0
    fi
    old="${HOLDER}"
    # Name the spare first: a crash before the stop leaves two holders, and holder_fix stops the one not named.
    holder_set "${sn}" "${NOS_IMAGE}" "$(sed -n 's/^started=//p' "${HOLDER_SWAP_FILE}")"
    "${RM_BIN}" -f "${HOLDER_SWAP_FILE}" "${HOLDER_SWAP_TRIED}"
    log "holder: spare ${sn} on ${NOS_IMAGE} passed its check; it is now the holder; stopping ${old}"
    holder_stop_one "${old}" "replaced by ${sn} on ${NOS_IMAGE}" || true
    return 0
  fi
  cur_img="$(sed -n 's/^image=//p' "${HOLDER_FILE}" 2>/dev/null)" || cur_img=""
  [[ "${cur_img}" != "${NOS_IMAGE}" ]] || return 0
  if [[ -f "${HOLDER_SWAP_TRIED}" ]]; then
    while IFS='=' read -r k v; do
      case "${k}" in
        image) ti="${v}" ;;
        at) ta="${v}" ;;
        *) ;;
      esac
    done <"${HOLDER_SWAP_TRIED}"
    [[ "${retry}" =~ ^[0-9]+$ ]] || retry=600
    if [[ "${ti}" == "${NOS_IMAGE}" && "${ta}" =~ ^[0-9]+$ ]] && ((t - ta < retry)); then return 0; fi
  fi
  running || return 0
  sn="$(holder_other "${HOLDER}")"
  ctr run -d --rm --name "${sn}" -c "${NOS_HOLDER_CPUS}" -m "${NOS_HOLDER_MEMORY}" \
    --entrypoint /bin/sleep "${NOS_IMAGE}" infinity || rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    log "holder: spare ${sn} on ${NOS_IMAGE} did not start (rc ${rc}); ${HOLDER} kept; next try in ${retry} s"
    printf 'image=%s\nat=%s\n' "${NOS_IMAGE}" "${t}" >"${HOLDER_SWAP_TRIED}" || log "cannot write ${HOLDER_SWAP_TRIED}"
    # A half-started spare must not stay: holder_fix stops a second holder with no swap file.
    return 0
  fi
  printf 'name=%s\nimage=%s\nstarted=%s\n' "${sn}" "${NOS_IMAGE}" "${t}" >"${HOLDER_SWAP_FILE}" || log "cannot write ${HOLDER_SWAP_FILE}"
  RUNNING="${RUNNING}"$'\n'"${sn}"
  log "holder: started spare ${sn} on ${NOS_IMAGE} beside ${HOLDER} (${cur_img:-unknown}); it is checked next pass"
}

# --- Canary: the holder's own view of the network ---

# canary_probe NAME: run the canary in holder NAME. Sets CP_RC, CP_W, CP_D, CP_H, CP_VERDICT (ok|fault|outage|unknown), CP_HOST.

# It writes no state: the current holder's count is canary_step's, and a spare's check is the image swap's.
canary_probe() {
  local rc=0 line f w="" d="" h="" verdict host=-
  bounded "${NOS_CANARY_TIMEOUT_S}" "${CONTAINER_BIN}" exec "$1" /bin/bash -c "${CANARY_SH}" canary "${NOS_GW}" || rc=$?
  line="$(grep '^canary ' "${CTR_OUT}" 2>/dev/null | tail -n 1)" || line=""
  for f in ${line#canary }; do
    case "${f}" in
      gw=ok | gw=fail) w="${f#gw=}" ;;
      dns=ok | dns=fail) d="${f#dns=}" ;;
      gh=ok | gh=fail) h="${f#gh=}" ;;
      *) ;;
    esac
  done
  if [[ -z "${w}" || -z "${d}" || -z "${h}" ]]; then
    verdict=unknown
  elif [[ "${d}" == ok && "${h}" == ok ]]; then
    verdict=ok
  elif "${CURL_BIN}" -sS --max-time 10 -o /dev/null "${GITHUB_API_URL}/" >/dev/null 2>&1; then
    verdict=fault
    host=ok
  else
    verdict=outage
    host=fail
  fi
  CP_RC="${rc}"
  CP_W="${w}"
  CP_D="${d}"
  CP_H="${h}"
  CP_VERDICT="${verdict}"
  CP_HOST="${host}"
}
# CANARY_SH runs inside the holder with bash; $1 is the gateway. Prints "canary gw=ok|fail dns=ok|fail gh=ok|fail".

# gw: /proc/net/arp holds the gateway as a complete entry (flags not 0x0) after the DNS and HTTPS tries.

# dns: getent, as smoke.sh does. gh: any HTTP answer from api.github.com (a 403 rate limit still proves the route).
read -r -d '' CANARY_SH <<'EOF' || true
g="$1"; w=fail; d=fail; h=fail
if timeout 6 getent hosts api.github.com >/dev/null 2>&1; then d=ok; fi
if curl -sS -m 8 -o /dev/null https://api.github.com/ >/dev/null 2>&1; then h=ok; fi
while read -r ip _ fl _; do if [ "$ip" = "$g" ] && [ "$fl" != 0x0 ]; then w=ok; fi; done </proc/net/arp
echo "canary gw=$w dns=$d gh=$h"
EOF

# canary_step: at most every NOS_CANARY_EVERY_S, once the holder is that old, run CANARY_SH in it (container exec).

# A failed check counts only when the host itself reaches GitHub. Host failing too: an outage, counted neither way.

# No result counts neither way. NOS_CANARY_FAIL_PASSES counted checks in a row: CAUSE canary, jobs to GitHub-hosted.

# Owner decision 2026-12-04: the canary fault also orders the rebuild. Unproven live: `container exec` on container 1.7.1.

# It runs only on a pass with no gateway fault: on a fault pass the gateway check acts, and the canary waits.
canary_step() {
  local t last started rc=0 line f w="" d="" h="" verdict host=- miss prev tries need="${NOS_CANARY_FAIL_PASSES}"
  [[ "${NOS_HOLDER}" == 1 && "${NOS_CANARY_EVERY_S}" =~ ^[1-9][0-9]*$ ]] || return 0
  listed "${HOLDER}" || return 0
  t="$(now)"
  started="$(sed -n 's/^started=//p' "${HOLDER_FILE}" 2>/dev/null)" || started=""
  if [[ ! "${started}" =~ ^[0-9]+$ ]]; then
    log "canary: ${HOLDER_FILE} has no start time; reset to now, so the canary runs one interval from now"
    holder_set "${HOLDER}" unknown "${t}"
    started="${t}"
  fi
  [[ "${need}" =~ ^[1-9][0-9]*$ ]] || need=3
  last="$(sed -n 's/^at=//p' "${CANARY_FILE}" 2>/dev/null)" || last=0
  # An outage or a missing result is logged when it begins, not on every check.
  prev="$(sed -n 's/^result=//p' "${CANARY_FILE}" 2>/dev/null)" || prev=""
  [[ "${last}" =~ ^[0-9]+$ ]] || last=0
  if ((t - started >= NOS_CANARY_EVERY_S && t - last >= NOS_CANARY_EVERY_S)) && running; then
    if [[ "${need}" != "${NOS_CANARY_FAIL_PASSES}" ]]; then
      log "NOS_CANARY_FAIL_PASSES='${NOS_CANARY_FAIL_PASSES}' is not a whole number above 0; using 3"
    fi
    canary_probe "${HOLDER}"
    rc="${CP_RC}"
    w="${CP_W}"
    d="${CP_D}"
    h="${CP_H}"
    verdict="${CP_VERDICT}"
    host="${CP_HOST}"
    printf 'at=%s\nresult=%s\ngw=%s\ndns=%s\ngh=%s\nhost=%s\n' "${t}" "${verdict}" "${w:--}" "${d:--}" "${h:--}" "${host}" \
      >"${CANARY_FILE}" || log "cannot write ${CANARY_FILE}"
    miss="$(cat "${CANARY_MISS_FILE}" 2>/dev/null)" || miss=0
    [[ "${miss}" =~ ^[0-9]+$ ]] || miss=0
    case "${verdict}" in
      ok)
        if [[ "${miss}" -gt 0 ]]; then
          log "canary: ok again after ${miss} failed checks"
          "${RM_BIN}" -f "${CANARY_MISS_FILE}"
        fi
        if [[ -e "${CANARY_REBUILD_FILE}" ]]; then
          log "canary: ok after the ordered rebuild; the rebuild fixed the fault"
          "${RM_BIN}" -f "${CANARY_REBUILD_FILE}"
        fi
        if [[ -e "${CANARY_GAVE_UP}" ]]; then "${RM_BIN}" -f "${CANARY_GAVE_UP}"; fi
        ;;
      fault)
        miss=$((miss + 1))
        echo "${miss}" >"${CANARY_MISS_FILE}" || log "cannot write ${CANARY_MISS_FILE}"
        log "canary: inside ${HOLDER} gw=${w} dns=${d} gh=${h} while the host reaches GitHub (failed check ${miss} of ${need})"
        ;;
      outage)
        if [[ "${prev}" != outage ]]; then
          log "canary: inside ${HOLDER} gw=${w} dns=${d} gh=${h}, and the host cannot reach GitHub either: a GitHub or internet outage; not counted"
        fi
        ;;
      *) if [[ "${prev}" != unknown ]]; then log "canary: no result from ${HOLDER} (exit ${rc}); not counted"; fi ;;
    esac
  fi
  miss="$(cat "${CANARY_MISS_FILE}" 2>/dev/null)" || miss=0
  [[ "${miss}" =~ ^[0-9]+$ ]] || miss=0
  if [[ "${miss}" -lt "${need}" ]]; then
    # After a canary rebuild, no page until a check proves it worked or failed: the pass counts, as cause gw-repair.
    if [[ -e "${CANARY_REBUILD_FILE}" ]]; then
      GW_BAD=1
      CAUSE=gw-repair
      last="$(sed -n 's/^at=//p' "${CANARY_REBUILD_FILE}" 2>/dev/null)" || last=""
      # Unproven for NOS_PAGE_AFTER_S (no check ran or answered): cause canary, so L-CANARY can still go out.
      prev="${NOS_PAGE_AFTER_S}"
      if [[ ! "${prev}" =~ ^[0-9]+$ ]]; then
        log "NOS_PAGE_AFTER_S='${prev}' is not whole seconds; using 3600"
        prev=3600
      fi
      if [[ ! "${last}" =~ ^[0-9]+$ ]]; then
        # A mark with no time (garbled): its hour starts now.
        if ! printf 'at=%s\n' "${t}" >"${CANARY_REBUILD_FILE}"; then
          log "cannot write ${CANARY_REBUILD_FILE}; cause canary, so the page can still go out"
          CAUSE=canary
        fi
      elif ((t - last >= prev)); then
        CAUSE=canary
      fi
    fi
    return 0
  fi
  GW_BAD=1
  set_ubuntu "the holder VM cannot reach GitHub while MIMOLETTE can (${miss} canary checks)" || true
  # Rebuild tries are shared with gateway faults. With none left, cause canary pages L-CANARY on the 1-hour clock.
  if [[ -e "${CANARY_GAVE_UP}" ]]; then
    CAUSE=canary
    return 0
  fi
  tries="$(gw_tries)" || tries=0
  [[ "${tries}" =~ ^[0-9]+$ ]] || tries=0
  if [[ "${tries}" -ge "${NOS_GW_REPAIR_MAX}" ]]; then
    log "canary fault after ${tries} ordered rebuilds in ${NOS_GW_REPAIR_WINDOW_S} s; no rebuild left, giving up until the canary is ok"
    : >"${CANARY_GAVE_UP}" || log "cannot write ${CANARY_GAVE_UP}"
    "${RM_BIN}" -f "${CANARY_REBUILD_FILE}"
    CAUSE=canary
    return 0
  fi
  CAUSE=gw-repair
  # The new holder must fail NOS_CANARY_FAIL_PASSES checks again before the next rebuild.
  "${RM_BIN}" -f "${CANARY_MISS_FILE}"
  printf 'at=%s\n' "${t}" >"${CANARY_REBUILD_FILE}" || log "cannot write ${CANARY_REBUILD_FILE}"
  gw_order "${tries}" "the holder VM cannot reach GitHub while MIMOLETTE can (${miss} canary checks)"
  return 1
}

# gw_step (after a good self-check): the gateway checks, the holder, the canary and the rebuild.

# Returns 1 when nothing may start or restart this pass: a fault pass (defect 3), or a rebuild in its drain phase.

# GW_BAD=1 counts the pass for the 1-hour clock. CAUSE gw-repair (a rebuild can still help) never pages.

# CAUSE gateway (NOS_GW_REPAIR_MAX rebuilds in the window did not help) pages after 1 hour, as any cause.
gw_step() {
  local rc fault="" miss tries linux="" add=1
  if [[ -z "${NOS_GW}" ]]; then
    holder_tend
    return 0
  fi
  host_has "${NOS_GW}"
  rc=$?
  if req_load; then
    gw_rebuild "${rc}"
    return
  fi
  if [[ "${rc}" -eq 2 ]]; then
    log "ifconfig failed; gateway check skipped this pass"
    holder_tend
    return 0
  fi
  # With no Linux VM there is no Linux gateway to expect: no evidence either way.
  linux="$(listed_linux)" || linux=""
  if [[ "${rc}" -eq 1 && -n "${linux}" ]]; then
    fault="gateway ${NOS_GW} is on no host interface while Linux VMs run"
  elif peer_fault; then
    fault="the macOS runner reports its gateway ${NOS_PEER_GW} on no host interface while its VM runs"
    # The fault holds while the report is fresh; only a new report adds a fault pass.
    add="${PEER_NEW}"
  fi
  if [[ -z "${fault}" ]]; then
    GW_WAIT_LOGGED=""
    if [[ "${rc}" -eq 0 && -e "${GW_GAVE_UP}" ]]; then
      log "gateway ${NOS_GW} is on a host interface again; rebuild give-up cleared"
      "${RM_BIN}" -f "${GW_GAVE_UP}"
    fi
    holder_tend
    # 1: the canary ordered a rebuild; nothing starts this pass.
    canary_step || return 1
    if [[ "${GW_BAD}" -eq 0 ]]; then holder_swap; fi
    return 0
  fi
  if [[ -e "${GW_GAVE_UP}" ]]; then
    GW_BAD=1
    CAUSE=gateway
    # As for a failed self-check, jobs go to GitHub-hosted runners. The VMs keep running, so a returning gateway is seen.
    set_ubuntu "${fault}, and the ordered rebuild gave up" || true
    holder_tend
    return 0
  fi
  GW_BAD=1
  CAUSE=gw-repair
  if [[ "${add}" -eq 1 ]]; then
    miss="$(gw_miss_add)" || miss=1
    [[ "${miss}" =~ ^[0-9]+$ ]] || miss=1
    log "${fault} (fault pass ${miss} of ${NOS_GW_MISS_PASSES} in ${NOS_GW_MISS_WINDOW_S} s)"
  else
    miss="$(gw_miss_now)" || miss=0
    [[ "${miss}" =~ ^[0-9]+$ ]] || miss=0
  fi
  if [[ "${miss}" -lt "${NOS_GW_MISS_PASSES}" ]]; then
    # A Linux VM start now could bring the shared bridge back to this side and hide the fault (defect 3).
    gw_wait_log "no Linux VM starts or restarts while the gateway fault is being counted"
    return 1
  fi
  "${RM_BIN}" -f "${GW_MISS_FILE}"
  tries="$(gw_tries)" || tries=0
  [[ "${tries}" =~ ^[0-9]+$ ]] || tries=0
  if [[ "${tries}" -ge "${NOS_GW_REPAIR_MAX}" ]]; then
    log "gateway fault still there after ${tries} ordered rebuilds in ${NOS_GW_REPAIR_WINDOW_S} s; giving up until it is gone"
    : >"${GW_GAVE_UP}" || log "cannot write ${GW_GAVE_UP}"
    CAUSE=gateway
    set_ubuntu "${fault}, and the ordered rebuild gave up" || true
    holder_tend
    return 0
  fi
  gw_order "${tries}" "${fault}"
  return 1
}
# gw_order TRIES WHY: start an ordered rebuild (one of NOS_GW_REPAIR_MAX in the window): drain phase, all Linux VMs stop.
gw_order() {
  REQ_ID="$(now)"
  echo "${REQ_ID}" >>"${GW_TRIES_FILE}" || log "cannot write ${GW_TRIES_FILE}"
  req_put drain "${REQ_ID}"
  log "ordered rebuild ${REQ_ID} (try $(($1 + 1)) of ${NOS_GW_REPAIR_MAX}): stopping the Linux VMs and the holder; cause: $2"
  stop_all_slots
  holder_stop "ordered rebuild ${REQ_ID}" || true
}

# gw_rebuild HOST_RC: one pass of the rebuild.

# drain: stop the runner VMs and the holder, deregister the runners, and wait for proof that no macOS VM runs.

# start: the holder starts first, then the runner VMs; the request ends once NOS_GW is back. Each phase has a time limit.
gw_rebuild() {
  local hrc="$1" t n linux=""
  t="$(now)"
  GW_BAD=1
  CAUSE=gw-repair
  if [[ ! "${REQ_ID}" =~ ^[0-9]+$ || ! "${REQ_AT}" =~ ^[0-9]+$ ]]; then
    log "garbled ${NET_REQ}; removed"
    req_end
    holder_tend
    return 0
  fi
  case "${REQ_PHASE}" in
    drain)
      req_put drain "${REQ_AT}"
      # A failed try returns 0 on purpose: both runners go on as before it, and the next detection counts toward the limit.
      if ((t - REQ_AT >= NOS_GW_DRAIN_MAX_S)); then
        log "ordered rebuild ${REQ_ID}: no proof within ${NOS_GW_DRAIN_MAX_S} s that the macOS VM is gone; this try failed"
        req_end
        holder_tend
        return 0
      fi
      stop_all_slots
      holder_stop "ordered rebuild ${REQ_ID}" || true
      refresh_ls
      linux="$(listed_linux)" || linux=""
      if [[ "${LS_OK}" -ne 1 || -n "${linux}" ]]; then
        stuck_alert "${t}"
        gw_wait_log "ordered rebuild ${REQ_ID}: waiting for the Linux VMs and the holder to stop"
        return 1
      fi
      if n="$(slot_id_left)"; then
        stuck_alert "${t}"
        gw_wait_log "ordered rebuild ${REQ_ID}: waiting until slot ${n}'s runner is deleted at GitHub"
        return 1
      fi
      if ! peer_released; then
        if [[ "${PEER_FOREIGN}" -eq 1 ]]; then foreign_alert; else stuck_alert "${t}"; fi
        gw_wait_log "ordered rebuild ${REQ_ID}: ${PEER_WAIT}"
        return 1
      fi
      req_put start "${t}"
      log "ordered rebuild ${REQ_ID}: Linux VMs stopped and ${PEER_WHY}; starting the Linux VMs first, the holder before the runners"
      if [[ "${NOS_HOLDER}" == 1 ]]; then holder_start || true; fi
      return 0
      ;;
    start)
      if [[ "${hrc}" -eq 0 ]]; then
        log "ordered rebuild ${REQ_ID}: gateway ${NOS_GW} is back; the macOS runner may start again"
        req_end
        GW_BAD=0
        CAUSE=""
        # A canary rebuild is proven only by a good check of the new holder; until then the pass still counts.
        if [[ -e "${CANARY_REBUILD_FILE}" ]]; then
          GW_BAD=1
          CAUSE=gw-repair
        fi
        holder_tend
        return 0
      fi
      if ((t - REQ_AT >= NOS_GW_UP_S)); then
        log "ordered rebuild ${REQ_ID}: gateway ${NOS_GW} not back ${NOS_GW_UP_S} s after the Linux start; this try failed"
        req_end
        holder_tend
        return 0
      fi
      req_put start "${REQ_AT}"
      holder_tend
      return 0
      ;;
    *)
      log "garbled ${NET_REQ} (phase '${REQ_PHASE}'); removed"
      req_end
      holder_tend
      return 0
      ;;
  esac
}

# pass_body: one pass. Returns 1 on a failed self-check, token or slot check (CAUSE set), or when a signal cut it short.
pass_body() {
  local ok=1
  HOLDER_FAILED_PASS=0
  holder_pick
  local_check || ok=0
  if [[ "${LS_OK}" -eq 1 ]]; then reconcile; fi
  # The LAN guard may be off: stop every VM now, before anything that needs the network or a token.
  # The holder too: it runs no job code, but a VM that can reach the LAN unguarded is not kept for the layout.
  if [[ "${ok}" -eq 0 && "${KIND}" == pf ]]; then
    stop_all_slots
    holder_stop "self-check: ${REASON}" || true
  fi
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
  # A rebuild in its drain phase starts nothing, and restarts nothing it just stopped.
  if ! gw_step; then return 1; fi
  # The holder starts before any runner VM; while it is retried under its limit, the runner VMs wait.
  if holder_hold; then return 0; fi
  running || return 1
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

# L-GATEWAY approved 2026-12-03. L-CANARY, L-HOLDER and L-FOREIGN approved 2026-12-04 (short: phone screens).
page_text() {
  case "$1" in
    canary)
      PAGE_KIND=L-CANARY
      PAGE_CLICK="https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/nos-runner.md#13-the-job-vms-have-no-gateway"
      PAGE_MSG="NOS Linux: VM network broken, rebuild failed. Jobs on GitHub runners."
      ;;
    gateway)
      PAGE_KIND=L-GATEWAY
      PAGE_CLICK="https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/nos-runner.md#13-the-job-vms-have-no-gateway"
      PAGE_MSG="NOS Linux runners: the job VMs have no network gateway on MIMOLETTE, and the automatic rebuild did not fix it. Jobs move to GitHub-hosted runners. Follow the runbook to restart both runners, Linux first."
      ;;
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
  # gw-repair: an ordered rebuild can still help, so no page yet; the page waits for cause gateway (the rebuilds gave up).
  if [[ "${INC_PAGED}" -ne 1 && "$1" != gw-repair ]] && ((t - INC_SINCE >= after)); then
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
  (umask 077 && mkdir -p "${NOS_NET_DIR}") || log "cannot create ${NOS_NET_DIR}; no rebuild request can be written"
  # A failed self-check or token must not let the macOS runner start mid-rebuild; its hold has its own cap.
  gw_beat
  CAUSE=""
  START_FAILED=0
  GH_SIDE=0
  RELOAD_FAILED=0
  GW_BAD=0
  reload_updater
  running || return 1
  pass_body || rc=1
  running || return 1
  if [[ "${rc}" -ne 0 || "${START_FAILED}" -eq 1 || "${RELOAD_FAILED}" -eq 1 || "${GW_BAD}" -eq 1 ]]; then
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
  # A stop mid-rebuild must not hold the macOS runner: drop the request (its beat would also go stale).
  if [[ -f "${NET_REQ}" ]]; then
    "${RM_BIN}" -f "${NET_REQ}"
    log "stopping: ordered rebuild request removed, so the macOS runner goes on"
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
  # The holder stays up: with no Linux VM, a macOS VM started now would build its network first (drill 2026-12-03).
  if [[ "${LS_OK}" -eq 1 ]] && listed "${HOLDER}"; then log "stopping: holder ${HOLDER} left running so the Linux network keeps a VM"; fi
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
