#!/usr/bin/env bash
# classify.sh must put every PR in the bucket that names what a human has to do
# about it, and must never drop a PR from the stream.
set -uo pipefail
unset CDPATH
# Hermetic: bash sources BASH_ENV in every non-interactive shell, and this
# machine's profile defines a `gh` shell function there. classify.sh does not
# call gh, but the same profile can also alter jq behavior, so unset it.
unset BASH_ENV GH_TOKEN GH_HOST GITHUB_TOKEN

HERE="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLASSIFY="${HERE}/../classify.sh"
FIX="${HERE}/fixtures"
WORK="${TMPDIR:-/tmp}/dd-classify-test-$$"
mkdir -p "${WORK}"
trap 'rm -rf "${WORK}"' EXIT

fail=0
_pass() { echo "  PASS: $1"; }
_fail() { echo "  FAIL: $1" >&2; fail=1; }

out="${WORK}/synthetic.out"
if ! bash "${CLASSIFY}" <"${FIX}/synthetic.ndjson" >"${out}" 2>"${WORK}/synthetic.err"; then
  _fail "classify.sh exited non-zero on the synthetic fixture"
  cat "${WORK}/synthetic.err" >&2
fi

# bucket_of <repo> -> the bucket assigned to that fixture record
bucket_of() {
  jq -r --arg r "$1" 'select(.repo == $r) | .bucket' "${out}"
}
field_of() {
  jq -r --arg r "$1" --arg f "$2" 'select(.repo == $r) | .[$f] | tostring' "${out}"
}

# Each case states the behavior it pins, not just the expected string, because
# several of these encode a distinction that was got wrong before.
expect_bucket() {
  local repo="$1" want="$2" why="$3" got
  got="$(bucket_of "${repo}")" || got=""
  if [[ "${got}" == "${want}" ]]; then
    _pass "${repo}: ${want} (${why})"
  else
    _fail "${repo}: expected ${want}, got ${got:-<missing>} (${why})"
  fi
}

expect_bucket o/ready ready-to-merge \
  "all required green, nothing advisory red"
expect_bucket o/hookblocked hook-blocked \
  "a required NEUTRAL CodeQL does not block GitHub but does block the hook"
expect_bucket o/neutralok ready-to-merge \
  "NEUTRAL on Netlify informational and Seer checks is excluded by the hook"
expect_bucket o/needswork needs-work \
  "a failing REQUIRED check is the only thing that means code changes"
expect_bucket o/behind update-branch "mergeable but BEHIND its base"
expect_bucket o/conflicted conflicted "DIRTY means a real conflict"
expect_bucket o/pendingctx waiting-on-ci \
  "a StatusContext still PENDING must not read as passed"
expect_bucket o/inherited advisory-red "red, but inherited from a red base branch"
expect_bucket o/held held "a hold label wins over any computed bucket"
expect_bucket o/changesreq hook-blocked "CHANGES_REQUESTED blocks the hook"
expect_bucket o/baseunknown advisory-red "base state unknown, still not ready"

# The inherited/own split is what tells a human whether to fix the PR or the
# repo. Getting it backwards sends them to the wrong file.
inherited_of_inherited="$(field_of o/inherited inheritedFailures)" || inherited_of_inherited=""
own_of_inherited="$(field_of o/inherited ownFailures)" || own_of_inherited=""
want_inherited='["audit-gate"]'
want_own='[]'
if [[ "${inherited_of_inherited}" == "${want_inherited}" \
  && "${own_of_inherited}" == "${want_own}" ]]; then
  _pass "o/inherited: audit-gate attributed to the base branch, not the PR"
else
  _fail "o/inherited: inherited/own split wrong (inherited=${inherited_of_inherited}, own=${own_of_inherited})"
fi

# When the base branch could not be read, claiming the PR owns its failures
# would be an assertion the data does not support.
base_known="$(field_of o/baseunknown baseRedKnown)" || base_known=""
base_inherited="$(field_of o/baseunknown inheritedFailures)" || base_inherited=""
if [[ "${base_known}" == "false" && "${base_inherited}" == "${want_own}" ]]; then
  _pass "o/baseunknown: unknown base state claims no attribution"
else
  _fail "o/baseunknown: should report baseRedKnown=false and claim nothing"
fi

# whyManual must state what was computed, never guess. A grouped-update title
# does not parse as a version bump, and saying "major" there would be a claim
# the script never checked.
why_needswork="$(field_of o/needswork whyManual)" || why_needswork=""
if [[ "${why_needswork}" == "major: vitest 3→5" ]]; then
  _pass "whyManual states the computed semver jump"
else
  _fail "whyManual should read 'major: vitest 3→5', got '${why_needswork}'"
fi
why_hookblocked="$(field_of o/hookblocked whyManual)" || why_hookblocked=""
if [[ "${why_hookblocked}" == "grouped update" ]]; then
  _pass "whyManual reports a grouped update as grouped, not as a major"
else
  _fail "whyManual should read 'grouped update', got '${why_hookblocked}'"
fi

# Dependabot PRs get a non-required NEUTRAL CodeQL; the hook allows it (#726).
advisory_in="${WORK}/neutral-advisory.ndjson"
jq -c 'select(.repo == "o/hookblocked")
  | .repo = "o/neutraladvisory"
  | .checks |= map(if .name == "CodeQL" then .required = false else . end)' \
  "${FIX}/synthetic.ndjson" >"${advisory_in}"
advisory_got="$(bash "${CLASSIFY}" <"${advisory_in}" | jq -r '"\(.bucket) \(.hookBlockers | length)"')" \
  || advisory_got=""
if [[ "${advisory_got}" == "ready-to-merge 0" ]]; then
  _pass "o/neutraladvisory: a non-required NEUTRAL CodeQL does not block the hook"
else
  _fail "o/neutraladvisory: expected 'ready-to-merge 0', got '${advisory_got:-<missing>}'"
fi

# No PR may be silently lost. jq drops a record whose expression raises without
# any error or non-zero exit, so a digest can quietly go incomplete — which
# defeats its only purpose. This is the guard, and the case below proves the
# guard is not vacuous.
in_n="$(grep -c . "${FIX}/synthetic.ndjson")" || in_n=0
out_n="$(grep -c . "${out}")" || out_n=0
if [[ "${in_n}" -eq "${out_n}" ]]; then
  _pass "every input PR appears in the output (${in_n})"
else
  _fail "dropped PRs: ${in_n} in, ${out_n} out"
fi

# Guard the guard: break capture() the way it was actually broken, and confirm
# classify.sh refuses to emit rather than returning a short list. Without this,
# the count assertion above could pass while proving nothing.
broken="${WORK}/broken-classify.sh"
# Build the sed program from a literal dollar rather than writing it inline,
# so the pattern reaches sed unexpanded without a single-quoted dollar for
# the linter to flag. The two forms must be byte-identical to the ones in
# classify.sh; the guard below proves the substitution actually happened.
dollar='\044'
good_form="$(printf '")? // null) as %bbump' "${dollar}")"
bad_form="$(printf '")) as %bbump' "${dollar}")"
sed "s|${good_form}|${bad_form}|" "${CLASSIFY}" >"${broken}"
if ! grep -qF "${bad_form}" "${broken}"; then
  _fail "could not reproduce the known-bad capture form; this test proves nothing"
elif bash "${broken}" <"${FIX}/synthetic.ndjson" >/dev/null 2>&1; then
  _fail "known-bad capture form still exited 0; the drop guard is not working"
else
  _pass "known-bad capture form is caught by the drop guard"
fi

# An empty queue is a real state. classify.sh must emit nothing at all for it:
# a lone newline would be counted downstream as one record, so the digest would
# report a PR that does not exist and the "queue: clear" title would never fire.
empty_out="$(: | bash "${CLASSIFY}" 2>/dev/null; printf 'rc=%s' "$?")"
if [[ "${empty_out}" == "rc=0" ]]; then
  _pass "empty input produces no output and exits 0"
else
  _fail "empty input should emit nothing and exit 0, got '${empty_out}'"
fi

# The real fleet state on 2026-09-11, recorded before it changed. All four of
# these were MERGEABLE with every required check green, which is exactly why a
# bucket built on branch protection alone would have recommended merging PRs
# whose builds fail.
real="${WORK}/real.out"
if bash "${CLASSIFY}" <"${FIX}/live-2026-09-11.ndjson" >"${real}" 2>/dev/null; then
  real_rows="$(grep -c . "${real}")" || real_rows=0
  if [[ "${real_rows}" -eq 4 ]]; then
    _pass "real fixture: all 4 PRs classified"
  else
    _fail "real fixture: expected 4 rows, got ${real_rows}"
  fi
  ready_rows="$(jq -r 'select(.bucket == "ready-to-merge")' "${real}" 2>/dev/null | wc -l | tr -d ' ')"
  if [[ "${ready_rows}" == "0" ]]; then
    _pass "real fixture: none recommended for merge despite all being MERGEABLE"
  else
    _fail "real fixture: a PR with failing builds was put in ready-to-merge"
  fi
else
  _fail "classify.sh failed on the real fixture"
fi


# A check whose fields came back null is an access failure, not a passing
# check. GitHub returns statusCheckRollup with HTTP 200 and the correct
# totalCount, then nulls every CheckRun the credential may not read —
# a fine-grained token, or an app installation lacking Checks: read
# (github.com/orgs/community/discussions/129512). Measured 2026-09-11: 11 of 12
# contexts null, and the one survivor was a Netlify StatusContext.
#
# collect.sh refuses that response outright. This asserts the consequence if it
# ever stops doing so: nulled checks must never read as "nothing is failing".
nulled='{"repo":"o/r","number":9,"title":"chore: bump foo from 1.0.0 to 2.0.0","createdAt":"2026-09-01T00:00:00Z","updatedAt":"2026-09-01T00:00:00Z","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"UNSTABLE","reviewDecision":null,"autoMerge":false,"labels":[],"checks":[{"name":null,"conclusion":null,"status":null,"required":null}],"baseRed":[]}'
nulled_bucket="$(bash "${CLASSIFY}" <<<"${nulled}" | jq -r '.bucket')"
if [[ -z "${nulled_bucket}" ]]; then
  _fail "the nulled-checks assertion produced no bucket — it would pass vacuously"
fi
if [[ "${nulled_bucket}" == "ready-to-merge" ]]; then
  _fail "a PR whose checks are all null classified as ready-to-merge — a token that cannot read checks would recommend merging failing PRs"
else
  _pass "nulled checks do not classify as ready-to-merge (got ${nulled_bucket})"
fi


# dev-env#228: a PR the automatic path did not merge. The synthetic fixture is
# dated 2026-09-01, so every record there is past the deadline.
expect_nm() {
  local repo="$1" want="$2" why="$3" got
  got="$(jq -r --arg r "${repo}" 'select(.repo == $r) | "\(.notMerged) \(.notMergedReason)"' "$4")"
  if [[ "${got}" == "${want}" ]]; then _pass "${repo}: ${want} (${why})"; else _fail "${repo}: expected '${want}', got '${got}' (${why})"; fi
}
expect_nm o/ready "true not-attempted" "green but still open: the gate did not merge it" "${out}"
expect_nm o/needswork "true red-check" "its own required check failed" "${out}"
expect_nm o/inherited "true main-red" "every failure is also red on the base branch" "${out}"
expect_nm o/baseunknown "true red-check" \
  "base state unreadable: never blamed on main" "${out}"
expect_nm o/conflicted "true conflicted" "a conflict stops the merge" "${out}"
expect_nm o/held "false null" "a held PR was parked on purpose" "${out}"

# Fresh records, so the age deadline can be tested on both sides.
fresh="${WORK}/fresh.ndjson"
hour_ago="$(date -u -v-1H '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null)" \
  || hour_ago="$(date -u -d '1 hour ago' '+%Y-%m-%dT%H:%M:%SZ')"
jq -c --arg t "${hour_ago}" '
  select(.repo == "o/ready" or .repo == "o/needswork")
  | .createdAt = $t | .updatedAt = $t' "${FIX}/synthetic.ndjson" >"${fresh}"
jq -c --arg t "${hour_ago}" '
  select(.repo == "o/ready")
  | .repo = "o/gatelabel" | .createdAt = $t | .updatedAt = $t
  | .labels += ["dependabot-blocked", "dependabot-blocked:main-red"]' "${FIX}/synthetic.ndjson" >>"${fresh}"
jq -c 'select(.repo == "o/ready") | .repo = "o/barelabel" | .labels += ["dependabot-blocked"]' \
  "${FIX}/synthetic.ndjson" >>"${fresh}"
fout="${WORK}/fresh.out"
if ! bash "${CLASSIFY}" <"${fresh}" >"${fout}" 2>"${WORK}/fresh.err"; then
  _fail "classify.sh exited non-zero on fresh records"
fi
expect_nm o/ready "false null" "an hour-old PR is inside the deadline" "${fout}"
expect_nm o/needswork "false null" "an hour-old red PR is inside the deadline too" "${fout}"
expect_nm o/gatelabel "true main-red" \
  "the gate's reason label counts at once and wins over the computed reason" "${fout}"
expect_nm o/barelabel "true unknown" "a bare dependabot-blocked label with no reason is unknown" "${fout}"
# An empty stream is all() true, so the count must match the input too.
fresh_n="$(grep -c . "${fresh}")"
if DIGEST_STALE_HOURS=0 bash "${CLASSIFY}" <"${fresh}" \
  | jq -e -s --argjson n "${fresh_n}" 'length == $n and $n > 0 and all(.[]; .notMerged)' >/dev/null 2>&1; then
  _pass "DIGEST_STALE_HOURS moves the deadline"
else
  _fail "DIGEST_STALE_HOURS=0 did not mark every record not merged"
fi
if DIGEST_STALE_HOURS=six bash "${CLASSIFY}" <"${fresh}" >/dev/null 2>&1; then
  _fail "a non-numeric DIGEST_STALE_HOURS was accepted"
else
  _pass "a non-numeric DIGEST_STALE_HOURS is refused"
fi

# dev-env#331: stale base pass = unverified; not run on base = own. From o/baseunknown: failing build, 06:00Z.
base331="${WORK}/base331.ndjson"
tmpl() {
  jq -c --arg repo "$1" --argjson red "$2" --argjson checks "$3" --argjson labels "$4" '
    select(.repo == "o/baseunknown")
    | .repo = $repo | .baseRed = $red | .labels += $labels
    | (if $checks == "omit" then del(.baseChecks) else .baseChecks = $checks end)
    | .checks |= map(.at = "2026-09-01T06:00:00Z")' "${FIX}/synthetic.ndjson"
}
{
  tmpl o/stalebase '[]' '{"build":{"conclusion":"SUCCESS","at":"2026-08-20T00:00:00Z"}}' '[]'
  tmpl o/nobase '[]' '{}' '[]'
  tmpl o/pronly '[]' '{"validate":{"conclusion":"SUCCESS","at":"2026-09-01T05:00:00Z"}}' '[]'
  tmpl o/skipfresh '[]' '{"build":{"conclusion":"SKIPPED","at":"2026-09-01T05:00:00Z"}}' '[]'
  tmpl o/skipstale '[]' '{"build":{"conclusion":"SKIPPED","at":"2026-08-20T00:00:00Z"}}' '[]'
  tmpl o/pendfresh '[]' '{"build":{"conclusion":"PENDING","at":"2026-09-01T05:00:00Z"}}' '[]'
  tmpl o/pendstale '[]' '{"build":{"conclusion":"PENDING","at":"2026-08-20T00:00:00Z"}}' '[]'
  tmpl o/neutralstale '[]' '{"build":{"conclusion":"NEUTRAL","at":"2026-08-20T00:00:00Z"}}' '[]'
  tmpl o/inflight '[]' '{"build":{"conclusion":null,"at":null}}' '[]'
  tmpl o/freshbase '[]' '{"build":{"conclusion":"SUCCESS","at":"2026-09-01T03:00:00Z"}}' '[]'
  tmpl o/gatestale '[]' '{"build":{"conclusion":"SUCCESS","at":"2026-08-20T00:00:00Z"}}' \
    '["dependabot-blocked","dependabot-blocked:red-check"]'
  tmpl o/gatefresh '[]' '{"build":{"conclusion":"SUCCESS","at":"2026-09-01T03:00:00Z"}}' \
    '["dependabot-blocked","dependabot-blocked:red-check"]'
  tmpl o/oldrecord '[]' '"omit"' '[]'
  tmpl o/daybase '[]' '{"build":{"conclusion":"SUCCESS","at":"2026-08-31T08:00:00Z"}}' '[]'
} >"${base331}"
# Mixed: one failure inherited, one unverified. The base is red, so fix it first.
jq -c 'select(.repo == "o/inherited") | .repo = "o/mixed"
  | .checks += [{"name":"build","conclusion":"FAILURE","status":"COMPLETED","required":false,"at":"2026-09-01T06:00:00Z"}]
  | .baseChecks = {"audit-gate":{"conclusion":"FAILURE","at":"2026-09-01T00:00:00Z"},
                   "build":{"conclusion":"SUCCESS","at":"2026-08-20T00:00:00Z"}}' \
  "${FIX}/synthetic.ndjson" >>"${base331}"
bout="${WORK}/base331.out"
if ! bash "${CLASSIFY}" <"${base331}" >"${bout}" 2>"${WORK}/base331.err"; then
  _fail "classify.sh exited non-zero on the dev-env#331 records"
fi
expect_nm o/stalebase "true base-unverified" "a base pass 12 days older than the failure proves nothing" "${bout}"
expect_nm o/nobase "true red-check" "a check absent from the base is the PR's own failure" "${bout}"
expect_nm o/pronly "true red-check" "a PR-only check (base has other checks, not this one) is the PR's own" "${bout}"
expect_nm o/skipfresh "true red-check" "a fresh SKIPPED base result means the base did not run it: own" "${bout}"
expect_nm o/skipstale "true red-check" "a stale SKIPPED base result is not a stale pass: own, not unverified" "${bout}"
expect_nm o/pendfresh "true red-check" "a fresh PENDING base result is not a pass: own" "${bout}"
expect_nm o/pendstale "true red-check" "a stale PENDING base result is not a stale pass: own, not unverified" "${bout}"
expect_nm o/neutralstale "true red-check" "a stale NEUTRAL base result is not a stale pass: own, not unverified" "${bout}"
expect_nm o/inflight "true red-check" "a base run with no conclusion or time yet is not a pass: own" "${bout}"
expect_nm o/freshbase "true red-check" "a base pass 3 hours before the failure makes it the PR's own" "${bout}"
expect_nm o/gatestale "true base-unverified" "the gate's red-check label does not override an unverified base" "${bout}"
expect_nm o/gatefresh "true red-check" "the gate's red-check label stands when the base is fresh" "${bout}"
expect_nm o/oldrecord "true red-check" "a record without baseChecks keeps the old rule" "${bout}"
expect_nm o/daybase "true base-unverified" "a base pass 22 hours old is outside the 6-hour default (projectinsomnia#253)" "${bout}"
expect_nm o/mixed "true main-red" "inherited plus unverified: the base is red, so fix it first" "${bout}"
unv="$(jq -c 'select(.repo == "o/stalebase") | [.unverifiedFailures, .ownFailures]' "${bout}")"
if [[ "${unv}" == '[["build"],[]]' ]]; then
  _pass "o/stalebase: build is unverified, not own"
else
  _fail "o/stalebase: expected [[\"build\"],[]], got ${unv}"
fi
own="$(jq -c 'select(.repo == "o/pronly") | [.unverifiedFailures, .ownFailures]' "${bout}")"
if [[ "${own}" == '[[],["build"]]' ]]; then
  _pass "o/pronly: build is own, not unverified"
else
  _fail "o/pronly: expected [[],[\"build\"]], got ${own}"
fi
if DIGEST_BASE_FRESH_HOURS=1000 bash "${CLASSIFY}" <"${base331}" \
  | jq -e -r 'select(.repo == "o/stalebase") | .notMergedReason == "red-check"' >/dev/null 2>&1; then
  _pass "DIGEST_BASE_FRESH_HOURS widens the window"
else
  _fail "DIGEST_BASE_FRESH_HOURS=1000 did not make a 12-day-old base pass count"
fi
if DIGEST_BASE_FRESH_HOURS=day bash "${CLASSIFY}" <"${base331}" >/dev/null 2>&1; then
  _fail "a non-numeric DIGEST_BASE_FRESH_HOURS was accepted"
else
  _pass "a non-numeric DIGEST_BASE_FRESH_HOURS is refused"
fi

# dev-env#170: a release freeze pauses auto-merge on purpose. Only a marker
# read as present is a pause. It never hides a red check.
fz="${WORK}/freeze.ndjson"
fzout="${WORK}/freeze.out"
{
  jq -c 'select(.repo == "o/ready") | .repo = "f/on-green"
    | .freeze = {state: "on", path: ".github/release-freeze", release: "1.18.5"}' "${FIX}/synthetic.ndjson"
  jq -c 'select(.repo == "o/ready") | .repo = "f/on-nolabel"
    | .freeze = {state: "on", path: ".github/release-freeze", release: null}' "${FIX}/synthetic.ndjson"
  jq -c 'select(.repo == "o/needswork") | .repo = "f/on-red"
    | .freeze = {state: "on", path: ".github/release-freeze", release: "1.18.5"}' "${FIX}/synthetic.ndjson"
  jq -c 'select(.repo == "o/ready") | .repo = "f/off"
    | .freeze = {state: "off", path: ".github/release-freeze", release: null}' "${FIX}/synthetic.ndjson"
  jq -c 'select(.repo == "o/ready") | .repo = "f/unknown"
    | .freeze = {state: "unknown", path: ".github/release-freeze", release: null}' "${FIX}/synthetic.ndjson"
  jq -c 'select(.repo == "o/ready") | .repo = "f/unlisted" | .freeze = null' "${FIX}/synthetic.ndjson"
} >"${fz}"
if ! bash "${CLASSIFY}" <"${fz}" >"${fzout}" 2>"${WORK}/freeze.err"; then
  _fail "classify.sh exited non-zero on the freeze records"
  cat "${WORK}/freeze.err" >&2
fi
expect_nm f/on-green "true release-freeze" "marker present, PR green: a pause, not a broken caller" "${fzout}"
expect_nm f/on-nolabel "true release-freeze" "a marker with no readable release name is still a pause" "${fzout}"
expect_nm f/on-red "true red-check" "a freeze does not hide a failed check" "${fzout}"
expect_nm f/off "true not-attempted" "marker absent: the caller is still the suspect" "${fzout}"
expect_nm f/unknown "true freeze-unknown" "marker unreadable: unknown, not paused" "${fzout}"
expect_nm f/unlisted "true not-attempted" "a repository not on the freeze list keeps the old reason" "${fzout}"
why_of() { jq -r --arg r "$1" 'select(.repo == $r) | .whyManual' "${fzout}"; }
if [[ "$(why_of f/on-green)" == "auto-merge paused for release 1.18.5" ]]; then
  _pass "a frozen patch bump names the release in the reason column"
else
  _fail "frozen whyManual wrong: '$(why_of f/on-green)'"
fi
if [[ "$(why_of f/on-nolabel)" == "auto-merge paused by the release freeze" ]]; then
  _pass "a freeze with no release name still says paused"
else
  _fail "unlabeled frozen whyManual wrong: '$(why_of f/on-nolabel)'"
fi
if [[ "$(why_of f/unknown)" == "patch/minor that did not auto-merge"* ]]; then
  _pass "an unknown freeze state does not claim a pause"
else
  _fail "unknown-freeze whyManual wrong: '$(why_of f/unknown)'"
fi

if [[ "${fail}" -eq 0 ]]; then
  echo "test-classify: all assertions passed"
else
  echo "test-classify: FAILURES"
fi
exit "${fail}"
