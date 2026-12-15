#!/bin/bash
# agentro's only sudo command: fixed-argv, read-only launchd, container, pf, diagnostic-report and log queries.
# Usage: sudo -n /usr/local/libexec/agent-ro/gate help
set -u
unset CDPATH
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

die() {
  echo "gate: $*" >&2
  exit 2
}

here="${BASH_SOURCE[0]%/*}"
[ "${here}" != "${BASH_SOURCE[0]}" ] || here="."
# shellcheck source=SCRIPTDIR/config.sh
. "${here}/config.sh" || die "cannot read ${here}/config.sh"

me=$("${AGENT_RO_ID}" -u) || die "cannot read uid"
[ "${me}" = "0" ] || die "run through sudo: sudo -n ${AGENT_RO_LIBEXEC}/gate <verb>"
ouid=$("${AGENT_RO_ID}" -u "${AGENT_RO_OWNER}") || die "no user ${AGENT_RO_OWNER}"
case "${ouid}" in '' | *[!0-9]*) die "bad uid for ${AGENT_RO_OWNER}: ${ouid}" ;; *) ;; esac

LABEL_RE='[A-Za-z0-9][A-Za-z0-9._-]*'

usage() {
  cat <<EOF
usage: sudo -n ${AGENT_RO_LIBEXEC}/gate <verb> [arg]
  launchctl-print <target>          target: system | gui/${ouid} | user/${ouid}, optionally /<label>
  launchctl-print-disabled <domain> domain: system | gui/${ouid} | user/${ouid}
  launchctl-list                    launchctl list, in ${AGENT_RO_OWNER}'s session
  container <what>                  what: ls | ls-all | image-ls | network-ls | system-status | system-property-list | version
  pfctl-show <what> [anchor]        what: rules | nat | states | info | anchors | tables
  diag-ls                           ls -lt of ${AGENT_RO_DIAG_DIR}
  diag-cat <name>                   print one file from ${AGENT_RO_DIAG_DIR}
  diag-spindump <name>              spindump -i of one file in ${AGENT_RO_DIAG_DIR}, text on stdout
  log-show-last <dur> [predicate]   log show --last; dur: 1-4 digits then m, h or d (30m)
  log-show-range <start> <end> [predicate]
                                    log show --start/--end; times: 'YYYY-MM-DD HH:MM:SS'
  help
EOF
}

# Run as the owner in his GUI session, clean env: container's XPC service answers only there.
as_owner() {
  # Start in /, not in a folder agentro controls.
  cd / || die "cannot cd /"
  exec "${AGENT_RO_LAUNCHCTL}" asuser "${ouid}" "${AGENT_RO_SUDO}" -n -u "${AGENT_RO_OWNER}" -- \
    "${AGENT_RO_ENV}" -i "PATH=/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin" \
    "HOME=${AGENT_RO_OWNER_HOME}" "USER=${AGENT_RO_OWNER}" "LOGNAME=${AGENT_RO_OWNER}" "$@"
}

domain_ok() {
  case "$1" in
    system | "gui/${ouid}" | "user/${ouid}") return 0 ;;
    *) return 1 ;;
  esac
}

target_ok() {
  local t="$1" d l
  if domain_ok "${t}"; then return 0; fi
  d="${t%/*}"
  l="${t##*/}"
  domain_ok "${d}" || return 1
  [[ "${l}" =~ ^${LABEL_RE}$ ]]
}

# A diagnostic-report name: one plain file name, no path parts.
diag_file() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._\ -]*$ ]] || die "name not allowed: $1"
  case "$1" in *..*) die "name not allowed: $1" ;; *) ;; esac
  # No symlinks: the gate runs as root, so a link in this folder would read any file.
  [ ! -L "${AGENT_RO_DIAG_DIR}/$1" ] || die "not a regular file: $1"
  [ -f "${AGENT_RO_DIAG_DIR}/$1" ] || die "no such report: $1"
}

# A log predicate is one argument: not empty, no leading dash, at most 500 characters, no control characters.
predicate_ok() {
  [ -n "$1" ] || die "predicate is empty"
  case "$1" in -*) die "predicate must not start with -" ;; *) ;; esac
  [ "${#1}" -le 500 ] || die "predicate longer than 500 characters"
  case "$1" in *[[:cntrl:]]*) die "predicate has a control character" ;; *) ;; esac
}

TIME_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}$'

[ "$#" -ge 1 ] || {
  usage >&2
  exit 2
}
verb="$1"
shift

case "${verb}" in
  help | -h | --help)
    [ "$#" -eq 0 ] || die "help takes no arguments"
    usage
    exit 0
    ;;
  launchctl-print)
    [ "$#" -eq 1 ] || die "launchctl-print takes one target"
    target_ok "$1" || die "target not allowed: $1"
    exec "${AGENT_RO_LAUNCHCTL}" print "$1"
    ;;
  launchctl-print-disabled)
    [ "$#" -eq 1 ] || die "launchctl-print-disabled takes one domain"
    domain_ok "$1" || die "domain not allowed: $1"
    exec "${AGENT_RO_LAUNCHCTL}" print-disabled "$1"
    ;;
  launchctl-list)
    [ "$#" -eq 0 ] || die "launchctl-list takes no arguments"
    as_owner "${AGENT_RO_LAUNCHCTL}" list
    ;;
  container)
    [ "$#" -eq 1 ] || die "container takes one of: ls ls-all image-ls network-ls system-status system-property-list version"
    case "$1" in
      ls) as_owner "${AGENT_RO_CONTAINER}" ls ;;
      ls-all) as_owner "${AGENT_RO_CONTAINER}" ls -a ;;
      image-ls) as_owner "${AGENT_RO_CONTAINER}" image ls ;;
      network-ls) as_owner "${AGENT_RO_CONTAINER}" network ls ;;
      system-status) as_owner "${AGENT_RO_CONTAINER}" system status ;;
      system-property-list) as_owner "${AGENT_RO_CONTAINER}" system property list ;;
      version) as_owner "${AGENT_RO_CONTAINER}" --version ;;
      *) die "container query not allowed: $1" ;;
    esac
    ;;
  pfctl-show)
    [ "$#" -ge 1 ] && [ "$#" -le 2 ] || die "pfctl-show takes <what> [anchor]"
    case "$1" in
      rules | nat | states | info | anchors | tables) ;;
      *) die "pfctl query not allowed: $1" ;;
    esac
    what="$1"
    [ "${what}" = anchors ] && what=Anchors
    [ "${what}" = tables ] && what=Tables
    if [ "$#" -eq 2 ]; then
      [[ "$2" =~ ^[A-Za-z0-9_][A-Za-z0-9._/-]*$ ]] || die "anchor not allowed: $2"
      case "$2" in *..*) die "anchor not allowed: $2" ;; *) ;; esac
      exec "${AGENT_RO_PFCTL}" -a "$2" -s "${what}"
    fi
    exec "${AGENT_RO_PFCTL}" -s "${what}"
    ;;
  diag-ls)
    [ "$#" -eq 0 ] || die "diag-ls takes no arguments"
    exec "${AGENT_RO_LS}" -lt "${AGENT_RO_DIAG_DIR}"
    ;;
  diag-cat)
    [ "$#" -eq 1 ] || die "diag-cat takes one file name"
    diag_file "$1"
    exec "${AGENT_RO_CAT}" -- "${AGENT_RO_DIAG_DIR}/$1"
    ;;
  diag-spindump)
    [ "$#" -eq 1 ] || die "diag-spindump takes one file name"
    diag_file "$1"
    # -noFile: spindump writes nothing (plain -stdout also writes a report under /tmp). -noBinary: text only.
    exec "${AGENT_RO_SPINDUMP}" -i "${AGENT_RO_DIAG_DIR}/$1" -noFile -noBinary
    ;;
  log-show-last)
    [ "$#" -ge 1 ] && [ "$#" -le 2 ] || die "log-show-last takes <duration> [predicate]"
    [[ "$1" =~ ^[0-9]{1,4}[mhd]$ ]] || die "duration not allowed: $1"
    if [ "$#" -eq 2 ]; then
      predicate_ok "$2"
      exec "${AGENT_RO_LOG_BIN}" show --style compact --last "$1" --predicate "$2"
    fi
    exec "${AGENT_RO_LOG_BIN}" show --style compact --last "$1"
    ;;
  log-show-range)
    [ "$#" -ge 2 ] && [ "$#" -le 3 ] || die "log-show-range takes <start> <end> [predicate]"
    [[ "$1" =~ ${TIME_RE} ]] || die "start not allowed: $1"
    [[ "$2" =~ ${TIME_RE} ]] || die "end not allowed: $2"
    if [ "$#" -eq 3 ]; then
      predicate_ok "$3"
      exec "${AGENT_RO_LOG_BIN}" show --style compact --start "$1" --end "$2" --predicate "$3"
    fi
    exec "${AGENT_RO_LOG_BIN}" show --style compact --start "$1" --end "$2"
    ;;
  *)
    usage >&2
    die "verb not allowed: ${verb}"
    ;;
esac
