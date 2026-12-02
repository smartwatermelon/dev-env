#!/bin/bash
# READ-ONLY macOS audit: bundle on stdout, progress on stderr; opens no file.
# Rules: docs/runbooks/mac-audit.md. Bash 3.2 safe.
unset IFS CDPATH BASH_ENV ENV
umask 077
# The collector's own directory, for the commit in the header; resolved before the cd, with builtins only.
SCRIPT_DIR="${BASH_SOURCE[0]%/*}"
[ "${SCRIPT_DIR}" = "${BASH_SOURCE[0]}" ] && SCRIPT_DIR=.
SCRIPT_DIR="$(cd "${SCRIPT_DIR}" 2>/dev/null && pwd)"
cd / || exit 2
NL='
'

# Root, or the test switch (which only tightens): pinned PATH, *_BIN and SYSROOT ignored.
IS_ROOT=0
[ "${EUID}" = "0" ] && IS_ROOT=1
HARDEN="${IS_ROOT}"
[ "${MAC_AUDIT_FORCE_ROOT_MODE:-}" = "1" ] && HARDEN=1
PLAN_ONLY=0
[ "${MAC_AUDIT_PLAN_ONLY:-}" = "1" ] && PLAN_ONLY=1
if [ "${HARDEN}" = "1" ]; then
  PATH=/usr/bin:/bin:/usr/sbin:/sbin:/usr/libexec
  export PATH
  # Interpreter hooks an environment could use to inject code into perl or the tools.
  unset PERL5OPT PERL5LIB PERLLIB PYTHONPATH PYTHONSTARTUP RUBYOPT DYLD_INSERT_LIBRARIES DYLD_LIBRARY_PATH
  hash -r
  PERL_BIN=/usr/bin/perl
  FW_BIN=/usr/libexec/ApplicationFirewall/socketfilterfw
  SSHD_BIN=/usr/sbin/sshd
  PLISTBUDDY_BIN=/usr/libexec/PlistBuddy
  SR=""
else
  PERL_BIN="${PERL_BIN:-perl}"
  FW_BIN="${FW_BIN:-/usr/libexec/ApplicationFirewall/socketfilterfw}"
  SSHD_BIN="${SSHD_BIN:-/usr/sbin/sshd}"
  PLISTBUDDY_BIN="${PLISTBUDDY_BIN:-/usr/libexec/PlistBuddy}"
  SR="${MAC_AUDIT_SYSROOT:-}"
fi
# Byte-wise text tools: macOS awk aborts the whole stream on a character it cannot convert (U+202F in codesign Timestamp lines).
LC_ALL=C
export LC_ALL
# Homebrew would otherwise run "brew update" (network, writes) before "brew services list".
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_ENV_HINTS=1

OFFLINE=0
TIMEOUT=20
APP_TIMEOUT=10
N_PROBES=0
N_NOTREAD=0

usage() {
  echo "usage: sudo /bin/bash collect.sh [--offline] [--timeout SECS]   (bundle goes to stdout)" >&2
}

while [ $# -gt 0 ]; do
  case "$1" in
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

# --- output: stdout only, every write checked ---------------------------------
die_write() {
  echo "mac-audit: cannot write the bundle to stdout; stopping (bundle incomplete)" >&2
  exit 3
}
trap 'printf "\n## aborted\n" 2>/dev/null; echo "mac-audit: aborted (bundle incomplete)" >&2; exit 130' INT TERM
trap die_write PIPE
emit() { printf '%s\n' "$*" 2>/dev/null || die_write; }
# esc TEXT: sets ESC to TEXT with control characters (newline included) shown as "?".
esc() { ESC="${1//[[:cntrl:]]/?}"; }
section() {
  emit ""
  emit "## $1"
  echo "mac-audit: $1" >&2
}
sub() {
  esc "$1"
  emit "### ${ESC}"
}

# --- probe machinery ----------------------------------------------------------
CAP=""
CAP_RC=0
CAP_MISSING=0
# The tool is the indirect object of exec, so perl never hands a single argument with shell metacharacters to a shell.
EXEC_PL="alarm shift; exec { \$ARGV[0] } @ARGV; print STDERR \"cannot execute: \$!\\n\"; exit 127"
# capture SECS CMD...: run CMD with stdout+stderr in CAP, status in CAP_RC. 142 = timed out.
capture() {
  local tmo="$1"
  shift
  CAP_MISSING=0
  if [ "${PLAN_ONLY}" = "1" ]; then
    CAP=""
    CAP_RC=0
    return 0
  fi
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
  if [ "${AS_USER}" = "1" ]; then
    as_user_capture "${tmo}" "$@"
    return 0
  fi
  CAP="$("${PERL_BIN}" -e "${EXEC_PL}" "${tmo}" "$@" 2>&1 </dev/null)"
  CAP_RC=$?
  return 0
}

# Per-user probe as root: pinned perl drops to the user's uid and gid for good, then execs the tool by path. No shell.
AS_USER=0
AS_TAG=""
# Perl's $) lists the directory-service groups, not the kernel list setgroups sets. Read the kernel list: syscall 79, getgroups.
KGROUPS_PL="sub kgroups_only { my (\$g) = @_; my \$b = \"\\0\" x 64; my \$n = syscall(79, 16, \$b); return 1 <= \$n &&!grep { \$_ != \$g } (unpack(\"L16\", \$b))[0 .. \$n - 1]; }"
DROP_PL="${KGROUPS_PL} my (\$t, \$u, \$g, \$h) = splice(@ARGV, 0, 4); require POSIX; my \$r = POSIX::geteuid() == 0; \$) = \"\$g \$g\"; POSIX::setgid(\$g) or die \"cannot set gid \$g: \$!\\n\"; POSIX::setuid(\$u) or die \"cannot set uid \$u: \$!\\n\"; die \"uid or gid drop failed\\n\" if POSIX::getuid() != \$u || POSIX::geteuid() != \$u || POSIX::getgid() != \$g || POSIX::getegid() != \$g || POSIX::setuid(0); die \"supplementary groups not dropped\\n\" if \$r && !kgroups_only(\$g); %ENV = (\"PATH\", \"/usr/bin:/bin:/usr/sbin:/sbin\", \"HOME\", \$h); alarm \$t; exec { \$ARGV[0] } @ARGV; print STDERR \"cannot execute: \$!\\n\"; exit 127"
as_user_capture() {
  local tmo="$1" tool
  shift
  tool="$(command -v "$1")"
  case "${tool}" in
    /*) ;;
    *) tool="" ;;
  esac
  # As root only tools from the pinned system directories run; none of them is user-writable.
  if [ "${HARDEN}" = "1" ]; then
    case "${tool}" in
      /usr/bin/* | /bin/* | /usr/sbin/* | /sbin/* | /usr/libexec/*) ;;
      *) tool="" ;;
    esac
  fi
  if [ -z "${tool}" ] || ! valid_uid "${TU_UID}" || ! valid_uid "${TU_GID}" || [ "${TU_UID}" -lt 500 ] || [ "${TU_GID}" -lt 1 ]; then
    CAP="per-user probe refused: no system path for $1, or no valid target uid or gid"
    CAP_RC=126
    return 0
  fi
  shift
  CAP="$("${PERL_BIN}" -e "${DROP_PL}" "${tmo}" "${TU_UID}" "${TU_GID}" "${TU_HOME}" "${tool}" "$@" 2>&1 </dev/null)"
  CAP_RC=$?
}

# Every probe's output: PEM blocks dropped, secret-looking values replaced, control characters shown as "?".
f_redact() {
  awk '
    BEGIN {
      w = "(password|passphrase|psk|token|secret|key|auth|bearer|credential|pass)"
      ak = "AKIA"
      for (i = 0; i < 16; i++) ak = ak "[A-Z0-9]"
      sk = "(^|[^A-Za-z0-9_])sk-"
      for (i = 0; i < 20; i++) sk = sk "[A-Za-z0-9_-]"
      sk = sk "[A-Za-z0-9_-]*"
    }
    pem { if ($0 ~ /-----END [A-Z0-9 ]+-----/) pem = 0; next }
    /-----BEGIN [A-Z0-9 ]+-----/ { print "[REDACTED: PEM block]"; if ($0 !~ /-----END [A-Z0-9 ]+-----/) pem = 1; next }
    { s = $0
      gsub(/\t/, "    ", s)
      gsub(/[[:cntrl:]]/, "?", s)
      gsub(/:\/\/[^\/@ :]+:[^\/@ ]*@/, "://[REDACTED]@", s)
      # Bare tokens by prefix, anywhere in the line.
      gsub(/gh[posu]_[A-Za-z0-9_]+/, "[REDACTED]", s)
      gsub(/github_pat_[A-Za-z0-9_]+/, "[REDACTED]", s)
      gsub(/xox[bp]-[A-Za-z0-9-]+/, "[REDACTED]", s)
      gsub(/xapp-[A-Za-z0-9-]+/, "[REDACTED]", s)
      gsub(/eyJ[A-Za-z0-9_-]*\.[A-Za-z0-9_-]*\.[A-Za-z0-9_-]*/, "[REDACTED]", s)
      gsub(ak, "[REDACTED]", s)
      rem = s
      s = ""
      while (match(rem, sk)) {
        lead = (substr(rem, RSTART, 3) == "sk-") ? 0 : 1
        tok = substr(rem, RSTART + lead, RLENGTH - lead)
        keep = (tok ~ /^sk-(ecdsa|ssh)-/) ? tok : "[REDACTED]"
        s = s substr(rem, 1, RSTART - 1 + lead) keep
        rem = substr(rem, RSTART + RLENGTH)
      }
      s = s rem
      # Identifiers: serial, hardware UUID, provisioning UDID, ECID keep their label.
      if (match(tolower(s), /(serial number|hardware uuid|provisioning udid|platform uuid|ioplatformserialnumber|ioplatformuuid|unique chip id|[(]ecid[)])[^:=]*[:=]/)) {
        s = substr(s, 1, RSTART + RLENGTH - 1) " [REDACTED]"
      }
      # Signer: a personal certificate (not Developer ID, which names a vendor) loses the name; kind and team id stay.
      if (match(s, /^[ ]*Authority=/) && (i = index(s, ": "))) {
        kind = substr(s, RSTART + RLENGTH, i - RSTART - RLENGTH)
        if (kind !~ /^Developer ID /) {
          rest = substr(s, i + 2)
          tid = match(rest, /\([A-Za-z0-9]+\)[ ]*$/) ? " " substr(rest, RSTART) : ""
          s = substr(s, 1, i + 1) "[REDACTED]" tid
        }
      }
      # ssh algorithm names carry @openssh.com or @libssh.org; they are not email addresses.
      gsub(/@openssh\.com/, "\001", s)
      gsub(/@libssh\.org,/, "\002,", s)
      gsub(/@libssh\.org /, "\002 ", s)
      gsub(/@libssh\.org$/, "\002", s)
      gsub(/[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z][A-Za-z]+/, "[REDACTED]", s)
      gsub(/\001/, "@openssh.com", s)
      gsub(/\002/, "@libssh.org", s)
      l = tolower(s)
      if (match(l, /authorization[ ]*:/)) { s = substr(s, 1, RSTART + RLENGTH - 1) " [REDACTED]"; l = tolower(s) }
      while (match(l, "--[a-z0-9_-]*" w "[a-z0-9_-]*(=|[ ]+)[^ []")) {
        p = RSTART + RLENGTH - 1
        n = vlen(substr(s, p))
        s = substr(s, 1, p - 1) "[REDACTED]" substr(s, p + n)
        l = tolower(s)
      }
      # sshd -T PerSourcePenalties holds "noauth:N" counters, not credentials.
      if (l !~ /^[ ]*persourcepenalties / && match(l, "(^|[^a-z0-9])[a-z0-9_.-]*" w "s?[\"]?[ ]*[=:]")) {
        v = substr(s, RSTART + RLENGTH)
        # A lone "(" or "{" opens a plist array or dict; its items follow on later lines.
        if (tolower(v) !~ /^[ ]*"?(0|1|yes|no|true|false|on|off|\*|\(|\{)?"?;?[ ]*$/) s = substr(s, 1, RSTART + RLENGTH - 1) " [REDACTED]"
      }
      s = pubv4(s)
      s = pubv6(s)
      print s }
    function vlen(t) { return match(t, /^[^ ]+/) ? RLENGTH : 0 }
    # Public IPv4: not RFC 1918, loopback, link-local, 0/8, multicast or reserved. Dotted quads inside longer tokens are kept.
    function pubv4(t,   out, ip, pre, post, n, o, k, ok, a, b) {
      out = ""
      while (match(t, /[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/)) {
        ip = substr(t, RSTART, RLENGTH)
        pre = (1 < RSTART) ? substr(t, RSTART - 1, 1) : ""
        post = substr(t, RSTART + RLENGTH, 1)
        ok = 1
        if (pre !~ /[A-Za-z0-9._-]/ && post !~ /[A-Za-z0-9.-]/) {
          n = split(ip, o, ".")
          for (k = 1; k <= n; k++) if (255 < o[k] + 0 || 3 < length(o[k])) ok = 2
          a = o[1] + 0
          b = o[2] + 0
          if (ok == 1 && !(a == 10 || a == 127 || a == 0 || 224 <= a || (a == 172 && 16 <= b && b <= 31) || (a == 192 && b == 168) || (a == 169 && b == 254))) ok = 0
        }
        out = out substr(t, 1, RSTART - 1) (ok ? ip : "[REDACTED: public IP]")
        t = substr(t, RSTART + RLENGTH)
      }
      return out t
    }
    # Public IPv6: global unicast 2000::/3 (first group of four hex digits starting 2 or 3). ULA, link-local, loopback kept.
    function pubv6(t,   out, c, pre, post, n, g, k, ok) {
      out = ""
      while (match(t, /[0-9A-Fa-f]*:[0-9A-Fa-f]*:[0-9A-Fa-f:]*/)) {
        c = substr(t, RSTART, RLENGTH)
        pre = (1 < RSTART) ? substr(t, RSTART - 1, 1) : ""
        post = substr(t, RSTART + RLENGTH, 1)
        n = split(c, g, ":")
        ok = 1
        if (pre !~ /[A-Za-z0-9._-]/ && post !~ /[A-Za-z0-9._-]/ && g[1] ~ /^[23][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]$/) {
          ok = 0
          for (k = 1; k <= n; k++) if (4 < length(g[k])) ok = 1
        }
        out = out substr(t, 1, RSTART - 1) (ok ? c : "[REDACTED: public IP]")
        t = substr(t, RSTART + RLENGTH)
      }
      return out t
    }'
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
    f_presence) f_presence ;;
    f_authkeys) f_authkeys ;;
    f_envkeys) f_envkeys ;;
    f_gui_env) f_gui_env ;;
    f_fingerprint) f_fingerprint ;;
    f_fingerprint_c) f_fingerprint_c ;;
    f_args) f_args ;;
    *) cat ;;
  esac
}

# verdict: one line when the probe did not succeed. Keyed on exit status first, then on the tool's own message.
verdict() {
  local base="$1" tmo="$2" first="$3" ab=""
  if [ "${CAP_RC}" = "142" ]; then
    emit "NOT READABLE: timed out after ${tmo}s"
    N_NOTREAD=$((N_NOTREAD + 1))
    return 0
  fi
  case "${CAP}" in
    *"Permission denied"* | *"Operation not permitted"*) ;;
    *"is not signed at all"*)
      emit "FINDING: unsigned: the code object has no signature"
      return 0
      ;;
    *"No such file or directory"* | *"File Doesn't Exist"*) ab="the file does not exist" ;;
    *"Could not find service"*) ab="launchd has no such service" ;;
    *"Does Not Exist"* | *"does not exist"* | *"Could not find key"* | *"Domain "*" not found"* | *"data was not found"*)
      ab="key or value is not set"
      ;;
    *"no crontab for"*)
      emit "ABSENT: no crontab"
      return 0
      ;;
    *) ;;
  esac
  if [ -n "${ab}" ]; then
    # KEYOFF: set before a probe whose missing key means the setting was never turned on. A read failure never gets here.
    # UNSURE: set before a probe whose key or source is not proven on current macOS; absent then proves nothing.
    if [ -n "${KEYOFF}" ] && [ "${ab}" = "key or value is not set" ]; then
      emit "OFF (key not set): ${KEYOFF}"
    elif [ -n "${UNSURE}" ]; then
      emit "NOT DETERMINED: ${ab}; ${UNSURE}"
    else
      emit "ABSENT: ${ab}"
    fi
    return 0
  fi
  if [ "${base}" = "spctl" ] && [ "${CAP_RC}" = "3" ]; then
    case "${CAP}" in
      *"origin=Apple iPhone OS Application Signing"*)
        emit "NOTE: iPhone or iPad app: spctl rejects these on a Mac by design; not a finding"
        return 0
        ;;
      *"does not seem to be an app"*)
        emit "NOTE: not applicable: the file is not an app (a script or bare binary), so Gatekeeper does not assess it; not a finding"
        return 0
        ;;
      *) ;;
    esac
    emit "FINDING: Gatekeeper assessment denied (spctl exit 3)"
  elif [ "${base}" = "grep" ] && [ "${CAP_RC}" = "1" ]; then
    emit "NO MATCH: grep found nothing"
  else
    emit "NOT READABLE: exit status ${CAP_RC}: ${first}${HINT:+ (${HINT})}"
    N_NOTREAD=$((N_NOTREAD + 1))
  fi
}

# probe FILTER TIMEOUT CMD...: print "$ CMD", "# exit: N", the output as "| " lines, and a verdict line.
probe() {
  local filter="$1" tmo="$2" out first
  shift 2
  N_PROBES=$((N_PROBES + 1))
  emit "\$ ${AS_TAG}$(shown_cmd "$@")"
  if [ "${PLAN_ONLY}" = "1" ]; then
    emit "# exit: n/a"
    emit "PLANNED: not run (plan-only mode)"
    return 0
  fi
  capture "${tmo}" "$@"
  if [ "${CAP_MISSING}" = "1" ]; then
    emit "# exit: n/a"
    esc "${CAP}"
    emit "NOT READABLE: ${ESC}"
    N_NOTREAD=$((N_NOTREAD + 1))
    return 0
  fi
  out="${CAP}"
  if [ -n "${filter}" ]; then
    out="$(printf '%s\n' "${out}" | apply_filter "${filter}")"
  fi
  out="$(printf '%s\n' "${out}" | f_redact)"
  emit "# exit: ${CAP_RC}"
  # awk adds the prefix: bash 3.2 substitution on a large string takes minutes.
  if [ -n "${out}" ]; then
    printf '%s\n' "${out}" | awk '{ print "| " $0 }' 2>/dev/null || die_write
  else emit "(no output)"; fi
  [ "${CAP_RC}" = "0" ] && return 0
  first="${out}"
  case "${filter}" in
    "" | f_presence | f_authkeys | f_envkeys | f_gui_env | f_fingerprint | f_fingerprint_c | f_args) ;;
    *) first="$(printf '%s\n' "${CAP}" | f_redact)" ;;
  esac
  first="${first%%"${NL}"*}"
  verdict "${1##*/}" "${tmo}" "${first:0:160}"
  return 0
}
HINT=""
UNSURE=""
KEYOFF=""
DISABLED_SYS=""
BTM_RAW=""
TCC_RAW=""
FW_RAW=""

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
    CAP=""
    CAP_RC=126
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
skipped_root() {
  N_PROBES=$((N_PROBES + 1))
  emit "\$ $(shown_cmd "$@")"
  emit "# exit: n/a"
  emit "SKIPPED AS ROOT: run by hand without sudo"
}
# pu CMD...: per-user probe, once per target user (as the caller if not root). PU_ONLY limits it to one target.
PU_ONLY=""
pu() {
  local i=0
  if [ "${HARDEN}" = "0" ] && [ "${TEST_DROP}" = "0" ]; then
    probe "" "${TIMEOUT}" "$@"
    return 0
  fi
  if [ "${#TG_UIDS[@]}" = "0" ]; then
    N_PROBES=$((N_PROBES + 1))
    N_NOTREAD=$((N_NOTREAD + 1))
    emit "\$ [as the invoking user] $(shown_cmd "$@")"
    emit "# exit: n/a"
    emit "NOT READABLE: per-user probe not run: the invoking user is unknown, and running it as root would describe root"
    return 0
  fi
  while [ "${i}" -lt "${#TG_UIDS[@]}" ]; do
    if [ -z "${PU_ONLY}" ] || [ "${PU_ONLY}" = "${i}" ]; then
      TU_UID="${TG_UIDS[${i}]}"
      TU_GID="${TG_GIDS[${i}]}"
      TU_HOME="${TG_HOMES[${i}]}"
      AS_USER=1
      AS_TAG="[as uid ${TU_UID}] "
      probe "" "${TIMEOUT}" "$@"
      AS_USER=0
      AS_TAG=""
    fi
    i=$((i + 1))
  done
  TU_UID="${TG_UIDS[0]}"
  TU_GID="${TG_GIDS[0]}"
  TU_HOME="${TG_HOMES[0]}"
}

# --- filters ------------------------------------------------------------------
f_uid500() { awk '/^name:/{n=$2} /^uid:/{u=$2} /^dir:/{ if (500 <= u+0 && u+0 < 65534) print n " uid=" u " home=" $2 }'; }
f_codesign() { grep -E '^(Identifier|TeamIdentifier|Authority|Signature|Format|Timestamp|Info.plist)|not signed|code object|No such file|nvalid'; }
f_launchd_state() { grep -E '^[[:space:]]*(state|pid|program|path|type|active count|runs|last exit code|disabled) ='; }
f_presence() { awk 'NF && !/not found|Error/ { found = 1 } END { print (found ? "present (value not printed)" : "absent") }'; }
# PATH is printed (a user-writable entry is a load-path risk); every other value is hidden.
f_envkeys() {
  awk '{ i = index($0, " = "); k = substr($0, 1, i - 1)
    if (i && k !~ /^[ ]*PATH$/) print k " (value not printed)"; else print }'
}
# launchctl print gui/UID: "key => value" lines keep the key, not the value. Other lines in an environment block are dropped.
f_gui_env() {
  awk '
    /environment = \{[ \t]*$/ { print; env = 1; next }
    env && /^[ \t]*\}[ \t]*$/ { print; env = 0; next }
    { i = index($0, " =\076 ")
      if (i) print substr($0, 1, i - 1) " =\076 (value not printed)"
      else if (env) print "(line not printed)"
      else print }'
}
# The comment becomes a stable djb2 hash (8 hex digits), so keys can be told apart without printing the comment.
f_authkeys() {
  LC_ALL=C awk '
    BEGIN { for (i = 1; i < 256; i++) ord[sprintf("%c", i)] = i }
    /^[ \t]*#/ || NF == 0 { next }
    { t = 0
      for (i = 1; i <= NF; i++) if ($i ~ /^(ssh-(rsa|ed25519|dss)|ecdsa-sha2-[a-z0-9]+|sk-[a-z0-9@.-]+)$/) { t = i; break }
      if (t == 0) { print "unparsed line (not printed)"; next }
      c = ""
      for (i = t + 2; i <= NF; i++) c = c (c == "" ? "" : " ") $i
      h = 5381
      for (i = 1; i <= length(c); i++) h = (h * 33 + ord[substr(c, i, 1)]) % 4294967296
      printf "type=%s comment=%s options=%s\n", $t, (c == "" ? "-" : sprintf("hash:%08x", h)), (1 < t ? "yes (not printed)" : "no")
    }'
}
# f_args: PlistBuddy array lines; the element after a flag named like a secret (--token, ...) is masked, path or not.
f_args() {
  awk '
    { e = $0; sub(/^[ ]+/, "", e)
      if (hide && e != "}") { print "    [REDACTED: value after a secret-named flag]"; hide = 0; next }
      hide = (tolower(e) ~ /^--?[a-z0-9_-]*(password|passphrase|psk|token|secret|key|auth|bearer|credential|pass)[a-z0-9_-]*$/)
      print }'
}
# f_nopasswd: sudoers in; "path P" per NOPASSWD path, "skip X" per alias or ALL, "incl F" per include line (not read).
f_nopasswd() {
  awk '
    /^[ \t]*[#@]include/ { if ($2 !~ /^(\/private)?\/etc\/sudoers\.d\/?$/) print "incl " $2; next }
    /^[ \t]*#([^0-9]|$)/ { next }
    { i = index($0, "NOPASSWD:"); if (!i) next
      off = 0
      n = split(substr($0, i + 9), c, ",")
      for (k = 1; k <= n; k++) {
        x = c[k]
        sub(/^[ \t]+/, "", x)
        while (match(x, /^[A-Z_]+:[ \t]*/)) {
          if (substr(x, 1, 7) == "PASSWD:") off = 1
          if (substr(x, 1, 9) == "NOPASSWD:") off = 0
          x = substr(x, RLENGTH + 1)
        }
        if (off) continue
        gsub(/\\ /, "\003", x)
        split(x, w, /[ \t]/)
        gsub(/\003/, " ", w[1])
        if (w[1] ~ /[[:cntrl:]]/ || w[1] == "" || seen[w[1]]++) continue
        print ((w[1] ~ /^\//) ? "path " : "skip ") w[1]
      } }'
}
# f_app_paths [1]: BTM, TCC (client_type 1), firewall lines in; .app or program paths out. 1: launch targets, .app only.
f_app_paths() {
  awk -v only_apps="${1:-0}" '
    function hex(h) { return index("0123456789abcdef", tolower(h)) - 1 }
    function dec(t,   o, v) {
      o = ""
      while (match(t, /%[0-9A-Fa-f][0-9A-Fa-f]/)) {
        v = hex(substr(t, RSTART + 1, 1)) * 16 + hex(substr(t, RSTART + 2, 1))
        o = o substr(t, 1, RSTART - 1) ((31 < v && v < 127) ? sprintf("%c", v) : "\001")
        t = substr(t, RSTART + 3)
      }
      return o t
    }
    { p = ""
      if (match($0, /^[ ]*(URL|Executable Path): /)) p = substr($0, RSTART + RLENGTH)
      else if (match($0, /^[ ]*[0-9]+ : \//)) { p = substr($0, index($0, " : ") + 3); sub(/[ ]+$/, "", p) }
      else if (2 < split($0, f, "|") && f[3] == "1") p = f[2]
      else if (only_apps == 1) p = $0
      if (p ~ /^file:\/\//) p = dec(substr(p, 8))
      sub(/\/$/, "", p)
      if (p !~ /^\// || p ~ /[[:cntrl:]]/ || p ~ /\/\.\.?(\/|$)/ || p ~ /\.plist$/) next
      if (p ~ /^\/(System|usr\/(bin|sbin|libexec)|bin|sbin)\//) next
      i = index(p, ".app/")
      if (i) p = substr(p, 1, i + 3)
      if (p !~ /\.app$/ && only_apps == 1) next
      if (!seen[p]++) print p }'
}
# ssh-keygen -l: bits, fingerprint and key type only; the comment (field 3 up to the last) is dropped.
f_fingerprint() { awk 'NF { if ($2 ~ /^(SHA256|MD5):/) print $1 " " $2 " " $NF; else print "unparsed line (not printed)" }'; }
# ssh-keygen -l, comment kept (sshd_config key files only). f_redact still masks emails.
f_fingerprint_c() { awk 'NF { if ($2 ~ /^(SHA256|MD5):/) print; else print "unparsed line (not printed)" }'; }

# --- users --------------------------------------------------------------------
valid_name() { case "$1" in '' | [!a-z_]* | *[!a-z0-9_-]*) return 1 ;; *) return 0 ;; esac; }
valid_uid() { case "$1" in '' | *[!0-9]*) return 1 ;; *) return 0 ;; esac; }
valid_scan_name() { case "$1" in '' | [!A-Za-z_]* | *[!A-Za-z0-9_.-]*) return 1 ;; *) return 0 ;; esac; }
# path_gone PATH: 0 when PATH is missing and the deepest existing parent can be searched; 2 when a parent cannot be searched; else 1.
path_gone() {
  local d
  [ -e "$1" ] && return 1
  d="${1%/*}"
  while [ -n "${d}" ] && [ ! -d "${d}" ]; do d="${d%/*}"; done
  if [ -n "${d}" ] && [ ! -x "${d}" ]; then return 2; fi
  return 0
}

# Scanned users: dscacheutil records with 500 <= uid < 65534 and a plain name.
USER_NAMES=()
USER_UIDS=()
USER_HOMES=()
USER_GIDS=()
N_ODD_USERS=0
capture 15 dscacheutil -q user
raw_users=""
if [ "${CAP_RC}" = "0" ]; then
  raw_users="$(printf '%s\n' "${CAP}" | awk '/^name:/{n=$2} /^uid:/{u=$2} /^gid:/{g=$2} /^dir:/{ if (500 <= u+0 && u+0 < 65534) print n ":" u ":" g ":" $2 }')"
fi
set -f
IFS="${NL}"
for line in ${raw_users}; do
  un="${line%%:*}"
  rest="${line#*:}"
  uu="${rest%%:*}"
  rest="${rest#*:}"
  ug="${rest%%:*}"
  uh="${rest#*:}"
  if valid_scan_name "${un}" && valid_uid "${uu}" && valid_uid "${ug}" && [ "${uh#/}" != "${uh}" ]; then
    USER_NAMES[${#USER_NAMES[@]}]="${un}"
    USER_UIDS[${#USER_UIDS[@]}]="${uu}"
    USER_GIDS[${#USER_GIDS[@]}]="${ug}"
    USER_HOMES[${#USER_HOMES[@]}]="${uh}"
  else
    N_ODD_USERS=$((N_ODD_USERS + 1))
  fi
done
unset IFS
set +f

# Invoking user. As root only a SUDO_USER that is a plain name and resolves with id -u is trusted.
INV_USER=""
INV_UID=""
INV_HOME=""
if [ "${HARDEN}" = "1" ]; then
  if valid_name "${SUDO_USER:-}"; then
    capture 5 id -u "${SUDO_USER}"
    if [ "${CAP_RC}" = "0" ] && valid_uid "${CAP}"; then
      INV_USER="${SUDO_USER}"
      INV_UID="${CAP}"
    fi
  fi
else
  capture 5 id -un
  [ "${CAP_RC}" = "0" ] && valid_name "${CAP}" && INV_USER="${CAP}"
  capture 5 id -u
  [ "${CAP_RC}" = "0" ] && valid_uid "${CAP}" && INV_UID="${CAP}"
fi
i=0
while [ "${i}" -lt "${#USER_NAMES[@]}" ]; do
  if [ -n "${INV_USER}" ] && [ "${USER_NAMES[${i}]}" = "${INV_USER}" ]; then INV_HOME="${USER_HOMES[${i}]}"; fi
  i=$((i + 1))
done
if [ -z "${INV_HOME}" ] && [ -n "${INV_USER}" ] && [ "${HARDEN}" = "0" ]; then INV_HOME="${HOME}"; fi

# Per-user probe targets: the sudo caller, then a console owner with another uid.
# Without a drop only the first runs.
TEST_DROP=0
[ "${HARDEN}" = "0" ] && [ "${MAC_AUDIT_TEST_DROP:-}" = "1" ] && TEST_DROP=1
CONSOLE_UID=""
capture 5 stat -f %u /dev/console
[ "${CAP_RC}" = "0" ] && valid_uid "${CAP}" && CONSOLE_UID="${CAP}"
TG_UIDS=()
TG_GIDS=()
TG_NAMES=()
TG_HOMES=()
TG_SRCS=()
INV_SRC="the caller"
[ "${HARDEN}" = "1" ] && INV_SRC="sudo caller"
for cand in "${INV_UID}:${INV_SRC}" "${CONSOLE_UID}:console owner"; do
  cu="${cand%%:*}"
  valid_uid "${cu}" || continue
  [ "${#TG_UIDS[@]}" = "0" ] || [ "${HARDEN}" = "1" ] || [ "${TEST_DROP}" = "1" ] || continue
  dup=0
  i=0
  while [ "${i}" -lt "${#TG_UIDS[@]}" ]; do
    [ "${TG_UIDS[${i}]}" = "${cu}" ] && dup=1
    i=$((i + 1))
  done
  [ "${dup}" = "0" ] || continue
  i=0
  while [ "${i}" -lt "${#USER_UIDS[@]}" ]; do
    if [ "${USER_UIDS[${i}]}" = "${cu}" ] && [ "${cu}" -ge 500 ]; then
      TG_UIDS[${#TG_UIDS[@]}]="${cu}"
      TG_GIDS[${#TG_GIDS[@]}]="${USER_GIDS[${i}]}"
      TG_NAMES[${#TG_NAMES[@]}]="${USER_NAMES[${i}]}"
      TG_HOMES[${#TG_HOMES[@]}]="${USER_HOMES[${i}]}"
      TG_SRCS[${#TG_SRCS[@]}]="${cand#*:}"
      break
    fi
    i=$((i + 1))
  done
done
# The first target is the primary one: its values name the user in the header and feed the capture helpers.
TU_UID="${TG_UIDS[0]:-}"
TU_GID="${TG_GIDS[0]:-}"
TU_NAME="${TG_NAMES[0]:-}"
TU_HOME="${TG_HOMES[0]:-}"
TU_SRC="${TG_SRCS[0]:-}"
# tg_index NAME: sets TG_IDX to the target index of that user name, or empty.
tg_index() {
  local i=0
  TG_IDX=""
  while [ "${i}" -lt "${#TG_NAMES[@]}" ]; do
    [ "${TG_NAMES[${i}]}" = "$1" ] && TG_IDX="${i}"
    i=$((i + 1))
  done
}

# Users whose home we scan: all listed users as root, only the invoking user otherwise.
SCAN_NAMES=()
SCAN_HOMES=()
if [ "${IS_ROOT}" = "1" ]; then
  i=0
  while [ "${i}" -lt "${#USER_NAMES[@]}" ]; do
    SCAN_NAMES[${#SCAN_NAMES[@]}]="${USER_NAMES[${i}]}"
    SCAN_HOMES[${#SCAN_HOMES[@]}]="${USER_HOMES[${i}]}"
    i=$((i + 1))
  done
elif [ -n "${INV_USER}" ] && [ -n "${INV_HOME}" ]; then
  SCAN_NAMES[0]="${INV_USER}"
  SCAN_HOMES[0]="${INV_HOME}"
fi

# --- header -------------------------------------------------------------------
emit "# mac-audit bundle v2"
# Read-only git: no optional locks (no index refresh), no fsmonitor program run as root.
GIT_REV="unknown (not a git checkout, or git unavailable or not trusted)"
if [ -n "${SCRIPT_DIR}" ]; then
  capture 5 git --no-optional-locks -c core.fsmonitor=false -C "${SCRIPT_DIR}" rev-parse --short HEAD
  case "${CAP_RC}:${CAP}" in
    0:*[!0-9a-f]* | 0:) ;;
    0:*)
      GIT_REV="${CAP}"
      capture 5 git --no-optional-locks -c core.fsmonitor=false -C "${SCRIPT_DIR}" status --porcelain
      if [ "${CAP_RC}" != "0" ]; then
        GIT_REV="${GIT_REV} (dirty state unknown)"
      elif [ -n "${CAP}" ]; then
        GIT_REV="${GIT_REV} dirty"
      fi
      ;;
    *) ;;
  esac
fi
emit "# collector-commit: ${GIT_REV}"
[ "${PLAN_ONLY}" = "1" ] && emit "# PLAN-ONLY RUN: no probe was run, so this bundle has no probe output; the commands listed are the plan."
capture 5 date -u +%Y-%m-%dT%H:%M:%SZ
esc "${CAP}"
emit "# generated: ${ESC}"
capture 5 hostname
esc "${CAP}"
emit "# host: ${ESC}"
if [ -n "${INV_USER}" ]; then
  esc "${INV_HOME}"
  emit "# invoking-user: ${INV_USER} uid=${INV_UID} home=${ESC:-unknown}"
else
  emit "# invoking-user: unknown (SUDO_USER missing, not a plain name, or not resolvable); probes for that user are skipped"
fi
[ "${N_ODD_USERS}" = "0" ] || emit "# users skipped (name or home not plain): ${N_ODD_USERS}"
if [ -n "${TU_UID}" ]; then
  emit "# per-user probes run as: ${TU_NAME} uid=${TU_UID} gid=${TU_GID} (${TU_SRC}); console owner uid=${CONSOLE_UID:-unknown}"
  i=1
  while [ "${i}" -lt "${#TG_UIDS[@]}" ]; do
    emit "# per-user probes also run as: ${TG_NAMES[${i}]} uid=${TG_UIDS[${i}]} gid=${TG_GIDS[${i}]} (${TG_SRCS[${i}]})"
    i=$((i + 1))
  done
  if [ "${#TG_UIDS[@]}" = "1" ] && [ -n "${CONSOLE_UID}" ] && [ "${CONSOLE_UID}" != "${TU_UID}" ]; then
    emit "# console owner uid=${CONSOLE_UID} differs from the target but no per-user probe can run as it (not root, or not a listed user)"
  fi
else
  emit "# per-user probes run as: unknown (no sudo caller or console owner among the listed users); as root they are not run"
fi
emit "# running-as-root: $([ "${IS_ROOT}" = "1" ] && echo yes || echo no)"
esc "${PATH}"
emit "# hardened: $([ "${HARDEN}" = "1" ] && echo yes || echo no) PATH=${ESC}"
esc "perl=${PERL_BIN} plistbuddy=${PLISTBUDDY_BIN} socketfilterfw=${FW_BIN} sshd=${SSHD_BIN}"
emit "# tools: ${ESC}"
emit "# brew-probes: $([ "${HARDEN}" = "1" ] && echo "skipped as root" || echo run)"
emit "# offline: $([ "${OFFLINE}" = "1" ] && echo yes || echo no)"
emit "# per-probe timeout: ${TIMEOUT}s; per-app timeout: ${APP_TIMEOUT}s"
emit "# read-only: every probe below only reads. Probe output lines start with '| '."
emit "# auth_value legend: 0 denied, 1 unknown, 2 allowed, 3 limited. A bundle without a final '## end' line is incomplete."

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
sub "users with uid 500 and up"
pf f_uid500 dscacheutil -q user
sub "admin group members"
p dscacheutil -q group -a name admin
p dscl . -read /Groups/admin GroupMembership
sub "auto-login and guest"
p defaults read "${SR}/Library/Preferences/com.apple.loginwindow" autoLoginUser
p defaults read "${SR}/Library/Preferences/com.apple.loginwindow" GuestEnabled
p sysadminctl -guestAccount status
p sysadminctl -autologin status

# ==============================================================================
section privacy-tcc
TCC_SQL="SELECT service, client, client_type, auth_value, datetime(last_modified,'unixepoch') AS last_modified, COALESCE(indirect_object_identifier,'') AS target FROM access ORDER BY service, client;"
# tcc FN PATH: read-only URI (%, ? and # encoded); FN is p (this process) or pu (the target user).
tcc() {
  local fn="$1" u="$2"
  u="${u//%/%25}"
  u="${u//\?/%3f}"
  u="${u//\#/%23}"
  "${fn}" sqlite3 -noinit -safe -readonly -header -separator '|' -cmd '.timeout 3000' -- "file:${u}?mode=ro" "${TCC_SQL}"
}
sub "system TCC database"
HINT="needs root and Full Disk Access for the terminal"
tcc p "${SR}/Library/Application Support/com.apple.TCC/TCC.db"
TCC_RAW="${CAP}"
i=0
while [ "${i}" -lt "${#SCAN_NAMES[@]}" ]; do
  sub "user TCC database: ${SCAN_NAMES[${i}]}"
  # Cause unproven: a user TCC.db can fail while the system TCC.db opens, so Full Disk Access alone does not explain it.
  HINT="cause not known; the system TCC.db result above shows whether this terminal has Full Disk Access"
  tg_index "${SCAN_NAMES[${i}]}"
  if [ -n "${TG_IDX}" ]; then
    PU_ONLY="${TG_IDX}"
    tcc pu "${SCAN_HOMES[${i}]}/Library/Application Support/com.apple.TCC/TCC.db"
    PU_ONLY=""
  else
    tcc p "${SCAN_HOMES[${i}]}/Library/Application Support/com.apple.TCC/TCC.db"
  fi
  TCC_RAW="${TCC_RAW}${NL}${CAP}"
  i=$((i + 1))
done
HINT=""

# ==============================================================================
section launch-items
sub "Background Task Management"
pr sfltool dumpbtm
BTM_RAW="${CAP}"
sub "launchd disabled overrides"
p launchctl print-disabled system
[ "${CAP_RC}" = "0" ] && DISABLED_SYS="${CAP}"
if [ -n "${INV_UID}" ]; then
  p launchctl print-disabled "gui/${INV_UID}"
else
  SKIP_WHY="invoking user unknown"
  skipped launchctl print-disabled "gui/(unknown)"
fi
sub "launchd jobs of this process's domain (the system domain when run as root)"
p launchctl list
i=0
while [ "${i}" -lt "${#TG_UIDS[@]}" ]; do
  sub "launchd gui domain of uid ${TG_UIDS[${i}]} (the user's LaunchAgents as loaded)"
  pf f_gui_env launchctl print "gui/${TG_UIDS[${i}]}"
  i=$((i + 1))
done

# f_wcheck: stat lines "uid gid mode name" in; one line per entry a non-root user can change; "!unparsed" if none parsed.
f_wcheck() {
  awk '
    $1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ || $3 !~ /^[0-7]+$/ { next }
    { np++; m = substr($3, length($3) - 3); why = ""
      if ($1 != 0) why = "owner uid " $1
      if (index("2367", substr(m, 3, 1)) && $2 != 0) why = why (why == "" ? "" : ", ") "group gid " $2 " can write"
      if (index("2367", substr(m, 4, 1))) why = why (why == "" ? "" : ", ") "anyone can write" (index("1357", substr(m, 1, 1)) ? " (sticky)" : "")
      if (why == "") next
      n = $0
      sub(/^[^ ]+ [^ ]+ [^ ]+ /, "", n)
      gsub(/[[:cntrl:]]/, "?", n)
      print n " (" why ")" }
    END { if (!np) print "!unparsed" }'
}
# wcheck TAG PATH: stat PATH and each parent directory; TAG (FINDING or NOTE) leads each line a non-root user can change.
wcheck() {
  local tag="$1" t="$2" d out line
  local -a chain
  case "${t}" in
    */../* | */./* | */.. | */.)
      emit "NOTE: path has . or .. parts; write check skipped"
      return 0
      ;;
    /*) ;;
    *) return 0 ;;
  esac
  d="${t}"
  chain=()
  while [ -n "${d}" ]; do
    chain[${#chain[@]}]="${d}"
    d="${d%/*}"
  done
  chain[${#chain[@]}]=/
  probe "" "${TIMEOUT}" stat -f '%u %g %p %N' -- "${chain[@]}"
  [ "${PLAN_ONLY}" = "1" ] && return 0
  out="$(printf '%s\n' "${CAP}" | f_wcheck)"
  [ "${CAP_RC}" = "0" ] || emit "WRITE CHECK: incomplete: stat exit ${CAP_RC}, so any line below covers only the entries it read"
  if [ "${out}" = "!unparsed" ]; then
    [ "${CAP_RC}" = "0" ] && emit "WRITE CHECK: incomplete: no stat line could be parsed"
    return 0
  fi
  if [ -z "${out}" ]; then
    [ "${CAP_RC}" = "0" ] && emit "WRITE CHECK: no non-root write access found on the path or its parent directories (ACLs not read; symlinks not followed)"
    return 0
  fi
  set -f
  IFS="${NL}"
  for line in ${out}; do
    emit "${tag}: writable by non-root: ${line}"
  done
  unset IFS
  set +f
}
# target_check TAG PATH: write check, then a script note or a code signature check.
target_check() {
  local tag="$1" t="$2"
  wcheck "${tag}" "${t}"
  LAUNCH_PATHS="${LAUNCH_PATHS}${t}${NL}"
  if [ -f "${t}" ]; then
    capture "${TIMEOUT}" head -c 2 -- "${t}"
    if [ "${CAP_RC}" = "0" ] && [ "${CAP}" = "#!" ]; then
      emit "NOTE: script: scripts carry no code signature, so codesign is not run; see the write check above"
      return 0
    fi
  fi
  probe f_codesign "${APP_TIMEOUT}" codesign -dv --verbose=2 -- "${t}"
}
# Program paths that only start another program; their arguments name the real target.
is_wrapper() {
  case "${1##*/}" in
    bash | sh | zsh | dash | ksh | csh | tcsh | lockf | open | env | osascript | python | python[0-9]* | perl | perl[0-9]* | ruby | node) return 0 ;;
    caffeinate | nohup | arch | nice | xargs | timeout | time | sudo | su | taskpolicy | sandbox-exec | xcrun | script | launchctl | chroot) return 0 ;;
    *) return 1 ;;
  esac
}
# plist_summary FILE: Label, Program, BundleProgram, ProgramArguments:0, RunAtLoad, KeepAlive, env keys, then the target.
plist_summary() {
  local f="$1" k prog args a n=0 m=0
  sub "plist: ${f}"
  for k in Label Program BundleProgram ProgramArguments:0 UserName RunAtLoad KeepAlive; do
    p "${PLISTBUDDY_BIN}" -c "Print :${k}" "${f}"
    # A LaunchDaemon with no UserName runs as root; a LaunchAgent runs as the user who loads it.
    if [ "${k}" = "UserName" ] && [ "${CAP_RC}" != "0" ] && [ "${PL_TAG}" = "FINDING" ] && [ "${PLAN_ONLY}" != "1" ]; then
      emit "NOTE: no UserName key: this LaunchDaemon runs as root"
    fi
  done
  pf f_envkeys "${PLISTBUDDY_BIN}" -c "Print :EnvironmentVariables" "${f}"
  capture "${TIMEOUT}" "${PLISTBUDDY_BIN}" -c "Print :BundleProgram" "${f}"
  [ "${CAP_RC}" = "0" ] && emit "NOTE: BundleProgram is relative to its app bundle; it is not write-checked or signed here"
  capture "${TIMEOUT}" "${PLISTBUDDY_BIN}" -c "Print :Program" "${f}"
  prog=""
  if [ "${CAP_RC}" = "0" ]; then
    prog="${CAP}"
  else
    capture "${TIMEOUT}" "${PLISTBUDDY_BIN}" -c "Print :ProgramArguments:0" "${f}"
    [ "${CAP_RC}" = "0" ] && prog="${CAP}"
  fi
  case "${prog}" in
    /*"${NL}"*) prog="" ;;
    /*) ;;
    *) prog="" ;;
  esac
  if [ -z "${prog}" ]; then
    N_PROBES=$((N_PROBES + 1))
    emit "\$ (codesign skipped: no absolute Program or ProgramArguments:0 in the plist)"
    emit "# exit: n/a"
    emit "NOT READABLE: no program path to check (see BundleProgram above)"
    N_NOTREAD=$((N_NOTREAD + 1))
    return 0
  fi
  if ! is_wrapper "${prog}"; then
    target_check "${PL_TAG}" "${prog}"
    return 0
  fi
  # The wrapper binary itself gets the write check (a user-owned python3 in a daemon runs as root), not codesign.
  wcheck "${PL_TAG}" "${prog}"
  esc "${prog}"
  emit "NOTE: ${ESC} is an interpreter or wrapper: all its arguments are shown, and each path argument is checked instead"
  pf f_args "${PLISTBUDDY_BIN}" -c "Print :ProgramArguments" "${f}"
  [ "${CAP_RC}" = "0" ] || return 0
  # Parse the redacted, filtered list, so no masked value reaches a NOTE line or a path.
  args="$(printf '%s\n' "${CAP}" | f_redact)"
  args="$(printf '%s\n' "${args}" | f_args)"
  set -f
  IFS="${NL}"
  for a in ${args}; do
    unset IFS
    a="${a#    }"
    case "${a}" in
      "Array {" | "}") ;;
      *)
        n=$((n + 1))
        # Index 0 is argv[0] (the wrapper or its name); only later elements can name the target.
        [ "${n}" = "1" ] && continue
        case "${a}" in
          /*)
            m=$((m + 1))
            if [ -e "${a}" ] || [ "${a}" = "${a#* }" ]; then
              target_check "${PL_TAG}" "${a}"
            else
              esc "${a}"
              emit "NOTE: argument is not an existing path (maybe an inline command): ${ESC}"
            fi
            ;;
          *) ;;
        esac
        ;;
    esac
    IFS="${NL}"
  done
  unset IFS
  set +f
  [ "${m}" -gt 0 ] || emit "NOTE: no absolute path among the arguments; the real target is not determined"
}
scan_plist_dir() {
  local d="$1" f
  sub "directory: ${d}"
  p ls -la -- "${d}"
  for f in "${d}"/*.plist; do
    [ -f "${f}" ] || continue
    plist_summary "${f}"
  done
}
# Root daemons: a target a non-root user can change is a FINDING (code that runs as root). Agents run as a user: NOTE.
LAUNCH_PATHS=""
PL_TAG=FINDING
scan_plist_dir "${SR}/Library/LaunchDaemons"
PL_TAG=NOTE
scan_plist_dir "${SR}/Library/LaunchAgents"
i=0
while [ "${i}" -lt "${#SCAN_NAMES[@]}" ]; do
  scan_plist_dir "${SCAN_HOMES[${i}]}/Library/LaunchAgents"
  i=$((i + 1))
done
sub "login items (see also the Background Task Management dump above)"
i=0
while [ "${i}" -lt "${#SCAN_NAMES[@]}" ]; do
  p ls -la -- "${SCAN_HOMES[${i}]}/Library/Application Support/com.apple.backgroundtaskmanagementagent"
  i=$((i + 1))
done
sub "crontabs (each labelled by owner)"
if [ "${IS_ROOT}" = "1" ]; then
  sub "crontab: root"
  p crontab -l -u root
  i=0
  while [ "${i}" -lt "${#SCAN_NAMES[@]}" ]; do
    sub "crontab: ${SCAN_NAMES[${i}]}"
    p crontab -l -u "${SCAN_NAMES[${i}]}"
    i=$((i + 1))
  done
else
  sub "crontab: ${INV_USER:-the caller}"
  p crontab -l
fi
pr ls -la -- "${SR}/var/at/tabs"
p ls -la -- "${SR}/etc/crontab"
sub "periodic additions"
p ls -la -- "${SR}/etc/periodic/daily" "${SR}/etc/periodic/weekly" "${SR}/etc/periodic/monthly"
p ls -la -- "${SR}/usr/local/etc/periodic"
sub "login and logout hooks"
p defaults read "${SR}/Library/Preferences/com.apple.loginwindow" LoginHook
p defaults read "${SR}/Library/Preferences/com.apple.loginwindow" LogoutHook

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
FW_RAW="${CAP}"
# One NOTE per allow-list path that is not on disk. The rule may still be the one that allows a newer, ad hoc signed binary.
FW_PATHS="$(printf '%s\n' "${FW_RAW}" | awk 'match($0, /^[0-9]+ : \//) { p = substr($0, index($0, " : ") + 3); sub(/[ ]+$/, "", p); if (p !~ /[[:cntrl:]]/) print p }')"
set -f
IFS="${NL}"
for f in ${FW_PATHS}; do
  unset IFS
  path_gone "${f}"
  case "$?" in
    0)
      esc "${f}"
      emit "NOTE: firewall allow-list entry names a path that is not on disk: ${ESC}"
      emit "NOTE: do not delete it on that alone: an entry for an old path of an ad hoc signed binary (an old Cellar version) can still allow the current one"
      ;;
    2) emit "NOTE: firewall allow-list entry not checked: a parent directory is not searchable by this process" ;;
    *) ;;
  esac
  IFS="${NL}"
done
unset IFS
set +f
sub "automatic updates"
p defaults read "${SR}/Library/Preferences/com.apple.SoftwareUpdate"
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
UNSURE="this NVRAM variable may not exist on this Mac or macOS version; compare Activation Lock Status in the host section"
pf f_presence nvram fmm-mobileme-token-FMM
UNSURE=""
sub "Lockdown Mode"
p defaults read "${SR}/Library/Preferences/.GlobalPreferences" LDMGlobalEnabled

# ==============================================================================
section sharing-remote
# Listeners first: the on-demand services below are judged by their override and their listener, not by launchd state.
sub "listening sockets with owning process"
p lsof -nP -iTCP -sTCP:LISTEN
LSOF_TCP=""
# lsof may exit non-zero without root yet list sockets: LISTEN rows count, unless it timed out (list may be cut).
case "${CAP_RC}:${CAP}" in
  142:*) ;;
  0:* | *"(LISTEN)"*) LSOF_TCP="${CAP}" ;;
  *) ;;
esac
p lsof -nP -iUDP
# listener PORT: yes, no, or not determined, from the TCP LISTEN list above.
listener() {
  if [ -z "${LSOF_TCP}" ]; then
    LISTEN="not determined (lsof gave no list)"
    return 0
  fi
  LISTEN="$(printf '%s\n' "${LSOF_TCP}" | awk -v p=":$1" '$NF == "(LISTEN)" && substr($(NF - 1), length($(NF - 1)) - length(p) + 1) == p { f = 1 } END { print (f ? "yes" : "no") }')"
  [ "${IS_ROOT}" = "1" ] || [ "${LISTEN}" = "yes" ] || LISTEN="${LISTEN} (without root, sockets of other users are hidden)"
}
# svc_status LABEL PORT: an on-demand service is on when enabled and launchd holds its socket, even with "state = not running".
svc_status() {
  local ov
  ov="$(printf '%s\n' "${DISABLED_SYS}" | awk -v q="\"$1\"" 'index($0, q) { print $NF; exit }')"
  case "${ov}" in
    enabled | disabled) ;;
    *) ov="not set (the macOS default applies)" ;;
  esac
  [ -n "${DISABLED_SYS}" ] || ov="not determined (print-disabled gave no list)"
  listener "$2"
  emit "STATUS: $1: launchd override ${ov}; TCP listener on port $2: ${LISTEN}."
  emit "STATUS: launchd state \"not running\" means no session is active now; for an on-demand service it does not mean off."
}
sub "Remote Login (ssh)"
pr systemsetup -getremotelogin
p dscl . -read /Groups/com.apple.access_ssh
p dscacheutil -q group -a name com.apple.access_ssh
pf f_launchd_state launchctl print system/com.openssh.sshd
svc_status com.openssh.sshd 22
sub "Screen Sharing"
pf f_launchd_state launchctl print system/com.apple.screensharing
svc_status com.apple.screensharing 5900
sub "File Sharing"
pf f_launchd_state launchctl print system/com.apple.smbd
svc_status com.apple.smbd 445
pr sharing -l
UNSURE="the key is not proven on this macOS version; see the guest access lines of sharing -l"
p defaults read "${SR}/Library/Preferences/SystemConfiguration/com.apple.smb.server" AllowGuestAccess
sub "Remote Management"
UNSURE="Remote Management may use another service or file on this macOS version (unverified)"
pf f_launchd_state launchctl print system/com.apple.RemoteDesktop.PrivilegedHelper
p defaults read "${SR}/Library/Preferences/com.apple.RemoteManagement"
UNSURE="the key name comes from ARD kickstart documentation and is unverified; absent may mean off or may mean the name is wrong"
p defaults read "${SR}/Library/Preferences/com.apple.RemoteManagement" VNCLegacyConnectionsEnabled
UNSURE=""
byhand "System Settings, General, Sharing, Remote Management (or Screen Sharing), (i), Computer Settings: 'VNC viewers may control screen with password'"
listener 3283
emit "STATUS: TCP listener on port 3283 (Apple Remote Desktop): ${LISTEN}."
sub "Remote Apple Events"
pr systemsetup -getremoteappleevents
sub "AirPlay Receiver"
UNSURE="the key may be wrong or kept elsewhere on this macOS version; an absent key may mean the default, which is not verified"
i=0
while [ "${i}" -lt "${#SCAN_NAMES[@]}" ]; do
  p defaults read "${SCAN_HOMES[${i}]}/Library/Preferences/com.apple.controlcenter" AirplayRecieverEnabled
  i=$((i + 1))
done
UNSURE=""
listener 7000
emit "STATUS: TCP listener on port 7000 (used by AirPlay Receiver; unverified on this macOS version): ${LISTEN}."
sub "Internet Sharing (whole file: Enabled lines sit in nested dicts)"
KEYOFF="the preference does not exist, so Internet Sharing was never turned on (the probe worked; this is not a failure)"
p defaults read "${SR}/Library/Preferences/SystemConfiguration/com.apple.nat"
sub "Bluetooth Sharing"
KEYOFF="the preference does not exist, so Bluetooth Sharing was never turned on (the probe worked; this is not a failure; unverified)"
pu defaults -currentHost read com.apple.Bluetooth PrefKeyServicesEnabled
KEYOFF=""
sub "Content Caching"
p AssetCacheManagerUtil status

# ==============================================================================
section sudo-ssh
sub "sudoers"
pr cat -- "${SR}/etc/sudoers"
SUDO_RAW="${CAP}"
p ls -la -- "${SR}/etc/sudoers.d"
for f in "${SR}"/etc/sudoers.d/*; do
  [ -e "${f}" ] || continue
  pr cat -- "${f}"
  SUDO_RAW="${SUDO_RAW}${NL}${CAP}"
done
sub "NOPASSWD commands: write check of each path and its parents (a user who can change one runs it as root)"
NOPW="$(printf '%s\n' "${SUDO_RAW}" | f_nopasswd)"
case "${NL}${NOPW}" in
  *"${NL}path "*) ;;
  *) emit "NOTE: no NOPASSWD command paths found (or sudoers not readable)" ;;
esac
set -f
IFS="${NL}"
for f in ${NOPW}; do
  unset IFS
  case "${f}" in
    "path "*) wcheck FINDING "${f#path }" ;;
    "incl "*)
      esc "${f#incl }"
      emit "NOTE: sudoers includes ${ESC}; only /etc/sudoers and /etc/sudoers.d are read, so its NOPASSWD entries may be unchecked"
      ;;
    *)
      esc "${f#skip }"
      emit "NOTE: NOPASSWD entry is not a path (an alias or ALL), so it is not write-checked: ${ESC}"
      ;;
  esac
  IFS="${NL}"
done
unset IFS
set +f
sub "PAM for sudo (is pam_tid present)"
p cat -- "${SR}/etc/pam.d/sudo"
p cat -- "${SR}/etc/pam.d/sudo_local"
p grep -n pam_tid -- "${SR}/etc/pam.d/sudo" "${SR}/etc/pam.d/sudo_local"
sub "sshd configuration"
p cat -- "${SR}/etc/ssh/sshd_config"
SSHD_RAW="${CAP}"
p ls -la -- "${SR}/etc/ssh/sshd_config.d"
for f in "${SR}"/etc/ssh/sshd_config.d/*; do
  [ -e "${f}" ] || continue
  p cat -- "${f}"
  SSHD_RAW="${SSHD_RAW}${NL}${CAP}"
done
pr "${SSHD_BIN}" -T
sub "authorized_keys: key type, comment hash and fingerprint; key bodies and comments are never printed"
i=0
while [ "${i}" -lt "${#SCAN_NAMES[@]}" ]; do
  ak="${SCAN_HOMES[${i}]}/.ssh/authorized_keys"
  if [ -L "${ak}" ] || { [ -e "${ak}" ] && [ ! -f "${ak}" ]; }; then
    SKIP_WHY="authorized_keys is not a regular file (a symlink or special file); not read"
    skipped cat -- "${ak}"
    skipped ssh-keygen -l -f "${ak}"
  else
    pf f_authkeys cat -- "${ak}"
    pf f_fingerprint ssh-keygen -l -f "${ak}"
  fi
  i=$((i + 1))
done
# AuthorizedKeysFile in sshd_config(.d), Match blocks too.
# Absolute paths are listed here; others are per-home.
AK_PATHS="$(printf '%s\n' "${SSHD_RAW}" | awk 'tolower($1) == "authorizedkeysfile" { for (i = 2; i <= NF; i++) if ($i ~ /^\// && $i !~ /[%[:cntrl:]]/ && !seen[$i]++) print $i }')"
AK_ODD="$(printf '%s\n' "${SSHD_RAW}" | awk 'tolower($1) == "authorizedkeysfile" { for (i = 2; i <= NF; i++) if ($i ~ /%/ || ($i !~ /^\// && $i !~ /^\.ssh\/authorized_keys2?$/)) print $i }')"
sub "authorized_keys files named by sshd_config (Match blocks included): key type, fingerprint and comment"
if [ -z "${AK_PATHS}" ]; then
  emit "NOTE: no absolute AuthorizedKeysFile path in sshd_config or sshd_config.d"
fi
set -f
IFS="${NL}"
for f in ${AK_PATHS}; do
  unset IFS
  ak="${SR}${f}"
  if [ -L "${ak}" ] || { [ -e "${ak}" ] && [ ! -f "${ak}" ]; }; then
    SKIP_WHY="authorized_keys is not a regular file (a symlink or special file); not read"
    skipped cat -- "${ak}"
    skipped ssh-keygen -l -f "${ak}"
  else
    pf f_authkeys cat -- "${ak}"
    pf f_fingerprint_c ssh-keygen -l -f "${ak}"
  fi
  IFS="${NL}"
done
for f in ${AK_ODD}; do
  unset IFS
  esc "${f}"
  emit "NOTE: AuthorizedKeysFile ${ESC} is relative to a home or uses % tokens; it is not expanded here"
  IFS="${NL}"
done
unset IFS
set +f
sub "names in ~/.ssh (listing only; private key contents are never read)"
i=0
while [ "${i}" -lt "${#SCAN_NAMES[@]}" ]; do
  p ls -la -- "${SCAN_HOMES[${i}]}/.ssh"
  i=$((i + 1))
done

# ==============================================================================
section biometrics-unlock
sub "Touch ID (-r and -c per user; -rs is system-wide)"
pu bioutil -r
p bioutil -rs
pu bioutil -c
sub "Apple Watch unlock (Auto Unlock)"
byhand "System Settings, Touch ID & Password, Apple Watch"

# ==============================================================================
section software
sub "pending software updates (cached list only: --no-scan; nothing is installed)"
if [ "${OFFLINE}" = "1" ]; then
  SKIP_WHY="--offline given; softwareupdate may contact Apple"
  skipped softwareupdate -l --no-scan
else
  probe "" 120 softwareupdate -l --no-scan
fi
sub "Homebrew services"
if [ "${HARDEN}" = "1" ]; then
  skipped_root brew services list
else
  p brew services list
fi
sub "installed apps: signing team and Gatekeeper assessment"
app_summary() {
  local a="$1"
  sub "app: ${a}"
  probe f_codesign "${APP_TIMEOUT}" codesign -dv --verbose=2 -- "${a}"
  if [ "${OFFLINE}" = "1" ]; then
    SKIP_WHY="--offline given; a Gatekeeper assessment may contact Apple"
    skipped spctl --assess --no-cache -vv -- "${a}"
  else
    probe "" "${APP_TIMEOUT}" spctl --assess --no-cache -vv -- "${a}"
  fi
}
# uid_path PATH: sets UP to PATH with a /Users/<uid> prefix turned into that user's home; UP_UNKNOWN to the uid when none is listed.
uid_path() {
  local u i=0
  UP="$1"
  UP_UNKNOWN=""
  case "$1" in
    /Users/[0-9]*/*)
      u="${1#/Users/}"
      u="${u%%/*}"
      valid_uid "${u}" || return 0
      while [ "${i}" -lt "${#USER_UIDS[@]}" ]; do
        if [ "${USER_UIDS[${i}]}" = "${u}" ]; then
          UP="${USER_HOMES[${i}]}${1#/Users/"${u}"}"
          return 0
        fi
        i=$((i + 1))
      done
      UP_UNKNOWN="${u}"
      ;;
    *) ;;
  esac
  return 0
}
SCANNED="${NL}"
for a in "${SR}"/Applications/*.app; do
  [ -e "${a}" ] || continue
  app_summary "${a}"
  SCANNED="${SCANNED}${a}${NL}"
done
i=0
while [ "${i}" -lt "${#SCAN_NAMES[@]}" ]; do
  for a in "${SCAN_HOMES[${i}]}"/Applications/*.app; do
    [ -e "${a}" ] || continue
    app_summary "${a}"
    SCANNED="${SCANNED}${a}${NL}"
  done
  i=$((i + 1))
done
sub "apps and programs named by background items, TCC rows, firewall entries or launch items, not scanned above"
EXTRA="$(printf '%s\n' "${BTM_RAW}" "${TCC_RAW}" "${FW_RAW}" | f_app_paths 0; printf '%s\n' "${LAUNCH_PATHS}" | f_app_paths 1)"
N_EXTRA=0
set -f
IFS="${NL}"
for a in ${EXTRA}; do
  unset IFS
  # Background items can name a home by uid (/Users/501/...); the directory on disk carries the user name.
  uid_path "${a}"
  a="${UP}"
  case "${SCANNED}" in
    *"${NL}${a}${NL}"*) ;;
    *)
      SCANNED="${SCANNED}${a}${NL}"
      N_EXTRA=$((N_EXTRA + 1))
      if [ -e "${a}" ]; then
        app_summary "${a}"
      else
        sub "app: ${a}"
        # If this process cannot search the deepest existing parent directory, absence is not proven.
        if [ -n "${UP_UNKNOWN}" ]; then
          emit "NOT DETERMINED: the path names uid ${UP_UNKNOWN}, which is not a listed user, so its home is not known"
        else
          path_gone "${a}"
          if [ "$?" = "2" ]; then
            emit "NOT DETERMINED: cannot see the path: a parent directory is not searchable by this process"
          else
            emit "STALE: path does not exist (stale record)"
          fi
        fi
      fi
      ;;
  esac
  IFS="${NL}"
done
unset IFS
set +f
[ "${N_EXTRA}" != "0" ] || emit "NOTE: every named path was already scanned, or none was named (background items need root)"

# ==============================================================================
section summary
emit "probes: ${N_PROBES}"
emit "not-readable: ${N_NOTREAD}"
emit ""
emit "## end"
echo "mac-audit: done (${N_PROBES} probes, ${N_NOTREAD} not readable)" >&2
exit 0
