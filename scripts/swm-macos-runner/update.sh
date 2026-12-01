#!/bin/bash
# Updater job (every 600 s): pull; run install.sh on new runner code when no job runs; exits 0. Pages after 24 h not good (A5).
set -uo pipefail
unset CDPATH

GIT_BIN="${GIT_BIN:-git}"
BASH_BIN="${BASH_BIN:-/bin/bash}"
RM_BIN="${RM_BIN:-rm}"
SLEEP_BIN="${SLEEP_BIN:-sleep}"
CURL_BIN="${CURL_BIN:-curl}"
NTFY_BASE="${NTFY_BASE:-https://ntfy.sh}"
CLONE="${SWM_CLONE:-${HOME}/.local/share/dev-env}"
STATE_DIR="${SWM_STATE_DIR:-${HOME}/.local/state/swm-macos-runner}"
MARK="${STATE_DIR}/installed"
SLOT_FILE="${STATE_DIR}/slot"
# Tells an idle supervisor to hold off starting a VM until this install is done.
PENDING="${STATE_DIR}/update-pending"
# BAD_SINCE: epoch of the first pass that was not good; ALERTED: MU-STALE went out for it.
BAD_SINCE="${STATE_DIR}/update-bad-since"
ALERTED="${STATE_DIR}/update-alerted"
STALE_S="${SWM_UPDATE_STALE_S:-86400}"
# Left by the v1 updater: a count, and its pending page's marker (a page went out, so an MU-OK is owed).
OLD_FAILS="${STATE_DIR}/update-fails"
OLD_PENDING_ALERTED="${STATE_DIR}/update-pending-alerted"
LINK=https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/swm-macos-runner.md#3a-the-updater

log() {
  local ts
  ts="$(date '+%Y-%m-%dT%H:%M:%S%z')" || ts=unknown-time
  printf '%s update: %s\n' "${ts}" "$*" >&2
}

# notify PRIO KIND MSG [CLICK]: Priority 4 page, 2 quiet; CLICK: tap-through link. NOTIFY_OK=1 when ntfy took it; logs ALERT.
notify() {
  local prio="$1" kind="$2" msg="$3" class=quiet click=()
  NOTIFY_OK=0
  if [[ -n "${4:-}" ]]; then click=(-H "Click: $4"); fi
  if [[ "${prio}" -eq 4 ]]; then class=page; fi
  log "ALERT class=${class} pool=macos kind=${kind}"
  if [[ -z "${NTFY_TOPIC:-}" ]]; then
    log "warning: NTFY_TOPIC is unset; alert not sent: ${msg}"
    return 0
  fi
  if [[ ! "${NTFY_TOPIC}" =~ ^[A-Za-z0-9_.-]+$ ]]; then
    log "warning: NTFY_TOPIC has characters outside A-Za-z0-9_.-; alert not sent: ${msg}"
    return 0
  fi
  # The URL goes to curl on stdin so the topic never shows in ps.
  if printf 'url = "%s/%s"\n' "${NTFY_BASE}" "${NTFY_TOPIC}" | "${CURL_BIN}" -fsS --max-time 20 -K - -H "Priority: ${prio}" ${click[@]+"${click[@]}"} -d "${msg}" >/dev/null 2>&1; then
    NOTIFY_OK=1
  else
    log "ntfy delivery failed"
  fi
  return 0
}

# pass_bad: a pass that failed or only waited. Starts the clock; one MU-STALE page once it is SWM_UPDATE_STALE_S old.
pass_bad() {
  local since t limit="${STALE_S}"
  if [[ ! "${limit}" =~ ^[0-9]+$ ]] || [[ "${limit}" -lt 1 ]]; then
    log "SWM_UPDATE_STALE_S is not a positive number; using 86400"
    limit=86400
  fi
  t="$(date +%s)"
  since="$(cat "${BAD_SINCE}" 2>/dev/null)" || since=""
  if [[ ! "${since}" =~ ^[0-9]+$ ]]; then
    # A new incident. ALERTED left with no v1 count is a fixed notice that never reached ntfy: drop it so this one can page.
    if [[ -e "${ALERTED}" && ! -e "${OLD_FAILS}" ]]; then
      log "the fixed notice for the last updater page never reached ntfy; dropped for this new incident"
      "${RM_BIN}" -f "${ALERTED}"
    fi
    # The v1 pending marker lived only while update-pending did; without it, that page's incident is over.
    if [[ -e "${OLD_PENDING_ALERTED}" && ! -e "${PENDING}" ]]; then "${RM_BIN}" -f "${OLD_PENDING_ALERTED}"; fi
    since="${t}"
    (umask 077 && mkdir -p "${STATE_DIR}" && printf '%s\n' "${since}" >"${BAD_SINCE}") || log "cannot write ${BAD_SINCE}"
  fi
  [[ $((t - since)) -ge "${limit}" ]] || return 0
  if [[ -e "${ALERTED}" || -e "${OLD_PENDING_ALERTED}" ]]; then
    log "ALERT class=none pool=macos kind=updater-stale (paged for this incident)"
    return 0
  fi
  notify 4 updater-stale "SWM macOS runners: no update has installed for 24 hours, so the runner keeps old code. Read the log: ~/Library/Logs/swm-macos-runner-update.log" "${LINK}"
  if [[ "${NOTIFY_OK}" -eq 1 ]]; then (umask 077 && : >"${ALERTED}") || log "cannot write ${ALERTED}"; fi
}

# pass_failed REASON: log the failed pass and count it as not good.
pass_failed() {
  log "$1; will retry"
  pass_bad
}

# pass_ok: a pass that ended up to date or installed. Ends the clock; one MU-OK only when MU-STALE (or a v1 page) went out.
pass_ok() {
  "${RM_BIN}" -f "${BAD_SINCE}" "${OLD_FAILS}"
  if [[ -e "${ALERTED}" || -e "${OLD_PENDING_ALERTED}" ]]; then
    notify 2 updater-ok "SWM macOS runners: fixed. Updates install again."
    if [[ "${NOTIFY_OK}" -eq 1 ]]; then "${RM_BIN}" -f "${ALERTED}" "${OLD_PENDING_ALERTED}"; fi
  fi
}

# mark_pending: write PENDING (with its first epoch, for the log) so an idle supervisor holds off a new VM.
mark_pending() {
  [[ -e "${PENDING}" ]] && return 0
  (umask 077 && mkdir -p "${STATE_DIR}" && date +%s >"${PENDING}") || log "cannot write ${PENDING}"
}

# Clone lock, same path in both updaters: "<epoch> <pid>". Busy: wait CLONE_LOCK_WAIT_S s. Older than CLONE_LOCK_STALE_S s: break.
GIT_LOCK="${CLONE_LOCK:-${HOME}/.local/state/dev-env-clone.lock}"
LOCK_WAIT_S="${CLONE_LOCK_WAIT_S:-60}"
LOCK_STALE_S="${CLONE_LOCK_STALE_S:-300}"
LOCK_HELD=0
UPDATE_WHY="git update failed"

# take_lock: 0 when this process holds the lock, 1 when it stayed busy for LOCK_WAIT_S s.
take_lock() {
  local waited=0 held now since
  mkdir -p "$(dirname "${GIT_LOCK}")" 2>/dev/null || true
  while :; do
    now="$(date +%s)" || now=0
    if (set -C && printf '%s %s\n' "${now}" "$$" >"${GIT_LOCK}") 2>/dev/null; then
      LOCK_HELD=1
      return 0
    fi
    held="$(cat "${GIT_LOCK}" 2>/dev/null)" || held=""
    since="${held%% *}"
    if [[ "${since}" =~ ^[0-9]+$ ]]; then
      if ((now - since >= LOCK_STALE_S)); then
        log "breaking a clone lock ${LOCK_STALE_S} s old or more"
        "${RM_BIN}" -f "${GIT_LOCK}"
        waited=$((waited + 1))
        [[ "${waited}" -le "${LOCK_WAIT_S}" ]] && continue
      fi
    fi
    if [[ "${waited}" -ge "${LOCK_WAIT_S}" ]]; then
      # A lock with no epoch is a holder that died while writing it: clear it for the next pass.
      if [[ ! "${since}" =~ ^[0-9]+$ ]]; then "${RM_BIN}" -f "${GIT_LOCK}"; fi
      return 1
    fi
    waited=$((waited + 1))
    "${SLEEP_BIN}" 1
  done
}

# release_lock: remove the lock only when this process still owns it (a stale-break may have replaced it).
release_lock() {
  local held
  [[ "${LOCK_HELD}" -eq 1 ]] || return 0
  LOCK_HELD=0
  held="$(cat "${GIT_LOCK}" 2>/dev/null)" || held=""
  if [[ "${held##* }" == "$$" ]]; then "${RM_BIN}" -f "${GIT_LOCK}"; fi
  return 0
}
trap release_lock EXIT
trap 'exit 1' HUP INT TERM

# git_update: fetch and merge under the clone lock. Lock still busy but the clone is at origin/main: good.
git_update() {
  local rc=0 head remote
  if ! take_lock; then
    head="$("${GIT_BIN}" -C "${CLONE}" rev-parse HEAD 2>/dev/null)" || head=""
    remote="$("${GIT_BIN}" -C "${CLONE}" rev-parse origin/main 2>/dev/null)" || remote=""
    if [[ -n "${head}" && "${head}" == "${remote}" ]]; then
      log "clone lock busy; the clone is already at origin/main"
      return 0
    fi
    UPDATE_WHY="git update failed: the clone lock stayed busy for ${LOCK_WAIT_S} s"
    return 1
  fi
  if ! "${GIT_BIN}" -C "${CLONE}" fetch --quiet --no-write-fetch-head origin >/dev/null 2>&1 ||
    ! "${GIT_BIN}" -C "${CLONE}" merge --quiet --ff-only origin/main >/dev/null 2>&1; then
    rc=1
  fi
  release_lock
  return "${rc}"
}

main() {
  # Not `git pull`: two pulls collide on FETCH_HEAD. The NOS updater runs in the same second; the clone lock orders them.
  if ! git_update; then
    pass_failed "${UPDATE_WHY}"
    return 0
  fi

  # Version: the last commit touching the runner code or the github-app.sh it borrows from nos-runner/.
  local rev have job k v
  rev="$("${GIT_BIN}" -C "${CLONE}" log -1 --format=%H -- scripts/swm-macos-runner scripts/nos-runner/github-app.sh 2>/dev/null)" || rev=""
  if [[ -z "${rev}" ]]; then
    pass_failed "cannot read the scripts/swm-macos-runner revision"
    return 0
  fi
  have="$(cat "${MARK}" 2>/dev/null)" || have=""
  if [[ "${rev}" == "${have}" ]]; then
    "${RM_BIN}" -f "${PENDING}"
    pass_ok
    return 0
  fi

  # install.sh restarts the supervisor, which would end a running job. Wait for job=0 (no slot file: no job).
  job=0
  if [[ -f "${SLOT_FILE}" ]]; then
    while IFS='=' read -r k v; do
      if [[ "${k}" == "job" ]]; then job="${v:-0}"; fi
    done <"${SLOT_FILE}"
  fi
  if [[ "${job}" != 0 ]]; then
    log "new version ${rev} but a job is running; waiting"
    mark_pending
    # Not a failure, but not good either: an update that waits 24 hours pages (A5).
    pass_bad
    return 0
  fi

  log "runner code changed (${have:-none} -> ${rev}); running install.sh"
  # SWM_FROM_UPDATER: install.sh must not bootout this job from inside itself.
  if SWM_FROM_UPDATER=1 "${BASH_BIN}" "${CLONE}/scripts/swm-macos-runner/install.sh"; then
    (umask 077 && mkdir -p "${STATE_DIR}" && printf '%s\n' "${rev}" >"${MARK}") || log "cannot write ${MARK}"
    "${RM_BIN}" -f "${PENDING}"
    pass_ok
  else
    pass_failed "install.sh failed"
  fi
  return 0
}

# One line, so bash has parsed it all before install.sh can replace this file.
main; exit 0
