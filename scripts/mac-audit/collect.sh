#!/bin/bash
# READ-ONLY macOS settings audit; writes only the --out bundle.
# Usage and rules: docs/runbooks/mac-audit.md. Bash 3.2 safe.
unset CDPATH
umask 077

PERL_BIN="${PERL_BIN:-perl}"
FW_BIN="${FW_BIN:-/usr/libexec/ApplicationFirewall/socketfilterfw}"
SSHD_BIN="${SSHD_BIN:-/usr/sbin/sshd}"
PLISTBUDDY_BIN="${PLISTBUDDY_BIN:-/usr/libexec/PlistBuddy}"
# Homebrew would otherwise run "brew update" (network, writes) before "brew services list".
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_ENV_HINTS=1

OUT=""
OFFLINE=0
TIMEOUT=20
APP_TIMEOUT=10
N_PROBES=0
N_NOTREAD=0

usage() {
  echo "usage: sudo /bin/bash collect.sh [--out FILE] [--offline] [--timeout SECS]" >&2
}

while [ $# -gt 0 ]; do
  case "$1" in
    --out)
      [ $# -ge 2 ] || { usage; exit 2; }
      OUT="$2"
      shift 2
      ;;
    --offline)
      OFFLINE=1
      shift
      ;;
    --timeout)
      [ $# -ge 2 ] || { usage; exit 2; }
      TIMEOUT="$2"
      APP_TIMEOUT="$2"
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      usage
      exit 2
      ;;
  esac
done
case "${TIMEOUT}" in
  '' | *[!0-9]* | 0)
    echo "mac-audit: --timeout must be a positive integer" >&2
    exit 2
    ;;
  *) ;;
esac

IS_ROOT=0
[ "$(id -u)" = "0" ] && IS_ROOT=1

# Invoking user and scanned users: dscacheutil records with uid >= 500.
f_users500() {
  awk '/^name:/{n=$2} /^uid:/{u=$2} /^dir:/{ if (u+0 >= 500 && u+0 < 65534) print n ":" u ":" $2 }'
}

USER_NAMES=()
USER_UIDS=()
USER_HOMES=()
raw_users="$("${PERL_BIN}" -e 'alarm shift; exec @ARGV or exit 127' 15 dscacheutil -q user 2>/dev/null </dev/null | f_users500)"
while IFS=: read -r un uu uh; do
  [ -n "${un}" ] || continue
  USER_NAMES[${#USER_NAMES[@]}]="${un}"
  USER_UIDS[${#USER_UIDS[@]}]="${uu}"
  USER_HOMES[${#USER_HOMES[@]}]="${uh}"
done <<EOF
${raw_users}
EOF

if [ "${IS_ROOT}" = "1" ] && [ -n "${SUDO_USER:-}" ]; then
  INV_USER="${SUDO_USER}"
else
  INV_USER="$(id -un)"
fi
INV_UID="$(id -u "${INV_USER}" 2>/dev/null)"
INV_HOME=""
i=0
while [ "${i}" -lt "${#USER_NAMES[@]}" ]; do
  if [ "${USER_NAMES[${i}]}" = "${INV_USER}" ]; then INV_HOME="${USER_HOMES[${i}]}"; fi
  i=$((i + 1))
done
if [ -z "${INV_HOME}" ]; then
  if [ "${IS_ROOT}" = "1" ] && [ -d "/Users/${INV_USER}" ]; then
    INV_HOME="/Users/${INV_USER}"
  else
    INV_HOME="${HOME}"
  fi
fi
[ -n "${INV_UID}" ] || INV_UID="$(id -u)"

# Users whose home we scan: all uid>=500 users as root, only the invoking user otherwise.
SCAN_NAMES=()
SCAN_HOMES=()
if [ "${IS_ROOT}" = "1" ] && [ "${#USER_NAMES[@]}" -gt 0 ]; then
  i=0
  while [ "${i}" -lt "${#USER_NAMES[@]}" ]; do
    SCAN_NAMES[${#SCAN_NAMES[@]}]="${USER_NAMES[${i}]}"
    SCAN_HOMES[${#SCAN_HOMES[@]}]="${USER_HOMES[${i}]}"
    i=$((i + 1))
  done
else
  SCAN_NAMES[0]="${INV_USER}"
  SCAN_HOMES[0]="${INV_HOME}"
fi

# --- the one output file ------------------------------------------------------
if [ -z "${OUT}" ]; then
  host_short="$(hostname -s 2>/dev/null | tr '[:upper:]' '[:lower:]')"
  [ -n "${host_short}" ] || host_short="unknown"
  OUT="${INV_HOME}/mac-audit-${host_short}-$(date +%Y%m%d).txt"
fi
if ! : >"${OUT}" 2>/dev/null; then
  echo "mac-audit: cannot create ${OUT}" >&2
  exit 2
fi
chmod 600 "${OUT}"
if [ "${IS_ROOT}" = "1" ] && [ -n "${SUDO_USER:-}" ]; then
  chown "${SUDO_USER}" "${OUT}" 2>/dev/null
fi
exec 3>>"${OUT}"

emit() { printf '%s\n' "$*" >&3; }
section() {
  emit ""
  emit "## $1"
  echo "mac-audit: $1" >&2
}
sub() { emit "### $1"; }

# --- probe machinery ----------------------------------------------------------
CAP=""
CAP_RC=0
CAP_MISSING=0
# capture SECS CMD...: run CMD with stdout+stderr in CAP, status in CAP_RC. 142 = timed out.
capture() {
  local tmo="$1"
  shift
  CAP_MISSING=0
  if ! command -v "$1" >/dev/null 2>&1; then
    CAP="command not found: $1"
    CAP_RC=127
    CAP_MISSING=1
    return 0
  fi
  if ! command -v "${PERL_BIN}" >/dev/null 2>&1; then
    CAP="perl not found, so the timeout cannot be armed; probe skipped"
    CAP_RC=127
    CAP_MISSING=1
    return 0
  fi
  CAP="$("${PERL_BIN}" -e 'alarm shift; exec @ARGV or exit 127' "${tmo}" "$@" 2>&1 </dev/null)"
  CAP_RC=$?
  return 0
}

# Safety net on every probe: drop any line that looks like key material or a secret.
f_redact() {
  awk '{ l = tolower($0)
    if (l ~ /private key|begin [a-z ]*key/ || (l ~ /(^|[^a-z])(password|passphrase|psk|token|secret)s?[ \t]*[=:]/ && l !~ /:[ \t]*\*?[ \t]*$/)) print "[REDACTED: line matched a secret pattern]"
    else print }'
}

shown_cmd() {
  local s="" a
  for a in "$@"; do
    s="${s}$(printf '%q' "${a}") "
  done
  printf '%s' "${s% }"
}

apply_filter() {
  case "$1" in
    f_uid500) f_uid500 ;;
    f_codesign) f_codesign ;;
    f_launchd_state) f_launchd_state ;;
    f_nat) f_nat ;;
    f_presence) f_presence ;;
    f_authkeys) f_authkeys ;;
    *) cat ;;
  esac
}

# probe FILTER TIMEOUT CMD...: print "$ CMD", "# exit: N", the output, and a verdict line.
probe() {
  local filter="$1" tmo="$2" out base first
  shift 2
  N_PROBES=$((N_PROBES + 1))
  emit "\$ $(shown_cmd "$@")"
  capture "${tmo}" "$@"
  if [ "${CAP_MISSING}" = "1" ]; then
    emit "# exit: n/a"
    emit "NOT READABLE: ${CAP}"
    N_NOTREAD=$((N_NOTREAD + 1))
    return 0
  fi
  out="${CAP}"
  if [ -n "${filter}" ]; then
    out="$(printf '%s\n' "${out}" | apply_filter "${filter}")"
  fi
  out="$(printf '%s\n' "${out}" | f_redact)"
  emit "# exit: ${CAP_RC}"
  if [ -n "${out}" ]; then emit "${out}"; else emit "(no output)"; fi
  base="${1##*/}"
  first="$(printf '%s\n' "${CAP}" | sed -n '1p' | cut -c1-160)"
  if [ "${CAP_RC}" = "142" ]; then
    emit "NOT READABLE: timed out after ${tmo}s"
    N_NOTREAD=$((N_NOTREAD + 1))
  elif [ "${CAP_RC}" != "0" ]; then
    case "${CAP}" in
      *"is not signed at all"*)
        emit "UNSIGNED: the code object has no signature"
        ;;
      *"Could not find key"* | *"does not exist"* | *"Does Not Exist"* | *"data was not found"*)
        emit "ABSENT: key or value is not set"
        ;;
      *)
        if [ "${base}" = "grep" ] && [ "${CAP_RC}" = "1" ]; then
          emit "NO MATCH: grep found nothing"
        else
          emit "NOT READABLE: exit status ${CAP_RC}: ${first}${HINT:+ (${HINT})}"
          N_NOTREAD=$((N_NOTREAD + 1))
        fi
        ;;
    esac
  fi
  return 0
}
HINT=""

# p CMD...: ordinary probe.   pf FILTER CMD...: probe with an output filter.
p() { probe "" "${TIMEOUT}" "$@"; }
pf() {
  local f="$1"
  shift
  probe "${f}" "${TIMEOUT}" "$@"
}
# pr CMD...: root-only probe. Without root it is reported, not run.
pr() {
  if [ "${IS_ROOT}" = "1" ]; then
    probe "" "${TIMEOUT}" "$@"
  else
    N_PROBES=$((N_PROBES + 1))
    N_NOTREAD=$((N_NOTREAD + 1))
    emit "\$ $(shown_cmd "$@")"
    emit "# exit: n/a"
    emit "NOT READABLE (needs root)"
  fi
}
byhand() {
  N_PROBES=$((N_PROBES + 1))
  emit "\$ (no command: no proven way to read this)"
  emit "# exit: n/a"
  emit "CHECK BY HAND: $1"
}
skipped() {
  N_PROBES=$((N_PROBES + 1))
  emit "\$ $(shown_cmd "$@")"
  emit "# exit: n/a"
  emit "SKIPPED: ${SKIP_WHY}"
}

# --- filters ------------------------------------------------------------------
f_uid500() { awk '/^name:/{n=$2} /^uid:/{u=$2} /^dir:/{ if (u+0 >= 500 && u+0 < 65534) print n " uid=" u " home=" $2 }'; }
f_codesign() { grep -E '^(Identifier|TeamIdentifier|Authority|Signature|Format|Timestamp|Info.plist)|not signed|code object|No such file|nvalid'; }
f_launchd_state() { grep -E '^[[:space:]]*(state|pid|program|path|type|active count|runs|last exit code|disabled) ='; }
f_nat() { grep -E 'Enabled|PrimaryInterface'; }
f_presence() { awk 'NF && !/not found|Error/ { found = 1 } END { print (found ? "present (value not printed)" : "absent") }'; }
f_authkeys() {
  awk '
    /^[ \t]*#/ || NF == 0 { next }
    { t = 0
      for (i = 1; i <= NF; i++) if ($i ~ /^(ssh-(rsa|ed25519|dss)|ecdsa-sha2-[a-z0-9]+|sk-[a-z0-9@.-]+)$/) { t = i; break }
      if (t == 0) { print "unparsed line (not printed)"; next }
      c = ""
      for (i = t + 2; i <= NF; i++) c = c (c == "" ? "" : " ") $i
      printf "type=%s comment=%s options=%s\n", $t, (c == "" ? "-" : c), (t > 1 ? "yes (not printed)" : "no")
    }'
}

# --- header -------------------------------------------------------------------
emit "# mac-audit bundle v1"
emit "# generated: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
emit "# host: $(hostname 2>/dev/null)"
emit "# invoking-user: ${INV_USER} uid=${INV_UID} home=${INV_HOME}"
emit "# running-as-root: $([ "${IS_ROOT}" = "1" ] && echo yes || echo no)"
emit "# offline: $([ "${OFFLINE}" = "1" ] && echo yes || echo no)"
emit "# per-probe timeout: ${TIMEOUT}s; per-app timeout: ${APP_TIMEOUT}s"
emit "# read-only: every probe below only reads. auth_value legend: 0 denied, 1 unknown, 2 allowed, 3 limited."

# ==============================================================================
section host
p hostname
p scutil --get ComputerName
p sw_vers
p uname -a
p sysctl -n hw.model
p system_profiler SPHardwareDataType
p uptime
p sysctl -n kern.boottime
sub "users with uid >= 500"
pf f_uid500 dscacheutil -q user
sub "admin group members"
p dscacheutil -q group -a name admin
p dscl . -read /Groups/admin GroupMembership
sub "auto-login and guest"
p defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser
p defaults read /Library/Preferences/com.apple.loginwindow GuestEnabled
p sysadminctl -guestAccount status
p sysadminctl -autologin status

# ==============================================================================
section privacy-tcc
TCC_SQL="SELECT service, client, client_type, auth_value, datetime(last_modified,'unixepoch') AS last_modified, COALESCE(indirect_object_identifier,'') AS target FROM access ORDER BY service, client;"
sub "system TCC database"
HINT="needs root and Full Disk Access for the terminal"
p sqlite3 -readonly -header -separator '|' -cmd '.timeout 3000' "/Library/Application Support/com.apple.TCC/TCC.db" "${TCC_SQL}"
i=0
while [ "${i}" -lt "${#SCAN_NAMES[@]}" ]; do
  sub "user TCC database: ${SCAN_NAMES[${i}]}"
  HINT="needs Full Disk Access for the terminal"
  p sqlite3 -readonly -header -separator '|' -cmd '.timeout 3000' "${SCAN_HOMES[${i}]}/Library/Application Support/com.apple.TCC/TCC.db" "${TCC_SQL}"
  i=$((i + 1))
done
HINT=""

# ==============================================================================
section launch-items
sub "Background Task Management"
pr sfltool dumpbtm
sub "launchd disabled overrides"
p launchctl print-disabled system
p launchctl print-disabled "gui/${INV_UID}"
p launchctl list

# plist_summary FILE: Label, Program, ProgramArguments, RunAtLoad, KeepAlive, and the signature of what it runs.
plist_summary() {
  local f="$1" k prog
  sub "plist: ${f}"
  for k in Label Program ProgramArguments RunAtLoad KeepAlive; do
    p "${PLISTBUDDY_BIN}" -c "Print :${k}" "${f}"
  done
  capture "${TIMEOUT}" "${PLISTBUDDY_BIN}" -c "Print :Program" "${f}"
  prog=""
  if [ "${CAP_RC}" = "0" ]; then
    prog="${CAP}"
  else
    capture "${TIMEOUT}" "${PLISTBUDDY_BIN}" -c "Print :ProgramArguments:0" "${f}"
    [ "${CAP_RC}" = "0" ] && prog="${CAP}"
  fi
  if [ -n "${prog}" ]; then
    probe f_codesign "${APP_TIMEOUT}" codesign -dv --verbose=2 "${prog}"
  else
    N_PROBES=$((N_PROBES + 1))
    emit "\$ (codesign skipped: no Program or ProgramArguments in the plist)"
    emit "# exit: n/a"
    emit "NOT READABLE: no program path to check"
    N_NOTREAD=$((N_NOTREAD + 1))
  fi
}
scan_plist_dir() {
  local d="$1" f
  sub "directory: ${d}"
  p ls -la "${d}"
  for f in "${d}"/*.plist; do
    [ -e "${f}" ] || continue
    plist_summary "${f}"
  done
}
scan_plist_dir /Library/LaunchDaemons
scan_plist_dir /Library/LaunchAgents
i=0
while [ "${i}" -lt "${#SCAN_NAMES[@]}" ]; do
  scan_plist_dir "${SCAN_HOMES[${i}]}/Library/LaunchAgents"
  i=$((i + 1))
done
sub "login items (see also the Background Task Management dump above)"
i=0
while [ "${i}" -lt "${#SCAN_NAMES[@]}" ]; do
  p ls -la "${SCAN_HOMES[${i}]}/Library/Application Support/com.apple.backgroundtaskmanagementagent"
  i=$((i + 1))
done
sub "crontabs"
p crontab -l
if [ "${IS_ROOT}" = "1" ]; then
  i=0
  while [ "${i}" -lt "${#SCAN_NAMES[@]}" ]; do
    p crontab -l -u "${SCAN_NAMES[${i}]}"
    i=$((i + 1))
  done
fi
pr ls -la /var/at/tabs
p ls -la /etc/crontab
sub "periodic additions"
p ls -la /etc/periodic/daily /etc/periodic/weekly /etc/periodic/monthly
p ls -la /usr/local/etc/periodic
sub "login and logout hooks"
p defaults read /Library/Preferences/com.apple.loginwindow LoginHook
p defaults read /Library/Preferences/com.apple.loginwindow LogoutHook

# ==============================================================================
section extensions-profiles
p systemextensionsctl list
p kmutil showloaded --no-kernel-components --list-only
p profiles list
sub "network extensions, content filters, VPN configurations (names only)"
p scutil --nc list
p networksetup -listallnetworkservices

# ==============================================================================
section security-posture
p csrutil status
p csrutil authenticated-root status
p spctl --status
p fdesetup status
sub "application firewall"
p "${FW_BIN}" --getglobalstate
p "${FW_BIN}" --getstealthmode
p "${FW_BIN}" --getblockall
p "${FW_BIN}" --getallowsigned
p "${FW_BIN}" --listapps
sub "automatic updates"
p defaults read /Library/Preferences/com.apple.SoftwareUpdate
p softwareupdate --schedule
sub "screen lock and password after sleep"
p sysadminctl -screenLock status
i=0
while [ "${i}" -lt "${#SCAN_NAMES[@]}" ]; do
  p defaults read "${SCAN_HOMES[${i}]}/Library/Preferences/com.apple.screensaver" askForPassword
  p defaults read "${SCAN_HOMES[${i}]}/Library/Preferences/com.apple.screensaver" askForPasswordDelay
  i=$((i + 1))
done
p pmset -g
sub "Secure Boot / startup security"
pr bputil -d
sub "Find My Mac (presence of the activation record only; the value is never printed)"
pf f_presence nvram fmm-mobileme-token-FMM
sub "Lockdown Mode"
p defaults read /Library/Preferences/.GlobalPreferences LDMGlobalEnabled

# ==============================================================================
section sharing-remote
sub "Remote Login (ssh)"
pr systemsetup -getremotelogin
p dscl . -read /Groups/com.apple.access_ssh
p dscacheutil -q group -a name com.apple.access_ssh
pf f_launchd_state launchctl print system/com.openssh.sshd
sub "Screen Sharing"
pf f_launchd_state launchctl print system/com.apple.screensharing
sub "File Sharing"
pf f_launchd_state launchctl print system/com.apple.smbd
pr sharing -l
sub "Remote Management"
pf f_launchd_state launchctl print system/com.apple.RemoteDesktop.PrivilegedHelper
sub "Remote Apple Events"
pr systemsetup -getremoteappleevents
sub "AirPlay Receiver"
i=0
while [ "${i}" -lt "${#SCAN_NAMES[@]}" ]; do
  p defaults read "${SCAN_HOMES[${i}]}/Library/Preferences/com.apple.controlcenter" AirplayRecieverEnabled
  i=$((i + 1))
done
sub "Internet Sharing"
pf f_nat defaults read /Library/Preferences/SystemConfiguration/com.apple.nat
sub "Bluetooth Sharing"
p defaults -currentHost read com.apple.Bluetooth PrefKeyServicesEnabled
sub "Content Caching"
p AssetCacheManagerUtil status
sub "listening sockets with owning process"
p lsof -nP -iTCP -sTCP:LISTEN
p lsof -nP -iUDP

# ==============================================================================
section sudo-ssh
sub "sudoers"
pr cat /etc/sudoers
p ls -la /etc/sudoers.d
for f in /etc/sudoers.d/*; do
  [ -e "${f}" ] || continue
  pr cat "${f}"
done
sub "PAM for sudo (is pam_tid present)"
p cat /etc/pam.d/sudo
p cat /etc/pam.d/sudo_local
p grep -n pam_tid /etc/pam.d/sudo /etc/pam.d/sudo_local
sub "sshd configuration"
p cat /etc/ssh/sshd_config
p ls -la /etc/ssh/sshd_config.d
for f in /etc/ssh/sshd_config.d/*; do
  [ -e "${f}" ] || continue
  p cat "${f}"
done
pr "${SSHD_BIN}" -T
sub "authorized_keys: key type and comment only; key bodies are never printed"
i=0
while [ "${i}" -lt "${#SCAN_NAMES[@]}" ]; do
  pf f_authkeys cat "${SCAN_HOMES[${i}]}/.ssh/authorized_keys"
  i=$((i + 1))
done
sub "names in ~/.ssh (listing only; private key contents are never read)"
i=0
while [ "${i}" -lt "${#SCAN_NAMES[@]}" ]; do
  p ls -la "${SCAN_HOMES[${i}]}/.ssh"
  i=$((i + 1))
done

# ==============================================================================
section biometrics-unlock
sub "Touch ID (under sudo, bioutil reports for root; see the runbook)"
p bioutil -r
p bioutil -rs
p bioutil -c
sub "Apple Watch unlock (Auto Unlock)"
byhand "System Settings > Touch ID & Password > Apple Watch"

# ==============================================================================
section software
sub "pending software updates (list only, nothing is installed)"
if [ "${OFFLINE}" = "1" ]; then
  SKIP_WHY="--offline given; softwareupdate -l contacts Apple"
  skipped softwareupdate -l
else
  probe "" 120 softwareupdate -l
fi
sub "Homebrew services (brew refuses to run as root; run by hand without sudo if this is empty)"
p brew services list
sub "installed apps: signing team and Gatekeeper assessment"
app_summary() {
  local a="$1"
  sub "app: ${a}"
  probe f_codesign "${APP_TIMEOUT}" codesign -dv --verbose=2 "${a}"
  probe "" "${APP_TIMEOUT}" spctl -a -vv "${a}"
}
for a in /Applications/*.app; do
  [ -e "${a}" ] || continue
  app_summary "${a}"
done
i=0
while [ "${i}" -lt "${#SCAN_NAMES[@]}" ]; do
  for a in "${SCAN_HOMES[${i}]}"/Applications/*.app; do
    [ -e "${a}" ] || continue
    app_summary "${a}"
  done
  i=$((i + 1))
done

# ==============================================================================
section end
emit "probes: ${N_PROBES}"
emit "not-readable: ${N_NOTREAD}"
exec 3>&-
echo "mac-audit: wrote ${OUT} (${N_PROBES} probes, ${N_NOTREAD} not readable)"
exit 0
