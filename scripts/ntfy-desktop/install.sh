#!/bin/bash
# Install or update the ntfy-desktop LaunchAgent for the login user. /bin/bash 3.2, no sudo.

# Usage: install.sh [--uninstall]. A rerun with nothing changed does nothing.

# --uninstall stops the agent and removes its plist and script; config and state stay.
set -uo pipefail
unset CDPATH
# Bash 5.2 treats & in a replacement as the match; the XML-escaped values are literal.
shopt -u patsub_replacement 2>/dev/null || true

ID_BIN="${ID_BIN:-id}"
LAUNCHCTL_BIN="${LAUNCHCTL_BIN:-launchctl}"
INSTALL_BIN="${INSTALL_BIN:-install}"
RM_BIN="${RM_BIN:-rm}"
CMP_BIN="${CMP_BIN:-cmp}"
SLEEP_BIN="${SLEEP_BIN:-sleep}"
HERE="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LABEL="com.smartwatermelon.ntfy-desktop"
LIBEXEC="${HOME}/.local/libexec/ntfy-desktop"
AGENTS="${HOME}/Library/LaunchAgents"
PLIST="${AGENTS}/${LABEL}.plist"
ENV_FILE="${HOME}/.config/ntfy-desktop/env"
# MIMOLETTE already keeps the topic here for the runner supervisors; the installer copies only its NTFY_TOPIC line.
RUNNER_ENV="${HOME}/.config/nos-runner/env"
STATE_DIR="${HOME}/.local/state/ntfy-desktop"

die() {
  echo "install: $*" >&2
  exit 1
}

# mode_ok FILE: true when only the owner can read or write FILE.
mode_ok() {
  local perms
  perms="$(ls -ln "$1" 2>/dev/null)" || return 1
  perms="${perms%% *}"
  perms="${perms%[@+.]}"
  [[ "${perms}" == "-rw-------" || "${perms}" == "-r--------" ]]
}

# xml_esc TEXT: escape the five XML characters (& first).
xml_esc() {
  local t="$1"
  t="${t//&/&amp;}"
  t="${t//</&lt;}"
  t="${t//>/&gt;}"
  t="${t//\"/&quot;}"
  t="${t//\'/&apos;}"
  printf '%s' "${t}"
}

mode=install
case "${1:-}" in
  "") ;;
  --uninstall) mode=uninstall ;;
  *) die "unknown argument '$1' (use no argument, or --uninstall)" ;;
esac
[[ $# -le 1 ]] || die "too many arguments"

uid="$("${ID_BIN}" -u)" || die "cannot read the user id"
[[ "${uid}" =~ ^[0-9]+$ ]] || die "bad user id '${uid}'"
[[ "${uid}" != "0" ]] || die "run as the login user, not root"
[[ -n "${HOME:-}" && "${HOME}" == /* ]] || die "HOME is not an absolute path"
domain="gui/${uid}"

loaded() { "${LAUNCHCTL_BIN}" print "${domain}/${LABEL}" >/dev/null 2>&1; }

# unload: bootout, then wait up to 10 s for the job to be gone; bootstrap right after bootout can fail.
unload() {
  local i
  loaded || return 0
  "${LAUNCHCTL_BIN}" bootout "${domain}/${LABEL}" || die "launchctl bootout failed"
  for i in 1 2 3 4 5 6 7 8 9 10; do
    loaded || return 0
    "${SLEEP_BIN}" 1
  done
  die "${LABEL} is still loaded ${i} s after bootout"
}

if [[ "${mode}" == uninstall ]]; then
  unload
  # Only these two exact paths; the config (with the topic) and the state stay.
  "${RM_BIN}" -f "${PLIST}" "${LIBEXEC}/subscribe.sh" || die "cannot remove the installed files"
  echo "install: removed ${LABEL}. The config ${ENV_FILE} and state ${STATE_DIR} are kept; delete them by hand if wanted."
  exit 0
fi

for tool in curl jq osascript; do
  command -v "${tool}" >/dev/null 2>&1 || die "${tool} not found; the subscriber needs it"
done

# The topic: this tool's own file, or a first copy from the runner env file (MIMOLETTE).
if [[ ! -f "${ENV_FILE}" && -f "${RUNNER_ENV}" ]]; then
  topic_line="$(grep -m1 '^NTFY_TOPIC=' "${RUNNER_ENV}")" || topic_line=""
  if [[ -n "${topic_line}" ]]; then
    (umask 077 && mkdir -p "${ENV_FILE%/*}" && printf '%s\n' "${topic_line}" >"${ENV_FILE}") || die "cannot write ${ENV_FILE}"
    echo "install: copied NTFY_TOPIC from ${RUNNER_ENV} to ${ENV_FILE}"
  fi
  unset topic_line
fi
[[ -f "${ENV_FILE}" ]] || die "no ${ENV_FILE}; write NTFY_TOPIC=<topic> to it with mode 600 (docs/runbooks/ntfy-desktop.md)"
mode_ok "${ENV_FILE}" || die "${ENV_FILE} must be mode 600 (run: chmod 600 ${ENV_FILE})"
topic="$(sed -n 's/^NTFY_TOPIC=//p' "${ENV_FILE}" | sed -n 1p)"
[[ -n "${topic}" ]] || die "no NTFY_TOPIC line in ${ENV_FILE}"
[[ "${topic}" =~ ^[A-Za-z0-9_.-]+$ ]] || die "NTFY_TOPIC in ${ENV_FILE} has characters outside A-Za-z0-9_.-"
unset topic

# Render the plist. It holds paths only, never the topic.
mkdir -p "${STATE_DIR}" || die "cannot create ${STATE_DIR}"
rendered="${STATE_DIR}/${LABEL}.plist.rendered"
x_home="$(xml_esc "${HOME}")"
x_libexec="$(xml_esc "${LIBEXEC}")"
: >"${rendered}" || die "cannot write ${rendered}"
while IFS= read -r line || [[ -n "${line}" ]]; do
  line="${line//@LIBEXEC@/${x_libexec}}"
  line="${line//@HOME@/${x_home}}"
  printf '%s\n' "${line}" >>"${rendered}"
done <"${HERE}/launchd/${LABEL}.plist"

if "${CMP_BIN}" -s "${HERE}/subscribe.sh" "${LIBEXEC}/subscribe.sh" &&
  "${CMP_BIN}" -s "${rendered}" "${PLIST}" && loaded; then
  echo "install: ${LABEL} is current and loaded; nothing to do"
  exit 0
fi

"${INSTALL_BIN}" -d -m 0700 "${LIBEXEC}" || die "cannot create ${LIBEXEC}"
"${INSTALL_BIN}" -d -m 0755 "${AGENTS}" || die "cannot create ${AGENTS}"
"${INSTALL_BIN}" -m 0755 "${HERE}/subscribe.sh" "${LIBEXEC}/subscribe.sh" || die "cannot install subscribe.sh"
"${INSTALL_BIN}" -m 0644 "${rendered}" "${PLIST}" || die "cannot install ${PLIST}"

unload
"${LAUNCHCTL_BIN}" bootstrap "${domain}" "${PLIST}" || die "launchctl bootstrap failed; see ~/Library/Logs/ntfy-desktop.log"
echo "install: ${LABEL} installed and loaded. Log: ~/Library/Logs/ntfy-desktop.log"
