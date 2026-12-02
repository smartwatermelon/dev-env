#!/bin/bash
# Tests for collect.sh. Hermetic: PATH holds only logging stubs and wrappers around harmless text tools.
set -uo pipefail
unset CDPATH
# EUID-GUARD-BEGIN
# As root collect.sh sets HARDEN=1 and ignores the BIN stubs, so the real tools would run. Refuse before anything else.
if [ "${EUID}" = "0" ]; then
  echo "refusing to run the mac-audit tests as root (EUID 0): the stubs are ignored and real tools would run" >&2
  exit 1
fi
# EUID-GUARD-END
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
# Direct rm is safe here: T is a fresh mktemp dir, checked above.
trap 'rm -rf "${T:?}"' EXIT
BIN="${T}/bin"
SYS="${T}/sys"
HOMEDIR="${T}/home/tester"
LOG="${T}/calls.log"
mkdir -p "${T}/scripts" "${T}/wwdir" "${T}/extra/Extra.app" "${BIN}" "${HOMEDIR}/.ssh" "${HOMEDIR}/Applications/Foo.app" "${HOMEDIR}/Library/LaunchAgents" \
  "${SYS}/Applications/Bar.app/Contents/MacOS" "${SYS}/Applications/Phoneish.app" "${SYS}/Applications/Scripty.app" "${SYS}/Library/LaunchDaemons" \
  "${SYS}/etc/pam.d" "${SYS}/etc/ssh/sshd_config.d" "${SYS}/etc/ssh/agent-ro" "${SYS}/etc/sudoers.d" "${HOMEDIR}/Library/UidApp.app"

# Per-user probes drop to the target uid; the stubs report the real uid and gid so a drop in the tests is a no-op.
TEST_RUID="$(id -u)"
TEST_RGID="$(id -g)"
TEST_T="${T}"
export TEST_RUID TEST_RGID TEST_T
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

# Every stub and wrapper logs "name~arg1~arg2..." (newlines in args shown as ^) to STUB_LOG.
PRELUDE="$(
  cat <<'EOP'
L="${0##*/}"; for a in "$@"; do L="${L}~${a}"; done
{ printf "%s" "${L}" | /usr/bin/tr "\n" "^"; printf "\n"; } >>"${STUB_LOG:-/dev/null}"
EOP
)"
mkstub() { # name; the stub body comes from stdin
  { echo '#!/bin/bash'; echo "${PRELUDE}"; cat; } >"${BIN}/$1"
  chmod 755 "${BIN}/$1"
}
# Logging wrappers around real, harmless text tools the script runs.
for u in awk grep cat ls perl sleep; do
  src="$(PATH=/usr/bin:/bin command -v "${u}")" || continue
  echo "exec ${src} \"\$@\"" | mkstub "${u}"
done
# Generic stub: prints its name and arguments.
for n in sw_vers system_profiler sysctl sysadminctl profiles systemextensionsctl networksetup fdesetup \
  softwareupdate pmset AssetCacheManagerUtil brew nvram sfltool dscl systemsetup sharing bputil; do
  mkstub "${n}" <<'EOS'
echo "stub-${0##*/} $*"
EOS
done
mkstub ssh-keygen <<'EOS'
case "$*" in
  *agent-ro*) printf '256 SHA256:ZZfpAgent agent-ro-comment (ED25519)\n' ;;
  *) printf '256 SHA256:ZZfpOne me@host (ED25519)\n3072 SHA256:ZZfpTwo other comment words (RSA)\n' ;;
esac
EOS
mkstub git <<'EOS'
[ -z "${STUB_GIT_FAIL:-}" ] || { echo "fatal: not a git repository"; exit 128; }
case "$*" in
  *rev-parse*) echo abc1234 ;;
  *status*) [ -z "${STUB_GIT_DIRTY:-}" ] || echo " M scripts/mac-audit/collect.sh" ;;
  *) ;;
esac
EOS
# bioutil reports what it inherited, so the tests can see the environment the uid drop leaves.
mkstub bioutil <<'EOS'
echo "stub-bioutil $* STUB_LOG=${STUB_LOG:-unset} PATH=${PATH} uid=$(/usr/bin/id -u)"
EOS
# stat: invented owners and modes; the scripts dir and run.sh belong to uid 501, wwdir is world-writable and sticky.
mkstub stat <<'EOS'
case "$*" in
  "-f %u /dev/console") echo "${STUB_CONSOLE_UID:-${TEST_RUID}}"; exit 0 ;;
  *) ;;
esac
seen=0
for a in "$@"; do
  if [ "${seen}" = "1" ]; then
    case "${a}" in
      "${TEST_T}/scripts" | "${TEST_T}/scripts/"*) echo "501 20 100755 ${a}" ;;
      "${TEST_T}/wwdir") echo "0 0 41777 ${a}" ;;
      "${TEST_T}/grpdir") echo "0 80 40775 ${a}" ;;
      *statfail*) echo "stat: ${a}: stat: No such file or directory" >&2; failed=1 ;;
      *) echo "0 0 40755 ${a}" ;;
    esac
  fi
  [ "${a}" = "--" ] && seen=1
done
exit "${failed:-0}"
EOS
mkstub head <<'EOS'
case "$4" in *.sh) printf '#!' ;; *) printf 'xx' ;; esac
EOS
mkstub lsof <<'EOS'
case "$*" in
  *TCP*) printf 'COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME\nlaunchd 1 root 7u IPv6 0x1 0t0 TCP *:2222 (LISTEN)\nlaunchd 1 root 8u IPv4 0x2 0t0 TCP *:5900 (LISTEN)\nlaunchd 1 root 9u IPv4 0x3 0t0 TCP 127.0.0.1:445 (LISTEN)\nx 2 u 4u IPv4 0x4 0t0 TCP *:7000 (LISTEN)\n' ;;
  *) echo "stub-lsof $*" ;;
esac
EOS
mkstub id <<'EOS'
case "$1" in -un) echo tester ;; *) echo "${STUB_UID:-${TEST_RUID}}" ;; esac
EOS
mkstub hostname <<'EOS'
echo testhost
EOS
mkstub date <<'EOS'
echo 2026-01-01T00:00:00Z
EOS
mkstub uname <<'EOS'
echo Darwin
EOS
mkstub uptime <<'EOS'
echo "up 1 day"
EOS
mkstub dscacheutil <<'EOS'
case "$*" in
  "-q user")
    printf "name: tester\npassword: *\nuid: %s\ngid: %s\ndir: %s\nshell: /bin/zsh\n\n" "${STUB_UID:-${TEST_RUID}}" "${STUB_GID:-${TEST_RGID}}" "${HOME}"
    [ -z "${STUB_CONSOLE_UID:-}" ] || printf "name: second\npassword: *\nuid: %s\ngid: %s\ndir: %s/home/second\nshell: /bin/zsh\n\n" "${STUB_CONSOLE_UID}" "${TEST_RGID}" "${TEST_T}" ;;
  *) printf "name: admin\npassword: *\ngid: 80\nusers: root tester\n" ;;
esac
EOS
mkstub socketfilterfw <<'EOS'
case "$1" in
  --listapps) printf 'ALF: total number of apps = 2 \n\n1 : %s/sys/Applications/Bar.app/Contents/MacOS/bar \n \t (Allow incoming connections)\n2 : %s/gone/Old.app/Contents/MacOS/old \n' "${TEST_T}" "${TEST_T}" ;;
  *) echo "Firewall is disabled. (State = 0)" ;;
esac
EOS
mkstub sqlite3 <<'EOS'
printf 'service|client|client_type|auth_value|last_modified|target\nkTCCServiceAccessibility|%s/extra/Extra.app/Contents/MacOS/extra|1|2|2026-01-01 00:00:00|UNUSED\nkTCCServiceAccessibility|com.example.zz|0|2|2026-01-01 00:00:00|UNUSED\nkTCCServiceSystemPolicyAllFiles|/usr/libexec/zzhelper|1|2|2026-01-01 00:00:00|UNUSED\nkTCCServiceAccessibility|/Users/%s/Library/UidApp.app/Contents/MacOS/uidapp|1|2|2026-01-01 00:00:00|UNUSED\nkTCCServiceAccessibility|/Users/4242/Library/Nope.app/Contents/MacOS/nope|1|2|2026-01-01 00:00:00|UNUSED\n' "${TEST_T}" "${TEST_RUID}"
EOS
mkstub sshd <<'EOS'
echo "port 22"
EOS
mkstub PlistBuddy <<'EOS'
case "$3" in
  *com.t.wrap.plist)
    case "$2" in
      "Print :Program") echo "Print: Entry, \":Program\", Does Not Exist" >&2; exit 1 ;;
      "Print :ProgramArguments:0") echo /bin/bash; exit 0 ;;
      "Print :ProgramArguments") printf 'Array {\n    /bin/bash\n    %s/scripts/run.sh\n    --token\n    WRAPSECRET\n    /no such/inline cmd\n    /zz/tool --token=GLUEDSECRET\n    http://zz.example/x\n}\n' "${TEST_T}"; exit 0 ;;
      *) ;;
    esac ;;
  *com.t.lockf.plist)
    case "$2" in
      "Print :Program") echo "Print: Entry, \":Program\", Does Not Exist" >&2; exit 1 ;;
      "Print :ProgramArguments:0") echo /usr/bin/lockf; exit 0 ;;
      "Print :ProgramArguments") printf 'Array {\n    /usr/bin/lockf\n    -k\n    %s/wwdir/lock\n    %s/bin/tool\n}\n' "${TEST_T}" "${TEST_T}"; exit 0 ;;
      *) ;;
    esac ;;
  *com.t.prog.plist)
    case "$2" in
      "Print :Program") echo /bin/zsh; exit 0 ;;
      "Print :BundleProgram") echo Contents/MacOS/zz; exit 0 ;;
      "Print :ProgramArguments") printf 'Array {\n    zsh\n    %s/statfail/x.sh\n}\n' "${TEST_T}"; exit 0 ;;
      *) ;;
    esac ;;
  *com.t.pyown.plist)
    case "$2" in
      "Print :Program") printf '%s/scripts/python3\n' "${TEST_T}"; exit 0 ;;
      "Print :ProgramArguments") printf 'Array {\n    python3\n}\n'; exit 0 ;;
      *) ;;
    esac ;;
  *com.t.inapp.plist)
    case "$2" in
      "Print :Program") printf '%s/apps2/Inner.app/Contents/MacOS/inner\n' "${TEST_T}"; exit 0 ;;
      *) ;;
    esac ;;
  *com.t.bare.plist)
    case "$2" in
      "Print :Program") echo "Print: Entry, \":Program\", Does Not Exist" >&2; exit 1 ;;
      "Print :ProgramArguments:0") echo /bin/sh; exit 0 ;;
      "Print :ProgramArguments") printf 'Array {\n    /bin/sh\n    -c\n    echo hi\n}\n'; exit 0 ;;
      *) ;;
    esac ;;
  *) ;;
esac
case "$2" in
  "Print :Program") echo "Print: Entry, \":Program\", Does Not Exist" >&2; exit 1 ;;
  "Print :UserName")
    case "$3" in
      *com.t.daemon.plist) echo _stubuser_ ;;
      *) echo "Print: Entry, \":UserName\", Does Not Exist" >&2; exit 1 ;;
    esac ;;
  "Print :ProgramArguments:0") echo /usr/bin/stubprog ;;
  "Print :ProgramArguments") printf 'Array {\n    /usr/bin/stubprog\n    --flag\n    ARGSECRET\n}\n' ;;
  "Print :EnvironmentVariables") printf 'Dict {\n    API_TOKEN = ENVSECRET\n    PLAIN = ENVPLAIN\n    PATH = /usr/bin:/ZZpathdir/bin\n}\n' ;;
  *) echo val ;;
esac
EOS
mkstub codesign <<'EOS'
case "$4" in
  *Foo.app) echo "$4: code object is not signed at all"; exit 1 ;;
  *) printf 'Identifier=x\nAuthority=Developer ID Application: Stub Vendor Inc (ABC123)\nAuthority=Apple Development: Jane Q Tester (DEV9ZZ)\nAuthority=Apple Root CA\nTeamIdentifier=ABC123\n' ;;
esac
EOS
mkstub spctl <<'EOS'
case "$*" in *Bar.app) echo "Bar.app: rejected"; exit 3 ;;
  *Phoneish.app) printf 'Phoneish.app: rejected\norigin=Apple iPhone OS Application Signing\n'; exit 3 ;;
  *Scripty.app) printf 'Scripty.app: rejected (the code is valid but does not seem to be an app)\norigin=Developer ID Application: Stub Vendor Inc (ABC123)\n'; exit 3 ;;
  *) echo "assessments enabled" ;; esac
EOS
mkstub launchctl <<'EOS'
case "$1 $2" in
  "print-disabled system") [ -z "${STUB_PD_FAIL:-}" ] || { echo "boom-pd"; exit 5; }; printf '\tdisabled services = {\n\t\t"com.openssh.sshd" => enabled\n\t\t"com.apple.screensharing" => disabled\n\t\t"com.openssh.sshd-x" => disabled\n\t}\n' ;;
  "print gui/"*) printf 'gui/501 = {\n\ttype = gui\n\tenvironment = {\n\t\tPATH => /usr/bin\n\t\tHARMLESS_NAME => GUISECRETVAL\n\t\tMULTI => first\n\t\tGUISECRETCONT\n\t}\n\tservices = {\n\t\t0 0 com.t.svc\n\t}\n}\n' ;;
  *system/com.apple.smbd) echo 'Bad request.'; echo 'Could not find service "com.apple.smbd" in domain for system'; exit 113 ;;
  *) echo "state = running" ;;
esac
EOS
mkstub defaults <<'EOS'
case "$*" in
  *LoginHook) echo "The domain/default pair of (x, LoginHook) does not exist"; exit 1 ;;
  *AirplayRecieverEnabled) echo "Error: Could not find key 'AirplayRecieverEnabled' in domain 'x'."; exit 1 ;;
  *com.apple.nat)
    [ -z "${STUB_NAT_ABSENT:-}" ] || { echo "Error: Domain '$2' not found."; exit 1; }
    [ -z "${STUB_NAT_DENIED:-}" ] || { echo "Operation not permitted"; exit 1; }
    printf '{\n    NAT =     {\n        AirPort =         {\n            Enabled = 0;\n        };\n        Enabled = 1;\n    };\n}\n' ;;
  *PrefKeyServicesEnabled) [ -z "${STUB_BT_ABSENT:-}" ] || { echo "Error: Domain 'com.apple.Bluetooth' not found."; exit 1; }; echo "stub-defaults $*" ;;
  *VNCLegacyConnectionsEnabled) [ -z "${STUB_VNC_ABSENT:-}" ] || { echo "Error: Could not find key 'VNCLegacyConnectionsEnabled' in domain 'x'."; exit 1; }; echo "stub-defaults $*" ;;
  *) echo "stub-defaults $*" ;;
esac
EOS
mkstub crontab <<'EOS'
echo '0 * * * * curl -H "Authorization: Bearer CRONBEARER" https://u:URLPASS@h/x --token CRONTOK'
echo "j gh""p_ZZghpBODY1 gh""o_ZZghoBODY2 gh""s_ZZghsBODY3 gh""u_ZZghuBODY4 github""_pat_ZZpatBODY5"
echo "k xox""b-ZZxoxbBODY6 xox""p-ZZxoxpBODY7 xap""p-ZZxappBODY8 AKI""AZZAKIABODY123456 sk""-ZZskBODY0123456789ABCD"
echo "m ey""Jhbc.ZZjwtBODY9.sigpart"
echo "MAILTO=jane.doe@example.com"
echo '## end'
EOS
mkstub system_profiler <<'EOS'
printf 'Hardware:\n  Model Name: Stub\n  Serial Number (system): ZZSERIAL123\n  Hardware UUID: 11111111-ZZUU-ID00-0000-000000000000\n  Provisioning UDID: 22222222-ZZUD-ID00-0000-000000000000\n  Chip: Stub\n'
EOS
mkstub scutil <<'EOS'
echo "Wi-Fi password: hunter2"; echo "VPN-name-ok"
EOS
mkstub nvram <<'EOS'
printf 'fmm-mobileme-token-FMM\tNVRAMSECRET\n'; exit 1
EOS
mkstub csrutil <<'EOS'
echo boom; exit 3
EOS
# kmutil is left out on purpose: a missing tool.

printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5SECRETBODYAAAA me@host\ncommand="x" ssh-rsa AAAAB3SECRETBODY2 other@host\nssh-ed25519 AAAAC3SECRETBODY3\nssh-ed25519 AAAAC3SECRETBODY4 me@host\n' >"${HOMEDIR}/.ssh/authorized_keys"
printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nPRIVATE-KEY-BYTES\n' >"${HOMEDIR}/.ssh/id_test"
printf 'auth sufficient pam_tid.so\n' >"${SYS}/etc/pam.d/sudo"
printf -- 'Port 22\n-----BEGIN OPENSSH PRIVATE KEY-----\nPEMBODY1\nPEMBODY2\n-----END OPENSSH PRIVATE KEY-----\nAfterPem yes\n' >"${SYS}/etc/ssh/sshd_config"
printf 'Match User agentro\n    AuthorizedKeysFile /etc/ssh/agent-ro/authorized_keys\n    AuthorizedKeysFile .ssh/authorized_keys %%h/.ssh/extra\n' >"${SYS}/etc/ssh/sshd_config.d/50-agent.conf"
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AGENTBODY agent-ro-comment\n' >"${SYS}/etc/ssh/agent-ro/authorized_keys"
: >"${SYS}/Applications/Bar.app/Contents/MacOS/bar"
: >"${SYS}/Library/LaunchDaemons/com.t.daemon.plist"
: >"${SYS}/Library/LaunchDaemons/com.t.wrap.plist"
: >"${SYS}/Library/LaunchDaemons/com.t.bare.plist"
: >"${SYS}/Library/LaunchDaemons/com.t.pyown.plist"
: >"${T}/scripts/python3"
mkdir -p "${T}/apps2/Inner.app/Contents/MacOS"
: >"${T}/apps2/Inner.app/Contents/MacOS/inner"
: >"${HOMEDIR}/Library/LaunchAgents/com.t.inapp.plist"
: >"${HOMEDIR}/Library/LaunchAgents/com.t.prog.plist"
: >"${HOMEDIR}/Library/LaunchAgents/com.t.lockf.plist"
printf '#!/bin/sh\n' >"${T}/scripts/run.sh"
: >"${T}/wwdir/lock"
: >"${HOMEDIR}/Library/LaunchAgents/com.t.agent.plist"
: >"${HOMEDIR}/Library/LaunchAgents/forge
## end
NOT READABLE: forged.plist"
: >"${SYS}/etc/sudoers.d/evil
## end"

run() { # bundle-file args...
  local out="$1"
  shift
  HOME="${HOMEDIR}" PATH="${BIN}" STUB_LOG="${LOG}" MAC_AUDIT_SYSROOT="${SYS}" \
    FW_BIN="${BIN}/socketfilterfw" SSHD_BIN="${BIN}/sshd" PLISTBUDDY_BIN="${BIN}/PlistBuddy" \
    /bin/bash "${script}" "$@" >"${out}" 2>"${T}/stderr.txt"
}

# Exact-argv allowlist: one ERE per line, __T__ is the temp dir. Any other logged call fails.
case "${T}" in *[!A-Za-z0-9/._-]*)
  echo "temp dir has characters the allowlist cannot quote: ${T}" >&2
  exit 1
  ;;
esac
TRE="$(printf '%s' "${T}" | sed 's/[.]/\\./g')"
ALLOW="${T}/allow.txt"
sed "s|__T__|${TRE}|g" >"${ALLOW}" <<'EOA'
awk~.*
grep~-E~[^~]*
perl~-e~alarm shift; exec \{ \$ARGV\[0\] \} @ARGV; print STDERR "cannot execute: \$!\\n"; exit 127~[0-9]+(~.*)?
id~-un
id~-u
hostname
date~-u~\+%Y-%m-%dT%H:%M:%SZ
dscacheutil~-q~user
dscacheutil~-q~group~-a~name~(admin|com\.apple\.access_ssh)
dscl~\.~-read~/Groups/(admin~GroupMembership|com\.apple\.access_ssh)
sw_vers
uname~-a
uptime
system_profiler~SPHardwareDataType
sysctl~-n~(hw\.model|kern\.boottime)
scutil~(--get~ComputerName|--nc~list)
sysadminctl~-(guestAccount|autologin|screenLock)~status
defaults~read~__T__/sys/Library/Preferences/(com\.apple\.loginwindow~(autoLoginUser|GuestEnabled|LoginHook|LogoutHook)|com\.apple\.SoftwareUpdate|com\.apple\.RemoteManagement(~VNCLegacyConnectionsEnabled)?|SystemConfiguration/com\.apple\.smb\.server~AllowGuestAccess|\.GlobalPreferences~LDMGlobalEnabled|SystemConfiguration/com\.apple\.nat)
defaults~read~__T__/home/tester/Library/Preferences/(com\.apple\.screensaver~askForPassword(Delay)?|com\.apple\.controlcenter~AirplayRecieverEnabled)
defaults~-currentHost~read~com\.apple\.Bluetooth~PrefKeyServicesEnabled
sqlite3~-noinit~-safe~-readonly~-header~-separator~\|~-cmd~\.timeout 3000~--~file:__T__/(sys|home/tester)/Library/Application Support/com\.apple\.TCC/TCC\.db\?mode=ro~SELECT [^~]*
launchctl~print-disabled~(system|gui/[0-9]+)
launchctl~print~gui/[0-9]+
stat~-f~%u~/dev/console
perl~-e~sub kgroups_only \{ [^~]* my \(\$t, \$u, \$g, \$h\) = [^~]*~[0-9]+~[0-9]+~[0-9]+~__T__/home/(tester|second)~__T__/bin/(bioutil~-(r|c)|defaults~-currentHost~read~com\.apple\.Bluetooth~PrefKeyServicesEnabled|sqlite3~-noinit~-safe~-readonly~[^~]*~[^~]*~[^~]*~[^~]*~[^~]*~--~file:__T__/home/tester/Library/Application Support/com\.apple\.TCC/TCC\.db\?mode=ro~SELECT [^~]*)
git~--no-optional-locks~-c~core\.fsmonitor=false~-C~[^~]*~(rev-parse~--short~HEAD|status~--porcelain)
launchctl~list
launchctl~print~system/com\.(openssh\.sshd|apple\.(screensharing|smbd|RemoteDesktop\.PrivilegedHelper))
PlistBuddy~-c~Print :(Label|Program|BundleProgram|ProgramArguments:0|UserName|ProgramArguments|RunAtLoad|KeepAlive|EnvironmentVariables)~__T__/[^~]*\.plist
stat~-f~%u %g %p %N~--(~/[^~]*)+
head~-c~2~--~__T__/[^~]*
codesign~-dv~--verbose=2~--~(__T__/[^~]*\.app(/[^~]*)?|/usr/bin/stubprog|__T__/wwdir/lock|__T__/bin/tool|__T__/statfail/x\.sh)
spctl~--status
spctl~--assess~--no-cache~-vv~--~__T__/[^~]*\.app
ls~-la~--(~__T__/[^~]*)+
cat~--~__T__/(sys/etc/(pam\.d/sudo(_local)?|ssh/(sshd_config|sshd_config\.d/[^~]*|agent-ro/authorized_keys))|home/tester/\.ssh/authorized_keys)
grep~-n~pam_tid~--~__T__/sys/etc/pam\.d/sudo~__T__/sys/etc/pam\.d/sudo_local
crontab~-l
systemextensionsctl~list
profiles~list
networksetup~-listallnetworkservices
csrutil~(authenticated-root~)?status
fdesetup~status
socketfilterfw~--(getglobalstate|getstealthmode|getblockall|getallowsigned|listapps)
pmset~-g
nvram~fmm-mobileme-token-FMM
AssetCacheManagerUtil~status
lsof~-nP~-i(TCP~-sTCP:LISTEN|UDP)
ssh-keygen~-l~-f~__T__/(home/tester/\.ssh|sys/etc/ssh/agent-ro)/authorized_keys
bioutil~-(r|rs|c)
softwareupdate~-l~--no-scan
brew~services~list
EOA
allowlisted() { # log: every line must match an allowlist entry exactly
  local extra rc
  [ -s "$1" ] || return 1
  extra="$(grep -vxEf "${ALLOW}" "$1")"
  rc=$?
  [ "${rc}" -le 1 ] || return 1
  [ -z "${extra}" ] || printf '    not allowlisted: %s\n' "${extra}"
  [ -z "${extra}" ]
}
printf 'launchctl~list\nlaunchctl~kickstart~-k~system/x\n' >"${T}/bad.log"
check "allowlist rejects a call that is not on it (negative control)" test "$(allowlisted "${T}/bad.log" >/dev/null && echo pass || echo fail)" = "fail"
snapshot() { find "${T}" -print | LC_ALL=C sort; }

echo "== non-root run, offline"
: >"${LOG}"
B1="${T}/b1.txt"
: >"${B1}"
: >"${T}/stderr.txt"
before="$(snapshot)"
run "${B1}" --offline
check "exits 0" test "$?" = "0"
check "the run created no file" test "$(snapshot)" = "${before}"
check "every external call is on the exact-argv allowlist" allowlisted "${LOG}"
check "last line is ## end" test "$(tail -n 1 "${B1}")" = "## end"
check "exactly one ## end line" test "$(grep -cx '## end' "${B1}")" = "1"
sections="host privacy-tcc launch-items extensions-profiles security-posture sharing-remote sudo-ssh biometrics-unlock software summary end"
want=""
for s in ${sections}; do want="${want}## ${s}
"; done
got="$(grep -E '^## ' "${B1}")
"
check "section headers present, in order" test "${got}" = "${want}"
check "no forged verdict line from a file name" bash -c "! grep -q '^NOT READABLE: forged' '${B1}'"
check "file name with a newline is escaped in the sub header" has "${B1}" "forge?## end?NOT READABLE: forged.plist"
check "probe output lines carry the | prefix" has "${B1}" "| ## end"
cmds="$(grep -c '^\$ ' "${B1}")"
exits="$(grep -c '^# exit: ' "${B1}")"
check "every probe prints its command and its exit status (${cmds}/${exits})" test "${cmds}" = "${exits}"
check "progress goes to stderr" has "${T}/stderr.txt" "mac-audit: host"
check "root-only probe is reported, not run" has "${B1}" "NOT READABLE (needs root)"
check "root-only probe was not executed" lacks "${LOG}" "sfltool"
check "missing tool gives NOT READABLE command not found" has "${B1}" "NOT READABLE: command not found: kmutil"
check "failing tool gives NOT READABLE exit status" has "${B1}" "NOT READABLE: exit status 3: boom"
check "unknown launchd service is ABSENT" has "${B1}" "ABSENT: launchd has no such service"
check "missing file is ABSENT" has "${B1}" "ABSENT: the file does not exist"
check "missing defaults key is ABSENT" has "${B1}" "ABSENT: key or value is not set"
check "unsigned app is a FINDING" has "${B1}" "FINDING: unsigned: the code object has no signature"
check "Watch unlock is a by-hand line" has "${B1}" "CHECK BY HAND: System Settings, Touch ID & Password, Apple Watch"
check "--offline skips softwareupdate" has "${B1}" "SKIPPED: --offline given; softwareupdate may contact Apple"
check "--offline skips spctl --assess" lacks "${LOG}" "spctl~--assess"
check "softwareupdate not executed offline" lacks "${LOG}" "softwareupdate"
check "brew probe runs when not root" has "${LOG}" "brew~services~list"
check "wifi password value is redacted" lacks "${B1}" "hunter2"
check "redacted key keeps its name" has "${B1}" "Wi-Fi password: [REDACTED]"
check "crontab bearer token redacted" lacks "${B1}" "CRONBEARER"
check "crontab URL password redacted" lacks "${B1}" "URLPASS"
check "crontab --token value redacted" lacks "${B1}" "CRONTOK"
check "failed presence probe never prints the value, even in its verdict" lacks "${B1}" "NVRAMSECRET"
check "PEM block body never printed" lacks "${B1}" "PEMBODY"
check "PEM block replaced by a marker" has "${B1}" "[REDACTED: PEM block]"
check "line after a PEM block is kept" has "${B1}" "| AfterPem yes"
check "plist arguments after index 0 never read or printed (not a wrapper)" lacks "${B1}" "ARGSECRET"
check "wrapper: all arguments are shown" has "${B1}" "|     ${T}/scripts/run.sh"
check "wrapper: a secret in its arguments is still masked" lacks "${B1}" "WRAPSECRET"
check "wrapper: a glued --token=VALUE never reaches a NOTE line" lacks "${B1}" "GLUEDSECRET"
check "wrapper: a URL argument is not treated as a path" lacks "${B1}" "codesign -dv --verbose=2 -- http"
check "wrapper: the masked value keeps its place" has "${B1}" "|     [REDACTED: value after a secret-named flag]"
check "wrapper: is named, not signed" has "${B1}" "NOTE: /bin/bash is an interpreter or wrapper"
check "wrapper: the wrapper binary is not codesigned" lacks "${B1}" "codesign -dv --verbose=2 -- /bin/bash"
check "wrapper: a user-owned wrapper binary in a daemon is a FINDING" has "${B1}" "FINDING: writable by non-root: ${T}/scripts/python3 (owner uid 501)"
check "wrapper: the wrapper binary itself is write-checked" has "${B1}" "\$ stat -f %u\\ %g\\ %p\\ %N -- /bin/bash /bin /"
check "wrapper: the script target gets a write check of each parent" has "${B1}" "\$ stat -f %u\\ %g\\ %p\\ %N -- ${T}/scripts/run.sh ${T}/scripts "
check "wrapper in a LaunchDaemon: user-owned script is a FINDING" has "${B1}" "FINDING: writable by non-root: ${T}/scripts/run.sh (owner uid 501)"
check "wrapper in a LaunchDaemon: user-owned parent is a FINDING" has "${B1}" "FINDING: writable by non-root: ${T}/scripts (owner uid 501)"
check "script target: no unsigned FINDING, a script NOTE instead" has "${B1}" "NOTE: script: scripts carry no code signature"
check "script target never codesigned" lacks "${LOG}" "codesign~-dv~--verbose=2~--~${T}/scripts/run.sh"
check "wrapper: an argument with spaces that is not a path is a NOTE" has "${B1}" "NOTE: argument is not an existing path (maybe an inline command): /no such/inline cmd"
check "lockf: lock file and command both checked; sticky world-writable dir is a NOTE in an agent" has "${B1}" "NOTE: writable by non-root: ${T}/wwdir (anyone can write (sticky))"
check "lockf: the command after the lock file is codesigned" has "${LOG}" "codesign~-dv~--verbose=2~--~${T}/bin/tool"
check "sh -c with no path: target not determined" has "${B1}" "NOTE: no absolute path among the arguments; the real target is not determined"
check "a root-owned chain reports no write access" has "${B1}" "WRITE CHECK: no non-root write access found"
check "BundleProgram is read" has "${LOG}" "PlistBuddy~-c~Print :BundleProgram~"
check "BundleProgram set: a note says it is not checked" has "${B1}" "NOTE: BundleProgram is relative to its app bundle"
check "Program set, argv[0] a bare name: the path at index 1 is still checked" has "${B1}" "-- ${T}/statfail/x.sh ${T}/statfail "
check "a failed stat never gives the clean write-check line" has "${B1}" "WRITE CHECK: incomplete: stat exit 1"
check "a failed stat: no clean line right after it" test "$(grep -A3 -F -- "-- ${T}/statfail/x.sh" "${B1}" | grep -c 'no non-root write access')" = "0"
check "plist environment values never printed" bash -c "! grep -qE 'ENVSECRET|ENVPLAIN' '${B1}'"
check "plist environment keys shown" hasre "${B1}" "^\|  *API_TOKEN \(value not printed\)$"
check "plist environment PATH value shown (load-path risk)" has "${B1}" "PATH = /usr/bin:/ZZpathdir/bin"
check "codesign Developer ID Authority keeps the vendor name (not a person)" has "${B1}" "| Authority=Developer ID Application: Stub Vendor Inc (ABC123)"
check "codesign Apple Development Authority keeps team id" has "${B1}" "| Authority=Apple Development: [REDACTED] (DEV9ZZ)"
check "codesign Authority without a name is unchanged" has "${B1}" "| Authority=Apple Root CA"
check "Apple Development signer name never printed" lacks "${B1}" "Jane Q"
check "authorized_keys type shown, comment hashed" hasre "${B1}" "^\\| type=ssh-ed25519 comment=hash:[0-9a-f]{8} options=no$"
check "authorized_keys options flagged, comment hashed" hasre "${B1}" "^\\| type=ssh-rsa comment=hash:[0-9a-f]{8} options=yes \\(not printed\\)$"
ak_hashes="$(grep -oE 'comment=hash:[0-9a-f]{8}' "${B1}" | sort | uniq -c | awk '{ print $1 }' | sort | tr '\n' ' ')"
check "authorized_keys: same comment, same hash; different comment, different hash; the agent-ro key adds one more (${ak_hashes})" test "${ak_hashes}" = "1 1 2 "
check "ssh-keygen fingerprint shown with bits and type" has "${B1}" "| 256 SHA256:ZZfpOne (ED25519)"
check "ssh-keygen comment dropped" bash -c "! grep -qE 'other comment words|SHA256:ZZfpOne me' '${B1}'"
check "authorized_keys key without comment still listed" has "${B1}" "type=ssh-ed25519 comment=- options=no"
check "authorized_keys email never printed" bash -c "! grep -qE 'me@host|other@host' '${B1}'"
check "email in a crontab line masked" lacks "${B1}" "jane.doe@example.com"
check "email line keeps its label" has "${B1}" "| MAILTO=[REDACTED]"
check "serial number masked, label kept" has "${B1}" "Serial Number (system): [REDACTED]"
check "serial value never printed" lacks "${B1}" "ZZSERIAL123"
check "hardware UUID masked, label kept" has "${B1}" "Hardware UUID: [REDACTED]"
check "provisioning UDID masked, label kept" has "${B1}" "Provisioning UDID: [REDACTED]"
check "UUID and UDID values never printed" bash -c "! grep -qE 'ZZUU|ZZUD' '${B1}'"
for tok in ZZghpBODY1 ZZghoBODY2 ZZghsBODY3 ZZghuBODY4 ZZpatBODY5 ZZxoxbBODY6 ZZxoxpBODY7 ZZxappBODY8 ZZAKIABODY123456 ZZskBODY0123456789ABCD ZZjwtBODY9; do
  check "bare token ${tok} in a crontab line is masked" lacks "${B1}" "${tok}"
done
check "authorized_keys body never printed" lacks "${B1}" "SECRETBODY"
check "private key contents never printed" lacks "${B1}" "PRIVATE-KEY-BYTES"
check "private key name is listed" has "${B1}" "id_test"
check "both app dirs are assessed" bash -c "grep -qF 'Foo.app' '${B1}' && grep -qF 'Bar.app' '${B1}'"

check "status: ssh override read, port 22 not matched by 2222" has "${B1}" "STATUS: com.openssh.sshd: launchd override enabled; TCP listener on port 22: no"
check "status: a label prefix does not match a longer label" lacks "${B1}" "com.openssh.sshd: launchd override disabled"
check "status: screen sharing disabled, listener on 5900" has "${B1}" "STATUS: com.apple.screensharing: launchd override disabled; TCP listener on port 5900: yes."
check "status: smbd not in the override list, listener on 445" has "${B1}" "STATUS: com.apple.smbd: launchd override not set (the macOS default applies); TCP listener on port 445: yes."
check "status: not running is explained, not read as off" has "${B1}" 'STATUS: launchd state "not running" means no session is active now'
check "status: ARD port without a listener" hasre "${B1}" "^STATUS: TCP listener on port 3283 \\(Apple Remote Desktop\\): no"
check "status: AirPlay port listener" hasre "${B1}" "^STATUS: TCP listener on port 7000 .*: yes\\.$"
check "unproven AirPlay key: absent is NOT DETERMINED, not ABSENT" has "${B1}" "NOT DETERMINED: key or value is not set; the key may be wrong"
check "ordinary absent key is still ABSENT" has "${B1}" "ABSENT: key or value is not set"
check "Internet Sharing prints the nested dict whole" has "${B1}" "|         AirPort =         {"

B1F="${T}/b1f.txt"
STUB_PD_FAIL=1 run "${B1F}" --offline
check "failed print-disabled: override is not determined" has "${B1F}" "STATUS: com.openssh.sshd: launchd override not determined (print-disabled gave no list)"
check "failed print-disabled: never claims not set" lacks "${B1F}" "launchd override not set"

check "header names the per-user target" has "${B1}" "# per-user probes run as: tester uid=${TEST_RUID} gid=${TEST_RGID} (the caller)"
check "crontab is labelled by owner" has "${B1}" "### crontab: tester"
check "user gui domain is printed" has "${B1}" "\$ launchctl print gui/${TEST_RUID}"
check "without root, per-user probes run directly" has "${B1}" "\$ bioutil -r"

echo "== per-user probes through the uid drop (test switch; the drop is to the caller's own uid)"
: >"${LOG}"
BD="${T}/bd.txt"
MAC_AUDIT_TEST_DROP=1 run "${BD}" --offline
check "exits 0 with the drop" test "$?" = "0"
check "every external call is on the exact-argv allowlist (drop)" allowlisted "${LOG}"
check "bioutil -r is shown as run as the user" has "${BD}" "\$ [as uid ${TEST_RUID}] bioutil -r"
check "bioutil -rs (system-wide) is not dropped" has "${BD}" "\$ bioutil -rs"
check "Bluetooth Sharing runs as the user" has "${BD}" "\$ [as uid ${TEST_RUID}] defaults -currentHost read com.apple.Bluetooth PrefKeyServicesEnabled"
check "user TCC.db is read as the user" hasre "${BD}" "^\\$ \\[as uid ${TEST_RUID}\\] sqlite3 .*home/tester/Library"
check "the dropped tool ran by absolute path through perl" has "${LOG}" "~${TEST_RUID}~${TEST_RGID}~${HOMEDIR}~${BIN}/bioutil~-r"
check "the dropped tool gets a cleared environment and a pinned PATH" has "${BD}" "| stub-bioutil -r STUB_LOG=unset PATH=/usr/bin:/bin:/usr/sbin:/sbin uid=${TEST_RUID}"
check "user TCC hint no longer blames Full Disk Access" lacks "${BD}" "(needs Full Disk Access for the terminal)"
if [ "${TEST_RUID}" != "0" ]; then
  BX="${T}/bx.txt"
  STUB_UID=$((TEST_RUID + 1)) MAC_AUDIT_TEST_DROP=1 run "${BX}" --offline
  check "a uid the drop cannot reach gives NOT READABLE, not root output" hasre "${BX}" "^NOT READABLE: exit status [0-9]+: cannot set uid $((TEST_RUID + 1))"
  check "after a failed drop the tool never ran" lacks "${BX}" "| stub-bioutil -r STUB_LOG"
fi

echo "== non-root run, online"
: >"${LOG}"
B2="${T}/b2.txt"
run "${B2}"
check "exits 0 online" test "$?" = "0"
check "every external call is on the exact-argv allowlist (online)" allowlisted "${LOG}"
check "softwareupdate runs with --no-scan when online" has "${LOG}" "softwareupdate~-l~--no-scan"
check "Gatekeeper denial is a FINDING" has "${B2}" "FINDING: Gatekeeper assessment denied (spctl exit 3)"
check "iPhone app rejection is a NOTE, not a FINDING" has "${B2}" "NOTE: iPhone or iPad app: spctl rejects these on a Mac by design; not a finding"
ios_block="$(grep -A5 -F "spctl --assess --no-cache -vv -- ${SYS}/Applications/Phoneish.app" "${B2}")"
check "iPhone app block found" test -n "${ios_block}"
check "iPhone app gets no Gatekeeper FINDING" test "$(printf '%s\n' "${ios_block}" | grep -c FINDING)" = "0"

echo "== the ten faults from the first real runs"
# blk FILE HEADING: the lines of one sub-section (heading to the next ###).
blk() { awk -v h="### $2" '$0 == h { f = 1; next } f && /^###? / { exit } f { print }' "$1"; }
# 1. BTM-style paths with a uid in place of the user name resolve to the user's home before the existence test.
check "uid path: /Users/<uid>/... is scanned under the user's real home" has "${B2}" "### app: ${HOMEDIR}/Library/UidApp.app"
check "uid path: the uid form is never reported as a stale record" lacks "${B2}" "### app: /Users/${TEST_RUID}/"
check "uid path: the resolved app is not called stale" test "$(blk "${B2}" "app: ${HOMEDIR}/Library/UidApp.app" | grep -c STALE)" = "0"
check "uid path: an unlisted uid is NOT DETERMINED, not stale" has "${B2}" "NOT DETERMINED: the path names uid 4242, which is not a listed user, so its home is not known"
check "uid path: an unlisted uid never says STALE" test "$(blk "${B2}" "app: /Users/4242/Library/Nope.app" | grep -c STALE)" = "0"
# 2. AuthorizedKeysFile named in sshd_config.d (Match block) is probed.
check "sshd AuthorizedKeysFile (Match block) file is read" has "${LOG}" "cat~--~${SYS}/etc/ssh/agent-ro/authorized_keys"
check "sshd AuthorizedKeysFile file: ssh-keygen -l runs on it" has "${B1}" "\$ ssh-keygen -l -f ${SYS}/etc/ssh/agent-ro/authorized_keys"
check "sshd AuthorizedKeysFile file: fingerprint and comment shown" has "${B1}" "| 256 SHA256:ZZfpAgent agent-ro-comment (ED25519)"
check "sshd AuthorizedKeysFile file: key body never printed" lacks "${B1}" "AGENTBODY"
check "sshd AuthorizedKeysFile: a relative or % path is noted, not expanded" has "${B1}" "NOTE: AuthorizedKeysFile %h/.ssh/extra is relative to a home or uses % tokens; it is not expanded here"
check "sshd AuthorizedKeysFile: the default relative path is not noted" lacks "${B1}" "NOTE: AuthorizedKeysFile .ssh/authorized_keys is relative"
# 3. A missing key is "off (key not set)", not ABSENT; a real read failure stays NOT READABLE.
BK="${T}/bk.txt"
STUB_NAT_ABSENT=1 STUB_BT_ABSENT=1 run "${BK}" --offline
check "Internet Sharing: missing domain reads OFF (key not set)" has "${BK}" "OFF (key not set): the preference does not exist, so Internet Sharing was never turned on"
check "Internet Sharing: not ABSENT" test "$(blk "${BK}" "Internet Sharing (whole file: Enabled lines sit in nested dicts)" | grep -c '^ABSENT')" = "0"
check "Bluetooth Sharing: missing domain reads OFF (key not set)" has "${BK}" "OFF (key not set): the preference does not exist, so Bluetooth Sharing was never turned on"
check "Bluetooth Sharing: not ABSENT" test "$(blk "${BK}" "Bluetooth Sharing" | grep -c '^ABSENT')" = "0"
check "the OFF text does not leak to other absent keys" test "$(grep -c '^OFF (key not set)' "${BK}")" = "2"
BN="${T}/bn.txt"
STUB_NAT_DENIED=1 run "${BN}" --offline
check "Internet Sharing: a permission failure stays NOT READABLE" hasre "${BN}" "^NOT READABLE: exit status 1: Operation not permitted"
check "Internet Sharing: a permission failure is never OFF" test "$(blk "${BN}" "Internet Sharing (whole file: Enabled lines sit in nested dicts)" | grep -c '^OFF')" = "0"
check "Internet Sharing present: the dict is printed, no OFF line" test "$(blk "${B1}" "Internet Sharing (whole file: Enabled lines sit in nested dicts)" | grep -c '^OFF')" = "0"
# 5. Gatekeeper on a non-app file is not a finding.
scripty="$(grep -A6 -F "spctl --assess --no-cache -vv -- ${SYS}/Applications/Scripty.app" "${B2}")"
check "Gatekeeper not-an-app block found" test -n "${scripty}"
check "Gatekeeper not-an-app: NOT a FINDING" test "$(printf '%s\n' "${scripty}" | sed '/^### /,$d' | grep -c FINDING)" = "0"
check "Gatekeeper not-an-app: classified as not applicable" has "${B2}" "NOTE: not applicable: the file is not an app (a script or bare binary), so Gatekeeper does not assess it; not a finding"
check "Gatekeeper: a plain denial is still a FINDING" has "${B2}" "FINDING: Gatekeeper assessment denied (spctl exit 3)"
# 7. UserName of each launchd job.
check "launchd: UserName is read" has "${LOG}" "PlistBuddy~-c~Print :UserName~${SYS}/Library/LaunchDaemons/com.t.daemon.plist"
check "launchd: a set UserName is printed" has "${B1}" "| _stubuser_"
check "launchd: a daemon without UserName is noted as root" has "${B1}" "NOTE: no UserName key: this LaunchDaemon runs as root"
check "launchd: only daemons without UserName get the root note (3 of 4)" test "$(grep -c 'NOTE: no UserName key' "${B1}")" = "3"
# 8. Collector commit in the header.
check "header: collector commit is the short SHA" has "${B1}" "# collector-commit: abc1234"
check "header: a clean tree has no dirty mark" lacks "${B1}" "# collector-commit: abc1234 dirty"
check "header: git ran read-only (no optional locks, no fsmonitor)" hasre "${LOG}" "^git~--no-optional-locks~-c~core\\.fsmonitor=false~-C~.*~rev-parse~--short~HEAD$"
BGD="${T}/bgd.txt"
STUB_GIT_DIRTY=1 run "${BGD}" --offline
check "header: a dirty tree is marked" has "${BGD}" "# collector-commit: abc1234 dirty"
BGF="${T}/bgf.txt"
STUB_GIT_FAIL=1 run "${BGF}" --offline
check "header: a failing git gives a fallback, not an abort" has "${BGF}" "# collector-commit: unknown (not a git checkout, or git unavailable or not trusted)"
mv "${BIN}/git" "${T}/git.off"
run "${BGF}" --offline
check "header: no git on PATH gives the same fallback and the run completes" test "$(grep -c '^# collector-commit: unknown' "${BGF}"):$(tail -n 1 "${BGF}")" = "1:## end"
mv "${T}/git.off" "${BIN}/git"
# 9. Firewall allow-list entries whose path is not on disk.
check "firewall: a missing path gets a NOTE naming it" has "${B1}" "NOTE: firewall allow-list entry names a path that is not on disk: ${T}/gone/Old.app/Contents/MacOS/old"
check "firewall: the NOTE warns against deleting on that alone" has "${B1}" "NOTE: do not delete it on that alone: an entry for an old path of an ad hoc signed binary (an old Cellar version) can still allow the current one"
check "firewall: an existing path gets no NOTE" lacks "${B1}" "is not on disk: ${SYS}/Applications/Bar.app"
check "firewall: the NOTE never calls the entry dead or stale" test "$(grep -E '^NOTE: (firewall|do not delete)' "${B1}" | grep -ciE 'dead|stale')" = "0"
# 10. Legacy VNC option.
check "VNC legacy: the key is read" has "${LOG}" "defaults~read~${SYS}/Library/Preferences/com.apple.RemoteManagement~VNCLegacyConnectionsEnabled"
check "VNC legacy: a by-hand line names the System Settings path" has "${B1}" "CHECK BY HAND: System Settings, General, Sharing, Remote Management (or Screen Sharing), (i), Computer Settings: 'VNC viewers may control screen with password'"
BV="${T}/bv.txt"
STUB_VNC_ABSENT=1 run "${BV}" --offline
check "VNC legacy: an absent key is NOT DETERMINED, never read as off" has "${BV}" "NOT DETERMINED: key or value is not set; the key name comes from ARD kickstart documentation and is unverified"
# 6. Per-user probes also run for a console owner that is another uid.
if [ "${TEST_RUID}" != "0" ] && [ "${TEST_RUID}" -ge 500 ]; then
  CU=$((TEST_RUID + 1))
  : >"${LOG}"
  BC="${T}/bc.txt"
  STUB_CONSOLE_UID="${CU}" MAC_AUDIT_TEST_DROP=1 run "${BC}" --offline
  check "console user: every external call is on the allowlist" allowlisted "${LOG}"
  check "console user: header names both targets" has "${BC}" "# per-user probes also run as: second uid=${CU} gid=${TEST_RGID} (console owner)"
  check "console user: the caller stays the primary target" has "${BC}" "# per-user probes run as: tester uid=${TEST_RUID} gid=${TEST_RGID} (the caller)"
  check "console user: bioutil -r runs for the caller" has "${BC}" "\$ [as uid ${TEST_RUID}] bioutil -r"
  check "console user: bioutil -r runs for the console user" has "${BC}" "\$ [as uid ${CU}] bioutil -r"
  check "console user: bioutil -c runs for the console user" has "${BC}" "\$ [as uid ${CU}] bioutil -c"
  check "console user: Bluetooth Sharing runs for the console user" has "${BC}" "\$ [as uid ${CU}] defaults -currentHost read com.apple.Bluetooth PrefKeyServicesEnabled"
  check "console user: its gui domain is printed" has "${BC}" "\$ launchctl print gui/${CU}"
  check "console user: the drop goes through the same perl helper (its home)" has "${LOG}" "~${CU}~${TEST_RGID}~${T}/home/second~${BIN}/bioutil~-r"
  check "console user: an unreachable uid is NOT READABLE, never root output" hasre "${BC}" "^NOT READABLE: exit status [0-9]+: cannot set uid ${CU}"
  check "console user: the caller's probe still ran" has "${BC}" "| stub-bioutil -r STUB_LOG=unset PATH=/usr/bin:/bin:/usr/sbin:/sbin uid=${TEST_RUID}"
  check "console user: no other-uid line without a console difference" test "$(grep -c 'per-user probes also run as' "${BD}")" = "0"
else
  echo "  SKIP: console-user checks need a non-root uid of 500 or more (this uid is ${TEST_RUID})"
fi

echo "== root mode (forced, plan only: nothing runs)"
: >"${LOG}"
B3="${T}/b3.txt"
HOME="${HOMEDIR}" PATH="${BIN}" STUB_LOG="${LOG}" MAC_AUDIT_SYSROOT="${SYS}" PERL_BIN="${BIN}/perl" \
  FW_BIN="${BIN}/socketfilterfw" SSHD_BIN="${BIN}/sshd" PLISTBUDDY_BIN="${BIN}/PlistBuddy" \
  SUDO_USER='bad;name' MAC_AUDIT_FORCE_ROOT_MODE=1 MAC_AUDIT_PLAN_ONLY=1 \
  /bin/bash "${script}" --offline >"${B3}" 2>"${T}/stderr.txt"
check "exits 0 in forced root plan mode" test "$?" = "0"
check "no tool ran in plan mode" test ! -s "${LOG}"
check "PATH is pinned" has "${B3}" "# hardened: yes PATH=/usr/bin:/bin:/usr/sbin:/sbin:/usr/libexec"
check "*_BIN overrides are ignored" has "${B3}" "# tools: perl=/usr/bin/perl plistbuddy=/usr/libexec/PlistBuddy socketfilterfw=/usr/libexec/ApplicationFirewall/socketfilterfw sshd=/usr/sbin/sshd"
check "firewall probe uses the fixed path" has "${B3}" "\$ /usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate"
check "SYSROOT override is ignored" lacks "${B3}" "${SYS}"
check "brew probe is skipped as root" has "${B3}" "SKIPPED AS ROOT: run by hand without sudo"
check "brew line is followed by the skip, not a plan" test "$(grep -A2 -F '$ brew services list' "${B3}" | tail -n 1)" = "SKIPPED AS ROOT: run by hand without sudo"
check "invalid SUDO_USER gives an unknown invoking user" has "${B3}" "# invoking-user: unknown"
# B3 is plan-only: no stub runs, so the user list and the console owner are empty and no target user exists.
check "as root with no known user, per-user probes are not run as root" has "${B3}" "NOT READABLE: per-user probe not run: the invoking user is unknown"
check "plan-only header says no probe output" has "${B3}" "# PLAN-ONLY RUN: no probe was run, so this bundle has no probe output"
check "a normal run has no plan-only header" lacks "${B1}" "PLAN-ONLY RUN"
check "last line is ## end in plan mode" test "$(tail -n 1 "${B3}")" = "## end"

echo "== root mode scrubs interpreter hooks"
hb="${T}/harden-block.sh"
{ awk '/^if \[ .*HARDEN.* = "1" \]; then/ && !d { f = 1 } f && /^else/ { f = 0; d = 1 } f { print }' "${script}"; printf 'fi\n'; } >"${hb}"
cat >>"${hb}" <<'EOH'
for v in PERL5OPT PERL5LIB PERLLIB PYTHONPATH PYTHONSTARTUP RUBYOPT DYLD_INSERT_LIBRARIES DYLD_LIBRARY_PATH; do
  [ -z "${!v+x}" ] || echo "still set: ${v}"
done
echo done
EOH
hres="$(HARDEN=1 PERL5OPT=-x PERL5LIB=/x PERLLIB=/x PYTHONPATH=/x PYTHONSTARTUP=/x RUBYOPT=-x DYLD_INSERT_LIBRARIES=/x DYLD_LIBRARY_PATH=/x /bin/bash "${hb}" 2>&1)"
check "forced root mode unsets all eight interpreter variables" test "${hres}" = "done"
hres2="$(HARDEN=0 PERL5OPT=-x /bin/bash -c 'HARDEN=0; . "$0"' "${hb}" 2>&1 | head -1)"
check "negative control: the block does nothing when HARDEN is 0" test "${hres2}" = "still set: PERL5OPT"
check "scrub is in the root-mode block of collect.sh" bash -c "sed -n '/^if \[ \"\\\${HARDEN}\" = \"1\" \]/,/^else/p' '${script}' | grep -q 'unset PERL5OPT PERL5LIB PERLLIB PYTHONPATH PYTHONSTARTUP RUBYOPT DYLD_INSERT_LIBRARIES DYLD_LIBRARY_PATH'"

echo "== write failure"
run_closed() {
  HOME="${HOMEDIR}" PATH="${BIN}" STUB_LOG=/dev/null MAC_AUDIT_SYSROOT="${SYS}" \
    /bin/bash "${script}" --offline >&- 2>"${T}/stderr.txt"
}
run_closed
check "closed stdout exits non-zero" test "$?" != "0"
check "closed stdout says so on stderr" has "${T}/stderr.txt" "cannot write the bundle to stdout"

echo "== timeout"
mkstub uptime <<'EOS'
exec sleep 30
EOS
B4="${T}/b4.txt"
start="$(date +%s)"
run "${B4}" --offline --timeout 1
dur=$(($(date +%s) - start))
check "hung probe is cut off and the run finishes (${dur}s)" test "${dur}" -lt 25
check "timeout is reported" has "${B4}" "NOT READABLE: timed out after 1s"
check "later sections still ran" has "${B4}" "## software"

echo "== arguments"
run "${T}/b5.txt" --out "${T}/x.txt"
check "--out is gone (usage error)" test "$?" = "2"

echo "== redaction filter"
fr="${T}/fr.sh"
{ sed -n '/^f_redact() {/,/^}/p' "${script}"; echo f_redact; } >"${fr}"
redact() { printf '%s\n' "$1" | /bin/bash "${fr}"; }
without_with() { [[ "$1" != *"$2"* && "$1" == *"$3"* ]]; }
rcase() { # input must-not-contain must-contain
  check "redact: $1" without_with "$(redact "$1")" "$2" "$3"
}
rcase 'db_password=hunter3' 'hunter3' 'db_password= [REDACTED]'
rcase 'passphrase: abc' 'abc' '[REDACTED]'
rcase 'wpa psk=zzz' 'zzz' '[REDACTED]'
rcase 'GITHUB_TOKEN=ghp_x' 'ghp_x' 'GITHUB_TOKEN='
rcase 'client_secret: s1' 's1' '[REDACTED]'
rcase 'API_KEY = k9' 'k9' 'API_KEY ='
rcase 'x_auth: a1' 'a1' '[REDACTED]'
rcase 'bearer: b1' 'b1' '[REDACTED]'
rcase 'credential=c1' 'c1' '[REDACTED]'
rcase 'pass: p1' 'p1' '[REDACTED]'
rcase 'Authorization: Basic dXNlcg==' 'dXNlcg' 'Authorization: [REDACTED]'
rcase 'run --api-key K2 --verbose' 'K2' '--api-key [REDACTED]'
rcase 'run --password=P2' 'P2' '[REDACTED]'
rcase 'git clone https://me:PW3@example.com/r' 'PW3' 'https://[REDACTED]@example.com'
rcase 'askForPassword = 1;' 'REDACTED' 'askForPassword = 1;'
rcase 'password: *' 'REDACTED' 'password: *'
rcase 'Authority=Apple Root CA' 'REDACTED' 'Authority=Apple Root CA'
rcase 'Authority=Apple Development: Jo Bloggs (T3AM1D)' 'Bloggs' 'Apple Development: [REDACTED] (T3AM1D)'
rcase 'Authority=Developer ID Application: Vendor Co (T3AM1D)' 'REDACTED' 'Developer ID Application: Vendor Co (T3AM1D)'
rcase 'Authority=Developer ID Installer: Vendor Co (T3AM1D)' 'REDACTED' 'Developer ID Installer: Vendor Co (T3AM1D)'
rcase 'Authority=Apple Distribution: Jo Bloggs (T3AM1D)' 'Bloggs' 'Apple Distribution: [REDACTED] (T3AM1D)'
rcase 'Unique Chip ID                          (ECID): 0xZZEC1D' 'ZZEC1D' '(ECID): [REDACTED]'
rcase 'KexAlgorithms a-1,curve25519-sha256@libssh.org,b-2' 'REDACTED' 'curve25519-sha256@libssh.org,b-2'
rcase 'mail jo@libssh.org.example.com x' 'jo@' 'mail [REDACTED] x'
rcase 'PerSourcePenalties crash:90.0 authfail:5.0 noauth:1.0 max:600' 'REDACTED' 'noauth:1.0 max:600'
rcase 'x noauth: ZZNA1' 'ZZNA1' 'noauth: [REDACTED]'
rcase '    AutoInstallProductKeys =     (' 'REDACTED' 'AutoInstallProductKeys =     ('
rcase '    DDMPersistedErrorKey =     {' 'REDACTED' 'DDMPersistedErrorKey =     {'
rcase 'ApiKey = (ZZAK1' 'ZZAK1' 'ApiKey = [REDACTED]'
rcase 'peer 8.8.4.4:500 x' '8.8.4.4' 'peer [REDACTED: public IP]:500 x'
rcase 'cgnat 100.64.1.2 x' '100.64.1.2' 'cgnat [REDACTED: public IP] x'
rcase 'lan 192.168.1.20 10.0.0.1 172.16.5.5 127.0.0.1 169.254.1.1 0.0.0.0' 'REDACTED' 'lan 192.168.1.20 10.0.0.1 172.16.5.5 127.0.0.1 169.254.1.1 0.0.0.0'
rcase 'mask 255.255.255.0 mc 224.0.0.251' 'REDACTED' 'mask 255.255.255.0 mc 224.0.0.251'
rcase 'tok v1.2.3.4 a1.2.3.4b 1.2.3.4.5 999.1.1.1' 'REDACTED' 'tok v1.2.3.4 a1.2.3.4b 1.2.3.4.5 999.1.1.1'
rcase 'TCP [2001:db8:1:2::5]:5060 (LISTEN)' '2001:db8' 'TCP [[REDACTED: public IP]]:5060 (LISTEN)'
rcase 'v6 2a01:4f8:0:1::2 end' '2a01:4f8' 'v6 [REDACTED: public IP] end'
rcase 'UDP [fe80:e::1c2:3]:55227->[fd12:3456::1]:61709 [::1]:8021' 'REDACTED' 'UDP [fe80:e::1c2:3]:55227->[fd12:3456::1]:61709 [::1]:8021'
rcase 'at 19:57:27 on 2026-11-30T21:51:00Z mac 2a:3b:4c:5d:6e:7f' 'REDACTED' 'at 19:57:27 on 2026-11-30T21:51:00Z mac 2a:3b:4c:5d:6e:7f'
rcase 'TCP *:22 (LISTEN) Timestamp=Nov 17, 2026 at 3:12:30 AM' 'REDACTED' 'TCP *:22 (LISTEN) Timestamp=Nov 17, 2026 at 3:12:30 AM'
rcase 'hex 2abc:def0123:x' 'REDACTED' 'hex 2abc:def0123:x'
rcase 'Serial Number (system): ZQ12' 'ZQ12' 'Serial Number (system): [REDACTED]'
rcase 'Hardware UUID: AB-CD' 'AB-CD' 'Hardware UUID: [REDACTED]'
rcase 'Provisioning UDID: EF-01' 'EF-01' 'Provisioning UDID: [REDACTED]'
rcase 'mail jo.b@sub.example.org now' 'jo.b@' 'mail [REDACTED] now'
rcase 'run ZZ1 tail' 'NOPE' 'run ZZ1 tail'
rcase 'task-12345678901234567890123 ok' 'REDACTED' 'task-12345678901234567890123 ok'
rcase 'type=sk-ecdsa-sha2-nistp256@openssh.com comment=-' 'REDACTED' 'type=sk-ecdsa-sha2-nistp256@openssh.com'
rcase 'program /opt/homebrew/opt/python@3.12/bin/python3.12 x' 'REDACTED' '/opt/homebrew/opt/python@3.12/bin/python3.12'
rcase '/opt/homebrew/opt/node@22/bin/node' 'REDACTED' '/opt/homebrew/opt/node@22/bin/node'
rcase '/usr/local/opt/openssl@3/bin/openssl' 'REDACTED' '/usr/local/opt/openssl@3/bin/openssl'
rcase 'type=sk-ssh-ed25519@openssh.com comment=-' 'REDACTED' 'type=sk-ssh-ed25519@openssh.com'
rcase 'ssh sk-ecdsa-sha2-nistp256@openssh.com AAAA' 'REDACTED' 'sk-ecdsa-sha2-nistp256@openssh.com AAAA'
rcase 'k sk-ZZLONG0123456789012345678901234567890123 e' 'ZZLONG' 'k [REDACTED] e'
rcase 'mail first.last@mail.example.co.uk x' 'first.last' 'mail [REDACTED] x'
rcase 'x sk-short ok' 'REDACTED' 'x sk-short ok'
rcase 'x AKIAABCDEFGHIJKLMNOP y' 'ABCDEFGHIJ' 'x [REDACTED] y'
rcase 'x AKIAABCDEFGH y' 'REDACTED' 'x AKIAABCDEFGH y'
pem="$(printf -- 'a\n-----BEGIN CERTIFICATE-----\nCERTBODY\n-----END CERTIFICATE-----\nb')"
check "redact: PEM block dropped, neighbours kept" test "$(redact "${pem}")" = "a
[REDACTED: PEM block]
b"
pem2="$(printf -- '-----BEGIN EC PRIVATE KEY-----\nNOEND1\nNOEND2')"
check "redact: unterminated PEM drops the rest" test "$(redact "${pem2}")" = "[REDACTED: PEM block]"

echo "== NOPASSWD path filter"
fn="${T}/fn.sh"
{ sed -n '/^f_nopasswd() {/,/^}/p' "${script}"; echo f_nopasswd; } >"${fn}"
np="$(printf '%s\n' '# x ALL=(ALL) NOPASSWD: /usr/bin/commented' 'u ALL=(ALL) NOPASSWD: /opt/zz/bin/tool, /usr/bin/two --flag' \
  '%g ALL = (root) NOPASSWD: SETENV: /usr/local/zz/run.sh arg' 'v ALL=(ALL) ALL' 'w ALL=(ALL) NOPASSWD: ALL' 'x ALL=(ALL) NOPASSWD: /opt/zz/bin/tool' '#599 ALL=(ALL) NOPASSWD: /opt/zz/uid-spec' 'm ALL=(ALL) NOPASSWD: /opt/zz/nopw, PASSWD: /opt/zz/needspw, /opt/zz/alsopw, NOPASSWD: /opt/zz/again' '#includedir /private/etc/sudoers.d' '@includedir /etc/sudoers.d/' '@include /etc/zz-extra' 'y ALL=(ALL) NOPASSWD: /Applications/Zz\ Tool.app/Contents/MacOS/zz -x, ZZ_CMNDS' | /bin/bash "${fn}")"
check "nopasswd: paths once each, tags skipped, comments ignored, aliases and ALL reported" test "${np}" = "path /opt/zz/bin/tool
path /usr/bin/two
path /usr/local/zz/run.sh
skip ALL
path /opt/zz/uid-spec
path /opt/zz/nopw
path /opt/zz/again
incl /etc/zz-extra
path /Applications/Zz Tool.app/Contents/MacOS/zz
skip ZZ_CMNDS"
check "without root, the NOPASSWD check says it found nothing" has "${B1}" "NOTE: no NOPASSWD command paths found (or sudoers not readable)"

echo "== argument filter"
fg="${T}/fg.sh"
{ sed -n '/^f_args() {/,/^}/p' "${script}"; echo f_args; } >"${fg}"
ag="$(printf '%s\n' 'Array {' '    /bin/bash' '    -p' '    /x/run.sh' '    --token' '    /x/tokfile' '    --api-key' '    ZZS3' '    --pass' '}' | /bin/bash "${fg}")"
check "args: -p is not a secret flag; any value after a secret flag is masked, path or not; a closing brace is never masked" test "${ag}" = "Array {
    /bin/bash
    -p
    /x/run.sh
    --token
    [REDACTED: value after a secret-named flag]
    --api-key
    [REDACTED: value after a secret-named flag]
    --pass
}"

echo "== write-check filter"
fw="${T}/fw.sh"
{ sed -n '/^f_wcheck() {/,/^}/p' "${script}"; echo f_wcheck; } >"${fw}"
wc_out="$(printf '%s\n' '0 0 100755 /a/root-file' '0 80 40775 /a/group dir' '0 0 41777 /tmp' '501 20 100644 /a/user file' '0 0 40777 /ww' 'stat: /gone: No such file' | /bin/bash "${fw}")"
check "wcheck: root-owned 755 is fine; group, sticky, owner and world cases flagged" test "${wc_out}" = "/a/group dir (group gid 80 can write)
/tmp (anyone can write (sticky))
/a/user file (owner uid 501)
/ww (anyone can write)"
wc_wheel="$(printf '%s\n' '0 0 40775 /wheel-group-writable' | /bin/bash "${fw}")"
check "wcheck: group write by gid 0 (wheel) is not flagged" test -z "${wc_wheel}"
wc_none="$(printf '%s\n' 'odd output' | /bin/bash "${fw}")"
check "wcheck: no parsable stat line is reported, never read as clean" test "${wc_none}" = "!unparsed"

echo "== app path filter"
fa="${T}/fa.sh"
{ sed -n '/^f_app_paths() {/,/^}/p' "${script}"; echo "f_app_paths \"\$1\""; } >"${fa}"
ap="$(printf '%s\n' '            URL: /Applications/Zz One.app' '            URL: (null)' '            URL: /Library/LaunchDaemons/zz.plist' \
  '            URL: file:///Applications/Zz%20Two.app/' '  Executable Path: /Applications/Zz One.app/Contents/MacOS/one' \
  '  Executable Path: /usr/libexec/zzsys' '12 : /opt/zz/bin/node ' 'svc|/Library/Zz/Three.app/Contents/MacOS/x|1|2|t|UNUSED' \
  'svc|com.example.bundle|0|2|t|UNUSED' '            URL: file:///Applications/Bad%0Aname.app/' '            URL: /Applications/../etc/x.app' '            URL: /System/Applications/Zz.app' '  Executable Path: /System/Applications/Zz.app/Contents/MacOS/zz' | /bin/bash "${fa}" 0)"
check "app paths: .app bundles from BTM, TCC and firewall lines, decoded, deduplicated; system, plist, bundle-id and odd paths dropped" test "${ap}" = "/Applications/Zz One.app
/Applications/Zz Two.app
/opt/zz/bin/node
/Library/Zz/Three.app"
ap1="$(printf '%s\n' '/opt/zz/run.sh' '/Applications/Zz.app/Contents/MacOS/zz' | /bin/bash "${fa}" 1)"
check "app paths: launch targets keep only paths inside an .app" test "${ap1}" = "/Applications/Zz.app"
check "app scan: a TCC-named app outside /Applications is scanned" has "${B2}" "### app: ${T}/extra/Extra.app"
check "app scan: a firewall entry for a missing app is a stale record" has "${B2}" "STALE: path does not exist (stale record)"
check "app scan: the stale entry names its path" has "${B2}" "### app: ${T}/gone/Old.app"
check "app scan: an app already scanned is not scanned twice" test "$(grep -c -F "### app: ${SYS}/Applications/Bar.app" "${B2}")" = "1"
check "app scan: a launch target inside an .app reaches the app scan as its bundle" has "${B2}" "### app: ${T}/apps2/Inner.app"
check "app scan: a TCC system binary is not scanned" lacks "${B2}" "### app: /usr/libexec/zzhelper"

echo "== probe output prefix"
# The block a probe prints for uptime: its output lines (or "(no output)"), minus the exit and verdict lines.
uptime_block() {
  LC_ALL=C awk '/^\$ uptime$/{f=1;next} f&&/^# exit/{next} f&&(/^\| /||/^\(no output\)$/){print;next} f{exit}' "$1"
}
mkstub uptime <<'EOS'
cat "${T_DATA}"
EOS
prefix_case() { # desc, printf format for the stub output, expected block (printf format)
  local d="$1" fmt="$2" want="$3" got
  printf '%b' "${fmt}" >"${T}/uptime.data"
  T_DATA="${T}/uptime.data" run "${T}/pf.txt" --offline
  got="$(uptime_block "${T}/pf.txt"; echo x)"
  check "${d}" test "${got}" = "$(printf '%b' "${want}"; echo x)"
}
prefix_case "prefix: empty output" '' '(no output)\n'
prefix_case "prefix: one line" 'one\n' '| one\n'
prefix_case "prefix: many lines and a blank line" 'a\n\nb\nc\n' '| a\n| \n| b\n| c\n'
prefix_case "prefix: backslashes kept" 'a\\\\b \\\\n\\\\t\n' '| a\\\\b \\\\n\\\\t\n'
prefix_case "prefix: percent signs kept" '100%s %d\n' '| 100%s %d\n'
prefix_case "prefix: leading dashes kept" '-n\n--help\n-e x\n' '| -n\n| --help\n| -e x\n'
prefix_case "prefix: no trailing newline on the last line" 'a\nb' '| a\n| b\n'
# macOS awk dies on U+202F (codesign Timestamp lines) and on invalid UTF-8 when the locale is UTF-8; the script must stay in the C locale.
utf8_case() { # desc, printf format for the stub output, expected block (printf format)
  local d="$1" fmt="$2" want="$3" got
  printf '%b' "${fmt}" >"${T}/uptime.data"
  LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 T_DATA="${T}/uptime.data" run "${T}/pf.txt" --offline
  got="$(uptime_block "${T}/pf.txt"; echo x)"
  check "${d}" test "${got}" = "$(printf '%b' "${want}"; echo x)"
  check "${d}: no awk warning on stderr" bash -c "! grep -qiE 'towc|multibyte|input record number' '${T}/stderr.txt'"
}
utf8_case "utf8: U+202F in the second line, later lines kept" \
  'Timestamp=Dec 1, 2025 at 3:40:12\xe2\x80\xafPM\nInfo.plist entries=20\nTeamIdentifier=Q6L2SF6YDW\n' \
  '| Timestamp=Dec 1, 2025 at 3:40:12\xe2\x80\xafPM\n| Info.plist entries=20\n| TeamIdentifier=Q6L2SF6YDW\n'
utf8_case "utf8: invalid bytes in the second line, later lines kept" \
  'one\nbad \xff\xfe name\nthree\n' '| one\n| bad \xff\xfe name\n| three\n'
# The whole run takes a few seconds on its own; time it once with a tiny probe and subtract that.
printf 'one\n' >"${T}/uptime.data"
SECONDS=0
T_DATA="${T}/uptime.data" run "${T}/pf.txt" --offline
base=${SECONDS}
awk 'BEGIN { for (i = 0; i < 3000; i++) printf "line %04d xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n", i }' >"${T}/uptime.data"
SECONDS=0
T_DATA="${T}/uptime.data" run "${T}/pf.txt" --offline
dur=$((SECONDS - base))
check "prefix: 3000-line probe output stays fast under /bin/bash 3.2 (${dur}s over ${base}s)" test "${dur}" -lt 5
check "prefix: all 3000 lines carry the prefix" test "$(uptime_block "${T}/pf.txt" | grep -c '^| line ')" = "3000"

echo "== reviewer fixes: gui env values, gid 0, authorized_keys file type, exec form, EUID guard"
check "gui domain: environment values never printed" bash -c "! grep -qE 'GUISECRETVAL|GUISECRETCONT' '${B1}'"
check "gui domain: environment key kept, value dropped" has "${B1}" "|         HARMLESS_NAME => (value not printed)"
check "gui domain: a multi-line value's continuation line is dropped" has "${B1}" "| (line not printed)"
check "gui domain: non-environment lines stay" has "${B1}" "|     type = gui"
check "gui domain: the service list stays" has "${B1}" "com.t.svc"
: >"${LOG}"
BG="${T}/bg.txt"
STUB_GID=0 MAC_AUDIT_TEST_DROP=1 run "${BG}" --offline
check "gid 0 target: the per-user probe is refused" has "${BG}" "per-user probe refused"
check "gid 0 target: the tool never ran" lacks "${BG}" "| stub-bioutil -r STUB_LOG"
check "gid 0 target: the tool was never logged as dropped" lacks "${LOG}" "~0~${HOMEDIR}~${BIN}/bioutil~-r"
check "exec of the tool is the indirect-object form in both paths" bash -c "grep -c 'exec { .\$ARGV\[0\] } @ARGV' '${script}' | grep -qx 2 && ! grep -q 'exec @ARGV' '${script}'"
# authorized_keys: a symlink or a non-regular file is skipped, never read.
AK="${HOMEDIR}/.ssh/authorized_keys"
mv "${AK}" "${T}/ak.real"
ln -s "${T}/ak.real" "${AK}"
: >"${LOG}"
BL="${T}/bl.txt"
run "${BL}" --offline
check "authorized_keys symlink: skipped with a reason" has "${BL}" "SKIPPED: authorized_keys is not a regular file"
check "authorized_keys symlink: cat never ran on it" lacks "${LOG}" "cat~--~${HOMEDIR}/.ssh/authorized_keys"
check "authorized_keys symlink: ssh-keygen never ran on it" lacks "${LOG}" "ssh-keygen~-l~-f~${HOMEDIR}/.ssh/authorized_keys"
rm "${AK}"
mkdir "${AK}"
: >"${LOG}"
run "${BL}" --offline
check "authorized_keys directory: skipped with a reason" has "${BL}" "SKIPPED: authorized_keys is not a regular file"
check "authorized_keys directory: cat never ran on it" lacks "${LOG}" "cat~--~${HOMEDIR}/.ssh/authorized_keys"
rmdir "${AK}"
mv "${T}/ak.real" "${AK}"
: >"${LOG}"
run "${BL}" --offline
check "authorized_keys regular file: still read" has "${LOG}" "cat~--~${HOMEDIR}/.ssh/authorized_keys"
# The EUID guard: run the guard block of each entry script with EUID replaced by 0; it must refuse.
for guarded in "${here}/run-tests.sh" "${here}/test-collect.sh"; do
  sed -n '/^# EUID-GUARD-BEGIN$/,/^# EUID-GUARD-END$/p' "${guarded}" | sed "s/\${EUID}/0/" >"${T}/guard.sh"
  check "EUID guard is present in ${guarded##*/}" test -s "${T}/guard.sh"
  guard_out="$(/bin/bash "${T}/guard.sh" 2>&1)"
  guard_rc=$?
  check "EUID guard in ${guarded##*/} refuses at EUID 0 with a message and a non-zero exit" test "${guard_rc}" != "0" -a -n "${guard_out}"
  check "EUID guard in ${guarded##*/} comes before the temp dir is made" bash -c "[ \$(grep -n '^# EUID-GUARD-END\$' '${guarded}' | cut -d: -f1) -lt \$(grep -nE '^(T=|for t in)' '${guarded}' | head -1 | cut -d: -f1) ]"
done
printf 'if [ "1" = "0" ]; then exit 1; fi\n' >"${T}/guard-ok.sh"

echo "== static safety checks on collect.sh"
code="${T}/code.txt"
grep -vE '^[[:space:]]*#' "${script}" >"${code}"
# A forbidden verb is bad in command position or up to four tokens after a probe wrapper. Each bad_* returns 0 on a find.
WRAP='(p|pr|pf|pu|probe|capture|as_user_capture|"\$\{[a-z_]+\}")'
VERBS='(rm|mv|cp|ln|dd|kill|killall|pkill|tccutil|security|eval|install)'
bad_verbs() { grep -qE "(^|[;&|(]|\\\$\\()[[:space:]]*${VERBS}[[:space:]]|(^|[[:space:];&|(])${WRAP}([[:space:]]+[^[:space:]]+){0,4}[[:space:]]+${VERBS}([[:space:]]|\$)" "$1"; }
bad_launchctl() { grep -oE 'launchctl[[:space:]]+[^[:space:]]+' "$1" | awk '$2 != "|" && $2 !~ /^(print|print-disabled|list)$/ { bad = 1 } END { exit !bad }'; }
bad_plistbuddy() { grep -E 'PLISTBUDDY_BIN[^|;]* -c ' "$1" | grep -vE -- ' -c "Print ' | grep -q .; }
bad_crontab() { grep -E 'crontab([[:space:]]+[^[:space:]]+)*[[:space:]]+-[a-zA-Z]*[re]' "$1" | grep -q .; }
sample="${T}/sample.txt"
for bad_line in 'rm x' 'p rm x' 'pf f_args rm x' 'pu rm x' 'probe "" 20 rm x' 'capture 5 rm x' 'as_user_capture 5 cp a b' "\"\${fn}\" rm x" 'x; pr kill 1' 'p env mv a b'; do
  printf '%s\n' "${bad_line}" >"${sample}"
  check "forbidden-verb check catches: ${bad_line}" bad_verbs "${sample}"
done
printf '%s\n' 'p ls -la -- /x' "pf f_args \"\${PLISTBUDDY_BIN}\" -c \"Print :A\" f" 'capture 5 stat -f %u /dev/console' 'probe "" 20 uptime' "\"\${fn}\" sqlite3 -noinit x" >"${sample}"
clean() { ! "$@"; }
check "forbidden-verb check passes clean wrapper lines" clean bad_verbs "${sample}"
printf '%s\n' 'p launchctl bootout system/x' >"${sample}"
check "launchctl check catches a sample with bootout" bad_launchctl "${sample}"
printf '%s\n' 'p launchctl kickstart -k system/x' >"${sample}"
check "launchctl check catches a sample with kickstart" bad_launchctl "${sample}"
printf '%s\n' "p \"\${PLISTBUDDY_BIN}\" -c \"Set :A b\" \"\${f}\"" >"${sample}"
check "PlistBuddy check catches a sample with Set" bad_plistbuddy "${sample}"
printf '%s\n' "pf f_args \"\${PLISTBUDDY_BIN}\" -c \"Delete :A\" \"\${f}\"" >"${sample}"
check "PlistBuddy check catches a sample with Delete" bad_plistbuddy "${sample}"
printf '%s\n' 'p crontab -r' >"${sample}"
check "crontab check catches a sample with -r" bad_crontab "${sample}"
printf '%s\n' 'p crontab -u root -e' >"${sample}"
check "crontab check catches a sample with -e" bad_crontab "${sample}"
check "no rm/mv/cp/kill/tccutil/security/eval/install in command position or after a probe wrapper" clean bad_verbs "${code}"
check "launchctl only with print, print-disabled or list" clean bad_launchctl "${code}"
check "PlistBuddy -c only with Print" clean bad_plistbuddy "${code}"
check "crontab never with -r or -e" clean bad_crontab "${code}"
check "no kill, tee, mktemp, mkfifo, chmod, chown, touch in any form" bash -c "! grep -nwE 'kill|killall|pkill|tccutil|tee|mktemp|mkfifo|chmod|chown|touch' '${code}'"
check "no defaults write/delete/import" bash -c "! grep -nE 'defaults[^|]* (write|delete|import|rename)' '${code}'"
check "no bash -c or sh -c" bash -c "! grep -nE '(bash|sh|zsh) -c' '${code}'"
check "no heredoc or here-string (bash 3.2 backs both with a temp file)" bash -c "! grep -n '<<' '${code}'"
redir_left="$(sed -e 's/2>&1//g' -e 's/2>\/dev\/null//g' -e 's/>\/dev\/null//g' -e 's/>&2//g' "${code}" | grep -n '>' || true)"
[ -z "${redir_left}" ] || printf '    redirect left: %s\n' "${redir_left}"
check "no output redirection except to stderr and /dev/null (catches > file, >>, awk print >)" test -z "${redir_left}"
check "awk never runs commands or reads files" bash -c "! grep -nE 'system\\(|getline' '${code}'"
check "nvram -p never used" bash -c "! grep -nE 'nvram[[:space:]]+-p' '${code}'"
check "root is decided by EUID, not id" has "${code}" "[ \"\${EUID}\" = \"0\" ] && IS_ROOT=1"
check "INT and TERM are trapped and print ## aborted" bash -c "grep -E '^trap .*## aborted.* INT TERM\$' '${code}' | grep -q ."
check "sqlite3 always -noinit -safe -readonly and mode=ro" bash -c "grep -E 'sqlite3 ' '${code}' | grep -q . && ! grep -E 'sqlite3 ' '${code}' | grep -vE -- '-noinit -safe -readonly .*mode=ro' | grep -q ."
check "no sqlite3 immutable" lacks "${code}" "immutable"
check "spctl assessment never writes the cache" bash -c "! grep -E 'spctl --assess' '${code}' | grep -v -- '--no-cache' | grep -q ."
check "softwareupdate only lists with --no-scan" bash -c "! grep -E '(p|probe|skipped)[^#]*softwareupdate ' '${code}' | grep -v -- '-l --no-scan' | grep -q ."
check "script uses /bin/bash 3.2-safe shebang" test "$(head -1 "${script}")" = "#!/bin/bash"

echo "== root group check: the kernel group list, not perl \$)"
{ grep '^KGROUPS_PL=' "${script}"; echo "printf '%s' \"\${KGROUPS_PL}\""; } >"${T}/kg.sh"
kg="$(/bin/bash "${T}/kg.sh")"
check "KGROUPS_PL is defined on one line" test -n "${kg}"
check "DROP_PL starts with KGROUPS_PL and checks it as root" has "${script}" "DROP_PL=\"\${KGROUPS_PL} my "
check "the root group check calls kgroups_only" has "${script}" "die \\\"supplementary groups not dropped\\\\n\\\" if \\\$r && !kgroups_only(\\\$g);"
check "the root group check no longer reads \$)" lacks "${script}" "split(\\\" \\\", \\\$))"
# syscall 79 is getgroups only on macOS; the Linux CI runner skips the live predicate checks.
if [ "$(uname -s)" = "Darwin" ] && [ "$(id -G | wc -w)" -gt 1 ]; then
  check "known bad: a process with several kernel groups is rejected" clean /usr/bin/perl -e "${kg} exit(kgroups_only(\$ARGV[0]) ? 0 : 1)" "${TEST_RGID}"
  check "known bad: a gid the process does not hold is rejected" clean /usr/bin/perl -e "${kg} exit(kgroups_only(\$ARGV[0]) ? 0 : 1)" 4294967
fi

echo "== drop diagnostic (root-only, read-only)"
diag="${here}/drop-diagnostic.sh"
diag_out="$(SUDO_UID=501 /bin/bash "${diag}" 2>&1)"
diag_rc=$?
check "diagnostic refuses to run as non-root" test "${diag_rc}" = "1"
check "diagnostic says why it refused" bash -c "printf '%s' \"\$1\" | grep -q '^refusing: run as root'" _ "${diag_out}"
check "diagnostic ran no perl as non-root" bash -c "! printf '%s' \"\$1\" | grep -q 'target uid'" _ "${diag_out}"
sed -n '/^# DIAG-GUARD-BEGIN$/,/^# DIAG-GUARD-END$/p' "${diag}" | sed "s/\${EUID}/0/" >"${T}/dguard.sh"
check "diagnostic guard block is present" test -s "${T}/dguard.sh"
for su in "" abc 0 499 "5 01" 9999999999; do
  check "diagnostic guard refuses SUDO_UID='${su}'" clean env SUDO_UID="${su}" /bin/bash "${T}/dguard.sh"
done
check "diagnostic guard accepts SUDO_UID=501 at EUID 0" env SUDO_UID=501 /bin/bash "${T}/dguard.sh"
dcode="${T}/dcode.txt"
grep -vE '^[[:space:]]*#' "${diag}" >"${dcode}"
check "diagnostic: no forbidden verb" clean bad_verbs "${dcode}"
check "diagnostic: no exec, system, open, backticks, unlink or kill" bash -c "! grep -nwE 'exec|system|open|sysopen|unlink|kill|rename|mkdir|rmdir' '${dcode}' && ! grep -n '\`' '${dcode}'"
check "diagnostic: perl never opens a file (no open, print FH or select)" bash -c "! grep -nwE 'open|select|syswrite|FH' '${dcode}'"
check "diagnostic: shell lines redirect only to stderr" bash -c "! sed '/^PL=\"/,/\"\$/d' '${dcode}' | sed 's/>&2//g' | grep -n '>'"
check "diagnostic: only /usr/bin/perl and /usr/bin/id are run by path" bash -c "! grep -oE '/(usr/)?s?bin/[a-z]+' '${dcode}' | grep -vxE '/usr/bin/(perl|id)|/bin/bash' | grep -q ."
check "diagnostic: shebang is /bin/bash" test "$(head -1 "${diag}")" = "#!/bin/bash"

echo "== ${pass} passed, ${fail} failed"
[ "${fail}" = "0" ]
