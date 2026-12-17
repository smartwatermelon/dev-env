#!/usr/bin/env bash
# subscribe.sh with stub curl, osascript, open, date and sleep in a fake HOME.

# Real jq parses the stream. Nothing reaches the network, the screen or the real topic file.
set -uo pipefail
unset CDPATH
unset NTFY_TOPIC NTFY_BASE NTFY_DESKTOP_ENV_FILE NTFY_DESKTOP_STATE_DIR NTFY_DESKTOP_READ_TIMEOUT_S NTFY_DESKTOP_MAX_LOOPS
unset CURL_BIN OSASCRIPT_BIN OPEN_BIN SLEEP_BIN DATE_BIN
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
# ok NAME: pass when the command just before it succeeded.
ok() {
  local rc=$?
  if [[ "${rc}" -eq 0 ]]; then _pass "$1"; else _fail "$1"; fi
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
SUB="${HERE}/../subscribe.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/ntfy-desktop-sub-test.XXXXXX")" || exit 1
[[ -d "${WORK}" ]] || exit 1
trap 'rm -rf "${WORK:?}"' EXIT
B="${WORK}/bin"
mkdir -p "${B}"
REAL_JQ="$(command -v jq)" || {
  echo "jq is required" >&2
  exit 1
}
TOPIC="tst-topic-9f3a7c1e"
NOW=1765900000
export TZ=UTC

# curl stub: records argv and the -K config, and leaks the topic to stderr (the script must drop it).

# Then it prints stream-N (N = call number) and exits, or sleeps when hang-N exists.
cat >"${B}/curl" <<'STUB'
#!/usr/bin/env bash
n=$(( $(cat "${STUB_DIR}/curl.count" 2>/dev/null || echo 0) + 1 ))
echo "${n}" >"${STUB_DIR}/curl.count"
printf '%s\n' "$*" >>"${STUB_DIR}/curl.argv"
cat >"${STUB_DIR}/curl.config.${n}"
echo "curl: (22) The requested URL returned error: $(cat "${STUB_DIR}/curl.config.${n}")" >&2
if [[ -f "${STUB_DIR}/stream-${n}" ]]; then cat "${STUB_DIR}/stream-${n}"; fi
if [[ -f "${STUB_DIR}/hang-${n}" ]]; then exec /bin/sleep 5; fi
exit 0
STUB
# osascript: one file per call, each argument NUL-terminated, so quoting is checked byte for byte.
cat >"${B}/osascript" <<'STUB'
#!/usr/bin/env bash
n=$(( $(cat "${STUB_DIR}/osa.count" 2>/dev/null || echo 0) + 1 ))
echo "${n}" >"${STUB_DIR}/osa.count"
printf '%s\0' "$@" >"${STUB_DIR}/osa.${n}"
case "$*" in *"display alert"*) printf '%s\n' "${STUB_BUTTON:-OK}" ;; esac
exit "${STUB_OSA_RC:-0}"
STUB
cat >"${B}/open" <<'STUB'
#!/usr/bin/env bash
printf '%s\0' "$@" >>"${STUB_DIR}/open.args"
STUB
cat >"${B}/date" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == "+%s" ]]; then echo "${STUB_NOW}"; else echo "2026-12-16T09:00:00+0000"; fi
STUB
cat >"${B}/sleep" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${STUB_DIR}/sleep.args"
STUB
chmod +x "${B}"/*

# setup: a fresh fake HOME with a mode-600 env file. Extra lines go to the env file.
setup() {
  H="${WORK}/home.$1"
  S="${WORK}/stub.$1"
  mkdir -p "${H}/.config/ntfy-desktop" "${S}"
  shift
  {
    printf 'NTFY_TOPIC=%s\n' "${TOPIC}"
    for l in "$@"; do printf '%s\n' "${l}"; done
  } >"${H}/.config/ntfy-desktop/env"
  chmod 600 "${H}/.config/ntfy-desktop/env"
  LOG="${S}/log"
}

# run_sub LOOPS: run subscribe.sh with every command stubbed; output goes to LOG.
run_sub() {
  HOME="${H}" STUB_DIR="${S}" STUB_NOW="${STUB_NOW:-${NOW}}" \
    CURL_BIN="${B}/curl" OSASCRIPT_BIN="${B}/osascript" OPEN_BIN="${B}/open" \
    DATE_BIN="${B}/date" SLEEP_BIN="${B}/sleep" JQ_BIN="${REAL_JQ}" \
    NTFY_DESKTOP_MAX_LOOPS="$1" NTFY_DESKTOP_READ_TIMEOUT_S="${READ_T:-5}" \
    /bin/bash "${SUB}" >"${LOG}" 2>&1
}

# msg ID TIME PRIO [TITLE] [MESSAGE] [CLICK]: one ntfy message event as a JSON line, built by jq.
cat >"${WORK}/msg.jq" <<'JQ'
{id:$id,time:$t,event:"message",topic:$topic,priority:$p,message:$m}
+ (if $title != "" then {title:$title} else {} end) + (if $c != "" then {click:$c} else {} end)
JQ
msg() {
  "${REAL_JQ}" -cn --arg id "$1" --argjson t "$2" --argjson p "$3" --arg title "${4:-}" --arg m "${5:-hello}" \
    --arg c "${6:-}" --arg topic "${TOPIC}" -f "${WORK}/msg.jq"
}

# arg N K: the K-th argument (1-based) of osascript call N.
arg() {
  local i=0 a
  while IFS= read -r -d '' a; do
    i=$((i + 1))
    if [[ "${i}" -eq "$2" ]]; then
      printf '%s' "${a}"
      return 0
    fi
  done <"${S}/osa.$1"
  return 1
}
# after_dd N K: the K-th argument after "--" in osascript call N (the texts).
after_dd() {
  local seen=0 i=0 a
  while IFS= read -r -d '' a; do
    if [[ "${seen}" -eq 1 ]]; then
      i=$((i + 1))
      if [[ "${i}" -eq "$2" ]]; then
        printf '%s' "${a}"
        return 0
      fi
    elif [[ "${a}" == "--" ]]; then seen=1; fi
  done <"${S}/osa.$1"
  return 1
}
osa_count() { cat "${S}/osa.count" 2>/dev/null || echo 0; }
is_alert() { grep -Fq 'display alert' < <(tr '\0' '\n' <"${S}/osa.$1"); }
no_topic_anywhere() { ! grep -rFq -- "${TOPIC}" "${LOG}" "${S}"/osa.* "${S}/curl.argv" 2>/dev/null; }

echo "-- config refusals"
setup nocfg
rm "${H}/.config/ntfy-desktop/env"
run_sub 1
rc=$?
check "missing env file exits non-zero" [ "${rc}" -ne 0 ]
check_has "missing env file is logged" "${LOG}" "no config file"
check_eq "missing env file: no notification" "$(osa_count)" 0
check_not "missing env file: curl never ran" test -f "${S}/curl.count"

setup badmode
chmod 644 "${H}/.config/ntfy-desktop/env"
run_sub 1
check "group-readable env file exits non-zero" [ $? -ne 0 ]
check_has "mode refusal says chmod 600" "${LOG}" "chmod 600"
check_eq "bad mode: no notification" "$(osa_count)" 0

setup notopic
printf 'OTHER=1\n' >"${H}/.config/ntfy-desktop/env"
run_sub 1
check "no NTFY_TOPIC line exits non-zero" [ $? -ne 0 ]
check_has "no NTFY_TOPIC is logged" "${LOG}" "no NTFY_TOPIC"

setup badtopic
printf 'NTFY_TOPIC=a/b?c\n' >"${H}/.config/ntfy-desktop/env"
run_sub 1
check "topic with / and ? exits non-zero" [ $? -ne 0 ]
check_not "bad topic: curl never ran" test -f "${S}/curl.count"

setup badknob "NTFY_DESKTOP_QUIET=loud"
run_sub 1
check "unknown NTFY_DESKTOP_QUIET value exits non-zero" [ $? -ne 0 ]

setup nojq
HOME="${H}" STUB_DIR="${S}" STUB_NOW="${NOW}" CURL_BIN="${B}/curl" OSASCRIPT_BIN="${B}/osascript" \
  DATE_BIN="${B}/date" SLEEP_BIN="${B}/sleep" JQ_BIN="${WORK}/no-such-jq" NTFY_DESKTOP_MAX_LOOPS=1 \
  /bin/bash "${SUB}" >"${LOG}" 2>&1
check "missing jq exits non-zero" [ $? -ne 0 ]
check_has "missing jq is named" "${LOG}" "not found"

echo "-- a page with a link"
setup page
msg pg1 "${NOW}" 4 "" "Runner down" "https://example.com/runbook#8" >"${S}/stream-1"
STUB_BUTTON="Open link" run_sub 1
check "page: exit 0 after the loop limit" [ $? -eq 0 ]
check_eq "page: two osascript calls (banner + alert)" "$(osa_count)" 2
check_eq "page: banner title is the fixed fallback" "$(after_dd 1 1)" "Runner alert"
check_eq "page: banner body is the message" "$(after_dd 1 2)" "Runner down"
check_eq "page: banner has a sound" "$(after_dd 1 3)" "Sosumi"
is_alert 2
ok "page: second call is a modal alert"
check_eq "page: alert gets the click link" "$(after_dd 2 3)" "https://example.com/runbook#8"
check_eq "page: 'Open link' opens the URL" "$(tr -d '\0' <"${S}/open.args")" "https://example.com/runbook#8"
check_has "page: log names id and class" "${LOG}" "shown id=pg1 class=page priority=4"
check_has "page: since on first start is now minus 10 s" "${S}/curl.config.1" "json?since=$((NOW - 10))\""
check_has "page: the topic reaches curl on stdin" "${S}/curl.config.1" "/${TOPIC}/json"
no_topic_anywhere
ok "page: topic is in no log line, osascript arg or curl argv"

echo "-- page dismissed with OK opens nothing"
setup pageok
msg pk1 "${NOW}" 5 "Site down: x" "down" "https://example.com/i/1" >"${S}/stream-1"
STUB_BUTTON="OK" run_sub 1
is_alert 2
ok "priority 5 is a page"
check_eq "message title is used" "$(after_dd 1 1)" "Site down: x"
check_not "OK opens nothing" test -f "${S}/open.args"

echo "-- a quiet notice"
setup quiet
msg q1 "${NOW}" 2 "" "fixed" "https://example.com/x" >"${S}/stream-1"
run_sub 1
check_eq "quiet: one osascript call" "$(osa_count)" 1
check_eq "quiet: no sound argument" "$(after_dd 1 3 || echo none)" "none"
check_eq "quiet: link printed in the body" "$(after_dd 1 2)" $'fixed\nLink: https://example.com/x'
! is_alert 1
ok "quiet: not a modal alert"

setup quietskip "NTFY_DESKTOP_QUIET=skip"
msg qs1 "${NOW}" 3 "" "default prio" >"${S}/stream-1"
msg qs2 "${NOW}" 4 "" "a page" >>"${S}/stream-1"
run_sub 1
check_eq "quiet=skip: priority 3 skipped, page still shown" "$(osa_count)" 2
check_has "quiet=skip: skip is logged" "${LOG}" "skipped id=qs1: quiet"

setup nopri
printf '{"id":"np1","time":%s,"event":"message","topic":"%s","message":"no priority"}\n' "${NOW}" "${TOPIC}" >"${S}/stream-1"
run_sub 1
check_has "missing priority counts as 3 (quiet)" "${LOG}" "shown id=np1 class=quiet priority=3"

echo "-- banner style for pages"
setup bstyle "NTFY_DESKTOP_PAGE_STYLE=banner"
msg bs1 "${NOW}" 4 "" "page" "https://example.com/y" >"${S}/stream-1"
run_sub 1
check_eq "banner style: one call, no alert" "$(osa_count)" 1
check_eq "banner style: sound" "$(after_dd 1 3)" "Sosumi"
check_eq "banner style: link in body" "$(after_dd 1 2)" $'page\nLink: https://example.com/y'

echo "-- quoting: message text never becomes code"
setup quote
evil=$'say "hi" \\ back\\slash\nline two $(touch '"${WORK}"$'/pwned) `touch '"${WORK}"$'/pwned2` end'
evil_title=$'-e "x" & \'y\' $(touch '"${WORK}"$'/pwned3)'
msg qt1 "${NOW}" 4 "${evil_title}" "${evil}" >"${S}/stream-1"
run_sub 1
check_eq "quoting: body reaches osascript byte for byte" "$(after_dd 1 2)" "${evil}"
check_eq "quoting: title reaches osascript byte for byte" "$(after_dd 1 1)" "${evil_title}"
check_eq "quoting: alert body byte for byte" "$(after_dd 2 2)" "${evil}"
check_eq "quoting: script source is fixed (-e 1 is 'on run argv')" "$(arg 1 2)" "on run argv"
check_not "quoting: \$(...) did not run" test -e "${WORK}/pwned"
check_not "quoting: backticks did not run" test -e "${WORK}/pwned2"
check_not "quoting: \$(...) in the title did not run" test -e "${WORK}/pwned3"

echo "-- dedupe across a reconnect"
setup dedupe
msg d1 $((NOW - 10)) 4 "" "first" >"${S}/stream-1"
{
  printf '{"id":"ka1","time":%s,"event":"open","topic":"%s"}\n' $((NOW - 5)) "${TOPIC}"
  msg d1 $((NOW - 10)) 4 "" "first"
  msg d2 $((NOW - 2)) 2 "" "second"
} >"${S}/stream-2"
run_sub 2
check_eq "dedupe: d1 shown once" "$(grep -c 'shown id=d1' "${LOG}")" 1
check_has "dedupe: replay of d1 is skipped" "${LOG}" "skipped id=d1: already shown"
check_has "dedupe: d2 shown" "${LOG}" "shown id=d2"
check_eq "dedupe: 3 osascript calls (page 2 + quiet 1)" "$(osa_count)" 3
check_has "reconnect asks since the newest time seen, minus 10 s" "${S}/curl.config.2" "json?since=$((NOW - 10))\""
check_has "reconnect slept between connections" "${S}/sleep.args" "5"
no_topic_anywhere
ok "dedupe: topic is in no log line"

setup restart
msg r1 $((NOW - 30)) 4 "" "one" >"${S}/stream-1"
run_sub 1
cp "${S}/stream-1" "${S}/stream-2"
run_sub 2
check_eq "dedupe survives a process restart" "$(osa_count)" 2

echo "-- an open line does not move since"
setup openonly
mkdir -p "${H}/.local/state/ntfy-desktop"
printf '%s\n' $((NOW - 600)) >"${H}/.local/state/ntfy-desktop/last_time"
printf '{"id":"op1","time":%s,"event":"open","topic":"%s"}\n' "${NOW}" "${TOPIC}" >"${S}/stream-1"
printf '{"id":"ka2","time":%s,"event":"keepalive","topic":"%s"}\n' $((NOW + 45)) "${TOPIC}" >"${S}/stream-2"
run_sub 3
check_has "open only: first since is last_time - 10" "${S}/curl.config.1" "json?since=$((NOW - 610))\""
check_has "open only: second since did not move" "${S}/curl.config.2" "json?since=$((NOW - 610))\""
check_has "a keepalive moves since" "${S}/curl.config.3" "json?since=$((NOW + 35))\""

echo "-- backoff is capped at 60 s"
setup backoff
run_sub 6
check_eq "backoff doubles to the cap" "$(tr '\n' ' ' <"${S}/sleep.args")" "5 10 20 40 60 "

echo "-- catch-up window and sent time"
setup catchup "NTFY_DESKTOP_CATCHUP_S=3600"
printf '%s\n' $((NOW - 100000)) >"${WORK}/lt"
mkdir -p "${H}/.local/state/ntfy-desktop"
cp "${WORK}/lt" "${H}/.local/state/ntfy-desktop/last_time"
{
  msg old1 $((NOW - 7200)) 4 "" "too old"
  msg mid1 $((NOW - 1800)) 4 "" "while asleep"
} >"${S}/stream-1"
run_sub 1
check_has "since is clamped to the catch-up window" "${S}/curl.config.1" "json?since=$((NOW - 3600))\""
check_has "a message older than the window is skipped" "${LOG}" "skipped id=old1: older than the catch-up window"
check_eq "a caught-up message says when it was sent" "$(after_dd 1 2)" "while asleep (sent 15:16)"

echo "-- odd input"
setup odd
{
  printf 'not json at all\n'
  printf '{"id":"bad id!","time":%s,"event":"message","topic":"%s","message":"x"}\n' "${NOW}" "${TOPIC}"
  msg c1 "${NOW}" 4 "" "bad link" "javascript:alert(1)"
  msg c2 "${NOW}" 4 "" "plain http" "http://example.com"
  msg long1 "${NOW}" 2 "" "$(printf 'x%.0s' $(seq 1 700))"
  printf '{"id":"del1","time":%s,"event":"message_delete","topic":"%s"}\n' "${NOW}" "${TOPIC}"
} >"${S}/stream-1"
run_sub 1
check_has "non-JSON line is skipped and logged" "${LOG}" "skipped a line that is not JSON"
check_has "unusable id is skipped" "${LOG}" "skipped a message with no usable id"
check_has "javascript: link dropped" "${LOG}" "id=c1: dropped a click link"
check_has "http: link dropped" "${LOG}" "id=c2: dropped a click link"
check_eq "c1 alert has no link" "$(after_dd 2 3)" ""
check_eq "long body is clipped to 600 + ..." "$(after_dd 5 2 | wc -c | tr -d ' ')" 603
check_lacks "message_delete shows nothing" "${LOG}" "del1"
no_topic_anywhere
ok "odd: topic is in no log line"

echo "-- dead stream (no keepalive) reconnects"
setup dead
msg h1 "${NOW}" 2 "" "before stall" >"${S}/stream-1"
: >"${S}/hang-1"
msg h2 "${NOW}" 2 "" "after reconnect" >"${S}/stream-2"
start=$SECONDS
READ_T=1 run_sub 2
check_eq "a silent stream is dropped after the read timeout" "$(cat "${S}/curl.count")" 2
check_has "a silent stream is logged as such" "${LOG}" "no data for 1 s; reconnecting"
check "the read timeout did not wait for curl to end" [ $((SECONDS - start)) -lt 5 ]
check_eq "both messages shown" "$(osa_count)" 2

echo "-- osascript failure is logged, not fatal"
setup osafail
msg of1 "${NOW}" 2 "" "x" >"${S}/stream-1"
STUB_OSA_RC=1 run_sub 1
check "osascript failure exits 0 at the loop limit" [ $? -eq 0 ]
check_has "osascript failure is logged" "${LOG}" "id=of1: osascript failed"

exit "${fail}"
