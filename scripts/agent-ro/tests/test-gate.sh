#!/usr/bin/env bash
# gate.sh with stubs: each allowed verb runs its fixed argv; everything else is refused unrun.
set -uo pipefail
unset CDPATH
fail=0
_pass() { echo "  PASS: $1"; }
_fail() {
  echo "  FAIL: $1" >&2
  fail=1
}

HERE="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${HERE}/.."
WORK="$(mktemp -d "${TMPDIR:-/tmp}/agent-ro-gate-test.XXXXXX")" || exit 1
[[ -d "${WORK}" ]] || exit 1
# Direct rm is safe here: WORK is a fresh mktemp dir, checked above.
trap 'rm -rf "${WORK:?}"' EXIT
mkdir -p "${WORK}/bin" "${WORK}/libexec"
LOG="${WORK}/calls"

# One logging stub for every binary the gate may run.
for b in launchctl sudo container pfctl env ls cat spindump; do
  cat >"${WORK}/bin/${b}" <<STUB
#!/usr/bin/env bash
echo "${b} \$*" >>"${LOG}"
STUB
done
# The log stub logs each argument in angle brackets, so one argument holding spaces stays one argument.
cat >"${WORK}/bin/log" <<STUB
#!/usr/bin/env bash
out="log"
for a in "\$@"; do out="\${out} <\${a}>"; done
echo "\${out}" >>"${LOG}"
STUB
cat >"${WORK}/bin/id" <<'STUB'
#!/usr/bin/env bash
if [[ "$#" -eq 1 && "$1" == "-u" ]]; then cat "${0%/*}/../uid"; exit 0; fi
if [[ "$1" == "-u" && "$2" == "andrewrich" ]]; then echo 501; exit 0; fi
exit 1
STUB
chmod +x "${WORK}/bin/"*
echo 0 >"${WORK}/uid"

# The gate reads binary paths only from its own config.sh; point them at stubs.
cp "${SRC}/gate.sh" "${WORK}/libexec/gate"
sed -e "s|^export AGENT_RO_LAUNCHCTL=.*|export AGENT_RO_LAUNCHCTL=\"${WORK}/bin/launchctl\"|" \
  -e "s|^export AGENT_RO_SUDO=.*|export AGENT_RO_SUDO=\"${WORK}/bin/sudo\"|" \
  -e "s|^export AGENT_RO_CONTAINER=.*|export AGENT_RO_CONTAINER=\"${WORK}/bin/container\"|" \
  -e "s|^export AGENT_RO_PFCTL=.*|export AGENT_RO_PFCTL=\"${WORK}/bin/pfctl\"|" \
  -e "s|^export AGENT_RO_ID=.*|export AGENT_RO_ID=\"${WORK}/bin/id\"|" \
  -e "s|^export AGENT_RO_ENV=.*|export AGENT_RO_ENV=\"${WORK}/bin/env\"|" \
  -e "s|^export AGENT_RO_LS=.*|export AGENT_RO_LS=\"${WORK}/bin/ls\"|" \
  -e "s|^export AGENT_RO_CAT=.*|export AGENT_RO_CAT=\"${WORK}/bin/cat\"|" \
  -e "s|^export AGENT_RO_SPINDUMP=.*|export AGENT_RO_SPINDUMP=\"${WORK}/bin/spindump\"|" \
  -e "s|^export AGENT_RO_LOG_BIN=.*|export AGENT_RO_LOG_BIN=\"${WORK}/bin/log\"|" \
  -e "s|^export AGENT_RO_DIAG_DIR=.*|export AGENT_RO_DIAG_DIR=\"${WORK}/diag\"|" \
  "${SRC}/config.sh" >"${WORK}/libexec/config.sh"
for v in LAUNCHCTL SUDO CONTAINER PFCTL ID ENV LS CAT SPINDUMP LOG_BIN; do
  grep -q "^export AGENT_RO_${v}=\"${WORK}/bin/" "${WORK}/libexec/config.sh" || _fail "test setup: config rewrite missed AGENT_RO_${v}"
done
grep -q "^export AGENT_RO_DIAG_DIR=\"${WORK}/diag\"" "${WORK}/libexec/config.sh" || _fail "test setup: config rewrite missed AGENT_RO_DIAG_DIR"
GATE="${WORK}/libexec/gate"

# Reports folder: one regular file, one symlink to a file outside it, one subdirectory.
mkdir -p "${WORK}/diag/subdir"
echo report >"${WORK}/diag/shutdown_stall_2026-12-15-075356_MiMOLETTE.shutdownStall"
echo report >"${WORK}/diag/SFA-rootNetworking.json_2026-12-15-063854_MiMOLETTE.diag"
echo "with space" >"${WORK}/diag/a b.diag"
echo secret >"${WORK}/secret"
ln -s "${WORK}/secret" "${WORK}/diag/link.diag"
D="${WORK}/diag"
STALL="shutdown_stall_2026-12-15-075356_MiMOLETTE.shutdownStall"
LONG="$(printf '%501s' '' | tr ' ' a)"
OK500="$(printf '%500s' '' | tr ' ' a)"

# allow NAME WANT_LOG_LINE ARGS...: exit 0 and exactly WANT_LOG_LINE logged.
allow() {
  local name="$1" want="$2"
  shift 2
  : >"${LOG}"
  if ! bash "${GATE}" "$@" >/dev/null 2>&1; then
    _fail "${name}: refused"
    return
  fi
  local got
  got="$(cat "${LOG}")"
  if [[ "${got}" == "${want}" ]]; then _pass "${name}"; else _fail "${name}: ran '${got}', want '${want}'"; fi
}
# refuse NAME ARGS...: non-zero exit and nothing run.
refuse() {
  local name="$1"
  shift
  : >"${LOG}"
  if bash "${GATE}" "$@" >/dev/null 2>&1; then
    _fail "${name}: allowed"
    return
  fi
  local ran
  ran="$(cat "${LOG}")"
  if [[ -n "${ran}" ]]; then _fail "${name}: refused but ran: ${ran}"; else _pass "${name}"; fi
}

W="${WORK}/bin"
OWNER_SUDO="sudo -n -u andrewrich -- ${W}/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin HOME=/Users/andrewrich USER=andrewrich LOGNAME=andrewrich"

echo "-- allowed verbs map to fixed argv"
allow "launchctl-print system" "launchctl print system" launchctl-print system
allow "launchctl-print gui/501" "launchctl print gui/501" launchctl-print gui/501
allow "launchctl-print user/501/label" "launchctl print user/501/com.example.job" launchctl-print user/501/com.example.job
allow "launchctl-print system/label" "launchctl print system/com.nightowlstudio.nos-runner-pf" launchctl-print system/com.nightowlstudio.nos-runner-pf
allow "launchctl-print-disabled system" "launchctl print-disabled system" launchctl-print-disabled system
# as_owner execs launchctl asuser; the stub logs that one call.
allow "launchctl-list runs as owner" "launchctl asuser 501 ${W}/sudo -n -u andrewrich -- ${W}/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin HOME=/Users/andrewrich USER=andrewrich LOGNAME=andrewrich ${W}/launchctl list" launchctl-list
allow "container ls" "launchctl asuser 501 ${W}/${OWNER_SUDO} ${W}/container ls" container ls
allow "container ls-all" "launchctl asuser 501 ${W}/${OWNER_SUDO} ${W}/container ls -a" container ls-all
allow "container system-status" "launchctl asuser 501 ${W}/${OWNER_SUDO} ${W}/container system status" container system-status
allow "container version" "launchctl asuser 501 ${W}/${OWNER_SUDO} ${W}/container --version" container version
allow "pfctl-show rules" "pfctl -s rules" pfctl-show rules
allow "pfctl-show anchors" "pfctl -s Anchors" pfctl-show anchors
allow "pfctl-show rules in anchor" "pfctl -a com.apple/nos-runner -s rules" pfctl-show rules com.apple/nos-runner
allow "diag-ls" "ls -lt ${D}" diag-ls
allow "diag-cat" "cat -- ${D}/${STALL}" diag-cat "${STALL}"
allow "diag-cat name with space" "cat -- ${D}/a b.diag" diag-cat "a b.diag"
allow "diag-spindump" "spindump -i ${D}/${STALL} -noFile -noBinary" diag-spindump "${STALL}"
allow "log-show-last" "log <show> <--style> <compact> <--last> <30m>" log-show-last 30m
allow "log-show-last 1d" "log <show> <--style> <compact> <--last> <1d>" log-show-last 1d
allow "log-show-last predicate is one argument" "log <show> <--style> <compact> <--last> <2h> <--predicate> <process == \"kernel\" AND eventMessage CONTAINS \"x y\">" log-show-last 2h 'process == "kernel" AND eventMessage CONTAINS "x y"'
allow "log-show-last predicate 500 chars" "log <show> <--style> <compact> <--last> <5m> <--predicate> <${OK500}>" log-show-last 5m "${OK500}"
allow "log-show-range" "log <show> <--style> <compact> <--start> <2026-12-15 07:00:00> <--end> <2026-12-15 08:00:00>" log-show-range "2026-12-15 07:00:00" "2026-12-15 08:00:00"
allow "log-show-range predicate is one argument" "log <show> <--style> <compact> <--start> <2026-12-15 07:00:00> <--end> <2026-12-15 08:00:00> <--predicate> <subsystem == \"a b\">" log-show-range "2026-12-15 07:00:00" "2026-12-15 08:00:00" 'subsystem == "a b"'

echo "-- help runs nothing"
: >"${LOG}"
if bash "${GATE}" help >/dev/null 2>&1 && [[ ! -s "${LOG}" ]]; then _pass "help"; else _fail "help"; fi

echo "-- refused"
refuse "no verb"
refuse "unknown verb" bootout system/x
refuse "launchctl-print other uid" launchctl-print gui/502
refuse "launchctl-print root gui" launchctl-print gui/0
refuse "launchctl-print nested path" launchctl-print gui/501/a/b
refuse "launchctl-print shell text" "launchctl-print" "system;id"
refuse "launchctl-print option" launchctl-print -h
refuse "launchctl-print empty" launchctl-print ""
refuse "launchctl-print two args" launchctl-print system gui/501
refuse "launchctl-print-disabled label" launchctl-print-disabled system/x
refuse "launchctl-list with args" launchctl-list gui/501
refuse "container exec" container exec mimolette-1 sh
refuse "container stop" container stop
refuse "container run" container run
refuse "container two words" container system stop
refuse "container shell text" container "ls; id"
refuse "pfctl flush" pfctl-show flush
refuse "pfctl -F" pfctl-show -F
refuse "pfctl anchor dotdot" pfctl-show rules ../x
refuse "pfctl anchor option" pfctl-show rules -F
refuse "pfctl three args" pfctl-show rules a b
refuse "help with args" help x

refuse "diag-ls with argument" diag-ls x
for v in diag-cat diag-spindump; do
  refuse "${v} no name" "${v}"
  refuse "${v} dotdot name" "${v}" "../x"
  refuse "${v} embedded dotdot" "${v}" "a..b"
  refuse "${v} slash name" "${v}" "a/b"
  refuse "${v} absolute name" "${v}" "${D}/${STALL}"
  refuse "${v} leading dash" "${v}" "-x"
  refuse "${v} leading dot" "${v}" ".hidden"
  refuse "${v} symlink name" "${v}" "link.diag"
  refuse "${v} directory name" "${v}" "subdir"
  refuse "${v} missing file" "${v}" "nope.diag"
  refuse "${v} empty name" "${v}" ""
  refuse "${v} shell text" "${v}" "a;id"
  refuse "${v} newline name" "${v}" $'a\nb'
  refuse "${v} two names" "${v}" "${STALL}" "a b.diag"
done

refuse "log-show-last no args" log-show-last
for d in 5 5x -1m 99999m 0 "" "1m;id" $'5m\n' "5 m" 5M; do
  refuse "log-show-last duration '${d}'" log-show-last "${d}"
done
refuse "log-show-last empty predicate" log-show-last 5m ""
refuse "log-show-last dash predicate" log-show-last 5m "--info"
refuse "log-show-last dash predicate single" log-show-last 5m "-x"
refuse "log-show-last 501-char predicate" log-show-last 5m "${LONG}"
refuse "log-show-last newline predicate" log-show-last 5m $'a\nb'
refuse "log-show-last tab predicate" log-show-last 5m $'a\tb'
refuse "log-show-last escape predicate" log-show-last 5m $'a\033b'
refuse "log-show-last three args" log-show-last 5m a b

refuse "log-show-range no args" log-show-range
refuse "log-show-range one arg" log-show-range "2026-12-15 07:00:00"
refuse "log-show-range date only" log-show-range "2026-12-15" "2026-12-16"
refuse "log-show-range bad start" log-show-range "2026-12-15T07:00:00" "2026-12-15 08:00:00"
refuse "log-show-range bad end" log-show-range "2026-12-15 07:00:00" "tomorrow"
refuse "log-show-range option start" log-show-range "-x" "2026-12-15 08:00:00"
refuse "log-show-range trailing text" log-show-range "2026-12-15 07:00:00 x" "2026-12-15 08:00:00"
refuse "log-show-range empty predicate" log-show-range "2026-12-15 07:00:00" "2026-12-15 08:00:00" ""
refuse "log-show-range dash predicate" log-show-range "2026-12-15 07:00:00" "2026-12-15 08:00:00" "-x"
refuse "log-show-range 501-char predicate" log-show-range "2026-12-15 07:00:00" "2026-12-15 08:00:00" "${LONG}"
refuse "log-show-range newline predicate" log-show-range "2026-12-15 07:00:00" "2026-12-15 08:00:00" $'a\nb'
refuse "log-show-range four args" log-show-range "2026-12-15 07:00:00" "2026-12-15 08:00:00" a b

echo "-- refuses to run unless root"
echo 501 >"${WORK}/uid"
refuse "not root" launchctl-print system
echo 0 >"${WORK}/uid"

echo "-- ignores binary paths from the environment"
: >"${LOG}"
AGENT_RO_LAUNCHCTL=/bin/false bash "${GATE}" launchctl-print system >/dev/null 2>&1
if grep -q "^launchctl print system$" "${LOG}"; then _pass "env cannot override binaries"; else _fail "env cannot override binaries"; fi

exit "${fail}"
