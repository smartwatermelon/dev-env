#!/usr/bin/env bash
# update.sh with stub git and a stub bash for install.sh: new commit with job=0/1, failures, github-app.sh version.
set -uo pipefail
unset CDPATH
unset SWM_STATE_DIR SWM_CLONE NTFY_TOPIC SWM_UPDATE_STALE_S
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
# check_is NAME WANT GOT: pass when GOT equals WANT.
check_is() {
  if [[ "$3" == "$2" ]]; then _pass "$1"; else _fail "$1 (got '$3', want '$2')"; fi
}

HERE="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UPDATE="${HERE}/../update.sh"
# shellcheck source=links.sh
. "${HERE}/links.sh"
WORK="${TMPDIR:-/tmp}/swm-update-test-$$"
mkdir -p "${WORK}/bin"
# WORK is under TMPDIR, never a real clone or state dir.
trap 'rm -rf "${WORK:?}"' EXIT

# git stub: fetch fails on STUB_PULL_FAIL, merge on STUB_MERGE_FAIL; log prints the rev of the first matching "<path> <rev>" line.
cat >"${WORK}/bin/git" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${STUB_LOG}/git"
args=("$@")
for ((i = 0; i < ${#args[@]}; i += 1)); do
  case "${args[i]}" in
    fetch) if [[ -n "${STUB_PULL_FAIL:-}" ]]; then exit 1; fi; exit 0 ;;
    merge) if [[ -n "${STUB_MERGE_FAIL:-}" ]]; then exit 1; fi; exit 0 ;;
    rev-parse)
      case "${args[$((${#args[@]} - 1))]}" in HEAD) echo "${STUB_HEAD:-}" ;; *) echo "${STUB_REMOTE:-}" ;; esac
      exit 0
      ;;
    log)
      while read -r p r; do
        for a in "${args[@]}"; do
          if [[ "${a}" == "${p}" ]]; then echo "${r}"; exit 0; fi
        done
      done <"${STUB_REVS}"
      exit 0
      ;;
    *) ;;
  esac
done
exit 0
STUB
# install.sh runner stub: logs its arguments and the updater flag; fails on STUB_INSTALL_FAIL.
cat >"${WORK}/bin/bashstub" <<'STUB'
#!/usr/bin/env bash
echo "$* from_updater=${SWM_FROM_UPDATER:-}" >>"${STUB_LOG}/install"
if [[ -n "${STUB_INSTALL_FAIL:-}" ]]; then exit 1; fi
exit 0
STUB
# rm stub: logs; removes only files inside this test's WORK dir.
cat >"${WORK}/bin/rm" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${STUB_LOG}/rm"
for a in "$@"; do
  case "${a}" in -*) ;; "${STUB_WORK}"/*) ;; *) echo "stub rm: outside WORK: ${a}" >&2; exit 9 ;; esac
done
exec /bin/rm "$@"
STUB
# curl stub: logs the arguments and stdin (the ntfy URL); fails on STUB_CURL_FAIL.
cat >"${WORK}/bin/curl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${STUB_LOG}/curl"
cat >>"${STUB_LOG}/curl.stdin"
if [[ -n "${STUB_CURL_FAIL:-}" ]]; then exit 22; fi
exit 0
STUB
# sleep stub: logs; STUB_SLEEP_RELEASE=1 makes the other updater finish (its lock file goes away) during the first wait.
cat >"${WORK}/bin/sleep" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${STUB_LOG}/sleep"
if [[ -n "${STUB_SLEEP_RELEASE:-}" ]]; then /bin/rm -f "${CLONE_LOCK}"; fi
exit 0
STUB
chmod +x "${WORK}"/bin/*

# run_update [NAME=value ...]: fresh dirs unless KEEP=1; sets S (state), L (log), OUT, RC.
n=0
run_update() {
  if [[ "${KEEP:-}" != 1 ]]; then
    n=$((n + 1))
    S="${WORK}/state${n}"
    L="${WORK}/log${n}"
    mkdir -p "${S}" "${L}"
    printf '%s\n' "scripts/swm-macos-runner REV1" >"${L}/revs"
    printf 'REV1\n' >"${S}/installed"
    printf 'name=\nid=\nfails=0\nalert=\njob=0\n' >"${S}/slot"
  fi
  OUT="$(env HOME="${WORK}/home" SWM_STATE_DIR="${S}" SWM_CLONE="${WORK}/clone" STUB_LOG="${L}" STUB_REVS="${L}/revs" \
    GIT_BIN="${WORK}/bin/git" RM_BIN="${WORK}/bin/rm" STUB_WORK="${WORK}" BASH_BIN="${WORK}/bin/bashstub" CURL_BIN="${WORK}/bin/curl" \
    SLEEP_BIN="${WORK}/bin/sleep" CLONE_LOCK="${WORK}/lock${n}" CLONE_LOCK_WAIT_S=3 "$@" bash "${UPDATE}" 2>&1)"
  RC=$?
}
# again [NAME=value ...]: run again in the same dirs.
again() { KEEP=1 run_update "$@"; }
newrev() { printf '%s\n' "scripts/swm-macos-runner REV2" >"${L}/revs"; }

echo "== no change"
run_update
check "exit 0" test "${RC}" -eq 0
check "fetched without FETCH_HEAD" grep -q -- "-C ${WORK}/clone fetch --quiet --no-write-fetch-head origin" "${L}/git"
check "fast-forwarded to origin/main" grep -q -- "-C ${WORK}/clone merge --quiet --ff-only origin/main" "${L}/git"
check_not "never git pull (it races the NOS updater)" grep -q -- " pull" "${L}/git"
check_not "no install" test -e "${L}/install"
check "mark unchanged" test "$(cat "${S}/installed")" = REV1

echo "== new commit, no job"
run_update
newrev
again
check "exit 0" test "${RC}" -eq 0
check "install ran" test -s "${L}/install"
check "install is the clone's install.sh" grep -q "${WORK}/clone/scripts/swm-macos-runner/install.sh" "${L}/install"
check "install told it runs from the updater" grep -q 'from_updater=1' "${L}/install"
check "mark updated" test "$(cat "${S}/installed")" = REV2

echo "== new commit, job running"
run_update
newrev
printf 'name=mimolette-macos-1\nid=7\nfails=0\nalert=\njob=1\n' >"${S}/slot"
again
check "exit 0" test "${RC}" -eq 0
check_not "no install" test -e "${L}/install"
check "mark unchanged" test "$(cat "${S}/installed")" = REV1
check "logged as waiting" grep -qi 'waiting' <<<"${OUT}"
echo "  (job ends)"
printf 'name=\nid=\nfails=0\nalert=\njob=0\n' >"${S}/slot"
again
check "next run installs" test -s "${L}/install"
check "mark updated then" test "$(cat "${S}/installed")" = REV2

echo "== update-pending marker"
run_update
check_not "no change: no marker" test -e "${S}/update-pending"
printf 'stale\n' >"${S}/update-pending"
again
check_not "no change clears a stale marker" test -e "${S}/update-pending"
run_update
newrev
printf 'name=mimolette-macos-1\nid=7\nfails=0\nalert=\njob=1\n' >"${S}/slot"
again
check "job=1 and a new version writes the marker" test -e "${S}/update-pending"
check_not "the marker is not an install" test -e "${L}/install"
again
check "still waiting keeps the marker" test -e "${S}/update-pending"
printf 'name=\nid=\nfails=0\nalert=\njob=0\n' >"${S}/slot"
again
check "install ran" test -s "${L}/install"
check_not "a successful install clears the marker" test -e "${S}/update-pending"
run_update
newrev
printf 'x\n' >"${S}/update-pending"
again STUB_INSTALL_FAIL=1
check "a failed install keeps the marker" test -e "${S}/update-pending"
run_update
newrev
printf 'name=mimolette-macos-1\nid=7\nfails=0\nalert=\njob=1\n' >"${S}/slot"
again STUB_PULL_FAIL=1
check_not "a failed pull writes no marker" test -e "${S}/update-pending"
check_not "a failed pull installs nothing" test -e "${L}/install"

echo "== no slot file"
run_update
newrev
rm -f "${S}/slot"
again
check "no slot file counts as no job" test -s "${L}/install"

echo "== no mark file (first run)"
run_update
rm -f "${S}/installed"
again
check "installs" test -s "${L}/install"
check "mark written" test "$(cat "${S}/installed")" = REV1

echo "== pull fails"
run_update
newrev
again STUB_PULL_FAIL=1
check "exit 0" test "${RC}" -eq 0
check_not "no install" test -e "${L}/install"
check "mark unchanged" test "$(cat "${S}/installed")" = REV1
check "logged" grep -q 'git update failed' <<<"${OUT}"

echo "== merge fails"
run_update
newrev
again STUB_MERGE_FAIL=1
check "exit 0" test "${RC}" -eq 0
check_not "no install" test -e "${L}/install"
check "mark unchanged" test "$(cat "${S}/installed")" = REV1
check "logged" grep -q 'git update failed' <<<"${OUT}"

echo "== install fails"
run_update
newrev
again STUB_INSTALL_FAIL=1
check "exit 0" test "${RC}" -eq 0
check "install was tried" test -s "${L}/install"
check "mark unchanged" test "$(cat "${S}/installed")" = REV1
check "logged" grep -q 'install.sh failed' <<<"${OUT}"

echo "== github-app.sh change is a new version"
run_update
printf '%s\n%s\n' "scripts/nos-runner/github-app.sh REV3" "scripts/swm-macos-runner REV1" >"${L}/revs"
again
check "install ran" test -s "${L}/install"
check "mark is the github-app.sh commit" test "$(cat "${S}/installed")" = REV3

echo "== unreadable revision"
run_update
: >"${L}/revs"
again
check "exit 0" test "${RC}" -eq 0
check_not "no install" test -e "${L}/install"
check "mark unchanged" test "$(cat "${S}/installed")" = REV1

# fails N [NAME=value ...]: N more failed passes (git fetch fails) in the same dirs.
fails() {
  local i count="$1"
  shift
  for ((i = 0; i < count; i += 1)); do again STUB_PULL_FAIL=1 "$@"; done
}
alerts() { if [[ -e "${L}/curl" ]]; then grep -c . "${L}/curl"; else echo 0; fi; }
# backdate SECS: the not-good clock started SECS ago.
backdate() { printf '%s\n' $(($(date +%s) - $1)) >"${S}/update-bad-since"; }
STALE_TEXT="SWM macOS runners: no update has installed for 24 hours, so the runner keeps old code. Read the log: ~/Library/Logs/swm-macos-runner-update.log"
OK_TEXT="SWM macOS runners: fixed. Updates install again."
LINK=https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/swm-macos-runner.md#3a-the-updater

echo "== MU-STALE after 24 hours of failed passes"
run_update
fails 7 NTFY_TOPIC=topic-abc
check "7 failures: no alert" test "$(alerts)" -eq 0
check "clock started" grep -qE '^[0-9]{10,}$' "${S}/update-bad-since"
first="$(cat "${S}/update-bad-since")"
fails 1 NTFY_TOPIC=topic-abc
check_is "clock keeps its first epoch" "${first}" "$(cat "${S}/update-bad-since")"
backdate 86000
fails 1 NTFY_TOPIC=topic-abc
check "just under 24 h: no alert" test "$(alerts)" -eq 0
backdate 86500
fails 1 NTFY_TOPIC=topic-abc
check "over 24 h: one alert" test "$(alerts)" -eq 1
check "MU-STALE text, word for word" grep -qF -- "-d ${STALE_TEXT}" "${L}/curl"
check "MU-STALE: Priority 4" test "$(tail -n 1 "${L}/curl" | grep -c -- '-H Priority: 4 ')" -eq 1
check "MU-STALE: Click link" grep -qF -- "-H Click: ${LINK} " "${L}/curl"
check "MU-STALE: the link opens a runbook heading" link_ok "${LINK}"
check_not "links: a wrong anchor fails the check" link_ok "${LINK}x"
check "MU-STALE: ALERT page line logged" grep -q 'ALERT class=page pool=macos kind=updater-stale' <<<"${OUT}"
check "alert marker written" test -e "${S}/update-alerted"
check "topic via stdin" grep -q 'topic-abc' "${L}/curl.stdin"
check_not "topic not in argv" grep -q 'topic-abc' "${L}/curl"
check "exit 0" test "${RC}" -eq 0
fails 1 NTFY_TOPIC=topic-abc
check "next failure: still one alert" test "$(alerts)" -eq 1
check "next failure: non-send logged with its class" grep -q 'ALERT class=none pool=macos kind=updater-stale' <<<"${OUT}"
again NTFY_TOPIC=topic-abc
check "success after the page: MU-OK (two in all)" test "$(alerts)" -eq 2
check "MU-OK text" grep -qF -- "-d ${OK_TEXT}" "${L}/curl"
check "MU-OK: Priority 2" test "$(tail -n 1 "${L}/curl" | grep -c -- '-H Priority: 2 ')" -eq 1
check_not "MU-OK: no Click" grep -q 'Click:' <<<"$(tail -n 1 "${L}/curl")"
check "MU-OK: ALERT quiet line logged" grep -q 'ALERT class=quiet pool=macos kind=updater-ok' <<<"${OUT}"
check_not "clock cleared" test -e "${S}/update-bad-since"
check_not "marker cleared" test -e "${S}/update-alerted"
again NTFY_TOPIC=topic-abc
check "next success is quiet" test "$(alerts)" -eq 2
fails 1 NTFY_TOPIC=topic-abc
backdate 86500
fails 1 NTFY_TOPIC=topic-abc
check "a new stale period pages again" test "$(alerts)" -eq 3

echo "== success without a page"
run_update
fails 3 NTFY_TOPIC=topic-abc
again NTFY_TOPIC=topic-abc
check "no page and no MU-OK" test "$(alerts)" -eq 0
check_not "clock cleared" test -e "${S}/update-bad-since"

echo "== an update that waits for a job counts toward MU-STALE"
busy() { printf 'name=mimolette-macos-1\nid=7\nfails=0\nalert=\njob=1\n' >"${S}/slot"; }
run_update
newrev
busy
again NTFY_TOPIC=topic-abc
check "waiting starts the clock" test -e "${S}/update-bad-since"
check "waiting writes update-pending" test -e "${S}/update-pending"
check "waiting: no alert yet" test "$(alerts)" -eq 0
backdate 86500
again NTFY_TOPIC=topic-abc
check "waiting 24 h: one MU-STALE" test "$(alerts)" -eq 1
check "waiting 24 h: same text" grep -qF -- "-d ${STALE_TEXT}" "${L}/curl"
again NTFY_TOPIC=topic-abc
check "waiting more: still one" test "$(alerts)" -eq 1
printf 'name=\nid=\nfails=0\nalert=\njob=0\n' >"${S}/slot"
again NTFY_TOPIC=topic-abc
check "install after the wait: MU-OK" test "$(alerts)" -eq 2
check_not "install clears update-pending" test -e "${S}/update-pending"
echo "  (waiting, then failures: one clock)"
run_update
newrev
busy
again NTFY_TOPIC=topic-abc
first="$(cat "${S}/update-bad-since")"
fails 3 NTFY_TOPIC=topic-abc
check_is "failures after a wait keep the clock" "${first}" "$(cat "${S}/update-bad-since")"

echo "== install failures and unreadable revisions count"
run_update
newrev
again NTFY_TOPIC=topic-abc STUB_INSTALL_FAIL=1
backdate 86500
again NTFY_TOPIC=topic-abc STUB_INSTALL_FAIL=1
check "install failing 24 h: one alert" test "$(alerts)" -eq 1
check "install failure logged" grep -q 'install.sh failed' <<<"${OUT}"
run_update
: >"${L}/revs"
again NTFY_TOPIC=topic-abc
backdate 86500
again NTFY_TOPIC=topic-abc
check "unreadable revision 24 h: one alert" test "$(alerts)" -eq 1

echo "== limit from the environment"
run_update
backdate 100
fails 1 NTFY_TOPIC=topic-abc SWM_UPDATE_STALE_S=60
check "SWM_UPDATE_STALE_S=60: alert after 100 s" test "$(alerts)" -eq 1
run_update
backdate 86500
fails 1 NTFY_TOPIC=topic-abc SWM_UPDATE_STALE_S=bogus
check "a bad limit falls back to 24 h" test "$(alerts)" -eq 1
check "bad limit is logged" grep -q 'not a positive number' <<<"${OUT}"

echo "== no topic"
run_update
backdate 86500
fails 1
check "no curl without NTFY_TOPIC" test "$(alerts)" -eq 0
check "warning logged" grep -q 'NTFY_TOPIC is unset' <<<"${OUT}"
check "exit 0" test "${RC}" -eq 0
check_not "no marker without a delivered alert" test -e "${S}/update-alerted"

echo "== failed delivery is retried"
run_update
backdate 86500
fails 1 NTFY_TOPIC=topic-abc STUB_CURL_FAIL=1
check "delivery failure logged" grep -q 'ntfy delivery failed' <<<"${OUT}"
check_not "no marker after a failed delivery" test -e "${S}/update-alerted"
fails 1 NTFY_TOPIC=topic-abc
check "the next failure sends it" test -e "${S}/update-alerted"

echo "== an undelivered MU-OK does not silence the next incident"
run_update
backdate 86500
fails 1 NTFY_TOPIC=topic-abc
again NTFY_TOPIC=topic-abc STUB_CURL_FAIL=1
check "MU-OK refused: marker kept" test -e "${S}/update-alerted"
check_not "MU-OK refused: clock cleared" test -e "${S}/update-bad-since"
fails 1 NTFY_TOPIC=topic-abc
check_not "new incident: the old marker is dropped" test -e "${S}/update-alerted"
backdate 86500
fails 1 NTFY_TOPIC=topic-abc
check "new incident: pages again" test "$(grep -c 'no update has installed' "${L}/curl")" -eq 2

echo "== state left by the v1 updater"
run_update
printf '7\n' >"${S}/update-fails"
fails 1 NTFY_TOPIC=topic-abc
check "old count: no page at once" test "$(alerts)" -eq 0
check "old count: the clock starts now" grep -qE '^[0-9]{10,}$' "${S}/update-bad-since"
again NTFY_TOPIC=topic-abc
check_not "old count removed on a good pass" test -e "${S}/update-fails"
run_update
: >"${S}/update-alerted"
printf '7\n' >"${S}/update-fails"
fails 1 NTFY_TOPIC=topic-abc
check "old failed-passes page, still failing: no second page" test "$(alerts)" -eq 0
check "old failed-passes page: marker kept" test -e "${S}/update-alerted"
again NTFY_TOPIC=topic-abc
check "old failed-passes page: MU-OK owed" grep -qF -- "-d ${OK_TEXT}" "${L}/curl"
run_update
newrev
busy
: >"${S}/update-pending-alerted"
backdate 86500
again NTFY_TOPIC=topic-abc
check "old pending page: no second page" test "$(alerts)" -eq 0
printf 'name=\nid=\nfails=0\nalert=\njob=0\n' >"${S}/slot"
again NTFY_TOPIC=topic-abc
check "old pending page: MU-OK owed" grep -qF -- "-d ${OK_TEXT}" "${L}/curl"
check_not "old pending marker removed" test -e "${S}/update-pending-alerted"
run_update
: >"${S}/update-pending-alerted"
fails 1 NTFY_TOPIC=topic-abc
check_not "old pending marker without update-pending: dropped at a new incident" test -e "${S}/update-pending-alerted"
backdate 86500
fails 1 NTFY_TOPIC=topic-abc
check "and the new incident pages" test "$(alerts)" -eq 1

echo "== clone lock (shared with the NOS updater)"
run_update
check_not "single updater: no wait" test -e "${L}/sleep"
check_not "single updater: lock released" test -e "${WORK}/lock${n}"
check_not "single updater: no failure logged" grep -q 'git update failed' <<<"${OUT}"
run_update
newrev
printf '%s 99999\n' "$(date +%s)" >"${WORK}/lock${n}"
again STUB_SLEEP_RELEASE=1
check "busy lock: the loser waits" test -s "${L}/sleep"
check "busy lock: then fetches" grep -q -- "fetch --quiet --no-write-fetch-head origin" "${L}/git"
check "busy lock: then fast-forwards" grep -q -- "merge --quiet --ff-only origin/main" "${L}/git"
check_not "busy lock: no 'git update failed'" grep -q 'git update failed' <<<"${OUT}"
check "busy lock: installs" test -s "${L}/install"
check_not "busy lock: lock released after" test -e "${WORK}/lock${n}"
run_update
newrev
printf '%s 99999\n' "$(date +%s)" >"${WORK}/lock${n}"
: >"${L}/git"
again
check "stuck lock: exit 0" test "${RC}" -eq 0
check "stuck lock: waits CLONE_LOCK_WAIT_S times" test "$(grep -c . "${L}/sleep")" -eq 3
check_is "stuck lock: failure logged once" "$(grep -c 'git update failed' <<<"${OUT}")" 1
check_not "stuck lock: no fetch" grep -q -- " fetch " "${L}/git"
check_not "stuck lock: no install" test -e "${L}/install"
check "stuck lock: other updater's lock left alone" test -e "${WORK}/lock${n}"
run_update
printf '%s 99999\n' "$(date +%s)" >"${WORK}/lock${n}"
again STUB_HEAD=abc STUB_REMOTE=abc
check_not "stuck lock, clone at origin/main: success" grep -q 'git update failed' <<<"${OUT}"
run_update
printf '%s 99999\n' "$(($(date +%s) - 400))" >"${WORK}/lock${n}"
again
check_not "stale lock: broken, no wait" test -e "${L}/sleep"
check "stale lock: fetches" grep -q -- " fetch " "${L}/git"
check_not "stale lock: no failure" grep -q 'git update failed' <<<"${OUT}"
run_update
: >"${WORK}/lock${n}"
again
check "empty lock: failed this pass" grep -q 'git update failed' <<<"${OUT}"
check_not "empty lock: cleared for the next pass" test -e "${WORK}/lock${n}"

exit "${fail}"
