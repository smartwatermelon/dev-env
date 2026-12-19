#!/usr/bin/env bash
# run-digest.sh must fail rather than publish a digest that understates the
# queue. Every assertion here covers a way the tool could report "nothing needs
# your attention" while actually having lost the ability to tell — which is the
# only failure mode that would make it worse than not existing.
set -uo pipefail
unset CDPATH
unset BASH_ENV GH_TOKEN GH_HOST GITHUB_TOKEN
# Inside a Claude Code session gh can be an exported function, which a child
# bash runs instead of the stub on PATH (dev-env#215).
unset -f gh

HERE="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DIR="${HERE}/.."
WORK="${TMPDIR:-/tmp}/dd-run-test-$$"
BIN="${WORK}/bin"
mkdir -p "${BIN}"
trap 'rm -rf "${WORK}"' EXIT

fail=0
_pass() { echo "  PASS: $1"; }
_fail() { echo "  FAIL: $1" >&2; fail=1; }

# Stub gh: one owner has an open Dependabot PR, the others have none. Enough
# to drive the pipeline without touching the network.
cat >"${BIN}/gh" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  search)
    if [[ "$*" == *"--owner one"* ]]; then
      echo '[{"repository":{"nameWithOwner":"one/repo"},"number":1}]'
    else
      echo '[]'
    fi ;;
  api)
    # The gh wrapper on PATH asks for the current identity before forwarding
    # any command, so a stub that does not answer this never sees the rest.
    if [[ "$*" == "api user"* ]]; then
      echo 'twistedmelonman'
    elif [[ "$*" == *graphql* ]]; then
      if [[ "$*" == *defaultBranchRef* ]]; then
        echo '{"data":{"repository":{"defaultBranchRef":{"target":{"statusCheckRollup":{"contexts":{"nodes":[]}}}}}}}'
      else
        cat <<'JSON'
{"data":{"repository":{"pullRequest":{
  "number":1,"title":"chore: bump left-pad from 1.0.0 to 1.0.1",
  "createdAt":"2026-09-01T00:00:00Z","updatedAt":"2026-09-01T00:00:00Z",
  "isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN",
  "headRefOid":"abc","reviewDecision":null,"autoMergeRequest":null,
  "labels":{"nodes":[]},
  "commits":{"nodes":[{"commit":{"statusCheckRollup":{"contexts":{"nodes":[
    {"name":"validate","conclusion":"SUCCESS","status":"COMPLETED","isRequired":true}
  ]}}}}]}}}}}
JSON
      fi
    else
      echo '{"name":"probe"}'
    fi ;;
  *) echo '[]' ;;
esac
STUB
chmod +x "${BIN}/gh"

# A missing token means an owner cannot be surveyed. Publishing anyway would
# report that owner's queue as empty, which is a lie the reader cannot detect.
PATH="${BIN}:${PATH}" DIGEST_OWNERS="one two" DIGEST_TOKEN_ONE="t" \
  bash "${DIR}/run-digest.sh" --dry-run >/dev/null 2>"${WORK}/missing.err"
missing_rc=$?
if [[ "${missing_rc}" -ne 0 ]] && grep -q "DIGEST_TOKEN_TWO is not set" "${WORK}/missing.err"; then
  _pass "a missing owner token fails the run instead of omitting that owner"
else
  _fail "a missing owner token did not fail the run"
fi

# The probe exists because a token that has lost private-repo access still
# answers searches successfully, returning only public results. Verified
# against the live API 2026-09-11: an unreadable probe exits 1 and run-digest
# propagates it.
cat >"${BIN}/gh" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  api)
    if [[ "$*" == "api user"* ]]; then echo 'twistedmelonman'
    elif [[ "$*" == *"repos/"* && "$*" != *graphql* ]]; then exit 1
    else echo '[]'; fi ;;
  *) echo '[]' ;;
esac
STUB
chmod +x "${BIN}/gh"
PATH="${BIN}:${PATH}" DIGEST_OWNERS="one" DIGEST_TOKEN_ONE="t" \
  DIGEST_PROBE_ONE="one/private" \
  bash "${DIR}/run-digest.sh" --dry-run >/dev/null 2>"${WORK}/probe.err"
probe_rc=$?
if [[ "${probe_rc}" -ne 0 ]] && grep -q "cannot read commits on private probe repo" "${WORK}/probe.err"; then
  _pass "an unreadable private probe fails the run"
else
  _fail "an unreadable private probe did not fail the run (exit ${probe_rc})"
fi

# An empty queue is a real state and must render as an explicit statement, not
# as a crash and not as a silently empty body.
cat >"${BIN}/gh" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  api)
    if [[ "$*" == "api user"* ]]; then echo 'twistedmelonman'
    else echo '{"name":"probe"}'; fi ;;
  *) echo '[]' ;;
esac
STUB
chmod +x "${BIN}/gh"
empty_out="$(PATH="${BIN}:${PATH}" DIGEST_OWNERS="one" DIGEST_TOKEN_ONE="t" \
  bash "${DIR}/run-digest.sh" --dry-run 2>/dev/null)"
if grep -q "No open Dependabot pull requests" <<<"${empty_out}"; then
  _pass "a genuinely empty queue renders as an explicit statement"
else
  _fail "an empty queue did not render correctly"
fi

# A malformed workflow exception list still publishes, then fails the run.
printf 'w/a\tall\n' >"${WORK}/bad-exceptions.tsv"
bad_out="$(PATH="${BIN}:${PATH}" DIGEST_OWNERS="one" DIGEST_TOKEN_ONE="t" \
  DIGEST_WORKFLOW_EXCEPTIONS="${WORK}/bad-exceptions.tsv" \
  bash "${DIR}/run-digest.sh" --dry-run 2>"${WORK}/badexc.err")"
bad_rc=$?
if [[ "${bad_rc}" -ne 0 ]] && grep -q 'workflow-exceptions.tsv is malformed' "${WORK}/badexc.err" \
  && grep -q 'Not checked: the exception list is malformed' <<<"${bad_out}"; then
  _pass "a malformed exception list renders as not checked and fails the run"
else
  _fail "a malformed exception list did not fail loudly (exit ${bad_rc})"
fi

# A populated queue must be surveyed and rendered, not merely "not crash".
# This is the positive case that proves the failure assertions above are not
# passing for the trivial reason that nothing ever works.
cat >"${BIN}/gh" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  search)
    if [[ "$*" == *"--owner one"* ]]; then
      echo '[{"repository":{"nameWithOwner":"one/repo"},"number":1}]'
    else
      echo '[]'
    fi ;;
  api)
    if [[ "$*" == "api user"* ]]; then echo 'twistedmelonman'
    elif [[ "$*" == *defaultBranchRef* ]]; then
      echo '{"data":{"repository":{"defaultBranchRef":{"target":{"statusCheckRollup":{"contexts":{"nodes":[
        {"name":"validate","conclusion":"SUCCESS","completedAt":"2026-08-30T00:00:00Z"},
        {"name":"validate","conclusion":"FAILURE","completedAt":"2026-08-31T00:00:00Z"},
        {"context":"netlify/x","state":"SUCCESS","createdAt":"2026-08-29T00:00:00Z"}]}}}}}}}'
    elif [[ "$*" == *graphql* ]]; then
      cat <<'JSON'
{"data":{"repository":{"pullRequest":{
  "number":1,"title":"chore: bump left-pad from 1.0.0 to 1.0.1",
  "createdAt":"2026-09-01T00:00:00Z","updatedAt":"2026-09-01T00:00:00Z",
  "isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN",
  "headRefOid":"abc","reviewDecision":null,"autoMergeRequest":null,
  "labels":{"nodes":[]},
  "commits":{"nodes":[{"commit":{"statusCheckRollup":{"contexts":{"nodes":[
    {"name":"validate","conclusion":"SUCCESS","status":"COMPLETED","isRequired":true}
  ]}}}}]}}}}}
JSON
    else echo '{"name":"probe"}'; fi ;;
  *) echo '[]' ;;
esac
STUB
chmod +x "${BIN}/gh"
populated="$(PATH="${BIN}:${PATH}" DIGEST_OWNERS="one" DIGEST_TOKEN_ONE="t" \
  bash "${DIR}/run-digest.sh" --dry-run 2>/dev/null)"

# dev-env#331: collect.sh records when each base-branch check last finished,
# keeping the latest of repeated names, and when each PR check finished.
collected="$(PATH="${BIN}:${PATH}" GH_TOKEN="t" bash "${DIR}/collect.sh" one 2>/dev/null)"
base_checks="$(jq -c '.baseChecks' <<<"${collected}" 2>/dev/null)"
want_checks='{"netlify/x":{"conclusion":"SUCCESS","at":"2026-08-29T00:00:00Z"},"validate":{"conclusion":"FAILURE","at":"2026-08-31T00:00:00Z"}}'
if [[ "${base_checks}" == "${want_checks}" ]]; then
  _pass "collect.sh records the latest base result and its time for each check"
else
  _fail "baseChecks wrong: ${base_checks:-<none>}"
fi
if [[ "$(jq -c '.baseRed' <<<"${collected}" 2>/dev/null)" == '["validate"]' ]]; then
  _pass "collect.sh still lists the red base checks"
else
  _fail "baseRed wrong: $(jq -c '.baseRed' <<<"${collected}" 2>/dev/null)"
fi
if grep -q "1 open Dependabot PRs" <<<"${populated}" \
  && grep -q "one/repo#1" <<<"${populated}"; then
  _pass "a populated queue is surveyed and rendered"
else
  _fail "a populated queue did not render the PR"
fi
if grep -q "No open Dependabot pull requests" <<<"${populated}"; then
  _fail "a populated queue was reported as empty"
else
  _pass "a populated queue is not reported as empty"
fi

# dev-env#179: the section always appears. An unlistable owner is not checked.
if grep -q '^## Standards warnings' <<<"${populated}"; then
  _pass "the digest carries a standards warnings section"
else
  _fail "the digest has no standards warnings section"
fi
if grep -q '| all of one | OWNER NOT LISTED:' <<<"${populated}" \
  && ! grep -q 'No warnings' <<<"${populated}"; then
  _pass "an owner whose repositories cannot be listed renders as not checked"
else
  _fail "an unlistable owner did not render as not checked"
fi
# dev-env#166: the CodeQL section appears too, and names the unlisted owner.
if grep -q '^## CodeQL' <<<"${populated}" \
  && grep -q 'one. CodeQL setup of their repositories is unknown' <<<"${populated}"; then
  _pass "the digest carries a CodeQL section that names an unlisted owner"
else
  _fail "the digest has no CodeQL section, or it hides the unlisted owner"
fi

# dev-env#228: the stub PR is from 2026-09-01, so it is past the deadline and
# must reach ntfy. The curl stub records its arguments and stdin.
cat >"${BIN}/curl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" >"${CURL_LOG}"
cat >"${CURL_LOG}.body"
exit "${CURL_RC:-0}"
STUB
chmod +x "${BIN}/curl"
publish() { # publish <topic> <curl rc>; prints the exit code
  : >"${WORK}/curl.log"
  rm -f "${WORK}/curl.log.body"
  PATH="${BIN}:${PATH}" DIGEST_OWNERS="one" DIGEST_TOKEN_ONE="t" \
    NTFY_TOPIC="$1" NTFY_BASE="https://ntfy.test" CURL_LOG="${WORK}/curl.log" CURL_RC="$2" \
    bash "${DIR}/run-digest.sh" >"${WORK}/publish.out" 2>&1
  echo "$?"
}
rc="$(publish topic 0)"
if [[ "${rc}" -eq 0 ]] && grep -qx 'https://ntfy.test/topic' "${WORK}/curl.log" \
  && grep -q '^Title: Dependabot: 1 PRs not merged automatically$' "${WORK}/curl.log" \
  && grep -qx 'one/repo#1: not-attempted' "${WORK}/curl.log.body"; then
  _pass "a PR past the deadline is pushed to ntfy with its reason"
else
  _fail "no ntfy push for a PR past the deadline (rc ${rc}); see ${WORK}/publish.out"
  cat "${WORK}/curl.log" "${WORK}/publish.out" >&2
fi
rc="$(publish "" 0)"
if [[ "${rc}" -ne 0 ]] && [[ ! -s "${WORK}/curl.log" ]] \
  && grep -q '::error::NTFY_TOPIC is empty; 1 PRs not merged automatically' "${WORK}/publish.out"; then
  _pass "an empty NTFY_TOPIC fails the run instead of dropping the alert"
else
  _fail "an empty NTFY_TOPIC did not fail the run (rc ${rc})"
fi
rc="$(publish topic 22)"
if [[ "${rc}" -ne 0 ]] && grep -q '::error::ntfy delivery failed' "${WORK}/publish.out"; then
  _pass "a failed ntfy delivery fails the run"
else
  _fail "a failed ntfy delivery did not fail the run (rc ${rc})"
fi
: >"${WORK}/curl.log"
PATH="${BIN}:${PATH}" DIGEST_OWNERS="one" DIGEST_TOKEN_ONE="t" NTFY_TOPIC=topic \
  CURL_LOG="${WORK}/curl.log" bash "${DIR}/run-digest.sh" --dry-run >/dev/null 2>&1
if [[ ! -s "${WORK}/curl.log" ]]; then
  _pass "a dry run sends no push"
else
  _fail "a dry run sent an ntfy push"
fi

# #229 D: no PR open, but the default branch is red.
# The alert still goes out at priority 4.
cat >"${BIN}/gh" <<'STUB'
#!/usr/bin/env bash
sha=dddddddddddddddddddddddddddddddddddddddd
case "$1" in
  api)
    if [[ "$*" == "api user"* ]]; then echo 'twistedmelonman'
    elif [[ "$*" == *installation/repositories* ]]; then
      echo '[{"total_count":1,"repositories":[{"full_name":"one/site","default_branch":"main","archived":false,"fork":false,"private":false}]}]'
    elif [[ "$*" == *"repos/one/site/commits/main"* ]]; then echo "${sha}"
    elif [[ "$*" == *"commits/${sha}/check-runs"* ]]; then
      echo '[{"total_count":1,"check_runs":[{"id":1,"name":"build","status":"completed","conclusion":"failure","app":{"slug":"github-actions"}}]}]'
    elif [[ "$*" == *"commits/${sha}/status"* ]]; then echo '{"state":"success","statuses":[]}'
    else echo '{"name":"probe"}'; fi ;;
  *) echo '[]' ;;
esac
STUB
chmod +x "${BIN}/gh"
rc="$(publish topic 0)"
if [[ "${rc}" -eq 0 ]] && grep -q '^Title: Digest: 1 default branches red$' "${WORK}/curl.log" \
  && grep -qx 'Priority: 4' "${WORK}/curl.log" \
  && grep -qx 'one/site: default branch red (build)' "${WORK}/curl.log.body"; then
  _pass "a red default branch is pushed to ntfy with no Dependabot PR open"
else
  _fail "no ntfy push for a red default branch (rc ${rc}); see ${WORK}/publish.out"
  cat "${WORK}/curl.log" "${WORK}/publish.out" >&2
fi

# dev-env#170: collect.sh reads the freeze marker only for a listed
# repository. 200 is on, 404 is off, anything else is unknown.
cat >"${BIN}/gh" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  search) echo '[{"repository":{"nameWithOwner":"one/repo"},"number":1}]' ;;
  api)
    if [[ "$*" == "api user"* ]]; then echo 'twistedmelonman'
    elif [[ "$*" == *"/contents/"* ]]; then
      echo "$*" >>"${STUB_LOG}"
      case "${STUB_FREEZE}" in
        on) echo '{"type":"file","encoding":"base64","content":"MS4xOC41Cg==\n"}' ;;
        odd) echo '{"type":"file","encoding":"base64","content":"fCBbeF0oaHR0cDovL3gpIHwK\n"}' ;;
        off) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
        *) echo "gh: Server Error (HTTP 500)" >&2; exit 1 ;;
      esac
    elif [[ "$*" == *defaultBranchRef* ]]; then
      echo '{"data":{"repository":{"defaultBranchRef":{"target":{"statusCheckRollup":{"contexts":{"nodes":[]}}}}}}}'
    elif [[ "$*" == *graphql* ]]; then
      echo '{"data":{"repository":{"pullRequest":{"number":1,"title":"chore: bump left-pad from 1.0.0 to 1.0.1","createdAt":"2026-09-01T00:00:00Z","updatedAt":"2026-09-01T00:00:00Z","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefOid":"abc","reviewDecision":null,"autoMergeRequest":null,"labels":{"nodes":[]},"commits":{"nodes":[{"commit":{"statusCheckRollup":{"contexts":{"nodes":[{"name":"validate","conclusion":"SUCCESS","status":"COMPLETED","isRequired":true}]}}}}]}}}}}'
    else echo '{"name":"probe"}'; fi ;;
  *) echo '[]' ;;
esac
STUB
chmod +x "${BIN}/gh"
fzlist="${WORK}/release-freeze.tsv"
printf '# test list\none/repo\t.github/release-freeze\n' >"${fzlist}"
fzlog="${WORK}/freeze-calls.log"
freeze_of() { # freeze_of <stub mode> <list file>
  : >"${fzlog}"
  PATH="${BIN}:${PATH}" GH_TOKEN="t" STUB_FREEZE="$1" STUB_LOG="${fzlog}" DIGEST_RELEASE_FREEZE="$2" \
    bash "${DIR}/collect.sh" one 2>/dev/null | jq -c '.freeze'
}
_freeze() { # _freeze <stub mode> <list file> <want> <label>
  local got
  got="$(freeze_of "$1" "$2")"
  if [[ "${got}" == "$3" ]]; then _pass "$4"; else _fail "$4 (freeze: ${got:-<none>})"; fi
}
_freeze on "${fzlist}" '{"state":"on","path":".github/release-freeze","release":"1.18.5"}' \
  "a marker on the default branch is a freeze, and its first line names the release"
_freeze odd "${fzlist}" '{"state":"on","path":".github/release-freeze","release":null}' \
  "marker text that is not a plain version word is not shown"
_freeze off "${fzlist}" '{"state":"off","path":".github/release-freeze","release":null}' \
  "a 404 for the marker is no freeze"
_freeze error "${fzlist}" '{"state":"unknown","path":".github/release-freeze","release":null}' \
  "a marker that cannot be read is unknown, not a freeze"
printf '# nothing listed\n' >"${WORK}/empty-freeze.tsv"
_freeze on "${WORK}/empty-freeze.tsv" 'null' "a repository not on the list is not asked"
if [[ -s "${fzlog}" ]]; then
  _fail "an unlisted repository's marker was read: $(cat "${fzlog}")"
else
  _pass "no marker read is made for an unlisted repository"
fi
printf 'one/repo .github/release-freeze\n' >"${WORK}/bad-freeze.tsv"
if PATH="${BIN}:${PATH}" GH_TOKEN="t" STUB_FREEZE=on STUB_LOG="${fzlog}" \
  DIGEST_RELEASE_FREEZE="${WORK}/bad-freeze.tsv" bash "${DIR}/collect.sh" one >/dev/null 2>"${WORK}/bad-freeze.err"; then
  _fail "a malformed freeze list was accepted"
elif grep -q "line 1" "${WORK}/bad-freeze.err"; then
  _pass "a malformed freeze list is refused, naming the line"
else
  _fail "a malformed freeze list failed without naming the line"
fi
if PATH="${BIN}:${PATH}" GH_TOKEN="t" DIGEST_RELEASE_FREEZE="" bash "${DIR}/collect.sh" one >/dev/null 2>&1; then
  _pass "the tracked freeze list loads"
else
  _fail "the tracked release-freeze.tsv does not load"
fi

if [[ "${fail}" -eq 0 ]]; then
  echo "test-run-digest: all assertions passed"
else
  echo "test-run-digest: FAILURES"
fi
exit "${fail}"
