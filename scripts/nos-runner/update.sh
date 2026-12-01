#!/bin/bash
# Updater LaunchAgent job (every 600 s): update the clone, run install.sh when scripts/nos-runner/ changed. Always exits 0.

# After NOS_UPDATE_STALE_S (default 24 h) with no good pass it pages once (LU-STALE); the next good pass sends LU-OK.
set -uo pipefail
unset CDPATH

GIT_BIN="${GIT_BIN:-git}"
BASH_BIN="${BASH_BIN:-/bin/bash}"
RM_BIN="${RM_BIN:-rm}"
SLEEP_BIN="${SLEEP_BIN:-sleep}"
CURL_BIN="${CURL_BIN:-curl}"
NTFY_BASE="${NTFY_BASE:-https://ntfy.sh}"
CLONE="${NOS_CLONE:-${HOME}/.local/share/dev-env}"
STATE_DIR="${NOS_STATE_DIR:-${HOME}/.local/state/nos-runner}"
MARK="${STATE_DIR}/installed-rev"
# Epoch of the first failed pass since the last good one, and a marker that LU-STALE went out (later failures stay quiet).
FAIL_SINCE="${STATE_DIR}/update-fail-since"
ALERTED="${STATE_DIR}/update-alerted"
STALE_AFTER="${NOS_UPDATE_STALE_S:-86400}"

log() {
  local ts
  ts="$(date '+%Y-%m-%dT%H:%M:%S%z')" || ts=unknown-time
  printf '%s update: %s\n' "${ts}" "$*" >&2
}

# notify PRIORITY KIND MSG [CLICK]: 4 pages, 2 is quiet; CLICK is the ntfy tap-through link. NOTIFY_OK=1 when ntfy accepted.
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

# pass_failed REASON: start the clock on the first failed pass; page once (LU-STALE) when no pass was good for STALE_AFTER s.
pass_failed() {
  local t since stale="${STALE_AFTER}"
  log "$1; will retry"
  t="$(date +%s)" || t=0
  since="$(cat "${FAIL_SINCE}" 2>/dev/null)" || since=""
  if [[ ! "${since}" =~ ^[0-9]+$ ]]; then
    since="${t}"
    (umask 077 && mkdir -p "${STATE_DIR}" && printf '%s\n' "${since}" >"${FAIL_SINCE}") || log "cannot write ${FAIL_SINCE}"
  fi
  if [[ ! "${stale}" =~ ^[0-9]+$ ]] || [[ "${stale}" -lt 1 ]]; then
    log "NOS_UPDATE_STALE_S is not a positive number; using 86400"
    stale=86400
  fi
  if ((t - since >= stale)) && [[ ! -e "${ALERTED}" ]]; then
    notify 4 LU-STALE "NOS Linux runners: the updater has failed for 24 hours, so the runners keep old code. Read the log: tail -n 50 ~/Library/Logs/nos-runner-update.log" \
      "https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/nos-runner.md#5-updates"
    if [[ "${NOTIFY_OK}" -eq 1 ]]; then (umask 077 && : >"${ALERTED}") || log "cannot write ${ALERTED}"; fi
  fi
}

# pass_ok: a pass that ended up to date or installed. Ends the clock; sends LU-OK only if LU-STALE went out.

# update-fails is the count file from before the 24-hour clock; nothing reads it.
pass_ok() {
  "${RM_BIN}" -f "${FAIL_SINCE}" "${STATE_DIR}/update-fails"
  if [[ -e "${ALERTED}" ]]; then
    notify 2 LU-OK "NOS Linux runners: fixed. The updater works again."
    if [[ "${NOTIFY_OK}" -eq 1 ]]; then "${RM_BIN}" -f "${ALERTED}"; fi
  fi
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
trap 'exit 0' HUP INT TERM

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
  # Not `git pull`: two pulls collide on FETCH_HEAD. The swm updater runs in the same second; the clone lock orders them.
  if ! git_update; then
    pass_failed "${UPDATE_WHY}"
    return 0
  fi

  # The last commit that touched scripts/nos-runner/ is the version to install; the mark file records what is installed.
  local rev have
  rev="$("${GIT_BIN}" -C "${CLONE}" log -1 --format=%H -- scripts/nos-runner 2>/dev/null)" || rev=""
  if [[ -z "${rev}" ]]; then
    pass_failed "cannot read the scripts/nos-runner revision"
    return 0
  fi
  have="$(cat "${MARK}" 2>/dev/null)" || have=""
  if [[ "${rev}" == "${have}" ]]; then
    pass_ok
    return 0
  fi

  log "scripts/nos-runner changed (${have:-none} -> ${rev}); running install.sh"
  if NOS_FROM_UPDATER=1 "${BASH_BIN}" "${CLONE}/scripts/nos-runner/install.sh"; then
    (umask 077 && mkdir -p "${STATE_DIR}" && printf '%s\n' "${rev}" >"${MARK}") || log "cannot write ${MARK}"
    pass_ok
  else
    pass_failed "install.sh failed"
  fi
  return 0
}

# One line, so bash has parsed it all before install.sh can replace this file.
main; exit 0
