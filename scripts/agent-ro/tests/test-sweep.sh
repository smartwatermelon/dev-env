#!/usr/bin/env bash
# sweep.sh in a fake home: real find, recording chmod stub, ls stub with canned ACLs. No real ACL changes.
set -uo pipefail
unset CDPATH
fail=0
_pass() { echo "  PASS: $1"; }
_fail() {
  echo "  FAIL: $1" >&2
  fail=1
}
check() {
  local name="$1"
  shift
  if "$@"; then _pass "${name}"; else _fail "${name}"; fi
}
# saw NAME STATUS / saw_not NAME STATUS: for the has/touched helpers.
saw() { if [[ "$2" == 0 ]]; then _pass "$1"; else _fail "$1"; fi; }
saw_not() { if [[ "$2" == 0 ]]; then _fail "$1"; else _pass "$1"; fi; }
check_not() {
  local name="$1"
  shift
  if "$@"; then _fail "${name}"; else _pass "${name}"; fi
}

HERE="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${HERE}/.."
WORK="$(mktemp -d "${TMPDIR:-/tmp}/agent-ro-sweep-test.XXXXXX")" || exit 1
[[ -d "${WORK}" ]] || exit 1
# Direct rm is safe here: WORK is a fresh mktemp dir, checked above; H is WORK/home.
trap 'rm -rf "${WORK:?}"' EXIT
mkdir -p "${WORK}/bin" "${WORK}/libexec"
ME="$(id -un)"
H="${WORK}/home"
LOG="${WORK}/chmod.log"
LSLOG="${WORK}/ls.log"
ACLS="${WORK}/acl"
NONCANON="${WORK}/noncanon"
REALPATH="$(command -v realpath)"
ST="${H}/.local/state/agent-ro"

# chmod stub: logs OP<TAB>ACE<TAB>PATH; never passes ACL options to the real chmod. $STUB_NONCANON paths fail.
cat >"${WORK}/bin/chmod" <<'STUB'
#!/usr/bin/env bash
op="$1"; shift
case "${op}" in
  +a | +ai) ace="$1"; shift ;;
  +a#) ace="#$1 $2"; shift 2 ;;
  -a#) ace="#$1"; shift ;;
  -N) ace="-" ;;
  *) echo "unexpected chmod ${op} $*" >&2; exit 9 ;;
esac
listed() { [[ -n "$2" && -f "$2" ]] && grep -qxF "$1" "$2"; }
rc=0
for p in "$@"; do
  case "${op}" in
    -N | -a#)
      if listed "${p}" "${STUB_STRIP_FAIL:-}"; then echo "chmod: ${p}: Operation not permitted" >&2; rc=1; continue; fi
      [[ -n "${STUB_NONCANON:-}" ]] && printf '%s\n' "${p}" >>"${STUB_NONCANON}.fixed"
      ;;
    +a | +ai)
      if listed "${p}" "${STUB_NONCANON:-}" && ! listed "${p}" "${STUB_NONCANON:-}.fixed"; then
        # Like real chmod: control bytes in the name printed escaped (\r, \v, else 3-digit octal).
        e="$(printf '%s' "${p}" | perl -pe 's/\r/\\r/g; s/\x0b/\\v/g; s/([\x00-\x1f])/sprintf("\\%03o", ord $1)/ge')"
        echo "chmod: The specified file '${e}' does not have an ACL in canonical order, please specify a position with +a# " >&2
        rc=1
        continue
      fi
      if [[ -n "${STUB_GHOST:-}" ]]; then
        echo "chmod: The specified file '${STUB_GHOST}' does not have an ACL in canonical order, please specify a position with +a# " >&2
        rc=1
      fi
      ;;
    *) ;;
  esac
  printf '%s\t%s\t%s\n' "${op}" "${ace}" "${p}" >>"${STUB_LOG}"
  # Like chmod +a, change ctime, not the mode. Not touch -a: macOS keeps ctime. GNU stat -c first.
  m="$(stat -c %a "${p}" 2>/dev/null || stat -f %Lp "${p}")"
  /bin/chmod 0 "${p}" && /bin/chmod "${m}" "${p}"
done
exit "${rc}"
STUB
chmod +x "${WORK}/bin/chmod"
cat >"${WORK}/bin/chmod-fail" <<'STUB'
#!/usr/bin/env bash
echo "chmod: Operation not permitted" >&2
exit 1
STUB
chmod +x "${WORK}/bin/chmod-fail"
# Refuses entries under a "locked" folder, as TCC does; other paths go to the normal stub.
cat >"${WORK}/bin/chmod-locked" <<'STUB'
#!/usr/bin/env bash
for p in "$@"; do case "$p" in */locked | */locked/*) echo "chmod: $p: Operation not permitted" >&2; exit 1 ;; esac; done
exec "${0%/*}/chmod" "$@"
STUB
chmod +x "${WORK}/bin/chmod-locked"
# lockf stub: logs its argv, then runs the command. STUB_LOCKF_BUSY=1: exit 75 (EX_TEMPFAIL).
cat >"${WORK}/bin/lockf" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${STUB_LOCKF_LOG}"
[[ "${STUB_LOCKF_BUSY:-}" == 1 ]] && exit 75
while [[ "$1" == -* ]]; do
  if [[ "$1" == -t ]]; then shift; fi
  shift
done
shift
exec "$@"
STUB
chmod +x "${WORK}/bin/lockf"
# unvis stub (no unvis on Linux): 3-digit octal, \r, \v, \t and \\ escapes.
cat >"${WORK}/bin/unvis" <<'STUB'
#!/usr/bin/env bash
perl -0777 -pe 's/\\([0-7]{3}|r|v|t|\\)/$1 eq "r" ? "\r" : $1 eq "v" ? "\x0b" : $1 eq "t" ? "\t" : $1 eq "\\" ? "\\" : chr oct $1/ge'
STUB
chmod +x "${WORK}/bin/unvis"
# ls stub: per path a long line, then the ACL in $STUB_ACLS<path>.acl if any. Logs each call's paths.
cat >"${WORK}/bin/ls" <<'STUB'
#!/usr/bin/env bash
echo "--" >>"${STUB_LS_LOG}"
for p in "$@"; do
  case "${p}" in -*) continue ;; esac
  printf '%s\n' "${p}" >>"${STUB_LS_LOG}"
  if [[ -L "${p}" ]]; then t=l; elif [[ -d "${p}" ]]; then t=d; elif [[ -e "${p}" ]]; then t=-; else
    echo "ls: ${p}: No such file or directory" >&2
    continue
  fi
  printf '%srwxr-xr-x+ 1 me  staff  64 Dec 15 19:52 %s\n' "${t}" "${p}"
  if [[ -f "${STUB_ACLS}${p}.acl" ]]; then cat "${STUB_ACLS}${p}.acl"; fi
done
STUB
chmod +x "${WORK}/bin/ls"

cp "${SRC}/sweep.sh" "${WORK}/libexec/sweep.sh"
sed -e "s|^export AGENT_RO_OWNER=.*|export AGENT_RO_OWNER=\"${ME}\"|" \
  -e "s|^export AGENT_RO_OWNER_HOME=.*|export AGENT_RO_OWNER_HOME=\"${H}\"|" \
  "${SRC}/config.sh" >"${WORK}/libexec/config.sh"
grep -q "^export AGENT_RO_OWNER_HOME=\"${H}\"" "${WORK}/libexec/config.sh" || _fail "test setup: home rewrite missed"

ALLOW_DIR="user:agentro allow list,search,readattr,readextattr,readsecurity,file_inherit,directory_inherit"
ALLOW_FILE="user:agentro allow read,execute,readattr,readextattr,readsecurity"
DENY_DIR="user:agentro deny list,search,readattr,readextattr,readsecurity,file_inherit,directory_inherit"
DENY_FILE="user:agentro deny read,execute,readattr,readextattr,readsecurity"
NOWRITE_DIR="user:agentro deny add_file,add_subdirectory,delete_child,delete,writeattr,writeextattr,writesecurity,chown,file_inherit,directory_inherit"
NOWRITE_DIR_SELF="user:agentro deny add_file,add_subdirectory,delete_child,delete,writeattr,writeextattr,writesecurity,chown"
NOWRITE_FILE="user:agentro deny write,append,delete,writeattr,writeextattr,writesecurity,chown"
# As ls -le shows them: same rights, another order.
L_ND="deny add_file,delete,add_subdirectory,delete_child,writeattr,writeextattr,writesecurity,chown,file_inherit,directory_inherit"
L_AD="allow list,search,readattr,readextattr,readsecurity,file_inherit,directory_inherit"
L_NND="deny add_file,delete,add_subdirectory,delete_child,writeattr,writeextattr,writesecurity,chown"
L_NF="deny write,delete,append,writeattr,writeextattr,writesecurity,chown"
L_AF="allow read,execute,readattr,readextattr,readsecurity"

# acl PATH LINE...: canned ls ACL lines for PATH, numbered from 0.
acl() {
  local p="$1" i=0 l
  shift
  mkdir -p "$(dirname "${ACLS}${p}")"
  : >"${ACLS}${p}.acl"
  for l in "$@"; do
    printf ' %s: %s\n' "${i}" "${l}" >>"${ACLS}${p}.acl"
    i=$((i + 1))
  done
}

make_home() {
  rm -rf "${H:?}" "${ACLS:?}" "${NONCANON:?}" "${NONCANON:?}.fixed"
  : >"${NONCANON}"
  mkdir -p "${H}/Library/Mobile Documents/com~apple~CloudDocs" "${H}/dir" "${H}/.ssh" "${H}/.claude" \
    "${H}/Library/CloudStorage/GoogleDrive" "${H}/Library/Group Containers/2BUA8C4S2C.com.1password" "${WORK}/outside" "${ACLS}"
  echo i >"${H}/Library/Mobile Documents/com~apple~CloudDocs/doc"
  echo a >"${H}/a.txt"
  echo b >"${H}/dir/b.txt"
  echo k >"${H}/.ssh/id_ed25519"
  echo c >"${H}/.claude/.credentials.json"
  echo s >"${H}/.claude/settings.json"
  echo g >"${H}/Library/CloudStorage/GoogleDrive/doc"
  echo o >"${H}/Library/Group Containers/2BUA8C4S2C.com.1password/data"
  echo x >"${WORK}/outside/target"
  ln -s "${WORK}/outside/target" "${H}/link-out"
  ln -s "${WORK}/outside" "${H}/dirlink-out"
  ln -s "${H}/a.txt" "${H}/.npmrc"
  ln -s "${WORK}/outside/target" "${H}/.netrc"
}

# sw [ENV=VALUE...] [ARGS...]: run the sweep with the stubs; extra env first.
sw() {
  local -a envs=()
  while [[ $# -gt 0 && "$1" == *=* ]]; do
    envs+=("$1")
    shift
  done
  env STUB_LOG="${LOG}" STUB_LS_LOG="${LSLOG}" STUB_ACLS="${ACLS}" STUB_NONCANON="${NONCANON}" \
    CHMOD_BIN="${WORK}/bin/chmod" LS_BIN="${WORK}/bin/ls" REALPATH_BIN="${REALPATH}" \
    LOCKF_BIN="${WORK}/bin/lockf" STUB_LOCKF_LOG="${WORK}/lockf.log" UNVIS_BIN="${WORK}/bin/unvis" \
    ${envs[@]+"${envs[@]}"} bash "${WORK}/libexec/sweep.sh" "$@"
}
run_sweep() {
  : >"${LOG}"
  : >"${LSLOG}"
  sw "$@"
}
# has OP ACE PATH: the chmod stub saw exactly that.
has() { grep -qxF -e "$1"$'\t'"$2"$'\t'"$3" "${LOG}"; }
touched() { grep -q $'\t'"$1"'$' "${LOG}"; }
# line OP ACE PATH: line number of that call in the chmod log (0 if none).
line() {
  local n
  n="$(grep -nxF -e "$1"$'\t'"$2"$'\t'"$3" "${LOG}" | head -1 | cut -d: -f1)"
  echo "${n:-0}"
}

echo "-- full sweep"
make_home
run_sweep --full
rc=$?
# Exit 1: the .netrc fixture links outside the home, so that credential is not denied.
check "exit 1 for a deny symlink outside the home" test "${rc}" -eq 1
has +a "${ALLOW_DIR}" "${H}"
saw "home: inheritable read" $?
has +a "${NOWRITE_DIR}" "${H}"
saw "home: inheritable no-write" $?
has +a "${NOWRITE_DIR_SELF}" "${H}"
saw_not "home: no non-inheritable form" $?
has +ai "${ALLOW_DIR}" "${H}/dir"
saw "bare subfolder: read pair as inherited (+ai)" $?
has +ai "${NOWRITE_DIR}" "${H}/dir"
saw "bare subfolder: no-write pair as inherited (+ai)" $?
has +a "${NOWRITE_DIR_SELF}" "${H}/dir"
saw "bare subfolder: explicit non-inheritable no-write" $?
has +a "${ALLOW_DIR}" "${H}/dir"
saw_not "subfolder: never an explicit inheritable entry" $?
has +a "${NOWRITE_DIR}" "${H}/dir"
saw_not "subfolder: never an explicit inheritable no-write" $?
has +a "${ALLOW_FILE}" "${H}/a.txt"
saw "allow on file" $?
has +a "${ALLOW_FILE}" "${H}/dir/b.txt"
saw "allow on nested file" $?
has +ai "${ALLOW_DIR}" "${H}/.claude"
saw "allow on .claude" $?
has +a "${ALLOW_FILE}" "${H}/.claude/settings.json"
saw "allow on .claude/settings.json" $?
touched "${H}/.ssh"
grep -q "allow.*${H}/.ssh" "${LOG}"
saw_not "no allow on .ssh" $?
has +a "${ALLOW_FILE}" "${H}/.ssh/id_ed25519"
saw_not "no allow on ssh key" $?
has +a "${ALLOW_FILE}" "${H}/.claude/.credentials.json"
saw_not "no allow on Claude credentials" $?
has +a "${DENY_DIR}" "${H}/.ssh"
saw "deny on .ssh" $?
has +a "${DENY_FILE}" "${H}/.ssh/id_ed25519"
saw "deny on ssh key" $?
has +a "${DENY_FILE}" "${H}/.claude/.credentials.json"
saw "deny on Claude credentials" $?
has +a "${DENY_FILE}" "${H}/Library/Group Containers/2BUA8C4S2C.com.1password/data"
saw "deny on path with spaces" $?
touched "${H}/Library/CloudStorage/GoogleDrive/doc"
saw_not "CloudStorage not walked" $?
touched "${H}/Library/CloudStorage"
saw_not "CloudStorage folder untouched" $?
has +a "${NOWRITE_FILE}" "${H}/a.txt"
saw "no-write on file" $?
touched "${H}/Library/Mobile Documents"
saw_not "iCloud folder not walked" $?
touched "${H}/Library/Mobile Documents/com~apple~CloudDocs/doc"
saw_not "iCloud file not walked" $?
touched "${H}/link-out"
saw_not "file symlink untouched" $?
touched "${H}/dirlink-out"
saw_not "folder symlink untouched" $?
check_not "symlink target untouched" grep -q "${WORK}/outside" "${LOG}"
touched "${H}/.npmrc"
saw_not "deny-list symlink itself untouched" $?
real_a="$("${REALPATH}" "${H}/a.txt")"
has +a "${DENY_FILE}" "${real_a}"
saw "deny-list symlink: target in home denied" $?
check "deny-list symlink: target outside home reported" grep -q "skipped symlink ${H}/.netrc" "${ST}/last-errors"
last_allow="$(grep -n 'allow' "${LOG}" | tail -1 | cut -d: -f1)"
first_deny="$(grep -n -e 'deny list,' -e 'deny read,' "${LOG}" | head -1 | cut -d: -f1)"
check "deny pass runs after allow pass" test "${last_allow}" -lt "${first_deny}"
check "no strip on a healthy home" test "$(grep -c -e $'^-N\t' -e $'^-a#' "${LOG}")" -eq 0
check_not "ls reads folders only, never files" grep -qxF "${H}/a.txt" "${LSLOG}"
check "one ls call for the folders" test "$(grep -c '^--$' "${LSLOG}")" -eq 1
check "full stamp written" test -s "${ST}/last-full"
check "log line written" grep -q "mode=full full=1 whole=1 rc=1" "${H}/Library/Logs/agent-ro-sweep.log"

echo "-- folder states: only wrong ones change"
make_home
rm -f "${H}/.netrc"
mkdir -p "${H}/origin" "${H}/child" "${H}/childok" "${H}/source" "${H}/mixed" "${H}/noncanon"
# Install-era: explicit inheritable pair only. Right as is.
acl "${H}/origin" "user:agentro ${L_ND}" "user:agentro ${L_AD}"
# Created after install: inherited pair; needs only the explicit non-inheritable no-write.
acl "${H}/child" "user:agentro inherited ${L_ND}" "user:agentro inherited ${L_AD}"
acl "${H}/childok" "user:agentro ${L_NND}" "user:agentro inherited ${L_ND}" "user:agentro inherited ${L_AD}"
# The defect: explicit and inherited inheritable pairs on one folder.
acl "${H}/source" "user:agentro ${L_ND}" "user:agentro ${L_AD}" "user:agentro inherited ${L_ND}" "user:agentro inherited ${L_AD}"
acl "${H}/mixed" "group:everyone deny delete" "user:agentro ${L_ND}" "user:agentro ${L_AD}" "user:agentro inherited ${L_ND}" "user:agentro inherited ${L_AD}"
acl "${H}/noncanon" "user:agentro inherited ${L_ND}" "user:agentro inherited ${L_AD}" "user:agentro inherited ${L_ND}" "user:agentro inherited ${L_AD}"
acl "${H}" "user:agentro ${L_ND}" "user:agentro ${L_AD}"
run_sweep --full
rc=$?
check "states: exit 0" test "${rc}" -eq 0
check_not "origin folder untouched" grep -q $'\t'"${H}/origin"'$' "${LOG}"
check_not "home with its pair untouched" grep -q $'\t'"${H}"'$' "${LOG}"
check_not "complete child folder untouched" grep -q $'\t'"${H}/childok"'$' "${LOG}"
has +a "${NOWRITE_DIR_SELF}" "${H}/child"
saw "child folder: explicit no-write added" $?
check "child folder: nothing else" test "$(grep -c $'\t'"${H}/child"'$' "${LOG}")" -eq 1
has -N - "${H}/source"
saw "source folder: stripped with -N" $?
for want in "+ai${NOWRITE_DIR}" "+ai${ALLOW_DIR}" "+a${NOWRITE_DIR_SELF}"; do
  n="$(line "${want%%user:*}" "user:${want#*user:}" "${H}/source")"
  check "source folder: ${want%%user:*} $(cut -c1-40 <<<"user:${want#*user:}")... after the strip" test "${n}" -gt "$(line -N - "${H}/source")"
done
has -N - "${H}/mixed"
saw_not "mixed folder: never -N (a third-party entry)" $?
check "mixed folder: agentro entries removed by index, highest first" \
  test "$(grep -F $'\t'"${H}/mixed" "${LOG}" | grep '^-a#' | cut -f2 | tr '\n' ' ')" = "#4 #3 #2 #1 "
has +ai "${ALLOW_DIR}" "${H}/mixed"
saw "mixed folder: read pair back" $?
has -N - "${H}/noncanon"
saw "non-canonical folder: stripped" $?
check "states: no errors" test ! -s "${ST}/last-errors"
check "states: log counts repairs" grep -q "folders-repaired=3" "${H}/Library/Logs/agent-ro-sweep.log"

echo "-- a file out of canonical order is repaired; the others are not"
make_home
rm -f "${H}/.netrc"
echo bad >"${H}/dir/bad.txt"
printf '%s\n' "${H}/dir/bad.txt" >"${NONCANON}"
acl "${H}/dir/bad.txt" "user:agentro inherited ${L_NF}" "user:agentro inherited ${L_AF}" "user:agentro inherited ${L_NF}" "user:agentro inherited ${L_AF}"
echo mix >"${H}/dir/mixed.txt"
printf '%s\n' "${H}/dir/mixed.txt" >>"${NONCANON}"
acl "${H}/dir/mixed.txt" "group:everyone deny delete" "user:agentro inherited ${L_NF}" "user:agentro inherited ${L_AF}" "user:agentro inherited ${L_NF}" "user:agentro inherited ${L_AF}"
run_sweep --full
rc=$?
check "file repair: exit 0" test "${rc}" -eq 0
has -N - "${H}/dir/bad.txt"
saw "file repair: -N" $?
check "file repair: no-write after the strip" test "$(line +a "${NOWRITE_FILE}" "${H}/dir/bad.txt")" -gt "$(line -N - "${H}/dir/bad.txt")"
check "file repair: read after the strip" test "$(line +a "${ALLOW_FILE}" "${H}/dir/bad.txt")" -gt "$(line -N - "${H}/dir/bad.txt")"
check "file repair: third-party file stripped by index only" \
  test "$(grep -F $'\t'"${H}/dir/mixed.txt" "${LOG}" | grep -c -e $'^-N\t' -e '^-a#')" -eq 4
has -N - "${H}/dir/mixed.txt"
saw_not "file repair: never -N with a third-party entry" $?
check "file repair: only the two bad files stripped" test "$(grep -c -e $'^-N\t' -e '^-a#' "${LOG}")" -eq 5
check "file repair: per-item ls only for those files" test "$(grep -c '^--$' "${LSLOG}")" -eq 3
check "file repair: no errors left" test ! -s "${ST}/last-errors"
check "file repair: counted" grep -q "items-repaired=2" "${H}/Library/Logs/agent-ro-sweep.log"

echo "-- a name with control bytes: chmod prints it escaped; the real file is repaired"
make_home
rm -f "${H}/.netrc"
CTL="${H}/dir/ic"$'\002\024'"on"$'\r'"x"$'\v'".heic"
echo c >"${CTL}"
printf '%s\n' "${CTL}" >"${NONCANON}"
acl "${CTL}" "user:agentro inherited ${L_NF}" "user:agentro inherited ${L_AF}" "user:agentro inherited ${L_NF}" "user:agentro inherited ${L_AF}"
run_sweep --full
rc=$?
check "control bytes: exit 0" test "${rc}" -eq 0
has -N - "${CTL}"
saw "control bytes: real path stripped" $?
has +a "${NOWRITE_FILE}" "${CTL}"
saw "control bytes: real path gets no-write" $?
check "control bytes: no errors" test ! -s "${ST}/last-errors"

echo "-- an escaped name that decodes to nothing real is logged, never acted on"
make_home
rm -f "${H}/.netrc"
GHOST="${H}/dir/ghost\\002name"
run_sweep STUB_GHOST="${GHOST}" --full
rc=$?
check "ghost: counted as a failure (non-zero exit)" test "${rc}" -ne 0
check "ghost: line logged" grep -qF "${GHOST}" "${ST}/last-errors"
check_not "ghost: no chmod for it" grep -q ghost "${LOG}"

echo "-- a credential file out of canonical order still gets its read deny"
make_home
rm -f "${H}/.netrc"
printf '%s\n' "${H}/.claude/.credentials.json" >"${NONCANON}"
acl "${H}/.claude/.credentials.json" "user:agentro inherited ${L_NF}" "user:agentro inherited ${L_AF}" "user:agentro inherited ${L_NF}" "user:agentro inherited ${L_AF}"
run_sweep --deny-only
rc=$?
check "credential repair: exit 0" test "${rc}" -eq 0
has -N - "${H}/.claude/.credentials.json"
saw "credential repair: stripped" $?
check "credential repair: deny after the strip" \
  test "$(line +a "${DENY_FILE}" "${H}/.claude/.credentials.json")" -gt "$(line -N - "${H}/.claude/.credentials.json")"
has +a "${NOWRITE_FILE}" "${H}/.claude/.credentials.json"
saw "credential repair: no-write entry put back" $?
check "credential repair: deny stamp moved" test -e "${ST}/deny-stamp"
check "credential repair: no errors" test ! -s "${ST}/last-errors"

echo "-- a credential repair that fails exits 1 and keeps the deny stamp back"
make_home
rm -f "${H}/.netrc"
printf '%s\n' "${H}/.claude/.credentials.json" >"${NONCANON}"
printf '%s\n' "${H}/.claude/.credentials.json" >"${WORK}/stripfail"
acl "${H}/.claude/.credentials.json" "user:agentro inherited ${L_NF}" "user:agentro inherited ${L_AF}" "user:agentro inherited ${L_NF}" "user:agentro inherited ${L_AF}"
run_sweep STUB_STRIP_FAIL="${WORK}/stripfail" --deny-only 2>/dev/null
rc=$?
check "credential repair fails: exit 1" test "${rc}" -eq 1
check_not "credential repair fails: no deny stamp" test -e "${ST}/deny-stamp"
check "credential repair fails: reported" grep -q "could not repair the ACL of ${H}/.claude/.credentials.json" "${ST}/last-errors"

echo "-- a second run within the week touches only what changed"
make_home
rm -f "${H}/.netrc"
run_sweep --full
mkdir -p "${ST}"
echo 1000 >"${ST}/last-full"
# Folders made after install hold the inherited pair and the explicit no-write.
for d in "${H}/dir" "${H}/.local" "${H}/.local/state" "${ST}"; do
  acl "${d}" "user:agentro ${L_NND}" "user:agentro inherited ${L_ND}" "user:agentro inherited ${L_AD}"
done
echo n >"${H}/dir/new.txt"
echo k2 >"${H}/.ssh/new_key"
run_sweep
has +a "${ALLOW_FILE}" "${H}/dir/new.txt"
saw "new file gets read" $?
has +a "${NOWRITE_FILE}" "${H}/dir/new.txt"
saw "new file gets explicit no-write" $?
# Not a.txt: it is the .npmrc deny target, so the deny pass changes its ctime after the allow stamp.
touched "${H}/dir/b.txt"
saw_not "unchanged file left alone" $?
touched "${H}/dir"
saw_not "changed folder already right: left alone" $?
has +a "${DENY_FILE}" "${H}/.ssh/new_key"
saw "new file in a deny folder denied" $?
touched "${H}/.ssh/id_ed25519"
saw_not "unchanged deny file left alone" $?

echo "-- a folder moved in (no agentro entry): its old files are covered in the same run"
mkdir -p "${WORK}/outside/movein/sub"
echo old >"${WORK}/outside/movein/old.txt"
echo old >"${WORK}/outside/movein/sub/deep.txt"
"${TOUCH_BIN:-touch}" "${ST}/allow-stamp"
echo 1000 >"${ST}/last-full"
mv "${WORK}/outside/movein" "${H}/dir/movein"
run_sweep
has +ai "${ALLOW_DIR}" "${H}/dir/movein"
saw "moved-in folder: read pair as inherited" $?
has +a "${ALLOW_FILE}" "${H}/dir/movein/old.txt"
saw "moved-in folder: old file covered" $?
has +a "${NOWRITE_FILE}" "${H}/dir/movein/sub/deep.txt"
saw "moved-in folder: nested old file covered" $?
touched "${H}/dir/b.txt"
saw_not "moved-in folder: siblings still left alone" $?

echo "-- R8: the errors of a whole walk survive the next run"
make_home
sw CHMOD_BIN="${WORK}/bin/chmod-fail" --full >/dev/null 2>&1
check "whole walk: last-full-errors written" test -s "${ST}/last-full-errors"
cp "${ST}/last-full-errors" "${WORK}/lfe"
rm -f "${H}/.netrc"
run_sweep
check "next run: last-errors empty" test ! -s "${ST}/last-errors"
check "next run: last-full-errors kept" cmp -s "${ST}/last-full-errors" "${WORK}/lfe"

echo "-- a folder name with a newline is skipped and counted, never acted on"
make_home
rm -f "${H}/.netrc"
mkdir -p "${H}/nl"$'\n'"x"
run_sweep --full
rc=$?
check "newline: exit 4 (allow gap)" test "${rc}" -eq 4
check "newline: reported" grep -q "newline" "${ST}/last-errors"
touched "${H}/nl"
saw_not "newline: no chmod on the cut-off path" $?

echo "-- a failed deny is retried: the deny stamp does not move"
rm -f "${ST}/deny-stamp"
sw CHMOD_BIN="${WORK}/bin/chmod-fail" --deny-only 2>/dev/null
check_not "no deny stamp after a failure" test -e "${ST}/deny-stamp"

echo "-- deny only"
make_home
run_sweep --deny-only
check_not "no allow entries" grep -q allow "${LOG}"
has +a "${DENY_FILE}" "${H}/.ssh/id_ed25519"
saw "deny on ssh key" $?

echo "-- auto: recent full sweep means deny pass only"
make_home
mkdir -p "${ST}"
date +%s >"${ST}/last-full"
run_sweep
check_not "no allow entries" grep -q allow "${LOG}"
has +a "${DENY_DIR}" "${H}/.ssh"
saw "deny entries" $?

echo "-- auto: old or broken stamp means a full sweep"
make_home
mkdir -p "${ST}"
echo 1000 >"${ST}/last-full"
run_sweep
has +a "${ALLOW_FILE}" "${H}/a.txt"
saw "allow entries after old stamp" $?
make_home
mkdir -p "${ST}"
echo garbage >"${ST}/last-full"
run_sweep
has +a "${ALLOW_FILE}" "${H}/a.txt"
saw "allow entries after broken stamp" $?

echo "-- a failing chmod is logged, and the stamp is still written"
make_home
sw CHMOD_BIN="${WORK}/bin/chmod-fail" --full 2>/dev/null
rc=$?
check "exit 1" test "${rc}" -eq 1
check "errors counted" grep -q "rc=1 errors=[1-9]" "${H}/Library/Logs/agent-ro-sweep.log"
check "stamp still written" test -s "${ST}/last-full"

echo "-- a locked folder in the allow pass exits 4, denies still applied"
make_home
rm -f "${H}/.netrc" # its outside-home link fails the deny pass (exit 1)
run_sweep --full
check "no gaps: exit 0" test "$?" -eq 0
make_home
rm -f "${H}/.netrc"
mkdir -p "${H}/locked"
: >"${H}/locked/mail"
: >"${LOG}"
sw CHMOD_BIN="${WORK}/bin/chmod-locked" --full
rc=$?
check "locked folder: exit 4" test "${rc}" -eq 4
check "locked folder: error logged" grep -q "locked" "${ST}/last-errors"
check "locked folder: deny ACL applied" grep -q $'^+a\t'"${DENY_FILE}"$'\t'"${H}/.ssh/" "${LOG}"

echo "-- one sweep at a time: lockf"
make_home
rm -f "${H}/.netrc"
: >"${WORK}/lockf.log"
run_sweep --full
rc=$?
check "lock: normal run exits 0" test "${rc}" -eq 0
check "lock: lockf called once, -k -s -t 0 on the state-dir lock" \
  test "$(cut -d' ' -f1-5 "${WORK}/lockf.log")" = "-k -s -t 0 ${ST}/lock"
check "lock: the work runs once" test "$(grep -c $'^+a\t'"${NOWRITE_FILE}"$'\t'"${H}/a.txt"'$' "${LOG}")" -eq 1
check "lock: one log line per run" test "$(grep -c 'mode=full' "${H}/Library/Logs/agent-ro-sweep.log")" -eq 1
echo keep >"${ST}/last-errors"
run_sweep STUB_LOCKF_BUSY=1
rc=$?
check "busy: auto run exits 0" test "${rc}" -eq 0
check_not "busy: no chmod" test -s "${LOG}"
check "busy: last-errors not emptied" grep -qx keep "${ST}/last-errors"
check "busy: skip logged" grep -q "mode=auto skipped: another sweep is running" "${H}/Library/Logs/agent-ro-sweep.log"
run_sweep STUB_LOCKF_BUSY=1 --full 2>/dev/null
rc=$?
check "busy: --full exits 3" test "${rc}" -eq 3
check_not "busy: --full no chmod" test -s "${LOG}"

echo "-- refuses the wrong user and unknown options"
make_home
cat >"${WORK}/bin/id-other" <<'STUB'
#!/usr/bin/env bash
echo someoneelse
STUB
chmod +x "${WORK}/bin/id-other"
: >"${LOG}"
sw ID_BIN="${WORK}/bin/id-other" --full 2>/dev/null
rc=$?
check "wrong user exits 1" test "${rc}" -eq 1
check_not "wrong user changes nothing" test -s "${LOG}"
run_sweep --bogus 2>/dev/null
rc=$?
check "unknown option exits 2" test "${rc}" -eq 2

exit "${fail}"
