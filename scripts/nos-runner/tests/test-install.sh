#!/usr/bin/env bash
# install.sh and update.sh in a fake HOME with stub id, launchctl, cp, mv and git: libexec copy, plists, idempotence, restarts.
set -uo pipefail
unset CDPATH
# The caller's environment must not reach real paths or change the rendered values.
unset NOS_ORG NOS_SLOTS NOS_CPUS NOS_MEMORY NOS_LABEL NOS_IMAGE NOS_SHUTDOWN_MAX_S NOS_STATE_DIR NOS_ENV_FILE NOS_CLONE NOS_FROM_UPDATER
unset NTFY_TOPIC NTFY_BASE CONTAINER_BIN CURL_BIN NOS_UPDATE_STALE_S NOS_UPDATE_ALERT_AFTER
fail=0
_pass() { echo "  PASS: $1"; }
_fail() { echo "  FAIL: $1" >&2; fail=1; }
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

HERE="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL="${HERE}/../install.sh"
UPDATE="${HERE}/../update.sh"
WORK="${TMPDIR:-/tmp}/nos-install-test-$$"
mkdir -p "${WORK}/bin"
trap 'rm -rf "${WORK:?}"' EXIT

cat >"${WORK}/bin/id" <<'STUB'
#!/usr/bin/env bash
echo "${STUB_UID:-501}"
STUB
cat >"${WORK}/bin/launchctl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${STUB_LOG}/launchctl"
# Record the planned-stop marker as the job would see it on SIGTERM.
pm="${HOME}/.local/state/nos-runner/planned-stop"
if [[ "$1" == bootout && -f "${pm}" ]]; then echo "$2 $(cat "${pm}")" >>"${STUB_LOG}/planned"; fi
if [[ "$1" == bootstrap && -n "${STUB_BOOTSTRAP_FAIL:-}" ]]; then exit 5; fi
if [[ "$1" == kill && -n "${STUB_KICK_FAIL:-}" ]]; then exit 6; fi
# print: the job stays loaded for STUB_LOADED_PRINTS calls after bootout (a draining supervisor), then is gone (113).
if [[ "$1" == print ]]; then
  n="$(cat "${STUB_LOG}/loaded" 2>/dev/null || echo "${STUB_LOADED_PRINTS:-0}")"
  if [[ "${n}" -gt 0 ]]; then
    echo "$((n - 1))" >"${STUB_LOG}/loaded"
    exit 0
  fi
  exit 113
fi
exit 0
STUB
cat >"${WORK}/bin/sleep" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${STUB_LOG}/sleep"
STUB
# cp and mv log their arguments, then delegate to the real binary.
cat >"${WORK}/bin/cp" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${STUB_LOG}/cp"
exec /bin/cp "$@"
STUB
cat >"${WORK}/bin/mv" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${STUB_LOG}/mv"
exec /bin/mv "$@"
STUB
cat >"${WORK}/bin/container" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${STUB_LOG}/container"
case "$1 $2" in
"image inspect") exit "${STUB_INSPECT_RC:-0}" ;;
build*) exit "${STUB_BUILD_RC:-0}" ;;
esac
exit 0
STUB
cat >"${WORK}/bin/curl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${STUB_LOG}/curl"
cat >>"${STUB_LOG}/curl.stdin"
if [[ -n "${STUB_CURL_FAIL:-}" ]]; then exit 22; fi
STUB
cat >"${WORK}/bin/git" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${STUB_LOG}/git"
case " $* " in
*" fetch "*) exit "${STUB_PULL_RC:-0}" ;;
*" merge "*) exit "${STUB_MERGE_RC:-0}" ;;
*" rev-parse HEAD"*) echo "${STUB_HEAD:-}" ;;
*" rev-parse origin/main"*) echo "${STUB_REMOTE:-}" ;;
*" log "*) echo "${STUB_REV-rev1}" ;;
esac
STUB
cat >"${WORK}/bin/bash-install" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${STUB_LOG}/install-run"
exit "${STUB_INSTALL_RC:-0}"
STUB
# rm stub for update.sh: removes only files under this test's WORK dir.
cat >"${WORK}/bin/rm-stub" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${STUB_LOG}/rm"
for a in "$@"; do
  case "${a}" in -*) ;; "${STUB_WORK}"/*) ;; *) echo "stub rm: outside WORK: ${a}" >&2; exit 9 ;; esac
done
exec /bin/rm "$@"
STUB
# sleep stub for update.sh: logs; STUB_SLEEP_RELEASE=1 makes the other updater finish (its lock file goes away).
cat >"${WORK}/bin/sleep-stub" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${STUB_LOG}/sleep"
if [[ -n "${STUB_SLEEP_RELEASE:-}" ]]; then /bin/rm -f "${CLONE_LOCK}"; fi
exit 0
STUB
chmod +x "${WORK}"/bin/*

new_home() {
  rm -rf "${WORK:?}/home" "${WORK:?}/log"
  mkdir -p "${WORK}/home" "${WORK}/log"
}
run_install() {
  HOME="${WORK}/home" STUB_LOG="${WORK}/log" ID_BIN="${WORK}/bin/id" LAUNCHCTL_BIN="${WORK}/bin/launchctl" \
    CP_BIN="${WORK}/bin/cp" MV_BIN="${WORK}/bin/mv" CONTAINER_BIN="${WORK}/bin/container" CURL_BIN="${WORK}/bin/curl" \
    SLEEP_BIN="${WORK}/bin/sleep" bash "${INSTALL}" >"${WORK}/out" 2>"${WORK}/err"
}
run_update() {
  HOME="${WORK}/home" STUB_LOG="${WORK}/log" STUB_WORK="${WORK}" GIT_BIN="${WORK}/bin/git" BASH_BIN="${WORK}/bin/bash-install" \
    RM_BIN="${WORK}/bin/rm-stub" CURL_BIN="${WORK}/bin/curl" NOS_CLONE="${WORK}/clone" \
    SLEEP_BIN="${WORK}/bin/sleep-stub" CLONE_LOCK="${WORK}/lock" CLONE_LOCK_WAIT_S=3 bash "${UPDATE}" >"${WORK}/out" 2>"${WORK}/err"
}
lib="${WORK}/home/.local/libexec/nos-runner"
agents="${WORK}/home/Library/LaunchAgents"
sup="${agents}/com.nightowlstudio.nos-runner.plist"
upd="${agents}/com.nightowlstudio.nos-runner-update.plist"
LC="${WORK}/log/launchctl"
# plutil exists only on macOS; elsewhere the lint check is a no-op.
if command -v plutil >/dev/null 2>&1; then LINT=(plutil -lint -s); else LINT=(true); fi

echo "-- first install"
new_home
rc=0
run_install || rc=$?
check "first install exits 0" test "${rc}" -eq 0
check "install_copies_to_libexec_not_volumes: supervisor.sh" test -x "${lib}/supervisor.sh"
check "install_copies_to_libexec_not_volumes: config.sh" test -f "${lib}/config.sh"
check "install_copies_to_libexec_not_volumes: github-app.sh" test -f "${lib}/github-app.sh"
check "install_copies_to_libexec_not_volumes: update.sh" test -x "${lib}/update.sh"
check_not "libexec has no tests dir" test -e "${lib}/tests"
check_not "libexec has no image dir" test -e "${lib}/image"
check_not "libexec has no net dir" test -e "${lib}/net"
check_not "install_copies_to_libexec_not_volumes: no /Volumes in plists" grep -q /Volumes "${sup}" "${upd}"
check "plists_use_bin_bash: supervisor" grep -qF -- '<string>/bin/bash</string>' "${sup}"
check "plists_use_bin_bash: supervisor runs libexec copy" grep -qF -- "<string>${lib}/supervisor.sh</string>" "${sup}"
check "plists_use_bin_bash: supervisor passes run" grep -qF -- '<string>run</string>' "${sup}"
check "plists_use_bin_bash: updater" grep -qF -- '<string>/bin/bash</string>' "${upd}"
check "plists_use_bin_bash: updater runs libexec copy" grep -qF -- "<string>${lib}/update.sh</string>" "${upd}"
check "supervisor PATH has /opt/homebrew/bin" grep -qF -- '<string>/opt/homebrew/bin:' "${sup}"
check "supervisor logs to Library/Logs" grep -qF -- "${WORK}/home/Library/Logs/nos-runner.log" "${sup}"
check "updater logs to Library/Logs" grep -qF -- "${WORK}/home/Library/Logs/nos-runner-update.log" "${upd}"
check "updater StartInterval 600" grep -qF -- '<integer>600</integer>' "${upd}"
check "supervisor KeepAlive true" grep -qF -- '<key>KeepAlive</key>' "${sup}"
check_not "no @ placeholder left in supervisor plist" grep -q '@[A-Z_]*@' "${sup}"
check_not "no @ placeholder left in updater plist" grep -q '@[A-Z_]*@' "${upd}"
check "supervisor plist lints" "${LINT[@]}" "${sup}"
check "updater plist lints" "${LINT[@]}" "${upd}"
check "bootstrap supervisor" grep -qF -- "bootstrap gui/501 ${sup}" "${LC}"
check "bootstrap updater" grep -qF -- "bootstrap gui/501 ${upd}" "${LC}"
check_not "first install does not HUP" grep -qF -- "kill SIGHUP" "${LC}"
check "warns when NTFY_TOPIC is unset" grep -qF -- 'no NTFY_TOPIC' "${WORK}/err"
check_not "no NTFY_TOPIC key without a topic" grep -qF -- '<key>NTFY_TOPIC</key>' "${sup}"
check_not "no NTFY_TOPIC key in the updater plist without a topic" grep -qF -- '<key>NTFY_TOPIC</key>' "${upd}"

echo "-- ExitTimeOut follows config.sh"
expected="$(bash -c 'source "$1/config.sh" && echo "${NOS_SHUTDOWN_MAX_S}"' _ "${HERE}/..")"
check "plist_exit_timeout_matches_shutdown_max: config default" grep -qF -- "<integer>${expected}</integer>" "${sup}"
check "plist_exit_timeout_matches_shutdown_max: default exceeds 30" test "${expected}" -gt 30
new_home
NOS_SHUTDOWN_MAX_S=4321 run_install
check "plist_exit_timeout_matches_shutdown_max: env override" grep -qF -- '<integer>4321</integer>' "${sup}"
check_not "image_tag_not_in_plist: no NOS_IMAGE key" grep -qF -- '<key>NOS_IMAGE</key>' "${sup}"
check "image_tag_in_libexec: version plus content hash" grep -qxE -- 'nos-runner:[0-9.]+-[0-9a-f]{12}' "${lib}/image.tag"
# cfg_tag DIR: NOS_IMAGE as config.sh in DIR resolves it, with no env override.
cfg_tag() { bash -c 'unset NOS_IMAGE; source "$1/config.sh" && printf "%s" "${NOS_IMAGE}"' _ "$1"; }
libtag="$(cat "${lib}/image.tag")"
srctag="$(cfg_tag "${HERE}/..")"
readtag="$(cfg_tag "${lib}")"
check "image_tag_in_libexec: matches the source tree" test "${libtag}" = "${srctag}"
check "image_tag_in_libexec: config.sh in libexec reads it" test "${readtag}" = "${libtag}"
mkdir -p "${WORK}/badlib" && cp "${lib}/config.sh" "${WORK}/badlib/" && echo "garbage" >"${WORK}/badlib/image.tag"
badtag="$(cfg_tag "${WORK}/badlib")"
check "image_tag_in_libexec: a malformed tag leaves NOS_IMAGE empty" test -z "${badtag}"

echo "-- image tag"
# tag_of DIR [SHA256SUM_BIN] [SHASUM_BIN]: NOS_IMAGE as config.sh in DIR derives it.
tag_of() {
  (
    unset NOS_IMAGE
    if [[ -n "${2:-}" ]]; then export SHA256SUM_BIN="$2"; fi
    if [[ -n "${3:-}" ]]; then export SHASUM_BIN="$3"; fi
    bash -c 'source "$1/config.sh" && printf "%s" "${NOS_IMAGE}"' _ "$1"
  )
}
tree="${WORK}/tree"
rm -rf "${tree:?}"
mkdir -p "${tree}"
cp -R "${HERE}/../config.sh" "${HERE}/../image" "${tree}/"
t1="$(tag_of "${tree}")"
t2="$(tag_of "${tree}")"
treal="$(tag_of "${HERE}/..")"
check "image_tag_stable_when_unchanged: form version-12hex" grep -qE '^nos-runner:[0-9.]+-[0-9a-f]{12}$' <<<"${t1}"
check "image_tag_stable_when_unchanged: same tag twice" test "${t1}" = "${t2}"
check "image_tag_stable_when_unchanged: a copy elsewhere gives the same tag" test "${t1}" = "${treal}"
touch -t 202001010000 "${tree}/image/entrypoint.sh"
t3="$(tag_of "${tree}")"
check "image_tag_stable_when_unchanged: mtime alone changes nothing" test "${t1}" = "${t3}"
echo "# changed" >>"${tree}/image/entrypoint.sh"
t4="$(tag_of "${tree}")"
check "image_tag_changes_with_entrypoint: tag differs" test "${t1}" != "${t4}"
check "image_tag_changes_with_entrypoint: version part kept" test "${t1%-*}" = "${t4%-*}"
echo "x" >"${tree}/image/new-file"
t5="$(tag_of "${tree}")"
check "image tag changes with a new image/ file" test "${t4}" != "${t5}"
# Both tools give the same digest, so GNU and macOS hosts agree on the tag.
cat >"${WORK}/bin/nohash" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
chmod +x "${WORK}/bin/nohash"
if command -v sha256sum >/dev/null 2>&1 && command -v shasum >/dev/null 2>&1; then
  tg="$(tag_of "${tree}" "" "${WORK}/bin/nohash")"
  tm="$(tag_of "${tree}" no-such-sha256sum)"
  check "image tag: sha256sum and shasum agree" test -n "${tg}" -a "${tg}" = "${tm}"
fi
tf="$(tag_of "${tree}" "${WORK}/bin/nohash" "${WORK}/bin/nohash")"
check "image tag: a failed hash leaves NOS_IMAGE empty, never a bare version" test -z "${tf}"

echo "-- idempotent"
new_home
run_install
rm -f "${WORK}/log/launchctl"
run_install
check "install_is_idempotent: second run exits 0" test "$?" -eq 0
check_not "install_is_idempotent: no launchctl call at all" test -s "${WORK}/log/launchctl"

echo "-- image change"
new_home
run_install
cp "${sup}" "${WORK}/sup-before"
rm -f "${WORK}/log/launchctl"
NOS_IMAGE="nos-runner:9.9.9-0123456789ab" run_install
check "image_change_sends_hup: exit 0" test "$?" -eq 0
check "image_change_sends_hup: kill SIGHUP" grep -qF -- "kill SIGHUP gui/501/com.nightowlstudio.nos-runner" "${LC}"
check_not "image_change_sends_hup: no bootout (SIGTERM would fail over)" grep -qF -- "bootout" "${LC}"
check "image_change_sends_hup: plist unchanged" cmp -s "${sup}" "${WORK}/sup-before"
check "image_change_sends_hup: new tag written" grep -qxF -- "nos-runner:9.9.9-0123456789ab" "${lib}/image.tag"
check_not "image_change_sends_hup: marker cleared" test -e "${WORK}/home/.local/state/nos-runner/pending/restart"

echo "-- script change"
new_home
run_install
echo "# changed" >>"${lib}/supervisor.sh"
ln "${lib}/supervisor.sh" "${WORK}/old-inode"
rm -f "${WORK}/log/launchctl" "${WORK}/log/mv"
run_install
check "script_change_sends_hup: kill SIGHUP" grep -qF -- "kill SIGHUP gui/501/com.nightowlstudio.nos-runner" "${LC}"
check_not "script_change_sends_hup: no bootstrap" grep -qF -- bootstrap "${LC}"
check_not "script_change_sends_hup: no bootout" grep -qF -- bootout "${LC}"
check_not "install_replaces_files_by_new_inode: same file as before" test "${WORK}/old-inode" -ef "${lib}/supervisor.sh"
check "install_replaces_files_by_new_inode: mv onto libexec file" grep -qF -- "${lib}/supervisor.sh" "${WORK}/log/mv"
check "changed file restored to the source" cmp -s "${lib}/supervisor.sh" "${HERE}/../supervisor.sh"
echo "# changed" >>"${lib}/update.sh"
rm -f "${WORK}/log/launchctl"
run_install
check_not "update.sh change alone does not restart the supervisor" test -s "${WORK}/log/launchctl"

echo "-- plist change"
new_home
run_install
echo "<!-- stale -->" >>"${sup}"
echo "# changed" >>"${lib}/supervisor.sh"
rm -f "${WORK}/log/launchctl" "${WORK}/log/planned"
run_install
check "plist change: bootout" grep -qF -- "bootout gui/501/com.nightowlstudio.nos-runner" "${LC}"
check "plist change: bootstrap" grep -qF -- "bootstrap gui/501 ${sup}" "${LC}"
check_not "plist change: no HUP" grep -qF -- "kill SIGHUP" "${LC}"
check "planned_stop_marker: present at the supervisor's bootout" grep -qE -- "^gui/501/com.nightowlstudio.nos-runner [0-9]+$" "${WORK}/log/planned"
planned_n="$(wc -l <"${WORK}/log/planned")"
check "planned_stop_marker: written for that bootout only" test "${planned_n}" -eq 1
check_not "planned_stop_marker: removed after the reload" test -e "${WORK}/home/.local/state/nos-runner/planned-stop"
check_not "plist change: updater untouched" grep -qF -- "${upd}" "${LC}"

echo "-- NTFY_TOPIC"
new_home
NTFY_TOPIC=topic-abc.123 run_install
check "topic from env lands in the supervisor plist" grep -qF -- '<string>topic-abc.123</string>' "${sup}"
check "topic from env is saved to the env file" grep -qF -- 'NTFY_TOPIC=topic-abc.123' "${WORK}/home/.config/nos-runner/env"
check "topic plist lints" "${LINT[@]}" "${sup}"
check "topic from env lands in the updater plist" grep -qF -- '<string>topic-abc.123</string>' "${upd}"
check "updater topic plist lints" "${LINT[@]}" "${upd}"
check_not "topic never printed" grep -qF -- 'topic-abc.123' "${WORK}/out"
rm -f "${WORK}/log/launchctl"
run_install
check_not "later run reads the env file: no launchctl call" test -s "${WORK}/log/launchctl"
new_home
rc=0
NTFY_TOPIC='bad topic<' run_install || rc=$?
check "invalid topic is refused" test "${rc}" -eq 1

echo "-- failures"
new_home
rc=0
STUB_UID=0 run_install || rc=$?
check "refuses root" test "${rc}" -eq 1
new_home
rc=0
STUB_BOOTSTRAP_FAIL=1 run_install || rc=$?
check "bootstrap failure exits 1" test "${rc}" -eq 1
check "bootstrap failure keeps the plist" test -e "${sup}"
rm -f "${LC}"
run_install
check "rerun after a failed bootstrap exits 0" test "$?" -eq 0
check "rerun after a failed bootstrap retries bootstrap" grep -qF -- "bootstrap gui/501 ${sup}" "${LC}"

echo "-- bootout returns before a draining job exits"
# 2026-11-12: bootstrap ran while the supervisor still drained its VMs and failed with 5 (EIO).
new_home
SUP_PRINT='print gui/501/com.nightowlstudio.nos-runner'
rc=0
STUB_LOADED_PRINTS=3 run_install || rc=$?
check "bootstrap_waits_for_bootout: exits 0" test "${rc}" -eq 0
polls="$(grep -cx -- "${SUP_PRINT}" "${LC}")" || true
check "bootstrap_waits_for_bootout: polled until gone" test "${polls}" -eq 4
sleeps="$(wc -l <"${WORK}/log/sleep")" || true
check "bootstrap_waits_for_bootout: slept between polls" test "${sleeps}" -eq 3
last_print="$(grep -nx -- "${SUP_PRINT}" "${LC}" | tail -n 1 | cut -d: -f1)" || true
first_boot="$(grep -nF -- "bootstrap gui/501 ${sup}" "${LC}" | head -n 1 | cut -d: -f1)" || true
check "bootstrap_waits_for_bootout: bootstrap after the last print" test "${first_boot:-0}" -gt "${last_print:-0}"
new_home
max_s="$(bash -c 'source "$1" && echo "${NOS_SHUTDOWN_MAX_S}"' _ "${HERE}/../config.sh")" || true
rc=0
STUB_LOADED_PRINTS=100000 run_install || rc=$?
check "bootout_wait_is_bounded: still tries bootstrap" grep -qF -- "bootstrap gui/501 ${sup}" "${LC}"
polls="$(grep -cx -- "${SUP_PRINT}" "${LC}")" || true
check "bootout_wait_is_bounded: at most the exit timeout plus 30 polls" test "${polls}" -le "$((max_s + 30))"
check "bootout_wait_is_bounded: logs the timeout" grep -qF "still loaded after bootout" "${WORK}/err"

echo "-- a failed step does not lose the restart"
new_home
run_install
echo "# changed" >>"${lib}/supervisor.sh"
rm -f "${agents}/com.nightowlstudio.nos-runner-update.plist" "${LC}"
rc=0
STUB_BOOTSTRAP_FAIL=1 run_install || rc=$?
check "updater bootstrap failure exits 1" test "${rc}" -eq 1
check "updater bootstrap failure still HUPs the supervisor" grep -qF -- "kill SIGHUP gui/501/com.nightowlstudio.nos-runner" "${LC}"
echo "# changed" >>"${lib}/config.sh"
rm -f "${LC}"
rc=0
STUB_KICK_FAIL=1 run_install || rc=$?
check "HUP failure exits 1" test "${rc}" -eq 1
rm -f "${LC}"
run_install
check "rerun retries the HUP though the files now match" grep -qF -- "kill SIGHUP" "${LC}"
rm -f "${LC}"
run_install
check_not "HUP done: next run calls launchctl no more" test -s "${LC}"

echo "-- image build"
new_home
STUB_INSPECT_RC=1 run_install
check "install_builds_image_when_missing: exit 0" test "$?" -eq 0
check "install_builds_image_when_missing: build -t image dir" grep -qE "^build -t nos-runner:[0-9.]+-[0-9a-f]{12} .*/scripts/nos-runner/image$" "${WORK}/log/container"
check "install_builds_image_when_missing: inspected first" grep -qE "^image inspect nos-runner:" "${WORK}/log/container"
new_home
run_install
check "install_skips_build_when_present: exit 0" test "$?" -eq 0
check_not "install_skips_build_when_present: no build" grep -q '^build' "${WORK}/log/container"
new_home
rc=0
STUB_INSPECT_RC=1 STUB_BUILD_RC=1 run_install || rc=$?
check "build_failure_fails_install: exit 1" test "${rc}" -eq 1
check "build_failure_fails_install: says so" grep -q 'image build failed' "${WORK}/err"
check_not "build_failure_fails_install: no libexec file" test -e "${lib}/supervisor.sh"
check_not "build_failure_fails_install: no plist" test -e "${sup}"
check_not "build_failure_fails_install: no launchctl call" test -s "${LC}"
new_home
rc=0
STUB_INSPECT_RC=2 run_install || rc=$?
check "inspect failure other than 1 is fatal, no build" test "${rc}" -eq 1
check_not "inspect failure other than 1: no build" grep -q '^build' "${WORK}/log/container"

echo "-- updater never reloads itself"
new_home
run_install
echo "<!-- stale -->" >>"${upd}"
rm -f "${LC}" "${WORK}/log/curl" "${WORK}/log/curl.stdin"
rc=0
NOS_FROM_UPDATER=1 NTFY_TOPIC=topic-abc run_install || rc=$?
check "updater_never_reloads_itself: exit 0" test "${rc}" -eq 0
check_not "updater_never_reloads_itself: no bootout of the updater" grep -qF -- "bootout gui/501/com.nightowlstudio.nos-runner-update" "${LC}"
check_not "updater_never_reloads_itself: no bootstrap of the updater" grep -qF -- "bootstrap gui/501 ${upd}" "${LC}"
check_not "updater_never_reloads_itself: new plist written" grep -q 'stale' "${upd}"
check "updater_plist_marker: left for the supervisor" test -e "${WORK}/home/.local/state/nos-runner/pending/load-com.nightowlstudio.nos-runner-update"
check "updater_plist_marker: logged" grep -q 'the supervisor reloads the updater job on its next pass' "${WORK}/err"
check "updater_plist_marker: ALERT class=none log line" grep -q 'install: ALERT class=none pool=nos kind=updater-plist$' "${WORK}/err"
check_not "updater_plist_marker: no push (A8 removed the notice)" test -e "${WORK}/log/curl"
rm -f "${LC}"
NOS_FROM_UPDATER=1 run_install
check_not "updater_never_reloads_itself: next run is quiet" test -s "${LC}"
check "updater_plist_marker: an updater run keeps the marker" test -e "${WORK}/home/.local/state/nos-runner/pending/load-com.nightowlstudio.nos-runner-update"
rm -f "${LC}"
run_install
check "updater_never_reloads_itself: a manual run still loads the new plist" grep -qF -- "bootstrap gui/501 ${upd}" "${LC}"
check_not "updater_plist_marker: the manual run consumes the marker" test -e "${WORK}/home/.local/state/nos-runner/pending/load-com.nightowlstudio.nos-runner-update"
rm -f "${LC}"
run_install
check_not "updater_never_reloads_itself: and only once" test -s "${LC}"
echo "# changed" >>"${lib}/supervisor.sh"
echo "<!-- stale -->" >>"${sup}"
rm -f "${LC}"
NOS_FROM_UPDATER=1 run_install
check "updater run still reloads the supervisor plist" grep -qF -- "bootstrap gui/501 ${sup}" "${LC}"

echo "-- hardening"
new_home
mkdir -p "${WORK}/home/.config/nos-runner"
echo "NTFY_TOPIC=abc" >"${WORK}/home/.config/nos-runner/env"
chmod 644 "${WORK}/home/.config/nos-runner/env"
run_install
envf="${WORK}/home/.config/nos-runner/env"
mode_ok="$(find "${envf}" -perm 600 || true)"
check "env file is chmod 600 on every install" test -n "${mode_ok}"
chmod 644 "${sup}"
run_install
mode_ok="$(find "${sup}" -perm 600 || true)"
check "plist mode drift is repaired" test -n "${mode_ok}"
state_mode="$(find "${WORK}/home/.local/state/nos-runner" -prune -perm 700 || true)"
check "state dir is mode 700" test -n "${state_mode}"
new_home
mkdir -p "${WORK}/h&m<e"
HOME="${WORK}/h&m<e" STUB_LOG="${WORK}/log" ID_BIN="${WORK}/bin/id" LAUNCHCTL_BIN="${WORK}/bin/launchctl" \
  CONTAINER_BIN="${WORK}/bin/container" bash "${INSTALL}" >/dev/null 2>&1
check "HOME with & and < is XML-escaped" grep -qF 'h&amp;m&lt;e' "${WORK}/h&m<e/Library/LaunchAgents/com.nightowlstudio.nos-runner.plist"
check "escaped plist lints" "${LINT[@]}" "${WORK}/h&m<e/Library/LaunchAgents/com.nightowlstudio.nos-runner.plist"

echo "-- update.sh"
new_home
mkdir -p "${WORK}/home/.local/state/nos-runner"
echo rev1 >"${WORK}/home/.local/state/nos-runner/installed-rev"
rc=0
STUB_REV=rev1 run_update || rc=$?
check "update_skips_install_when_no_change: exit 0" test "${rc}" -eq 0
check_not "update_skips_install_when_no_change: install not run" test -e "${WORK}/log/install-run"
check "update fetches without FETCH_HEAD" grep -qF -- 'fetch --quiet --no-write-fetch-head origin' "${WORK}/log/git"
check "update fast-forwards to origin/main" grep -qF -- 'merge --quiet --ff-only origin/main' "${WORK}/log/git"
check_not "update never runs git pull (it races the swm updater)" grep -qF -- ' pull' "${WORK}/log/git"
rc=0
STUB_REV=rev2 run_update || rc=$?
check "update_runs_install_on_change: exit 0" test "${rc}" -eq 0
check "update_runs_install_on_change: install ran" grep -qF -- 'scripts/nos-runner/install.sh' "${WORK}/log/install-run"
check "update_runs_install_on_change: rev recorded" grep -qF -- rev2 "${WORK}/home/.local/state/nos-runner/installed-rev"
rm -f "${WORK}/log/install-run"
STUB_REV=rev2 run_update
check_not "update does not rerun install for a recorded rev" test -e "${WORK}/log/install-run"
rc=0
STUB_PULL_RC=1 STUB_REV=rev3 run_update || rc=$?
check "update_pull_failure_exits_0" test "${rc}" -eq 0
check "update_pull_failure_logs" grep -qF -- 'git update failed' "${WORK}/err"
check_not "update_pull_failure_skips_install" test -e "${WORK}/log/install-run"
rc=0
STUB_MERGE_RC=1 STUB_REV=rev3 run_update || rc=$?
check "update_merge_failure_exits_0" test "${rc}" -eq 0
check_not "update_merge_failure_skips_install" test -e "${WORK}/log/install-run"
rc=0
STUB_INSTALL_RC=1 STUB_REV=rev4 run_update || rc=$?
check "update_install_failure_exits_0" test "${rc}" -eq 0
check "update_install_failure_keeps_old_rev" grep -qF -- rev2 "${WORK}/home/.local/state/nos-runner/installed-rev"

echo "-- update.sh failure alerts"
ns="${WORK}/home/.local/state/nos-runner"
alerts() { if [[ -e "${WORK}/log/curl" ]]; then grep -c . "${WORK}/log/curl"; else echo 0; fi; }
# age_fail SECS: move the first failed pass SECS seconds into the past (the 24-hour clock, without waiting).
age_fail() { echo "$(($(date +%s) - $1))" >"${ns}/update-fail-since"; }
LU_STALE="NOS Linux runners: the updater has failed for 24 hours, so the runners keep old code. Read the log: tail -n 50 ~/Library/Logs/nos-runner-update.log"
new_home
mkdir -p "${ns}"
echo rev1 >"${ns}/installed-rev"
export NTFY_TOPIC=topic-abc
for _ in 1 2 3 4 5 6 7 8; do STUB_PULL_RC=1 run_update; done
check "failures start the clock" grep -qE '^[0-9]+$' "${ns}/update-fail-since"
check "8 failures inside 24 hours: no alert (the 6-pass page is gone)" test "$(alerts)" -eq 0
age_fail $((86400 - 120))
STUB_PULL_RC=1 run_update
check "23 h 58 min: no alert" test "$(alerts)" -eq 0
age_fail $((86400 + 60))
STUB_PULL_RC=1 run_update
check "24 hours: one alert" test "$(alerts)" -eq 1
check "LU-STALE: page priority 4" grep -qF -- 'Priority: 4' "${WORK}/log/curl"
check "LU-STALE: Click link" grep -qF -- 'Click: https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/nos-runner.md#5-updates' "${WORK}/log/curl"
check "LU-STALE: text" grep -qF -- "${LU_STALE}" "${WORK}/log/curl"
check "LU-STALE: ALERT log line" grep -q 'update: ALERT class=page pool=nos kind=LU-STALE$' "${WORK}/err"
check "alert marker written" test -e "${ns}/update-alerted"
check "alert topic via stdin" grep -q 'topic-abc' "${WORK}/log/curl.stdin"
check_not "alert topic not in argv" grep -q 'topic-abc' "${WORK}/log/curl"
STUB_PULL_RC=1 run_update
check "next failure: still one alert" test "$(alerts)" -eq 1
STUB_REV=rev1 run_update
check "success after alert: LU-OK (two in all)" test "$(alerts)" -eq 2
check "LU-OK text" grep -qF -- 'NOS Linux runners: fixed. The updater works again.' "${WORK}/log/curl"
check "LU-OK is quiet: priority 2" test "$(sed -n 2p "${WORK}/log/curl" | grep -c 'Priority: 2')" -eq 1
check "LU-OK has no Click link" test "$(sed -n 2p "${WORK}/log/curl" | grep -c 'Click:')" -eq 0
check "LU-OK ALERT log line" grep -q 'update: ALERT class=quiet pool=nos kind=LU-OK$' "${WORK}/err"
check_not "clock cleared" test -e "${ns}/update-fail-since"
check_not "marker cleared" test -e "${ns}/update-alerted"
STUB_REV=rev1 run_update
check "next success is quiet" test "$(alerts)" -eq 2
STUB_PULL_RC=1 run_update
age_fail $((86400 + 60))
STUB_PULL_RC=1 run_update
check "a new 24 hours of failures alerts again" test "$(alerts)" -eq 3

new_home
mkdir -p "${ns}"
echo rev1 >"${ns}/installed-rev"
STUB_PULL_RC=1 run_update
age_fail $((86400 - 60))
STUB_REV=rev1 run_update
check "good pass inside 24 hours: no alert" test "$(alerts)" -eq 0
check_not "good pass inside 24 hours: clock cleared" test -e "${ns}/update-fail-since"
STUB_PULL_RC=1 run_update
check "a good pass restarts the clock" test "$(($(date +%s) - $(cat "${ns}/update-fail-since")))" -lt 60

new_home
mkdir -p "${ns}"
echo rev1 >"${ns}/installed-rev"
STUB_INSTALL_RC=1 STUB_REV=rev5 run_update
age_fail $((86400 + 60))
STUB_INSTALL_RC=1 STUB_REV=rev5 run_update
check "install failures count: one alert" test "$(alerts)" -eq 1
check "install failure reason logged" grep -qF -- 'install.sh failed; will retry' "${WORK}/err"

new_home
mkdir -p "${ns}"
echo rev1 >"${ns}/installed-rev"
STUB_REV='' run_update
age_fail $((86400 + 60))
STUB_REV='' run_update
check "unreadable revision counts: one alert" test "$(alerts)" -eq 1
check "revision reason logged" grep -qF -- 'cannot read the scripts/nos-runner revision' "${WORK}/err"

new_home
mkdir -p "${ns}"
echo rev1 >"${ns}/installed-rev"
STUB_PULL_RC=1 run_update
age_fail 200
STUB_PULL_RC=1 NOS_UPDATE_STALE_S=100 run_update
check "NOS_UPDATE_STALE_S overrides the 24 hours" test "$(alerts)" -eq 1

new_home
mkdir -p "${ns}"
echo rev1 >"${ns}/installed-rev"
STUB_PULL_RC=1 run_update
age_fail $((86400 + 60))
STUB_PULL_RC=1 NOS_UPDATE_STALE_S=bogus run_update
check "bad NOS_UPDATE_STALE_S falls back to 24 hours" test "$(alerts)" -eq 1
check "bad NOS_UPDATE_STALE_S is logged" grep -qF -- 'not a positive number' "${WORK}/err"

new_home
mkdir -p "${ns}"
echo rev1 >"${ns}/installed-rev"
echo garbage >"${ns}/update-fail-since"
STUB_PULL_RC=1 run_update
check "garbled clock: restarts, no alert" test "$(alerts)" -eq 0
check "garbled clock: rewritten as a number" grep -qE '^[0-9]+$' "${ns}/update-fail-since"

new_home
mkdir -p "${ns}"
echo rev1 >"${ns}/installed-rev"
echo 7 >"${ns}/update-fails"
: >"${ns}/update-alerted"
STUB_PULL_RC=1 run_update
age_fail $((86400 + 60))
STUB_PULL_RC=1 run_update
check "old state: a page already sent for this streak, no LU-STALE" test "$(alerts)" -eq 0
STUB_REV=rev1 run_update
check "old state: LU-OK closes it" test "$(alerts)" -eq 1
check_not "old state: the old count file is removed" test -e "${ns}/update-fails"

new_home
mkdir -p "${ns}"
echo rev1 >"${ns}/installed-rev"
STUB_PULL_RC=1 run_update
age_fail $((86400 + 60))
STUB_PULL_RC=1 STUB_CURL_FAIL=1 run_update
check "failed delivery is logged" grep -qF -- 'ntfy delivery failed' "${WORK}/err"
check_not "no marker after a failed delivery" test -e "${ns}/update-alerted"
STUB_PULL_RC=1 run_update
check "the next failure sends it" test -e "${ns}/update-alerted"

unset NTFY_TOPIC
new_home
mkdir -p "${ns}"
echo rev1 >"${ns}/installed-rev"
rc=0
STUB_PULL_RC=1 run_update || rc=$?
age_fail $((86400 + 60))
STUB_PULL_RC=1 run_update || rc=$?
check "no topic: exit 0" test "${rc}" -eq 0
check "no topic: no curl" test "$(alerts)" -eq 0
check "no topic: warning logged" grep -qF -- 'NTFY_TOPIC is unset' "${WORK}/err"
check_not "no topic: no marker" test -e "${ns}/update-alerted"

echo "-- update.sh clone lock (shared with the swm updater)"
new_home
mkdir -p "${ns}"
echo rev1 >"${ns}/installed-rev"
rm -f "${WORK}/lock"
STUB_REV=rev1 run_update
check_not "single updater: no wait" test -e "${WORK}/log/sleep"
check_not "single updater: lock released" test -e "${WORK}/lock"
check_not "single updater: no failure logged" grep -q 'git update failed' "${WORK}/err"
new_home
mkdir -p "${ns}"
echo rev1 >"${ns}/installed-rev"
printf '%s 99999\n' "$(date +%s)" >"${WORK}/lock"
STUB_SLEEP_RELEASE=1 STUB_REV=rev1 run_update
check "busy lock: the loser waits" test -s "${WORK}/log/sleep"
check "busy lock: then fetches" grep -qF -- 'fetch --quiet --no-write-fetch-head origin' "${WORK}/log/git"
check "busy lock: then fast-forwards" grep -qF -- 'merge --quiet --ff-only origin/main' "${WORK}/log/git"
check_not "busy lock: no 'git update failed'" grep -q 'git update failed' "${WORK}/err"
check_not "busy lock: lock released after" test -e "${WORK}/lock"
new_home
mkdir -p "${ns}"
echo rev1 >"${ns}/installed-rev"
printf '%s 99999\n' "$(date +%s)" >"${WORK}/lock"
rc=0
STUB_REV=rev2 run_update || rc=$?
check "stuck lock: exit 0" test "${rc}" -eq 0
check "stuck lock: waits CLONE_LOCK_WAIT_S times" test "$(grep -c . "${WORK}/log/sleep")" -eq 3
check "stuck lock: failure logged once" test "$(grep -c 'git update failed' "${WORK}/err")" -eq 1
check_not "stuck lock: no fetch" grep -qF -- ' fetch ' "${WORK}/log/git"
check_not "stuck lock: no install" test -e "${WORK}/log/install-run"
check "stuck lock: other updater's lock left alone" test -e "${WORK}/lock"
new_home
mkdir -p "${ns}"
echo rev1 >"${ns}/installed-rev"
printf '%s 99999\n' "$(date +%s)" >"${WORK}/lock"
STUB_HEAD=abc STUB_REMOTE=abc STUB_REV=rev1 run_update
check_not "stuck lock, clone at origin/main: success" grep -q 'git update failed' "${WORK}/err"
new_home
mkdir -p "${ns}"
echo rev1 >"${ns}/installed-rev"
printf '%s 99999\n' "$(($(date +%s) - 400))" >"${WORK}/lock"
STUB_REV=rev1 run_update
check_not "stale lock: broken, no wait" test -e "${WORK}/log/sleep"
check "stale lock: fetches" grep -qF -- ' fetch ' "${WORK}/log/git"
check_not "stale lock: no failure" grep -q 'git update failed' "${WORK}/err"
new_home
mkdir -p "${ns}"
echo rev1 >"${ns}/installed-rev"
: >"${WORK}/lock"
STUB_REV=rev1 run_update
check "empty lock: failed this pass" grep -q 'git update failed' "${WORK}/err"
check_not "empty lock: cleared for the next pass" test -e "${WORK}/lock"

exit "${fail}"
