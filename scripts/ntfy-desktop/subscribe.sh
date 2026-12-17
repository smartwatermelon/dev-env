#!/bin/bash
# Show ntfy pushes on this Mac's screen: one stream to the topic, one notification per message.

# Runs from a LaunchAgent under /bin/bash 3.2: no bash 4+ features.

# The topic is a secret: read from a mode-600 file, sent to curl on stdin, never logged.
set -uo pipefail
unset CDPATH

CURL_BIN="${CURL_BIN:-curl}"
JQ_BIN="${JQ_BIN:-jq}"
OSASCRIPT_BIN="${OSASCRIPT_BIN:-osascript}"
OPEN_BIN="${OPEN_BIN:-open}"
SLEEP_BIN="${SLEEP_BIN:-sleep}"
DATE_BIN="${DATE_BIN:-date}"
NTFY_BASE="${NTFY_BASE:-https://ntfy.sh}"
ENV_FILE="${NTFY_DESKTOP_ENV_FILE:-${HOME}/.config/ntfy-desktop/env}"
STATE_DIR="${NTFY_DESKTOP_STATE_DIR:-${HOME}/.local/state/ntfy-desktop}"
# No data (not even ntfy's keepalive, about every 45 s) for this long means a dead stream, as after sleep.
READ_TIMEOUT_S="${NTFY_DESKTOP_READ_TIMEOUT_S:-120}"
# Stop after this many connections; 0 runs forever. Tests set it.
MAX_LOOPS="${NTFY_DESKTOP_MAX_LOOPS:-0}"
# The fixed fallback title. ntfy's own default title contains the topic, so it is never shown.
DEFAULT_TITLE="Runner alert"
PID_FILE="${STATE_DIR}/curl.pid"
SEEN_KEEP=500
MAX_BODY=600
MAX_TITLE=120

TOPIC=""
QUIET=show
PAGE_STYLE=alert
CATCHUP_S=43200

log() {
  local ts
  ts="$("${DATE_BIN}" '+%Y-%m-%dT%H:%M:%S%z')" || ts="-"
  printf '%s ntfy-desktop: %s\n' "${ts}" "$*"
}
die() {
  log "error: $*"
  exit 1
}

# mode_ok FILE: true when only the owner can read or write FILE (ls is the same on macOS and Linux).
mode_ok() {
  local perms
  perms="$(ls -ln "$1" 2>/dev/null)" || return 1
  perms="${perms%% *}"
  perms="${perms%[@+.]}"
  [[ "${perms}" == "-rw-------" || "${perms}" == "-r--------" ]]
}

# conf_value KEY: the value of the first KEY= line in the env file. The file is parsed, never sourced.
conf_value() { sed -n "s/^$1=//p" "${ENV_FILE}" | sed -n 1p; }

load_config() {
  local v
  [[ -f "${ENV_FILE}" ]] || die "no config file ${ENV_FILE}; see docs/runbooks/ntfy-desktop.md"
  mode_ok "${ENV_FILE}" || die "${ENV_FILE} must be mode 600 (run: chmod 600 ${ENV_FILE})"
  TOPIC="$(conf_value NTFY_TOPIC)"
  [[ -n "${TOPIC}" ]] || die "no NTFY_TOPIC line in ${ENV_FILE}"
  [[ "${TOPIC}" =~ ^[A-Za-z0-9_.-]+$ ]] || die "NTFY_TOPIC in ${ENV_FILE} has characters outside A-Za-z0-9_.-"
  v="$(conf_value NTFY_DESKTOP_QUIET)"
  case "${v}" in "") ;; show | skip) QUIET="${v}" ;; *) die "NTFY_DESKTOP_QUIET must be show or skip" ;; esac
  v="$(conf_value NTFY_DESKTOP_PAGE_STYLE)"
  case "${v}" in "") ;; alert | banner) PAGE_STYLE="${v}" ;; *) die "NTFY_DESKTOP_PAGE_STYLE must be alert or banner" ;; esac
  v="$(conf_value NTFY_DESKTOP_CATCHUP_S)"
  if [[ -n "${v}" ]]; then
    [[ "${v}" =~ ^[0-9]+$ ]] || die "NTFY_DESKTOP_CATCHUP_S must be a number of seconds"
    CATCHUP_S="${v}"
  fi
}

now() { "${DATE_BIN}" +%s; }

# jfield LINE FILTER: one field of a JSON line, raw. Each field is its own jq call: no eval, no shell parsing.
jfield() { printf '%s\n' "$1" | "${JQ_BIN}" -r "$2" 2>/dev/null; }

# clip TEXT MAX: TEXT cut to MAX characters, with an ellipsis when cut.
clip() {
  if [[ "${#1}" -gt "$2" ]]; then printf '%s...' "${1:0:$2}"; else printf '%s' "$1"; fi
}

last_time() { cat "${STATE_DIR}/last_time" 2>/dev/null || echo 0; }

# note_time T: remember the newest server time seen, so a reconnect asks only for what came after it.
note_time() {
  local last
  [[ "$1" =~ ^[0-9]+$ ]] || return 0
  last="$(last_time)"
  [[ "${last}" =~ ^[0-9]+$ ]] || last=0
  if [[ "$1" -gt "${last}" ]]; then printf '%s\n' "$1" >"${STATE_DIR}/last_time"; fi
}

# since_value: 10 s before the newest time seen (dedupe drops the overlap), never before the catch-up window.
since_value() {
  local floor last
  floor=$(($(now) - CATCHUP_S))
  last="$(last_time)"
  [[ "${last}" =~ ^[0-9]+$ ]] || last=0
  last=$((last - 10))
  if [[ "${last}" -gt "${floor}" ]]; then echo "${last}"; else echo "${floor}"; fi
}

seen() { grep -Fxq -- "$1" "${STATE_DIR}/seen" 2>/dev/null; }

# remember ID: add ID to the seen list; keep the newest SEEN_KEEP ids.
remember() {
  local keep
  keep="$(tail -n $((SEEN_KEEP - 1)) "${STATE_DIR}/seen" 2>/dev/null)"
  if [[ -n "${keep}" ]]; then printf '%s\n%s\n' "${keep}" "$1" >"${STATE_DIR}/seen"; else printf '%s\n' "$1" >"${STATE_DIR}/seen"; fi
}

# The notification mechanism. Texts go to osascript as arguments after "--", never into script source.

# banner TITLE BODY SOUND: a Notification Center banner; an empty SOUND plays none.
banner() {
  if [[ -n "$3" ]]; then
    "${OSASCRIPT_BIN}" -e 'on run argv' \
      -e 'display notification (item 2 of argv) with title (item 1 of argv) sound name (item 3 of argv)' \
      -e 'end run' -- "$1" "$2" "$3" >/dev/null 2>&1
  else
    "${OSASCRIPT_BIN}" -e 'on run argv' \
      -e 'display notification (item 2 of argv) with title (item 1 of argv)' \
      -e 'end run' -- "$1" "$2" >/dev/null 2>&1
  fi
}

# modal_alert TITLE BODY CLICK: an alert that stays until dismissed. "Open link" opens CLICK.

# Runs in the background. AbandonProcessGroup (plist) keeps it up across restarts.
modal_alert() {
  (
    local choice
    choice="$("${OSASCRIPT_BIN}" -e 'on run argv' \
      -e 'if item 3 of argv is "" then' -e 'set b to {"OK"}' -e 'else' -e 'set b to {"Open link", "OK"}' -e 'end if' \
      -e 'activate' \
      -e 'with timeout of 86400 seconds' \
      -e 'set r to display alert (item 1 of argv) message (item 2 of argv) as critical buttons b default button "OK"' \
      -e 'end timeout' \
      -e 'return button returned of r' \
      -e 'end run' -- "$1" "$2" "$3" 2>/dev/null)"
    if [[ "${choice}" == "Open link" && -n "$3" ]]; then "${OPEN_BIN}" "$3" >/dev/null 2>&1; fi
  ) &
}

# notify_desktop CLASS TITLE BODY CLICK: CLASS is page or quiet. Swap the mechanism here.
notify_desktop() {
  local class="$1" title="$2" body="$3" click="$4" rc=0
  if [[ "${class}" == quiet ]]; then
    if [[ -n "${click}" ]]; then body="${body}"$'\n'"Link: ${click}"; fi
    banner "${title}" "${body}" "" || rc=1
    return "${rc}"
  fi
  if [[ "${PAGE_STYLE}" == alert ]]; then
    # The banner gives the sound and a Notification Center entry; the alert stays on screen.
    banner "${title}" "${body}" Sosumi || rc=1
    modal_alert "${title}" "${body}" "${click}"
  else
    if [[ -n "${click}" ]]; then body="${body}"$'\n'"Link: ${click}"; fi
    banner "${title}" "${body}" Sosumi || rc=1
  fi
  return "${rc}"
}

# handle_line LINE: one line of the JSON stream. Never logs the line: every line carries the topic.
handle_line() {
  local line="$1" ev id t prio title msg click class age
  ev="$(jfield "${line}" '.event // empty')" || {
    log "skipped a line that is not JSON"
    return 0
  }
  case "${ev}" in
    keepalive)
      # Not on "open": cached messages older than the open line may still follow it.
      t="$(jfield "${line}" '.time // empty')" || t=""
      note_time "${t}"
      return 0
      ;;
    message) ;;
    *) return 0 ;;
  esac
  id="$(jfield "${line}" '.id // empty')"
  if [[ ! "${id}" =~ ^[A-Za-z0-9_-]{1,64}$ ]]; then
    log "skipped a message with no usable id"
    return 0
  fi
  if seen "${id}"; then
    log "skipped id=${id}: already shown"
    return 0
  fi
  t="$(jfield "${line}" '.time // 0')"
  [[ "${t}" =~ ^[0-9]+$ ]] || t=0
  age=$(($(now) - t))
  remember "${id}"
  note_time "${t}"
  if [[ "${age}" -gt "${CATCHUP_S}" ]]; then
    log "skipped id=${id}: older than the catch-up window"
    return 0
  fi
  prio="$(jfield "${line}" '.priority // 3')"
  [[ "${prio}" =~ ^[1-5]$ ]] || prio=3
  class=quiet
  if [[ "${prio}" -ge 4 ]]; then class=page; fi
  if [[ "${class}" == quiet && "${QUIET}" == skip ]]; then
    log "skipped id=${id}: quiet (priority ${prio}) and NTFY_DESKTOP_QUIET=skip"
    return 0
  fi
  title="$(jfield "${line}" '.title // empty')"
  [[ -n "${title}" ]] || title="${DEFAULT_TITLE}"
  msg="$(jfield "${line}" '.message // empty')"
  click="$(jfield "${line}" '.click // empty')"
  if [[ -n "${click}" && ! "${click}" =~ ^https://[^[:space:]]+$ ]]; then
    log "id=${id}: dropped a click link that is not https"
    click=""
  fi
  msg="$(clip "${msg}" "${MAX_BODY}")"
  # A message from the catch-up (after sleep or a lost network) says when it was sent.
  if [[ "${age}" -gt 120 && "${t}" -gt 0 ]]; then
    msg="${msg} (sent $(jfield "${line}" '.time | localtime | strftime("%H:%M")'))"
  fi
  title="$(clip "${title}" "${MAX_TITLE}")"
  if notify_desktop "${class}" "${title}" "${msg}" "${click}"; then
    log "shown id=${id} class=${class} priority=${prio}"
  else
    log "id=${id}: osascript failed to show the notification (class=${class})"
  fi
  return 0
}

# connect_once: read one stream until it ends or is silent READ_TIMEOUT_S. GOT_DATA=1 if a line came.

# A pipe, not a named fifo: under bash 3.2 a fifo open fails with EINTR when a child exits.

# bash 3.2 has no $! for a process substitution, so the producer writes curl's pid to a file.

# The producer ends the stream with a "#curl-exit N" line.
connect_once() {
  local since line curl_rc="unknown"
  GOT_DATA=0
  since="$(since_value)"
  : >"${PID_FILE}"
  # The URL goes to curl on stdin so the topic never shows in ps. curl's stderr can name the URL: it is dropped.
  exec 3< <(
    printf 'url = "%s/%s/json?since=%s"\n' "${NTFY_BASE}" "${TOPIC}" "${since}" |
      "${CURL_BIN}" -sN --fail --connect-timeout 20 -K - 2>/dev/null &
    echo "$!" >"${PID_FILE}"
    wait "$!"
    echo "#curl-exit $?"
  )
  while IFS= read -t "${READ_TIMEOUT_S}" -r line <&3; do
    if [[ "${line}" =~ ^#curl-exit\ ([0-9]+)$ ]]; then
      curl_rc="${BASH_REMATCH[1]}"
      continue
    fi
    GOT_DATA=1
    handle_line "${line}"
  done
  # No exit line: the stream went silent (or was cut), so curl may still run.
  if [[ "${curl_rc}" == unknown ]]; then
    stop_curl
    log "no data for ${READ_TIMEOUT_S} s; reconnecting"
  else
    log "stream closed (curl exit ${curl_rc}); reconnecting"
  fi
  : >"${PID_FILE}"
  exec 3<&-
}

# stop_curl: end the current curl, if it still runs (a silent stream, or a signal).
stop_curl() {
  local pid
  pid="$(cat "${PID_FILE}" 2>/dev/null)" || pid=""
  if [[ "${pid}" =~ ^[0-9]+$ ]]; then kill "${pid}" 2>/dev/null; fi
  : >"${PID_FILE}"
}

# on_term: stop curl too. AbandonProcessGroup keeps open alerts up, so launchd no longer kills curl for us.
on_term() {
  stop_curl
  log "stopped"
  exit 0
}

main() {
  local loops=0 backoff=5
  load_config
  for b in "${CURL_BIN}" "${JQ_BIN}" "${OSASCRIPT_BIN}"; do
    command -v "${b}" >/dev/null 2>&1 || die "${b} not found on PATH"
  done
  mkdir -p "${STATE_DIR}" || die "cannot create ${STATE_DIR}"
  chmod 700 "${STATE_DIR}" || die "cannot chmod ${STATE_DIR}"
  # A pid left by an earlier run must never be signalled.
  : >"${PID_FILE}" || die "cannot reset ${PID_FILE}"
  trap on_term TERM INT HUP
  # First start: no history is replayed, only the last 10 s (see since_value) and later.
  if [[ ! -s "${STATE_DIR}/last_time" ]]; then now >"${STATE_DIR}/last_time"; fi
  log "started (quiet=${QUIET}, pages=${PAGE_STYLE}, catch-up ${CATCHUP_S} s)"
  while :; do
    connect_once
    loops=$((loops + 1))
    if [[ "${MAX_LOOPS}" -gt 0 && "${loops}" -ge "${MAX_LOOPS}" ]]; then
      # Only tests stop: let any background alert finish first.
      wait
      return 0
    fi
    if [[ "${GOT_DATA}" -eq 1 ]]; then backoff=5; fi
    "${SLEEP_BIN}" "${backoff}"
    backoff=$((backoff * 2))
    if [[ "${backoff}" -gt 60 ]]; then backoff=60; fi
  done
}

# Sourced by the tests for the functions; run directly by launchd.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
