#!/bin/bash
# REAL ACLs and a new user (acltest): run ONLY in a disposable macOS VM. Needs ACL_INTEGRATION_DISPOSABLE=1 and sudo.
umask 022
unset CDPATH

if [ "${ACL_INTEGRATION_DISPOSABLE:-}" != 1 ]; then
  echo "acl-integration: refusing to run: set ACL_INTEGRATION_DISPOSABLE=1, and only in a disposable VM" >&2
  exit 2
fi

CHMOD=/bin/chmod
CHFLAGS=/usr/bin/chflags
LS=/bin/ls
FIND=/usr/bin/find
STAT=/usr/bin/stat
SUDO=/usr/bin/sudo
DSCL=/usr/bin/dscl

here="${BASH_SOURCE[0]%/*}"
[ "${here}" != "${BASH_SOURCE[0]}" ] || here="."
SRC=$(cd "${here}/.." && pwd) || exit 1

echo "=== ENV"
/usr/bin/sw_vers
/usr/bin/id
echo "bash ${BASH_VERSION}"
"${SUDO}" -n /usr/bin/true || {
  echo "acl-integration: needs passwordless sudo" >&2
  exit 2
}

# The temp tree lives under /Users/Shared so the test user can traverse it.
T=$(/usr/bin/mktemp -d /Users/Shared/acl-int.XXXXXX) || exit 1
case "${T}" in
  /Users/Shared/acl-int.?*) ;;
  *)
    echo "acl-integration: unexpected temp dir ${T}" >&2
    exit 1
    ;;
esac
echo "temp tree: ${T}"

# guard PATH: refuse any path outside the temp dir.
guard() {
  case "$1" in
    "${T}" | "${T}"/*) ;;
    *)
      echo "GUARD: refusing path outside ${T}: $1" >&2
      exit 99
      ;;
  esac
}

# run CMD...: echo the command, its output and rc; sets LAST_RC and LAST_OUT.
run() {
  printf '+'
  printf ' %q' "$@"
  printf '\n'
  LAST_OUT=$("$@" 2>&1)
  LAST_RC=$?
  if [ -n "${LAST_OUT}" ]; then printf '%s\n' "${LAST_OUT}"; fi
  echo "  rc=${LAST_RC}"
}

# ch ARGS... PATH: chmod; the last argument and every absolute-path argument must be in the temp dir.
ch() {
  local a
  for a in "$@"; do
    case "${a}" in /*) guard "${a}" ;; *) ;; esac
  done
  guard "${a}"
  run "${CHMOD}" "$@"
}
# chq: ch without the echo, for fixture building.
chq() {
  local a
  for a in "$@"; do
    case "${a}" in /*) guard "${a}" ;; *) ;; esac
  done
  guard "${a}"
  "${CHMOD}" "$@" || echo "  FIXTURE chmod failed: $*"
}
mkd() {
  guard "$1"
  /bin/mkdir "$1" || echo "  FIXTURE mkdir failed: $1"
}
mkf() {
  guard "$1"
  printf '%s\n' "${2:-data}" >"$1" || echo "  FIXTURE write failed: $1"
}
show() {
  local p
  for p in "$@"; do
    guard "${p}"
    "${LS}" -led "${p}"
  done
}

# canon PATH: yes if entries follow local deny, local allow, inherited deny, inherited allow.
canon() {
  "${LS}" -led "$1" | awk '
    NR > 1 && $1 ~ /^[0-9]+:$/ {
      inh = 0; act = ""
      for (i = 2; i <= NF; i++) {
        if ($i == "inherited") inh = 1
        if ($i == "allow" || $i == "deny") { act = $i; break }
      }
      c = (inh ? 2 : 0) + (act == "allow" ? 1 : 0)
      if (c < prev) bad = 1
      prev = c
    }
    END { print (bad ? "no" : "yes") }'
}
# nprin PATH: number of the test principal's entries.
nprin() {
  "${LS}" -led "$1" | awk -v w="user:${P}" 'NR > 1 && $1 ~ /^[0-9]+:$/ && $2 == w { n++ } END { print n + 0 }'
}
# has_entry PATH REGEX: an ACL line matches the extended regex.
has_entry() {
  "${LS}" -led "$1" | awk 'NR > 1' | grep -Eq "$2"
}
aclonly() {
  "${LS}" -led "$1" | awk 'NR > 1'
}

NPASS=0
NFAIL=0
FAILS=()
pass() {
  NPASS=$((NPASS + 1))
  echo "PASS: $1"
}
# fail NAME [PATH...]: count, and show the ACL of each PATH.
fail() {
  local n="$1" p
  shift
  NFAIL=$((NFAIL + 1))
  FAILS+=("${n}")
  echo "FAIL: ${n}"
  for p in "$@"; do "${LS}" -led "${p}" 2>&1 | sed 's/^/      /'; done
}
# expect NAME COND-CMD... : PASS if the command succeeds.
expect() {
  local n="$1"
  shift
  if "$@"; then pass "${n}"; else fail "${n}"; fi
}

# ---------- principal ----------
P=acltest
if ! /usr/bin/id "${P}" >/dev/null 2>&1; then
  uid=7001
  uids=$("${DSCL}" . -list /Users UniqueID)
  while awk -v u="${uid}" '$2 == u { f = 1 } END { exit !f }' <<<"${uids}"; do uid=$((uid + 1)); done
  echo "creating ${P} uid=${uid} with dscl"
  "${SUDO}" -n "${DSCL}" . -create "/Users/${P}"
  "${SUDO}" -n "${DSCL}" . -create "/Users/${P}" UserShell /usr/bin/false
  "${SUDO}" -n "${DSCL}" . -create "/Users/${P}" RealName "ACL test"
  "${SUDO}" -n "${DSCL}" . -create "/Users/${P}" UniqueID "${uid}"
  "${SUDO}" -n "${DSCL}" . -create "/Users/${P}" PrimaryGroupID 20
  "${SUDO}" -n "${DSCL}" . -create "/Users/${P}" NFSHomeDirectory /var/empty
  "${SUDO}" -n /usr/bin/dscacheutil -flushcache
  i=0
  while [ "${i}" -lt 10 ] && ! /usr/bin/id "${P}" >/dev/null 2>&1; do
    sleep 1
    i=$((i + 1))
  done
fi
if ! /usr/bin/id "${P}" >/dev/null 2>&1 || ! "${SUDO}" -n -u "${P}" /usr/bin/true; then
  echo "acl-integration: test user ${P} unusable" >&2
  exit 2
fi
/usr/bin/id "${P}"

# Access checks as the test user. Each returns 0 when the access WORKED.
as_t() { "${SUDO}" -n -u "${P}" "$@" >/dev/null 2>&1; }
can_read() { as_t /bin/cat "$1"; }
can_list() { as_t /bin/ls "$1"; }
can_write() { printf x | "${SUDO}" -n -u "${P}" /usr/bin/tee -a "$1" >/dev/null 2>&1; }
can_create() {
  local r=1
  if as_t /usr/bin/touch "$1/made-by-test-user"; then r=0; fi
  rm -f "$1/made-by-test-user"
  return "${r}"
}
# access NAME want(ok|denied) CHECK PATH
access() {
  local n="$1" want="$2" fn="$3" p="$4" got=denied
  guard "${p}"
  case "${fn}" in
    can_read) if can_read "${p}"; then got=ok; fi ;;
    can_list) if can_list "${p}"; then got=ok; fi ;;
    can_write) if can_write "${p}"; then got=ok; fi ;;
    can_create) if can_create "${p}"; then got=ok; fi ;;
    *)
      echo "acl-integration: unknown check ${fn}" >&2
      exit 1
      ;;
  esac
  if [ "${got}" = "${want}" ]; then pass "${n}: ${got}"; else fail "${n}: ${got}, want ${want}" "${p}"; fi
}

# ---------- sweep install copy, config rewritten for the fake home ----------
"${CHMOD}" 755 "${T}"
"${CHMOD}" -N "${T}"
HH="${T}/home"
LIB="${T}/libexec"
STATE="${T}/state"
SLOG="${T}/log/agent-ro-sweep.log"
mkdir -p "${LIB}" "${T}/outside" "${T}/q"
cp "${SRC}/sweep.sh" "${LIB}/sweep.sh"
ME=$(/usr/bin/id -un)
sed -e "s|^export AGENT_RO_USER=.*|export AGENT_RO_USER=\"${P}\"|" \
  -e "s|^export AGENT_RO_OWNER=.*|export AGENT_RO_OWNER=\"${ME}\"|" \
  -e "s|^export AGENT_RO_OWNER_HOME=.*|export AGENT_RO_OWNER_HOME=\"${HH}\"|" \
  -e "s|^export AGENT_RO_STATE_DIR=.*|export AGENT_RO_STATE_DIR=\"${STATE}\"|" \
  -e "s|^export AGENT_RO_LOG=.*|export AGENT_RO_LOG=\"${SLOG}\"|" \
  -e "s|user:agentro |user:${P} |g" \
  "${SRC}/config.sh" >"${LIB}/config.sh"
for want in "AGENT_RO_USER=\"${P}\"" "AGENT_RO_OWNER=\"${ME}\"" "AGENT_RO_OWNER_HOME=\"${HH}\"" \
  "AGENT_RO_STATE_DIR=\"${STATE}\"" "AGENT_RO_LOG=\"${SLOG}\""; do
  grep -q "^export ${want}$" "${LIB}/config.sh" || {
    echo "acl-integration: config rewrite missed ${want}" >&2
    exit 1
  }
done
if grep -q 'user:agentro' "${LIB}/config.sh"; then
  echo "acl-integration: config rewrite left user:agentro" >&2
  exit 1
fi
# shellcheck source=SCRIPTDIR/../config.sh
. "${LIB}/config.sh" || exit 1
AD="${AGENT_RO_ALLOW_DIR}"
ND="${AGENT_RO_NOWRITE_DIR}"
NND="${AGENT_RO_NOWRITE_DIR_SELF}"
AF="${AGENT_RO_ALLOW_FILE}"
NF="${AGENT_RO_NOWRITE_FILE}"
DD="${AGENT_RO_DENY_DIR}"
DF="${AGENT_RO_DENY_FILE}"
printf 'AD=%s\nND=%s\nNND=%s\nAF=%s\nNF=%s\nDD=%s\nDF=%s\n' "${AD}" "${ND}" "${NND}" "${AF}" "${NF}" "${DD}" "${DF}"
TP="group:everyone deny delete"

# sweep ARGS...: run the real sweep as the owner; prints rc, its log line and its errors.
sweep() {
  echo "+ /bin/bash ${LIB}/sweep.sh $*"
  /bin/bash "${LIB}/sweep.sh" "$@"
  SRC_RC=$?
  echo "  rc=${SRC_RC}"
  echo "  log: $(tail -1 "${SLOG}" 2>/dev/null)"
  if [ -s "${STATE}/last-errors" ]; then
    echo "  last-errors (first 20 lines):"
    head -20 "${STATE}/last-errors" | sed 's/^/    /'
  fi
}

# ======================================================================
echo
echo "=== Q1: ls -ledf keeps the operand order, and each long line ends with ' PATH'"
Q="${T}/q/q1"
mkd "${Q}"
mkf "${Q}/zz"
mkf "${Q}/aa"
mkf "${Q}/m m'q"
out=$("${LS}" -ledf "${Q}/zz" "${Q}/aa" "${Q}/m m'q")
printf '%s\n' "${out}"
got=""
while IFS= read -r l; do
  for p in "${Q}/zz" "${Q}/aa" "${Q}/m m'q"; do
    case "${l}" in
      *" ${p}") got="${got}${p##*/}|" ;;
      *) ;;
    esac
  done
done <<<"${out}"
if [ "${got}" = "zz|aa|m m'q|" ]; then pass "Q1 operand order kept (${got})"; else fail "Q1 operand order: ${got}"; fi

echo
echo "=== Q2: chmod -N on non-canonical items (file and folder)"
Q="${T}/q/q2"
mkd "${Q}"
chq +a "${AD}" "${Q}"
chq +a "${ND}" "${Q}"
mkd "${Q}/c"
chq +a "${AD}" "${Q}/c"
chq +a "${ND}" "${Q}/c"
mkf "${Q}/c/f"
mkd "${Q}/c/d"
show "${Q}/c/f" "${Q}/c/d"
ch -N "${Q}/c/f"
r1=${LAST_RC}
ch -N "${Q}/c/d"
r2=${LAST_RC}
show "${Q}/c/f" "${Q}/c/d"
if [ "${r1}${r2}" = 00 ] && [ "$(nprin "${Q}/c/f")$(nprin "${Q}/c/d")" = 00 ]; then pass "Q2 -N strips non-canonical file and folder"; else fail "Q2 -N" "${Q}/c/f" "${Q}/c/d"; fi

echo
echo "=== Q3: strip by index on a non-canonical file with a third-party entry, then +a"
mkf "${Q}/c/g"
ch +a# 0 "${TP}" "${Q}/c/g"
show "${Q}/c/g"
idx=$("${LS}" -led "${Q}/c/g" | awk -v w="user:${P}" '$1 ~ /^[0-9]+:$/ && $2 == w { sub(":", "", $1); print $1 }' | sort -rn | tr '\n' ' ')
echo "indexes, highest first: ${idx}"
read -r -a idxs <<<"${idx}"
for i in "${idxs[@]}"; do ch -a# "${i}" "${Q}/c/g"; done
ch +a "${NF}" "${Q}/c/g"
ch +a "${AF}" "${Q}/c/g"
show "${Q}/c/g"
if [ "$(canon "${Q}/c/g")" = yes ] && has_entry "${Q}/c/g" "group:everyone deny delete" && [ "$(nprin "${Q}/c/g")" = 2 ]; then
  pass "Q3 index strip keeps the third-party entry; result canonical"
else fail "Q3 index strip" "${Q}/c/g"; fi

echo
echo "=== Q4: bare moved-in folder: +a NND, +ai ND, +ai AD (with a third-party entry); children; repeat"
Q="${T}/q/q4"
mkd "${Q}"
mkd "${T}/outside/q4b"
/bin/mv "${T}/outside/q4b" "${Q}/b"
chq +a "${TP}" "${Q}/b"
ch +a "${NND}" "${Q}/b"
ch +ai "${ND}" "${Q}/b"
ch +ai "${AD}" "${Q}/b"
show "${Q}/b"
before=$(aclonly "${Q}/b")
ch +a "${NND}" "${Q}/b"
ch +ai "${ND}" "${Q}/b"
ch +ai "${AD}" "${Q}/b"
after=$(aclonly "${Q}/b")
mkd "${Q}/b/kid"
mkf "${Q}/b/kidf"
show "${Q}/b/kid" "${Q}/b/kidf"
if [ "$(canon "${Q}/b")" = yes ] && [ "$(nprin "${Q}/b")" = 3 ]; then pass "Q4 layout canonical, 3 entries"; else fail "Q4 layout" "${Q}/b"; fi
if [ "${before}" = "${after}" ]; then pass "Q4 repeat changes nothing"; else fail "Q4 repeat changed the ACL" "${Q}/b"; fi
if [ "$(canon "${Q}/b/kid")$(nprin "${Q}/b/kid")$(canon "${Q}/b/kidf")$(nprin "${Q}/b/kidf")" = yes2yes2 ]; then
  pass "Q4 children get exactly the inherited pair"
else fail "Q4 children" "${Q}/b/kid" "${Q}/b/kidf"; fi

echo
echo "=== Q5: +a# 0 read deny on a file whose third-party entries are out of order"
Q="${T}/q/q5"
mkd "${Q}"
mkf "${Q}/n" secret
chq +a# 0 "group:staff allow read" "${Q}/n"
chq +a# 1 "${TP}" "${Q}/n"
show "${Q}/n"
echo "canonical: $(canon "${Q}/n") (want no)"
ch +a "${DF}" "${Q}/n"
echo "  plain +a rc=${LAST_RC} (expect 1)"
ch +a# 0 "${DF}" "${Q}/n"
show "${Q}/n"
access "Q5 read after +a# 0 deny" denied can_read "${Q}/n"
ch +a# 0 "${DF}" "${Q}/n"
show "${Q}/n"
echo "Q5 INFO: test-user entries after a second +a# 0: $(nprin "${Q}/n") (1 = deduped, 2 = duplicate)"

echo
echo "=== Q6: stacked inherited read deny, 3 levels, after two deny passes"
Q="${T}/q/q6"
mkd "${Q}"
chq +a "${ND}" "${Q}"
chq +a "${AD}" "${Q}"
mkd "${Q}/cred"
chq +a "${DD}" "${Q}/cred"
mkd "${Q}/cred/l1"
dpass() { "${FIND}" "${Q}/cred" \( -type d -exec "${CHMOD}" +a "${DD}" {} + -o -type f -exec "${CHMOD}" +a "${DF}" {} + \); }
dpass
mkd "${Q}/cred/l1/l2"
dpass
mkd "${Q}/cred/l1/l2/l3"
mkf "${Q}/cred/l1/l2/l3/f" secret
show "${Q}/cred" "${Q}/cred/l1" "${Q}/cred/l1/l2" "${Q}/cred/l1/l2/l3" "${Q}/cred/l1/l2/l3/f"
ok=1
for p in "${Q}/cred" "${Q}/cred/l1" "${Q}/cred/l1/l2" "${Q}/cred/l1/l2/l3" "${Q}/cred/l1/l2/l3/f"; do
  [ "$(canon "${p}")" = yes ] || ok=0
done
if [ "${ok}" = 1 ]; then pass "Q6 every level canonical"; else fail "Q6 a level is not canonical"; fi
access "Q6 read 3 levels down" denied can_read "${Q}/cred/l1/l2/l3/f"

echo
echo "=== Q7: +a NND on an install-era folder (explicit inheritable pair): merge or add; children"
Q="${T}/q/q7"
mkd "${Q}"
chq +a "${AD}" "${Q}"
chq +a "${ND}" "${Q}"
ch +a "${NND}" "${Q}"
b=$(aclonly "${Q}")
ch +a "${NND}" "${Q}"
mkd "${Q}/kid"
show "${Q}" "${Q}/kid"
echo "Q7 INFO: entries $(nprin "${Q}"), repeat same: $([ "${b}" = "$(aclonly "${Q}")" ] && echo yes || echo no), kid entries $(nprin "${Q}/kid") canonical $(canon "${Q}/kid")"

echo
echo "=== Q8: does mv of a folder change its ctime past a stamp (find -cnewer)?"
mkd "${T}/outside/q8"
/usr/bin/touch "${T}/q/q8-stamp"
sleep 1
/bin/mv "${T}/outside/q8" "${T}/q/q8"
if [ -n "$("${FIND}" "${T}/q/q8" -prune -cnewer "${T}/q/q8-stamp")" ]; then pass "Q8 moved folder is newer than the stamp"; else fail "Q8 moved folder not newer than the stamp"; fi

echo
echo "=== Q9: how chmod and a piped ls -led print names with control bytes, a backslash, space, quote, non-ASCII"
# The sweep takes chmod's name as is if it exists, else decodes it with unvis; it must match the real name.
Q="${T}/q/q9"
mkd "${Q}"
chq +a "${AD}" "${Q}"
chq +a "${ND}" "${Q}"
mkd "${Q}/src"
chq +a "${AD}" "${Q}/src"
chq +a "${ND}" "${Q}/src"
for n in "c"$'\002'"x" "c"$'\024'"x" "c"$'\r'"x" "c"$'\v'"x" "c"$'\t'"x" 'c\x' "c sp" "c'q" "cƬx"; do
  f="${Q}/src/${n}"
  mkf "${f}"
  err=$("${CHMOD}" +a "${NF}" "${f}" 2>&1)
  echo "name bytes: $(printf '%s' "${n}" | od -An -c | tr -s ' ')"
  echo "  chmod said (cat -v): $(printf '%s' "${err}" | cat -v)"
  got="${err#"chmod: The specified file '"}"
  got="${got%"' does not have an ACL in canonical order"*}"
  if [ ! -e "${got}" ]; then got=$(printf '%s' "${got}" | /usr/bin/unvis && printf x) && got="${got%x}"; fi
  if [ "${got}" = "${f}" ]; then pass "Q9 chmod name resolves to the real name: $(printf '%s' "${n}" | cat -v)"; else
    fail "Q9 chmod name does not resolve: $(printf '%s' "${n}" | cat -v) -> $(printf '%s' "${got}" | cat -v)"
  fi
  h=$("${LS}" -led "${f}" | head -1)
  echo "  ls -led piped (cat -v): $(printf '%s' "${h}" | cat -v)"
  case "${h}" in
    *" ${f}") pass "Q9 piped ls prints the raw name: $(printf '%s' "${n}" | cat -v)" ;;
    *) fail "Q9 piped ls does not end with the raw name: $(printf '%s' "${n}" | cat -v)" ;;
  esac
done

# ======================================================================
echo
echo "=== BUILD: a fake home with every shape (old sweep emulated with the old ACE forms)"
mkd "${HH}"
# old_allow ROOT [STAMP]: the pre-fix allow pass (+a inheritable dir pair on every folder).
old_allow() {
  local -a a=("$1" -xdev ! -type l)
  if [ -n "${2:-}" ]; then a+=(-cnewer "$2"); fi
  a+=("(" -type d -exec "${CHMOD}" +a "${AD}" {} + -exec "${CHMOD}" +a "${ND}" {} +
    -o -type f -exec "${CHMOD}" +a "${AF}" {} + -exec "${CHMOD}" +a "${NF}" {} + ")")
  guard "$1"
  "${FIND}" "${a[@]}" 2>&1 | sed 's/^/  old sweep: /'
}
# t0: install era
mkd "${HH}/install"
mkf "${HH}/install/f1"
mkd "${HH}/install/s1"
mkf "${HH}/install/s1/f2"
mkd "${HH}/tpdir"
chq +a "${TP}" "${HH}/tpdir"
mkd "${HH}/priv"
chq 700 "${HH}/priv"
mkf "${HH}/priv/secret" private
chq 600 "${HH}/priv/secret"
echo "+ old install: whole walk"
old_allow "${HH}"
# t1: after install: items inherit the pair from the home
mkd "${HH}/post"
mkd "${HH}/.config"
mkd "${HH}/.claude"
mkd "${HH}/.ssh"
mkf "${HH}/.ssh/id_ed25519" key
mkf "${HH}/ew.txt"
chq +a "group:everyone allow write,append" "${HH}/ew.txt"
mkd "${HH}/ewdir"
chq +a "group:everyone allow add_file,add_subdirectory" "${HH}/ewdir"
mkf "${HH}/p666"
chq 666 "${HH}/p666"
mkd "${HH}/d777"
chq 777 "${HH}/d777"
mkd "${HH}/dotfiles"
mkf "${HH}/dotfiles/npmrc" token
ln -s "${HH}/dotfiles/npmrc" "${HH}/.npmrc"
mkd "${HH}/dir with space"
mkf "${HH}/dir with space/file with 'quote'.txt"
# t2: the old sweep touches changed folders: they become sources. Old deny pass on .ssh.
echo "+ old incremental pass on changed folders"
for d in post .config .claude; do
  chq +a "${AD}" "${HH}/${d}"
  chq +a "${ND}" "${HH}/${d}"
done
chq +a "${DD}" "${HH}/.ssh"
chq +a "${DF}" "${HH}/.ssh/id_ed25519"
# t3: new items in sources: non-canonical, 2 levels; credentials among them
mkf "${HH}/post/pf"
mkd "${HH}/post/pd"
mkf "${HH}/post/pd/pdf"
mkd "${HH}/post/pd/pdd"
mkf "${HH}/post/pd/pdd/x"
# Names with control bytes and a backslash: chmod prints them escaped (dev-env, chronod icons on MIMOLETTE).
mkf "${HH}/post/ic"$'\002\024'"on.heic"
mkf "${HH}/post/cr"$'\r'"x"
mkf "${HH}/post/back\\slash"
mkf "${HH}/post/tpbad"
chq +a# 0 "${TP}" "${HH}/post/tpbad"
mkd "${HH}/.config/bash"
mkf "${HH}/.config/bash/secrets.sh" secret
mkd "${HH}/.config/gh"
mkf "${HH}/.config/gh/hosts.yml" token
mkf "${HH}/.claude/.credentials.json" token
mkf "${HH}/.claude/settings.json"
# t4: a bare folder moved in, with old contents
mkd "${T}/outside/mv"
mkf "${T}/outside/mv/a.txt"
mkd "${T}/outside/mv/sub"
mkf "${T}/outside/mv/sub/b.txt"
/bin/mv "${T}/outside/mv" "${HH}/moved"

echo "--- fixture ACLs before the sweep"
"${FIND}" "${HH}" -exec "${LS}" -led {} + 2>&1
nbad=0
while IFS= read -r p; do [ "$(canon "${p}")" = yes ] || nbad=$((nbad + 1)); done < <("${FIND}" "${HH}" ! -type l)
if [ "${nbad}" -gt 0 ]; then pass "fixture reproduces the defect: ${nbad} non-canonical items"; else fail "fixture has no non-canonical item"; fi
pre_fail=1
if ! can_read "${HH}/.claude/.credentials.json"; then pre_fail=0; fi
echo "INFO before the sweep: credential in a source readable by the test user: $([ "${pre_fail}" = 1 ] && echo yes || echo no)"

# ======================================================================
echo
echo "=== SWEEP --full on the damaged home"
t0=${SECONDS}
sweep --full
echo "  seconds: $((SECONDS - t0))"
expect "full sweep exits 0" test "${SRC_RC}" -eq 0
expect "full sweep: errors=0 in the log" grep -q "errors=0 " <(tail -1 "${SLOG}")
expect "full sweep: last-errors empty" test ! -s "${STATE}/last-errors"

# is_deny_path PATH: under a credential path (as listed, or the in-home target of a listed symlink).
DENYROOTS=()
for rel in "${AGENT_RO_DENY[@]}"; do
  p="${HH}/${rel}"
  if [ -L "${p}" ]; then p=$(/bin/realpath "${p}"); fi
  DENYROOTS+=("${p}")
done
is_deny_path() {
  local r
  for r in "${DENYROOTS[@]}"; do
    case "$1" in "${r}" | "${r}"/*) return 0 ;; *) ;; esac
  done
  return 1
}

# check_tree LABEL: canonical everywhere; explicit no-write on swept items; explicit read deny on credential items.
check_tree() {
  local label="$1" p nc=0 nw=0 nd=0 re
  while IFS= read -r p; do
    if [ "$(canon "${p}")" != yes ]; then
      fail "${label}: non-canonical ${p}" "${p}"
      nc=$((nc + 1))
    fi
    if is_deny_path "${p}"; then
      if [ -d "${p}" ]; then re="^ *[0-9]+: user:${P} deny list,"; else re="^ *[0-9]+: user:${P} deny read,"; fi
      if ! has_entry "${p}" "${re}"; then
        fail "${label}: credential item without an explicit read deny: ${p}" "${p}"
        nd=$((nd + 1))
      fi
    else
      if [ -d "${p}" ]; then re="^ *[0-9]+: user:${P} deny add_file,"; else re="^ *[0-9]+: user:${P} deny write,"; fi
      if ! has_entry "${p}" "${re}"; then
        fail "${label}: no explicit no-write: ${p}" "${p}"
        nw=$((nw + 1))
      fi
    fi
  done < <("${FIND}" "${HH}" ! -type l)
  if [ "${nc}" = 0 ]; then pass "${label}: no non-canonical item"; fi
  if [ "${nw}" = 0 ]; then pass "${label}: every swept item has an explicit no-write deny (R1)"; fi
  if [ "${nd}" = 0 ]; then pass "${label}: every credential item has an explicit read deny (R2)"; fi
}
check_tree "after --full"

echo "--- access as ${P}"
access "read install-era file" ok can_read "${HH}/install/s1/f2"
access "read repaired file in a source" ok can_read "${HH}/post/pf"
access "read 2 levels down a source" ok can_read "${HH}/post/pd/pdd/x"
access "list repaired folder" ok can_list "${HH}/post/pd"
access "read mode 600 in a 700 folder" ok can_read "${HH}/priv/secret"
access "read old file in a moved-in folder" ok can_read "${HH}/moved/sub/b.txt"
access "read a name with spaces and a quote" ok can_read "${HH}/dir with space/file with 'quote'.txt"
access "read third-party file" ok can_read "${HH}/post/tpbad"
access "write file with everyone allow write" denied can_write "${HH}/ew.txt"
access "create in folder with everyone allow add_file" denied can_create "${HH}/ewdir"
access "write mode 666 file" denied can_write "${HH}/p666"
access "create in mode 777 folder" denied can_create "${HH}/d777"
access "write an ordinary file" denied can_write "${HH}/install/f1"
access "create in the home" denied can_create "${HH}"
access "read ssh key" denied can_read "${HH}/.ssh/id_ed25519"
access "list .ssh" denied can_list "${HH}/.ssh"
access "read credential file in a source (was non-canonical)" denied can_read "${HH}/.claude/.credentials.json"
access "read credential file in a non-canonical folder" denied can_read "${HH}/.config/bash/secrets.sh"
access "read file in a credential folder born in a source" denied can_read "${HH}/.config/gh/hosts.yml"
access "list credential folder born in a source" denied can_list "${HH}/.config/gh"
access "read symlinked credential (target in home)" denied can_read "${HH}/.npmrc"

echo "--- third-party entries kept"
for p in "${HH}/tpdir" "${HH}/post/tpbad"; do
  if has_entry "${p}" "group:everyone deny delete"; then pass "third-party deny kept: ${p}"; else fail "third-party deny lost: ${p}" "${p}"; fi
done
if has_entry "${HH}/ew.txt" "group:everyone allow write"; then pass "third-party allow kept: ew.txt"; else fail "third-party allow lost: ew.txt" "${HH}/ew.txt"; fi
if has_entry "${HH}/ewdir" "group:everyone allow add_file"; then pass "third-party allow kept: ewdir"; else fail "third-party allow lost: ewdir" "${HH}/ewdir"; fi

echo "--- new children in each folder shape"
NEWS=()
for d in "${HH}" "${HH}/install" "${HH}/install/s1" "${HH}/post" "${HH}/post/pd" "${HH}/post/pd/pdd" "${HH}/moved" \
  "${HH}/moved/sub" "${HH}/.config" "${HH}/.config/bash" "${HH}/tpdir" "${HH}/ewdir" "${HH}/d777" "${HH}/dir with space"; do
  mkd "${d}/newd"
  mkf "${d}/newf" fresh
  NEWS+=("${d}/newd" "${d}/newf")
done
for p in "${NEWS[@]}"; do
  if [ "$(canon "${p}")" = yes ] && [ "$(nprin "${p}")" = 2 ]; then pass "new child canonical, 2 entries: ${p}"; else fail "new child: ${p}" "${p}" "${p%/*}"; fi
done
access "read a new file in a repaired source" ok can_read "${HH}/post/newf"
access "read a new file in a moved-in folder" ok can_read "${HH}/moved/sub/newf"
access "write a new file" denied can_write "${HH}/post/pd/newf"
for d in "${HH}/.ssh" "${HH}/.config/gh"; do
  mkf "${d}/newcred" token
  if [ "$(canon "${d}/newcred")" = yes ]; then pass "new credential file canonical: ${d}/newcred"; else fail "new credential file: ${d}/newcred" "${d}/newcred"; fi
  access "read new credential file in ${d##*/}" denied can_read "${d}/newcred"
done

echo
echo "=== SWEEP incremental (allow pass due, stamps present), with a second folder moved in"
mkd "${T}/outside/mv2"
mkd "${T}/outside/mv2/deep"
mkf "${T}/outside/mv2/deep/old.txt" old
sleep 1
/bin/mv "${T}/outside/mv2" "${HH}/post/moved2"
echo 1000 >"${STATE}/last-full"
sweep
expect "incremental exits 0" test "${SRC_RC}" -eq 0
check_tree "after incremental"
access "R6: old file in a folder moved in since the last sweep" ok can_read "${HH}/post/moved2/deep/old.txt"
mkf "${HH}/post/moved2/deep/after.txt" new
if [ "$(canon "${HH}/post/moved2/deep/after.txt")$(nprin "${HH}/post/moved2/deep/after.txt")" = yes2 ]; then
  pass "R6: new child of a moved-in folder canonical with the pair"
else fail "R6: new child of a moved-in folder" "${HH}/post/moved2/deep/after.txt"; fi
# Made after the incremental run, so never swept: remove it, or the second --full rightly adds its entries.
guard "${HH}/post/moved2/deep/after.txt"
rm -f "${HH}/post/moved2/deep/after.txt"

# snap: every item's path and ACL lines; dir ctimes separately.
snap() {
  "${FIND}" "${HH}" ! -type l -print | sort | while IFS= read -r p; do
    printf '%s\n' "${p}"
    aclonly "${p}"
  done
}
# Credential folders are left out: the deny pass re-applies +a there on --full, by design.
dctimes() {
  "${FIND}" "${HH}" -type d -print | sort | while IFS= read -r p; do
    if ! is_deny_path "${p}"; then printf '%s %s\n' "$("${STAT}" -f %c "${p}")" "${p}"; fi
  done
}

echo
echo "=== SWEEP --full again: must change no ACL"
before=$(snap)
dbefore=$(dctimes)
sweep --full
expect "second full exits 0" test "${SRC_RC}" -eq 0
after=$(snap)
dafter=$(dctimes)
if [ "${before}" = "${after}" ]; then pass "second full changes no ACL (R5)"; else
  fail "second full changed ACLs"
  diff -U6 <(printf '%s\n' "${before}") <(printf '%s\n' "${after}") | head -80
fi
nd=$(diff <(printf '%s\n' "${dbefore}") <(printf '%s\n' "${dafter}") | grep -c '^>')
if [ "${nd}" = 0 ]; then pass "second full touches no folder (ctime unchanged)"; else
  fail "second full changed the ctime of ${nd} folders"
  diff <(printf '%s\n' "${dbefore}") <(printf '%s\n' "${dafter}") | head -20
fi
expect "second full: log reports nothing repaired" grep -q "folders-changed=0 folders-repaired=0 items-repaired=0" <(tail -1 "${SLOG}")

echo
echo "=== R8: a whole walk's errors survive the next run"
mkf "${HH}/locked.txt"
guard "${HH}/locked.txt"
"${CHFLAGS}" uchg "${HH}/locked.txt"
sweep --full
expect "locked file: full exits 4" test "${SRC_RC}" -eq 4
expect "locked file: in last-full-errors" grep -q "locked.txt" "${STATE}/last-full-errors"
sweep
expect "next run exits 0" test "${SRC_RC}" -eq 0
expect "next run: last-errors empty" test ! -s "${STATE}/last-errors"
expect "next run: last-full-errors kept" grep -q "locked.txt" "${STATE}/last-full-errors"

echo
echo "=== LOCK: a held lock makes auto skip (rc 0) and --full exit 3; after it ends a run works"
/usr/bin/lockf -k -t 0 "${STATE}/lock" sleep 5 &
holder=$!
sleep 1
sweep
expect "lock held: auto exits 0" test "${SRC_RC}" -eq 0
expect "lock held: skip logged" grep -q "skipped: another sweep is running" <(tail -1 "${SLOG}")
sweep --full
expect "lock held: --full exits 3" test "${SRC_RC}" -eq 3
wait "${holder}"
sweep --deny-only
expect "lock free: run works" test "${SRC_RC}" -eq 0
expect "lock free: no skip" grep -q "mode=deny full=0" <(tail -1 "${SLOG}")
"${CHFLAGS}" nouchg "${HH}/locked.txt"

echo
echo "=== SUMMARY"
for f in "${FAILS[@]+"${FAILS[@]}"}"; do echo "FAILED: ${f}"; done
echo "pass=${NPASS} fail=${NFAIL}"
echo "+ cleanup: chmod -R -N ${T}; rm -rf ${T}"
guard "${T}"
"${CHFLAGS}" -R nouchg "${T}" 2>/dev/null
"${CHMOD}" -R -N "${T}" 2>/dev/null
rm -rf "${T:?}"
if [ "${NFAIL}" = 0 ]; then
  echo "=== RESULT: ALL PASS"
  exit 0
fi
echo "=== RESULT: ${NFAIL} FAIL"
exit 1
