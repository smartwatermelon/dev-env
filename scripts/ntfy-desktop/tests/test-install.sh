#!/usr/bin/env bash
# install.sh in a fake HOME with stub id, launchctl, install, rm and sleep: refusals, topic copy, idempotence, uninstall.
set -uo pipefail
unset CDPATH
unset ID_BIN LAUNCHCTL_BIN INSTALL_BIN RM_BIN CMP_BIN SLEEP_BIN NTFY_TOPIC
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
check_not() {
  local name="$1"
  shift
  if "$@"; then _fail "${name}"; else _pass "${name}"; fi
}
check_eq() {
  if [[ "$2" == "$3" ]]; then _pass "$1"; else _fail "$1 (got '$2', want '$3')"; fi
}
check_has() {
  if grep -Fq -- "$3" "$2" 2>/dev/null; then _pass "$1"; else _fail "$1"; fi
}
check_lacks() {
  if grep -Fq -- "$3" "$2" 2>/dev/null; then _fail "$1"; else _pass "$1"; fi
}

HERE="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$(CDPATH='' cd "${HERE}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/ntfy-desktop-install-test.XXXXXX")" || exit 1
[[ -d "${WORK}" ]] || exit 1
trap 'rm -rf "${WORK:?}"' EXIT
B="${WORK}/bin"
mkdir -p "${B}"
TOPIC="tst-topic-4b2d81aa"

cat >"${B}/id" <<'STUB'
#!/usr/bin/env bash
echo "${STUB_UID:-501}"
STUB
# launchctl: print succeeds while the "loaded" flag exists; bootstrap sets it, bootout clears it.
cat >"${B}/launchctl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${STUB_DIR}/launchctl"
case "$1" in
  print) [[ -f "${STUB_DIR}/loaded" ]] ;;
  bootout) /bin/rm -f "${STUB_DIR}/loaded" ;;
  bootstrap)
    if [[ -n "${STUB_BOOTSTRAP_FAIL:-}" ]]; then exit 5; fi
    : >"${STUB_DIR}/loaded"
    ;;
  *) exit 64 ;;
esac
STUB
# install: refuses a destination outside HOME, then copies (or makes the directory).
cat >"${B}/install" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${STUB_DIR}/install"
mode="" dir=0 args=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -m) mode="$2"; shift 2 ;;
    -d) dir=1; shift ;;
    *) args+=("$1"); shift ;;
  esac
done
dst="${args[${#args[@]}-1]}"
case "${dst}" in "${HOME}"/*) ;; *) echo "stub install: destination outside HOME: ${dst}" >&2; exit 9 ;; esac
if [[ "${dir}" == 1 ]]; then /bin/mkdir -p "${dst}" && chmod "${mode:-0755}" "${dst}"; exit; fi
/bin/cp "${args[0]}" "${dst}" && chmod "${mode:-0755}" "${dst}"
STUB
# rm: logs; removes only paths under the fake HOME.
cat >"${B}/rm" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${STUB_DIR}/rm"
for a in "$@"; do
  case "${a}" in -f) ;; "${HOME}"/*) /bin/rm -f "${a}" ;; *) echo "stub rm: outside HOME: ${a}" >&2; exit 9 ;; esac
done
STUB
cat >"${B}/sleep" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${STUB_DIR}/sleep"
STUB
# The installer only checks that these exist.
for t in curl jq osascript; do printf '#!/usr/bin/env bash\nexit 0\n' >"${B}/${t}"; done
chmod +x "${B}"/*

setup() {
  H="${WORK}/home.$1"
  S="${WORK}/stub.$1"
  mkdir -p "${H}" "${S}"
  OUT="${S}/out"
}
write_env() {
  mkdir -p "${H}/.config/ntfy-desktop"
  printf '%s\n' "$@" >"${H}/.config/ntfy-desktop/env"
  chmod 600 "${H}/.config/ntfy-desktop/env"
}
# run_inst [ARGS]: install.sh from SRC_DIR (default the repo copy), every system command stubbed.
run_inst() {
  HOME="${H}" STUB_DIR="${S}" PATH="${B}:${PATH}" \
    ID_BIN="${B}/id" LAUNCHCTL_BIN="${B}/launchctl" INSTALL_BIN="${B}/install" RM_BIN="${B}/rm" SLEEP_BIN="${B}/sleep" \
    /bin/bash "${SRC_DIR:-${SRC}}/install.sh" "$@" >"${OUT}" 2>&1
}
count() { grep -c -- "$2" "$1" 2>/dev/null || true; }
perms() {
  local p
  p="$(ls -ln "$1")"
  p="${p%% *}"
  printf '%s' "${p%[@+.]}"
}

echo "-- refusals"
setup root
write_env "NTFY_TOPIC=${TOPIC}"
STUB_UID=0 run_inst
check "root is refused" [ $? -ne 0 ]
check_has "root refusal says why" "${OUT}" "not root"
check_not "root: launchctl never ran" test -f "${S}/launchctl"

setup badarg
write_env "NTFY_TOPIC=${TOPIC}"
run_inst --force
check "unknown argument is refused" [ $? -ne 0 ]
check_not "unknown argument: nothing installed" test -f "${S}/install"

setup noenv
run_inst
check "no env file and no runner env is refused" [ $? -ne 0 ]
check_has "no env file names the runbook" "${OUT}" "docs/runbooks/ntfy-desktop.md"
check_lacks "no env file: launchctl never bootstrapped" "${S}/launchctl" bootstrap

setup mode
write_env "NTFY_TOPIC=${TOPIC}"
chmod 640 "${H}/.config/ntfy-desktop/env"
run_inst
check "group-readable env file is refused" [ $? -ne 0 ]
check_not "bad mode: nothing installed" test -f "${S}/install"

setup badtopic
write_env 'NTFY_TOPIC=x y'
run_inst
check "topic with a space is refused" [ $? -ne 0 ]

echo "-- topic copied from the runner env file (MIMOLETTE)"
setup copy
mkdir -p "${H}/.config/nos-runner"
printf 'SWM_X_S=1\nNTFY_TOPIC=%s\nOTHER=secretish\n' "${TOPIC}" >"${H}/.config/nos-runner/env"
chmod 600 "${H}/.config/nos-runner/env"
run_inst
check "copy: install succeeds" [ $? -eq 0 ]
check_eq "copy: new env file holds only the topic line" "$(cat "${H}/.config/ntfy-desktop/env")" "NTFY_TOPIC=${TOPIC}"
check_eq "copy: new env file is mode 600" "$(perms "${H}/.config/ntfy-desktop/env")" "-rw-------"
check_lacks "copy: output never shows the topic" "${OUT}" "${TOPIC}"

echo "-- fresh install"
setup fresh
write_env "NTFY_TOPIC=${TOPIC}"
run_inst
check "fresh: exit 0" [ $? -eq 0 ]
P="${H}/Library/LaunchAgents/com.smartwatermelon.ntfy-desktop.plist"
check "fresh: plist installed" test -f "${P}"
check "fresh: script installed" cmp -s "${SRC}/subscribe.sh" "${H}/.local/libexec/ntfy-desktop/subscribe.sh"
check_has "fresh: plist points at the installed script" "${P}" "<string>${H}/.local/libexec/ntfy-desktop/subscribe.sh</string>"
check_has "fresh: log path rendered" "${P}" "<string>${H}/Library/Logs/ntfy-desktop.log</string>"
check_lacks "fresh: no placeholder left" "${P}" "@"
check_lacks "fresh: plist never holds the topic" "${P}" "${TOPIC}"
check_has "fresh: bootstrap into the gui domain" "${S}/launchctl" "bootstrap gui/501 ${P}"
check_lacks "fresh: nothing to boot out" "${S}/launchctl" "bootout"
check_lacks "fresh: output never shows the topic" "${OUT}" "${TOPIC}"
check_not "fresh: rm never ran" test -f "${S}/rm"
if command -v plutil >/dev/null 2>&1; then
  check "fresh: plist is valid (plutil)" plutil -lint -s "${P}"
fi

echo "-- second run is a no-op"
run_inst
check "rerun: exit 0" [ $? -eq 0 ]
check_has "rerun: says nothing to do" "${OUT}" "nothing to do"
check_eq "rerun: still one bootstrap" "$(count "${S}/launchctl" bootstrap)" 1
check_eq "rerun: no bootout" "$(count "${S}/launchctl" bootout)" 0

echo "-- loaded job missing: reinstall loads it"
/bin/rm -f "${S}/loaded"
run_inst
check_eq "unloaded: bootstrapped again" "$(count "${S}/launchctl" bootstrap)" 2

echo "-- changed script: update reloads"
setup update
write_env "NTFY_TOPIC=${TOPIC}"
mkdir -p "${WORK}/src.update/launchd"
cp "${SRC}/install.sh" "${SRC}/subscribe.sh" "${WORK}/src.update/"
cp "${SRC}/launchd/"*.plist "${WORK}/src.update/launchd/"
SRC_DIR="${WORK}/src.update" run_inst
printf '# changed\n' >>"${WORK}/src.update/subscribe.sh"
SRC_DIR="${WORK}/src.update" run_inst
check "update: exit 0" [ $? -eq 0 ]
check_eq "update: booted out the old job" "$(count "${S}/launchctl" bootout)" 1
check_eq "update: bootstrapped twice in all" "$(count "${S}/launchctl" bootstrap)" 2
check "update: new script in place" cmp -s "${WORK}/src.update/subscribe.sh" "${H}/.local/libexec/ntfy-desktop/subscribe.sh"

echo "-- bootstrap failure"
setup bsfail
write_env "NTFY_TOPIC=${TOPIC}"
STUB_BOOTSTRAP_FAIL=1 run_inst
check "bootstrap failure exits non-zero" [ $? -ne 0 ]
check_has "bootstrap failure is reported" "${OUT}" "bootstrap failed"

echo "-- uninstall"
setup uninst
write_env "NTFY_TOPIC=${TOPIC}"
run_inst
run_inst --uninstall
check "uninstall: exit 0" [ $? -eq 0 ]
check_has "uninstall: booted out" "${S}/launchctl" "bootout gui/501/com.smartwatermelon.ntfy-desktop"
check_eq "uninstall: rm got exactly the plist and the script" "$(cat "${S}/rm")" \
  "-f ${H}/Library/LaunchAgents/com.smartwatermelon.ntfy-desktop.plist ${H}/.local/libexec/ntfy-desktop/subscribe.sh"
check_not "uninstall: plist gone" test -f "${H}/Library/LaunchAgents/com.smartwatermelon.ntfy-desktop.plist"
check "uninstall: config with the topic is kept" test -f "${H}/.config/ntfy-desktop/env"
run_inst --uninstall
check "uninstall twice: exit 0" [ $? -eq 0 ]
check_eq "uninstall twice: no second bootout" "$(count "${S}/launchctl" bootout)" 1

exit "${fail}"
