#!/bin/bash
# Keep agentro's ACLs on the owner's home current. Runs as the owner; deny pass every run, allow pass daily.
#   sweep.sh [--full | --deny-only]
# Exit 0 ok; 3 another sweep is running (--full); 4 only the allow pass had errors. Layout: runbook, "ACL layout".
set -u
unset CDPATH

# Exported: the --batch children that find starts read them too.
export FIND_BIN="${FIND_BIN:-/usr/bin/find}"
export CHMOD_BIN="${CHMOD_BIN:-/bin/chmod}"
export LS_BIN="${LS_BIN:-/bin/ls}"
export AWK_BIN="${AWK_BIN:-/usr/bin/awk}"
export BASH_BIN="${BASH_BIN:-/bin/bash}"
export SORT_BIN="${SORT_BIN:-/usr/bin/sort}"
ID_BIN="${ID_BIN:-/usr/bin/id}"
MV_BIN="${MV_BIN:-/bin/mv}"
DATE_BIN="${DATE_BIN:-/bin/date}"
REALPATH_BIN="${REALPATH_BIN:-/bin/realpath}"
TOUCH_BIN="${TOUCH_BIN:-/usr/bin/touch}"
LOCKF_BIN="${LOCKF_BIN:-/usr/bin/lockf}"
UNVIS_BIN="${UNVIS_BIN:-/usr/bin/unvis}"

here="${BASH_SOURCE[0]%/*}"
[ "${here}" != "${BASH_SOURCE[0]}" ] || here="."
here=$(cd "${here}" && pwd) || exit 1
self="${here}/${BASH_SOURCE[0]##*/}"
# shellcheck source=SCRIPTDIR/config.sh
. "${here}/config.sh" || {
  echo "sweep: cannot read ${here}/config.sh" >&2
  exit 1
}

H="${AGENT_RO_OWNER_HOME}"
tab=$'\t'
nl=$'\n'
ND="${AGENT_RO_NOWRITE_DIR}"
AD="${AGENT_RO_ALLOW_DIR}"
NND="${AGENT_RO_NOWRITE_DIR_SELF}"
NF="${AGENT_RO_NOWRITE_FILE}"
AF="${AGENT_RO_ALLOW_FILE}"

# Input: the paths, an empty line, their `ls -led` output. Prints ACTION<TAB>N[<TAB>INDEXES], N = place in the list.
IFS= read -r -d '' ACL_AWK <<'AWK'
function srt(s,  t, n, i, j, x, o) {
  n = split(s, t, ",")
  for (i = 2; i <= n; i++) {
    x = t[i]
    for (j = i - 1; j > 0 && t[j] > x; j--) t[j + 1] = t[j]
    t[j + 1] = x
  }
  o = ""
  for (i = 1; i <= n; i++) o = o (i > 1 ? "," : "") t[i]
  return o
}
function key(ace,  f) { split(ace, f, " "); return f[2] " " srt(f[3]) }
function start(j) {
  cur = j; ai = j; seen[j] = 1; kind = substr($0, 1, 1)
  rk = 0; canon = 1; third = 0; bad = 0; ids = ""
  eND = 0; eAD = 0; iND = 0; iAD = 0; eNND = 0
}
function entry(  s, c, id, f, n, i, inh, r, k) {
  s = $0
  sub(/^ +/, "", s)
  c = index(s, ":")
  id = substr(s, 1, c - 1)
  n = split(substr(s, c + 1), f, " ")
  inh = 0
  i = 2
  if (f[i] == "inherited") { inh = 1; i++ }
  r = (inh ? 2 : 0) + (f[i] == "allow" ? 1 : 0)
  if (r < rk) canon = 0
  if (r > rk) rk = r
  if (f[1] != who) { third = 1; return }
  ids = id " " ids
  if (n > i + 1) bad = 1
  k = f[i] " " srt(i < n ? f[i + 1] : "")
  if (!inh && k == KND) eND++
  else if (!inh && k == KAD) eAD++
  else if (!inh && k == KNND) eNND++
  else if (inh && k == KND) iND++
  else if (inh && k == KAD) iAD++
  else bad = 1
}
# strip list: ALL (every entry is agentro's), NONE, or agentro's indexes, highest first.
function strip() { return ids == "" ? "NONE" : (third ? ids : "ALL") }
# classify (folders): nothing if right; ROOT, NND, BARE or REPAIR. UNREAD if ls showed nothing.
function finish(  any) {
  if (mode == "strip") { print "STRIP" T cur T strip(); return }
  if (kind != "d") return
  if (!canon || bad || eNND > 1) { print "REPAIR" T cur T strip(); return }
  if (eND == 1 && eAD == 1 && iND == 0 && iAD == 0) return
  any = eND + eAD + iND + iAD
  if (arg[cur] == root) {
    if (any == 0) print "ROOT" T cur
    else print "REPAIR" T cur T strip()
    return
  }
  if (eND == 0 && eAD == 0 && iND == 1 && iAD == 1) { if (!eNND) print "NND" T cur; return }
  if (any == 0) { print "BARE" T cur; return }
  print "REPAIR" T cur T strip()
}
BEGIN {
  T = "\t"; split(nd, f, " "); who = f[1]
  KND = key(nd); KAD = key(ad); KNND = key(nnd)
  phase = 0; na = 0; ai = 0; cur = 0
}
phase == 0 { if ($0 == "") phase = 1; else arg[++na] = $0; next }
/^ *[0-9]+: / { if (cur) entry(); next }
# A block must end with " PATH" for a later listed path, so no ACL is matched to a wrong path.
{
  if (cur) finish()
  cur = 0
  L = length($0)
  for (j = ai + 1; j <= na; j++) {
    M = length(arg[j])
    if (L > M && substr($0, L - M) == " " arg[j]) { start(j); break }
  }
}
END {
  if (cur) finish()
  for (j = 1; j <= na; j++) if (!(j in seen)) print "UNREAD" T j
}
AWK

# acl_awk MODE: run ACL_AWK on stdin.
acl_awk() {
  "${AWK_BIN}" -v mode="$1" -v root="${H}" -v nd="${ND}" -v ad="${AD}" -v nnd="${NND}" "${ACL_AWK}"
}

# strip_list PATH LIST: remove agentro's entries from PATH; LIST as ACL_AWK prints it.
strip_list() {
  local p="$1" i
  local -a idx=()
  case "$2" in
    NONE) return 0 ;;
    ALL)
      "${CHMOD_BIN}" -N "${p}"
      return
      ;;
    *) ;;
  esac
  read -r -a idx <<<"$2"
  for i in "${idx[@]}"; do
    case "${i}" in '' | *[!0-9]*) return 1 ;; *) ;; esac
    "${CHMOD_BIN}" -a# "${i}" "${p}" || return 1
  done
}

# batch DIR...: find runs this (sweep.sh --batch) on folders. One ls for the lot; chmod only where needed.
batch() {
  local p i act list out rc=0 unread=0 repaired=0
  local -a a=() alln=() bare=() nnd=() rootp=() moved=()
  for p in "$@"; do
    case "${p}" in
      *"${nl}"*)
        echo "sweep: skipped a folder whose name has a newline, in ${p%%"${nl}"*}" >&2
        unread=$((unread + 1))
        continue
        ;;
      *) ;;
    esac
    a+=("${p}")
  done
  if [ "${#a[@]}" -gt 0 ]; then
    out=$({
      printf '%s\n' "${a[@]}"
      echo
      "${LS_BIN}" -ledf "${a[@]}" 2>/dev/null || true
    } | acl_awk classify)
    while IFS="${tab}" read -r act i list; do
      case "${i}" in '' | *[!0-9]*) continue ;; *) ;; esac
      if [ "${i}" -lt 1 ] || [ "${i}" -gt "${#a[@]}" ]; then continue; fi
      p="${a[$((i - 1))]}"
      case "${act}" in
        ROOT) rootp+=("${p}") ;;
        NND) nnd+=("${p}") ;;
        BARE)
          bare+=("${p}")
          nnd+=("${p}")
          moved+=("${p}")
          ;;
        REPAIR)
          repaired=$((repaired + 1))
          if [ "${list}" = ALL ]; then
            alln+=("${p}")
          elif ! strip_list "${p}" "${list}"; then
            echo "sweep: could not strip the ACL of ${p}" >&2
            rc=1
            continue
          fi
          if [ "${p}" = "${H}" ]; then
            rootp+=("${p}")
          else
            bare+=("${p}")
            nnd+=("${p}")
            moved+=("${p}")
          fi
          ;;
        UNREAD)
          if [ -e "${p}" ] || [ -L "${p}" ]; then
            echo "sweep: cannot read the ACL of ${p}" >&2
            unread=$((unread + 1))
          fi
          ;;
        *) ;;
      esac
    done <<<"${out}"
  fi
  # Strip first, then deny before allow, so no-write is back before read.
  if [ "${#alln[@]}" -gt 0 ]; then "${CHMOD_BIN}" -N "${alln[@]}" || rc=1; fi
  if [ "${#rootp[@]}" -gt 0 ]; then "${CHMOD_BIN}" +a "${ND}" "${rootp[@]}" || rc=1; fi
  if [ "${#nnd[@]}" -gt 0 ]; then "${CHMOD_BIN}" +a "${NND}" "${nnd[@]}" || rc=1; fi
  if [ "${#bare[@]}" -gt 0 ]; then
    "${CHMOD_BIN}" +ai "${ND}" "${bare[@]}" || rc=1
    "${CHMOD_BIN}" +ai "${AD}" "${bare[@]}" || rc=1
  fi
  if [ "${#rootp[@]}" -gt 0 ]; then "${CHMOD_BIN}" +a "${AD}" "${rootp[@]}" || rc=1; fi
  if [ -n "${SWEEP_MOVED:-}" ] && [ "${#moved[@]}" -gt 0 ]; then printf '%s\n' "${moved[@]}" >>"${SWEEP_MOVED}"; fi
  if [ -n "${SWEEP_STATS:-}" ]; then
    printf '%s %s %s\n' "$((${#rootp[@]} + ${#nnd[@]}))" "${repaired}" "${unread}" >>"${SWEEP_STATS}"
  fi
  if [ "${unread}" -gt 0 ]; then rc=1; fi
  return "${rc}"
}

if [ "${1:-}" = "--batch" ]; then
  shift
  batch "$@"
  exit $?
fi

mode="auto"
case "${1:-}" in
  "") ;;
  --full) mode="full" ;;
  --deny-only) mode="deny" ;;
  *)
    echo "sweep: unknown option: $1 (use --full or --deny-only)" >&2
    exit 2
    ;;
esac

me=$("${ID_BIN}" -un) || exit 1
if [ "${me}" != "${AGENT_RO_OWNER}" ]; then
  echo "sweep: run as ${AGENT_RO_OWNER}, not ${me}" >&2
  exit 1
fi
[ -d "${H}" ] || {
  echo "sweep: no home folder ${H}" >&2
  exit 1
}

S="${AGENT_RO_STATE_DIR}"
mkdir -p "${S}" "${AGENT_RO_LOG%/*}" || exit 1

log() {
  local ts
  ts=$("${DATE_BIN}" '+%Y-%m-%dT%H:%M:%S%z')
  printf '%s %s\n' "${ts}" "$*" >>"${AGENT_RO_LOG}"
}

# One sweep at a time, under a kernel lock (flock; it ends with the process). The run itself exits 0, 1 or 4, never 75.
if [ "${AGENT_RO_SWEEP_LOCKED:-}" != 1 ]; then
  lrc=0
  AGENT_RO_SWEEP_LOCKED=1 "${LOCKF_BIN}" -k -s -t 0 "${S}/lock" "${BASH_BIN}" "${self}" "$@" || lrc=$?
  if [ "${lrc}" = 75 ]; then
    log "mode=${mode} skipped: another sweep is running (${S}/lock is held)"
    if [ "${mode}" = full ]; then
      echo "sweep: another sweep is running; --full did nothing. Run it again when that one ends." >&2
      exit 3
    fi
    exit 0
  fi
  exit "${lrc}"
fi

# Keep the log small: one old copy, about 1 MB each.
if [ -f "${AGENT_RO_LOG}" ]; then
  size=$(wc -c <"${AGENT_RO_LOG}")
  if [ "${size}" -gt 1048576 ]; then "${MV_BIN}" -f "${AGENT_RO_LOG}" "${AGENT_RO_LOG}.1"; fi
fi
errs="${S}/last-errors"
raw="${S}/pass-errors"
todo="${S}/repair-list"
export SWEEP_STATS="${S}/batch-stats"
export SWEEP_MOVED=""

RH=$("${REALPATH_BIN}" "${H}" 2>/dev/null) || RH="${H}"
in_home() {
  case "$1" in
    "${H}" | "${H}"/* | "${RH}" | "${RH}"/*) return 0 ;;
    *) return 1 ;;
  esac
}

# prune: find arguments that skip the never-walked and credential paths.
prune=()
for rel in "${AGENT_RO_SWEEP_SKIP[@]}" "${AGENT_RO_DENY[@]}"; do
  if [ "${#prune[@]}" -gt 0 ]; then prune+=("-o"); fi
  prune+=("-path" "${H}/${rel}")
done
prune=("(" "${prune[@]}" ")" -prune -o)

# allow_walk ROOT STAMP: folders go to --batch, files get +a; only entries changed after STAMP, if given.
allow_walk() {
  local -a args=("$1" -xdev "${prune[@]}" "!" -type l -user "${AGENT_RO_OWNER}")
  if [ -n "$2" ]; then args+=(-cnewer "$2"); fi
  args+=("(" -type d -exec "${BASH_BIN}" "${self}" --batch {} +
    -o -type f -exec "${CHMOD_BIN}" +a "${NF}" {} + -exec "${CHMOD_BIN}" +a "${AF}" {} + ")")
  "${FIND_BIN}" "${args[@]}"
}

# deny_walk ROOT STAMP: the read deny on ROOT and everything in it.
deny_walk() {
  local -a args=("$1" -xdev "!" -type l -user "${AGENT_RO_OWNER}")
  if [ -n "$2" ]; then args+=(-cnewer "$2"); fi
  args+=("(" -type d -exec "${CHMOD_BIN}" +a "${AGENT_RO_DENY_DIR}" {} +
    -o -type f -exec "${CHMOD_BIN}" +a "${AGENT_RO_DENY_FILE}" {} + ")")
  "${FIND_BIN}" "${args[@]}"
}

# add_deny ACE PATH: +a; if the ACL is out of order (not agentro's entries), insert at the top.
add_deny() {
  "${CHMOD_BIN}" +a "$1" "$2" 2>/dev/null || "${CHMOD_BIN}" +a# 0 "$1" "$2"
}

# repair_item PASS PATH: remove agentro's entries (others stay, in order), then add the target set.
repair_item() {
  local p="$2" out act i list r=0
  [ ! -L "${p}" ] || return 1
  out=$({
    printf '%s\n\n' "${p}"
    "${LS_BIN}" -led "${p}" 2>/dev/null || true
  } | acl_awk strip)
  IFS="${tab}" read -r act i list <<<"${out}"
  [ "${act}" = STRIP ] || return 1
  strip_list "${p}" "${list}" || return 1
  if [ "$1" = deny ]; then
    # The allow pass never comes here, so the no-write entry goes back with the read deny.
    if [ -d "${p}" ]; then
      add_deny "${NND}" "${p}" || r=1
      add_deny "${AGENT_RO_DENY_DIR}" "${p}" || r=1
    else
      add_deny "${NF}" "${p}" || r=1
      add_deny "${AGENT_RO_DENY_FILE}" "${p}" || r=1
    fi
  elif [ "${p}" = "${H}" ]; then
    add_deny "${ND}" "${p}" || r=1
    "${CHMOD_BIN}" +a "${AD}" "${p}" || r=1
  elif [ -d "${p}" ]; then
    add_deny "${NND}" "${p}" || r=1
    "${CHMOD_BIN}" +ai "${ND}" "${p}" || r=1
    "${CHMOD_BIN}" +ai "${AD}" "${p}" || r=1
  else
    add_deny "${NF}" "${p}" || r=1
    "${CHMOD_BIN}" +a "${AF}" "${p}" || r=1
  fi
  return "${r}"
}

fixed=0
# unvis_path TEXT: decode a name that chmod printed escaped (\002, \r). Fails with no backslash, or on a newline.
unvis_path() {
  local d
  case "$1" in *\\*) ;; *) return 1 ;; esac
  d=$(printf '%s' "$1" | "${UNVIS_BIN}" && printf x) || return 1
  case "${d}" in *x) d="${d%x}" ;; *) return 1 ;; esac
  case "${d}" in *"${nl}"*) return 1 ;; *) ;; esac
  printf '%s' "${d}"
}

# settle PASS: repair items chmod refused for ACL order; the rest goes to last-errors. Returns 1 if any is left.
settle() {
  local line p left=0
  local pre="chmod: The specified file '" suf="' does not have an ACL in canonical order"
  : >"${todo}"
  while IFS= read -r line || [ -n "${line}" ]; do
    case "${line}" in
      "${pre}"*"${suf}"*)
        p="${line#"${pre}"}"
        p="${p%"${suf}"*}"
        if [ ! -e "${p}" ] && [ ! -L "${p}" ]; then p=$(unvis_path "${p}") || p=""; fi
        if [ -n "${p}" ] && in_home "${p}" && [ -e "${p}" ] && [ ! -L "${p}" ]; then
          printf '%s\n' "${p}" >>"${todo}"
          continue
        fi
        ;;
      *) ;;
    esac
    printf '%s\n' "${line}" >>"${errs}"
    left=1
  done <"${raw}"
  "${SORT_BIN}" -u "${todo}" >"${todo}.u" || return 1
  while IFS= read -r p; do
    if repair_item "$1" "${p}" 2>>"${errs}"; then
      fixed=$((fixed + 1))
    else
      echo "sweep: could not repair the ACL of ${p}" >>"${errs}"
      left=1
    fi
  done <"${todo}.u"
  return "${left}"
}

# walk KIND ROOT STAMP: one walk, then settle; returns 1 if anything is left unfixed.
walk() {
  local frc=0
  : >"${raw}"
  if [ "$1" = allow ]; then
    allow_walk "$2" "$3" 2>"${raw}" || frc=1
  else
    deny_walk "$2" "$3" 2>"${raw}" || frc=1
  fi
  # find failed without a word: count it.
  if [ "${frc}" = 1 ] && [ ! -s "${raw}" ]; then
    echo "sweep: find on $2 failed with no message" >>"${errs}"
    return 1
  fi
  settle "$1"
}

: >"${errs}"
: >"${SWEEP_STATS}"
rc=0
gap=0
whole=0
start=${SECONDS}

now=$("${DATE_BIN}" +%s)
need_full=0
if [ "${mode}" = full ]; then
  need_full=1
elif [ "${mode}" = auto ]; then
  last=$(cat "${S}/last-full" 2>/dev/null || echo 0)
  case "${last}" in '' | *[!0-9]*) last=0 ;; *) ;; esac
  if [ $((now - last)) -ge "${AGENT_RO_FULL_SWEEP_S}" ]; then need_full=1; fi
fi

if [ "${need_full}" = 1 ]; then
  # Whole walk only at install (no stamp) or on --full: each chmod +a bumps a file's ctime,
  # and git, watchers and backups rescan on that.
  st="${S}/allow-stamp"
  if [ "${mode}" = full ] || [ ! -f "${st}" ]; then
    st=""
    whole=1
  else
    # Incremental: a folder with no agentro entry was moved in; its old contents get a walk below.
    SWEEP_MOVED="${S}/moved"
    : >"${SWEEP_MOVED}"
  fi
  walk allow "${H}" "${st}" || gap=1
  if [ -n "${SWEEP_MOVED}" ]; then
    m="${SWEEP_MOVED}"
    SWEEP_MOVED=""
    "${SORT_BIN}" -u "${m}" >"${m}.u" || gap=1
    done_dirs=()
    while IFS= read -r d; do
      if [ ! -d "${d}" ] || [ -L "${d}" ] || ! in_home "${d}"; then continue; fi
      under=0
      for k in "${done_dirs[@]+"${done_dirs[@]}"}"; do
        case "${d}" in "${k}"/*) under=1 ;; *) ;; esac
      done
      [ "${under}" = 0 ] || continue
      done_dirs+=("${d}")
      walk allow "${d}" "" || gap=1
    done <"${m}.u"
  fi
  # Stamp even on errors, or a TCC-blocked folder turns every run into a full walk.
  echo "${now}" >"${S}/last-full"
  # Stamp AFTER the pass: its own chmods change ctime, and must not count as changes.
  "${TOUCH_BIN}" "${S}/allow-stamp"
fi

# Deny pass, after the allow pass so it always has the last word.
st="${S}/deny-stamp"
if [ "${mode}" = full ] || [ ! -f "${st}" ]; then st=""; fi
deny_rc=0
for rel in "${AGENT_RO_DENY[@]}"; do
  p="${H}/${rel}"
  if [ -L "${p}" ]; then
    # Dotfiles often link credential files from a repo: deny the target.
    t=$("${REALPATH_BIN}" "${p}" 2>/dev/null) || t=""
    case "${t}" in
      "${H}"/* | "${RH}"/*) p="${t}" ;;
      *)
        echo "skipped symlink ${p} -> ${t:-?} (target outside ${H}; deny it by hand)" >>"${errs}"
        rc=1
        continue
        ;;
    esac
  fi
  [ -e "${p}" ] || continue
  walk deny "${p}" "${st}" || deny_rc=1
done
# A failed deny is retried in full next run: the stamp moves only on success.
if [ "${deny_rc}" = 0 ]; then "${TOUCH_BIN}" "${S}/deny-stamp"; else rc=1; fi

if [ "${rc}" = 0 ] && [ "${gap}" = 1 ]; then rc=4; fi
nerr=$(grep -c '' "${errs}" || true)
# A whole walk's errors get their own copy: the next 10-minute run empties last-errors.
if [ "${whole}" = 1 ]; then cat "${errs}" >"${S}/last-full-errors"; fi
dchanged=0
drepaired=0
while read -r c r _; do
  dchanged=$((dchanged + c))
  drepaired=$((drepaired + r))
done <"${SWEEP_STATS}"
log "mode=${mode} full=${need_full} whole=${whole} rc=${rc} errors=${nerr} folders-changed=${dchanged} folders-repaired=${drepaired} items-repaired=${fixed} seconds=$((SECONDS - start))"
exit "${rc}"
