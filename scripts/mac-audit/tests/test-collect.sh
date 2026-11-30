#!/bin/bash
# Tests for collect.sh. Hermetic: PATH holds only stubs and harmless text tools.
set -uo pipefail
unset CDPATH
here="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="${here}/../collect.sh"

T="$(mktemp -d "${TMPDIR:-/tmp}/mac-audit-test.XXXXXX")"
case "${T}" in
  */mac-audit-test.*) ;;
  *)
    echo "refusing odd temp dir ${T}" >&2
    exit 1
    ;;
esac
trap 'rm -rf "${T}"' EXIT
BIN="${T}/bin"
HOMEDIR="${T}/home/tester"
mkdir -p "${BIN}" "${HOMEDIR}/.ssh" "${HOMEDIR}/Applications/Foo.app"

pass=0
fail=0
ok() {
  pass=$((pass + 1))
  echo "  ok: $1"
}
bad() {
  fail=$((fail + 1))
  echo "  FAIL: $1"
}
check() { # desc cmd...
  local d="$1"
  shift
  if "$@"; then ok "${d}"; else bad "${d}"; fi
}
has() { grep -qF -- "$2" "$1"; }
hasre() { grep -qE -- "$2" "$1"; }
lacks() { ! grep -qF -- "$2" "$1"; }

# Real, harmless utilities the script itself needs.
for u in awk sed grep cat cut tr date ls sleep chmod uname head perl sort wc dirname basename cp; do
  src="$(command -v "${u}")" || continue
  [ "${u}" = "cp" ] && continue
  ln -s "${src}" "${BIN}/${u}"
done

mkstub() { # name; the stub body comes from stdin (quoted heredoc: nothing expands here)
  { echo '#!/bin/bash'; cat; } >"${BIN}/$1"
  chmod 755 "${BIN}/$1"
}
# Generic stub: prints its name and arguments.
for n in sw_vers scutil system_profiler sysctl defaults sysadminctl launchctl crontab profiles systemextensionsctl \
  networksetup csrutil spctl fdesetup softwareupdate pmset lsof AssetCacheManagerUtil brew bioutil nvram \
  sfltool dscl systemsetup sharing bputil codesign sqlite3 kmutil; do
  mkstub "${n}" <<'EOS'
echo "stub-${0##*/} $*"; echo "$0 $*" >>"${STUB_LOG:-/dev/null}"
EOS
done
mkstub id <<'EOS'
case "$1" in -un) echo tester ;; -u) echo "${STUB_UID:-501}" ;; *) echo "${STUB_UID:-501}" ;; esac
EOS
mkstub hostname <<'EOS'
echo testhost
EOS
mkstub dscacheutil <<'EOS'
case "$*" in
  "-q user") printf "name: tester\npassword: *\nuid: 501\ngid: 20\ndir: %s\nshell: /bin/zsh\n\n" "${HOME}" ;;
  *) printf "name: admin\npassword: *\ngid: 80\nusers: root tester\n" ;;
esac
EOS
mkstub socketfilterfw <<'EOS'
echo "Firewall is disabled. (State = 0)"
EOS
mkstub sshd <<'EOS'
echo "port 22"
EOS
mkstub PlistBuddy <<'EOS'
case "$2" in "Print :Program") echo "Print: Entry, \":Program\", Does Not Exist" >&2; exit 1 ;; *) echo "val" ;; esac
EOS
mkstub uptime <<'EOS'
echo "up 1 day"
EOS
mkstub scutil <<'EOS'
echo "Wi-Fi password: hunter2"; echo "VPN-name-ok"
EOS
mkstub csrutil <<'EOS'
echo boom; exit 3
EOS
rm -f "${BIN}/kmutil" # left out on purpose: a missing tool

printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5SECRETBODYAAAA me@host\ncommand="x" ssh-rsa AAAAB3SECRETBODY2 other@host\n' >"${HOMEDIR}/.ssh/authorized_keys"
printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nPRIVATE-KEY-BYTES\n' >"${HOMEDIR}/.ssh/id_test"

run() { # outfile args...  (env: STUB_UID, extra)
  local out="$1"
  shift
  HOME="${HOMEDIR}" PATH="${BIN}" STUB_LOG="${T}/calls.log" \
    FW_BIN="${BIN}/socketfilterfw" SSHD_BIN="${BIN}/sshd" PLISTBUDDY_BIN="${BIN}/PlistBuddy" \
    /bin/bash "${script}" --out "${out}" "$@" >"${T}/stdout.txt" 2>"${T}/stderr.txt"
}

echo "== non-root run"
: >"${T}/calls.log"
B1="${T}/b1.txt"
run "${B1}" --offline
check "exits 0" test "$?" = "0"
check "bundle is mode 600" bash -c "ls -l '${B1}' | grep -q '^-rw-------'"
sections="host privacy-tcc launch-items extensions-profiles security-posture sharing-remote sudo-ssh biometrics-unlock software end"
want=""
for s in ${sections}; do want="${want}## ${s}
"; done
got="$(grep -E '^## ' "${B1}")
"
check "section headers present, in order" test "${got}" = "${want}"
cmds="$(grep -c '^\$ ' "${B1}")"
exits="$(grep -c '^# exit: ' "${B1}")"
check "every probe prints its command and its exit status (${cmds}/${exits})" test "${cmds}" = "${exits}"
check "root-only probe is reported, not run" has "${B1}" "NOT READABLE (needs root)"
check "root-only probe was not executed" lacks "${T}/calls.log" "sfltool"
check "missing tool gives NOT READABLE command not found" has "${B1}" "NOT READABLE: command not found: kmutil"
check "failing tool gives NOT READABLE exit status" has "${B1}" "NOT READABLE: exit status 3"
check "Watch unlock is a by-hand line" has "${B1}" "CHECK BY HAND: System Settings > Touch ID & Password > Apple Watch"
check "--offline skips softwareupdate -l" has "${B1}" "SKIPPED: --offline"
check "softwareupdate -l not executed offline" bash -c "! grep -q 'softwareupdate -l' '${T}/calls.log'"
check "wifi password line is redacted" lacks "${B1}" "hunter2"
check "redaction marker present" has "${B1}" "[REDACTED: line matched a secret pattern]"
check "authorized_keys type and comment shown" has "${B1}" "type=ssh-ed25519 comment=me@host options=no"
check "authorized_keys options flagged, not printed" has "${B1}" "type=ssh-rsa comment=other@host options=yes (not printed)"
check "authorized_keys body never printed" lacks "${B1}" "SECRETBODY"
check "private key contents never printed" lacks "${B1}" "PRIVATE-KEY-BYTES"
check "private key name is listed" has "${B1}" "id_test"
check "app is assessed" has "${B1}" "Foo.app"
check "every sqlite3 call is read-only" bash -c "grep sqlite3 '${T}/calls.log' | grep -q . && ! grep sqlite3 '${T}/calls.log' | grep -v -e '-readonly' | grep -q ."

echo "== root run"
: >"${T}/calls.log"
B2="${T}/b2.txt"
STUB_UID=0 run "${B2}"
check "exits 0 as root" test "$?" = "0"
check "root probe runs as root" has "${T}/calls.log" "sfltool dumpbtm"
check "softwareupdate -l runs when online" has "${T}/calls.log" "softwareupdate -l"
check "no needs-root lines as root" bash -c "! grep -q 'NOT READABLE (needs root)' '${B2}'"

echo "== timeout"
mkstub uptime <<'EOS'
exec sleep 30
EOS
B3="${T}/b3.txt"
start="$(date +%s)"
run "${B3}" --offline --timeout 1
dur=$(($(date +%s) - start))
check "hung probe is cut off and the run finishes (${dur}s)" test "${dur}" -lt 25
check "timeout is reported" has "${B3}" "NOT READABLE: timed out after 1s"
check "later sections still ran" has "${B3}" "## software"

echo "== arguments"
run "${T}/nodir/x.txt" --offline
check "unwritable --out exits 2" test "$?" = "2"

echo "== static safety checks on collect.sh"
code="${T}/code.txt"
grep -vE '^[[:space:]]*#' "${script}" >"${code}"
check "no rm/mv/cp/kill/pkill/killall/tccutil/security command" bash -c "! grep -nE '(^|[;&|(]|\\\$\\()[[:space:]]*(p|pr|pf)?[[:space:]]*(rm|mv|cp|kill|killall|pkill|tccutil|security|eval)[[:space:]]' '${code}'"
check "no kill in any form" bash -c "! grep -nwE 'kill|killall|pkill|tccutil' '${code}'"
check "no defaults write/delete/import" bash -c "! grep -nE 'defaults[^|]* (write|delete|import|rename)' '${code}'"
check "no bash -c or sh -c" bash -c "! grep -nE '(bash|sh|zsh) -c' '${code}'"
allowed_verbs() { # tool allowed-regex
  local bad_lines
  bad_lines="$(grep -E "^[[:space:]]*(p|pr|pf|probe|capture|skipped)[[:space:]](.*[[:space:]\"])?$1 " "${code}" | grep -vE "$2" || true)"
  [ -z "${bad_lines}" ]
}
check "launchctl only print, print-disabled, list" allowed_verbs launchctl 'launchctl (print |print-disabled |list)'
check "csrutil only status" allowed_verbs csrutil 'csrutil (authenticated-root )?status'
check "fdesetup only status" allowed_verbs fdesetup 'fdesetup status'
check "systemsetup only -get" allowed_verbs systemsetup 'systemsetup -get'
check "pmset only -g" allowed_verbs pmset 'pmset -g'
check "networksetup only -list" allowed_verbs networksetup 'networksetup -list'
check "spctl only --status or -a" allowed_verbs spctl 'spctl (--status|-a -vv)'
check "softwareupdate only -l and --schedule" allowed_verbs softwareupdate 'softwareupdate (-l|--schedule)'
check "bioutil only -r -rs -c" allowed_verbs bioutil 'bioutil -(r|rs|c)([[:space:]]|$)'
check "sysadminctl only status" allowed_verbs sysadminctl 'sysadminctl -(guestAccount|autologin|screenLock) status'
check "crontab only -l" allowed_verbs crontab 'crontab -l'
check "nvram only reads the one Find My variable" allowed_verbs nvram 'nvram fmm-mobileme-token-FMM'
check "bputil only -d" allowed_verbs bputil 'bputil -d'
check "brew only services list" allowed_verbs brew 'brew services list'
check "sqlite3 always read-only" bash -c "! grep -E 'sqlite3 ' '${code}' | grep -v -e '-readonly' | grep -q ."
check "no redirect except to the one --out file" bash -c "! grep -nE '[0-9]?>>?[^&=[:space:]]' '${code}' | grep -vE '>/dev/null|>\"\\\$\\{OUT\\}\"|>>\"\\\$\\{OUT\\}\"|>>?\"\\\$\\{OUT\\}\"' | grep -q ."
check "chmod and chown touch only the --out file" bash -c "! grep -E '^[[:space:]]*(chmod|chown) ' '${code}' | grep -v 'OUT' | grep -q ."
check "umask 077 is set" has "${script}" "umask 077"
check "script uses /bin/bash 3.2-safe shebang" test "$(head -1 "${script}")" = "#!/bin/bash"

echo "== ${pass} passed, ${fail} failed"
[ "${fail}" = "0" ]
