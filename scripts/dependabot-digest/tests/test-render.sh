#!/usr/bin/env bash
# render.sh must produce a body that tells the truth about what will happen,
# and every script here must parse — an apostrophe inside a comment within a
# single-quoted jq program silently ends the string and breaks the file.
set -uo pipefail
unset CDPATH
unset BASH_ENV GH_TOKEN GH_HOST GITHUB_TOKEN

HERE="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DIR="${HERE}/.."
FIX="${HERE}/fixtures"
WORK="${TMPDIR:-/tmp}/dd-render-test-$$"
mkdir -p "${WORK}"
trap 'rm -rf "${WORK}"' EXIT

fail=0
_pass() { echo "  PASS: $1"; }
_fail() { echo "  FAIL: $1" >&2; fail=1; }

# Every shell file in the directory must parse. This exists because the hazard
# is invisible on reading: these scripts embed jq programs in single quotes, and
# a comment containing an apostrophe ends that string early. It happened twice
# while writing them, and both times the file still looked correct.
for f in "${DIR}"/*.sh "${HERE}"/*.sh; do
  base="$(basename "${f}")" || base="${f}"
  if bash -n "${f}" 2>"${WORK}/syn.err"; then
    _pass "${base}: parses"
  else
    first_error="$(head -1 "${WORK}/syn.err")" || first_error="(no detail)"
    _fail "${base}: syntax error — ${first_error}"
  fi
done

# Every jq program embedded in these scripts must parse, and the ones that
# format diagnostics must also say what they mean. `+` binds tighter than `//`
# in jq, so `.type // "?" + ": " + .message` silently parses as
# `.type // ("?: " + .message)` and prints a bare "FORBIDDEN" with the message
# dropped — the failure is invisible until the moment you need the message.
# Extract the error formatter from collect.sh and run it against a real error
# body rather than eyeballing the source.
# The formatter spans several lines, so extract from `jq -r '.errors` to the
# closing quote rather than matching a single line. A line-based grep silently
# found nothing once the program was reformatted, which failed the assertion
# for the wrong reason.
gql_fmt="$(sed -n "/jq -r '\.errors/,/'[[:space:]]*<<</p" "${DIR}/collect.sh" \
  | sed "s/.*jq -r '//; s/'[[:space:]]*<<<.*//")"
if [[ -z "${gql_fmt}" ]]; then
  _fail "could not find the GraphQL error formatter in collect.sh"
else
  # The `path` matters as much as the message. It is what identified the
  # failing field as `commits` on 2026-09-11 — the message alone
  # ("Resource not accessible by personal access token") names no field, and
  # the CI log could not show which read was refused because collect.sh was
  # dropping the path.
  sample='{"errors":[{"type":"FORBIDDEN","path":["repository","pullRequest","commits","nodes",0],"message":"Resource not accessible by integration"}]}'
  formatted="$(jq -r "${gql_fmt}" <<<"${sample}" 2>/dev/null)"
  if [[ "${formatted}" == *"FORBIDDEN"* && "${formatted}" == *"not accessible"* ]]; then
    _pass "the GraphQL error formatter keeps both the type and the message"
  else
    _fail "the error formatter dropped part of the error: '${formatted}'"
  fi
  if [[ "${formatted}" == *"commits"* ]]; then
    _pass "the GraphQL error formatter keeps the field path"
  else
    _fail "the error formatter dropped the path, which names the failing field: '${formatted}'"
  fi
fi

body="${WORK}/body.md"
cat "${FIX}/synthetic.ndjson" "${FIX}/live-2026-09-11.ndjson" \
  | bash "${DIR}/classify.sh" \
  | bash "${DIR}/render.sh" --run-url "https://example/run/1" >"${body}" 2>"${WORK}/render.err"
if [[ ! -s "${body}" ]]; then
  _fail "render.sh produced no output"
  cat "${WORK}/render.err" >&2
fi

_has() {
  if grep -qF "$1" "${body}"; then _pass "$2"; else _fail "$2 (missing: $1)"; fi
}
_hasnt() {
  if grep -qF "$1" "${body}"; then _fail "$2 (present: $1)"; else _pass "$2"; fi
}

_has '<!-- dependabot-digest:v1 -->' \
  "carries the upsert marker, so the issue is matched by marker not title"

# The single most important property: a PR whose builds fail must never appear
# in the ready section. That section is an invitation to merge, and every one
# of the four real PRs is MERGEABLE with required checks green.
ready_section="$(sed -n '/^## Ready to merge/,/^## /p' "${body}")"
for pr in kebab-tax-netlify cleanroom amelia-boone; do
  if grep -qF "${pr}" <<<"${ready_section}"; then
    _fail "${pr} appears in the ready section despite failing builds"
  else
    _pass "${pr} is not listed as ready to merge"
  fi
done

if grep -qF '[o/ready#1](https://github.com/o/ready/pull/1)' <<<"${ready_section}"; then
  _pass "a genuinely ready PR is listed as ready to merge"
else
  _fail "o/ready#1 is missing from the ready section"
fi
if grep -qi 'merge-lock' "${body}"; then
  _fail "the digest still mentions merge-lock, which is retired (dev-env#331)"
else
  _pass "the digest does not mention the retired merge-lock"
fi

# The digest must not promise a merge it cannot promise: the hook runs an AI
# review that can block on content no classifier can predict.
_has 'not that the merge will succeed' \
  "states that a ready PR may still be blocked by the AI review"

_has 'inherited from a red base branch: audit-gate' \
  "attributes an inherited failure to the base branch"
_has 'base branch state unreadable' \
  "says so when base attribution could not be verified"

# Matrix jobs report one check per leg under one name. Listing it twice makes a
# PR look worse than it is.
if grep -q 'Code standards & build (24), Code standards & build (24)' "${body}"; then
  _fail "duplicate check names are not deduplicated"
else
  _pass "repeated matrix check names are deduplicated"
fi

_hasnt 'undefined' "no undefined values leaked into the body"
_has 'A digest older than a day or two is stale' \
  "carries its own staleness warning"

# Empty input is a real state (the queue does get cleared) and must render as
# a valid body, not a crash or a misleading blank.
empty="${WORK}/empty.md"
: | bash "${DIR}/render.sh" >"${empty}" 2>/dev/null
if grep -q 'No open Dependabot pull requests' "${empty}"; then
  _pass "an empty queue renders as an explicit statement"
else
  _fail "an empty queue did not render correctly"
fi

# #229 decision D: the SessionStart hook reads this line.
# Empty: none red. Missing: unknown. So it must be present.
if grep -qxF '<!-- dependabot-digest:main-red: -->' "${empty}"; then
  _pass "an empty queue carries an empty main-red marker"
else
  _fail "an empty queue lacks the empty main-red marker"
fi
# #229 D: a red head joins the marker and leads the body, even with no PRs.
cat >"${WORK}/ci.ndjson" <<'EOF'
{"owner":"r","repo":"r/a","state":"ok","branchCi":{"state":"red","detail":"x","failing":["build","deploy"]}}
{"owner":"r","repo":"r/b","state":"ok","branchCi":{"state":"green","detail":null,"failing":[]}}
{"owner":"r","repo":"r/c","state":"ok","branchCi":{"state":"none","detail":"no checks ran","failing":[]}}
{"owner":"r","repo":"r/d","state":"ok","branchCi":{"state":"unreadable","detail":"statuses unreadable","failing":[]}}
{"owner":"r","repo":"r/e","state":"archived","branchCi":null}
EOF
: | bash "${DIR}/render.sh" --standards "${WORK}/ci.ndjson" >"${WORK}/ci.md" 2>/dev/null
if grep -qxF '<!-- dependabot-digest:main-red: r/a -->' "${WORK}/ci.md"; then
  _pass "a red default-branch head is in the marker with no Dependabot PR open"
else
  _fail "marker wrong for a red head: $(grep 'main-red' "${WORK}/ci.md")"
fi
if [[ "$(grep -m1 '^## ' "${WORK}/ci.md")" == "## Red default branches" ]] \
  && grep -qF '| [r/a](https://github.com/r/a) | build, deploy |' "${WORK}/ci.md"; then
  _pass "red heads lead the body and name their failing checks"
else
  _fail "the red-default-branch section is missing or not first"
fi
if grep -qF 'No checks ran on the head, so its state is unknown:** r/c.' "${WORK}/ci.md" \
  && grep -qF 'Could not read:** r/d (statuses unreadable).' "${WORK}/ci.md"; then
  _pass "heads with no checks and unreadable heads are listed, not counted green"
else
  _fail "none/unreadable heads are not listed"
fi
# Union: a PR-inferred red repo and a head-red repo, each once.
bash "${DIR}/classify.sh" <"${FIX}/synthetic.ndjson" 2>/dev/null \
  | bash "${DIR}/render.sh" --standards "${WORK}/ci.ndjson" >"${WORK}/union.md" 2>/dev/null
if grep -qxF '<!-- dependabot-digest:main-red: o/inherited r/a -->' "${WORK}/union.md"; then
  _pass "the marker unions PR-inferred and head-red repos"
else
  _fail "marker union wrong: $(grep 'main-red' "${WORK}/union.md")"
fi
echo '{not json' >"${WORK}/badci.ndjson"
: | bash "${DIR}/render.sh" --standards "${WORK}/badci.ndjson" >"${WORK}/badci.md" 2>/dev/null
if grep -q 'dependabot-digest:main-red' "${WORK}/badci.md"; then
  _fail "an unreadable survey still wrote a main-red marker, so a reader would say clear"
else
  _pass "an unreadable survey leaves the marker out, so a reader says unknown"
fi

red_line="$(grep -m1 '^<!-- dependabot-digest:main-red:' "${body}")"
if [[ "${red_line}" == '<!-- dependabot-digest:main-red: o/inherited -->' ]]; then
  _pass "the main-red marker names each red repo once, and only those"
else
  _fail "the main-red marker is wrong: ${red_line}"
fi

# dev-env#211: no survey, no protection section; a malformed one must not
# read clean.
_hasnt '## Branch protection' "no survey, no protection section"
printf '%s\n' '{not json' >"${WORK}/bad.ndjson"
: | bash "${DIR}/render.sh" --standards "${WORK}/bad.ndjson" >"${WORK}/bad.md" 2>/dev/null
# Each range stops at the next section, so one section's text cannot pass for another's.
prot_section="$(sed -n '/^## Branch protection/,/^## CodeQL/p' "${WORK}/bad.md")"
if [[ "${prot_section}" == *"**Not checked.**"* && "${prot_section}" != *"No gaps"* ]]; then
  _pass "a malformed survey renders protection as not checked"
else
  _fail "a malformed survey did not render protection as not checked: ${prot_section}"
fi
# dev-env#166: the same for the CodeQL section.
_hasnt '## CodeQL' "no survey, no CodeQL section"
cq_section="$(sed -n '/^## CodeQL/,/^## Dependabot alerts/p' "${WORK}/bad.md")"
if [[ "${cq_section}" == *"**Not checked.**"* && "${cq_section}" != *"No gaps"* ]]; then
  _pass "a malformed survey renders CodeQL as not checked"
else
  _fail "a malformed survey did not render CodeQL as not checked: ${cq_section}"
fi
# The same for the Dependabot alerts section.
_hasnt '## Dependabot alerts' "no survey, no alerts section"
al_section="$(sed -n '/^## Dependabot alerts/,/^---/p' "${WORK}/bad.md")"
if [[ "${al_section}" == *"**Not checked.**"* && "${al_section}" != *"No gaps"* ]]; then
  _pass "a malformed survey renders alerts as not checked"
else
  _fail "a malformed survey did not render alerts as not checked: ${al_section}"
fi

# Semgrep CE (2026-10-21): no substitute field or an unknown one is unreadable.
: | bash "${DIR}/render.sh" --standards "${FIX}/codeql-semgrep.ndjson" >"${WORK}/sg.md" 2>/dev/null
_under() {
  awk -v h="$1" '$0 == h {on = 1; next} on && /^(#|---|\*\*Not listed)/ {exit} on {print}' "${WORK}/sg.md"
}
sg_sum="$(sed -n '/^## CodeQL/,/^## Dependabot alerts/p' "${WORK}/sg.md")"
if [[ "${sg_sum}" == *'**6 repositories surveyed**: 1 configured, 0 exempt, 1 covered by Semgrep, **0 not configured, 1 with no code scanning, 3 with Semgrep coverage unreadable, 0 unreadable.**'* ]]; then
  _pass "the CodeQL summary counts each Semgrep substitute state"
else
  _fail "the CodeQL summary miscounts Semgrep states: ${sg_sum}"
fi
if [[ "${sg_sum}" == *"Code Security is not bought, by decision (2026-10-21"* \
  && "${sg_sum}" == *"Semgrep CE is the substitute"* && "${sg_sum}" != *"open cost decision"* ]]; then
  _pass "the section says Code Security is not bought by decision and names Semgrep CE"
else
  _fail "the section still calls Code Security an open decision: ${sg_sum}"
fi
if [[ "${sg_sum}" == *"No gaps"* ]]; then
  _fail "a survey with repos lacking Code Security claims no gaps"
else
  _pass "a survey with repos lacking Code Security never claims no gaps"
fi
sg_cov="$(_under '#### Covered by Semgrep (CodeQL substitute)')"
sg_none="$(_under '#### No code scanning: paid Code Security not bought, no Semgrep caller')"
sg_unk="$(_under '#### Semgrep coverage unreadable')"
if [[ "${sg_cov}" == *"- [o/sg-covered](https://github.com/o/sg-covered)"* \
  && "${sg_cov}" != *"sg-none"* && "${sg_cov}" != *"sg-unreadable"* \
  && "${sg_cov}" != *"sg-older"* && "${sg_cov}" != *"sg-odd"* ]]; then
  _pass "only a semgrep record is listed as covered"
else
  _fail "the covered list is wrong: ${sg_cov}"
fi
if [[ "${sg_none}" == *"- [o/sg-none](https://github.com/o/sg-none)"* \
  && "${sg_none}" != *"sg-covered"* && "${sg_none}" != *"sg-unreadable"* \
  && "${sg_none}" != *"sg-older"* && "${sg_none}" != *"sg-odd"* ]]; then
  _pass "only a none record is listed as no code scanning"
else
  _fail "the no-code-scanning list is wrong: ${sg_none}"
fi
if [[ "${sg_unk}" == *"- [o/sg-unreadable](https://github.com/o/sg-unreadable): cannot read"*"HTTP 502"* \
  && "${sg_unk}" == *"- [o/sg-older](https://github.com/o/sg-older): no Semgrep result recorded"* \
  && "${sg_unk}" == *"- [o/sg-odd](https://github.com/o/sg-odd): "* \
  && "${sg_unk}" != *"sg-covered"* && "${sg_unk}" != *"sg-none]"* ]]; then
  _pass "unreadable, older-survey and unknown records are listed as unreadable with a reason"
else
  _fail "the Semgrep-unreadable list is wrong: ${sg_unk}"
fi
if [[ "${sg_sum}" == *"[o/configured]"* ]]; then
  _fail "a configured repo is listed in the CodeQL section"
else
  _pass "a configured repo is counted, not listed"
fi

# dev-env#228: the automatic path's failures lead the digest.
_has '## Not merged automatically' "PRs past the deadline get the not-merged section"
_has '| [o/inherited#8](https://github.com/o/inherited/pull/8) | main-red | Fix the default branch first' \
  "a PR red only on checks the base branch fails is sent to the default branch"
_has '| [o/baseunknown#11](https://github.com/o/baseunknown/pull/11) | red-check | Fix the bump: a check fails on this PR. |' \
  "with the base branch unreadable, the red PR is not blamed on main"
# dev-env#331: a failure the base branch has no recent result for is not
# blamed on the bump, and the row names the check to re-run on the base.
jq -c 'select(.repo == "o/baseunknown") | .repo = "o/stalebase" | .baseRed = []
  | .baseChecks = {"build":{"conclusion":"SUCCESS","at":"2026-08-20T00:00:00Z"}}
  | .checks |= map(.at = "2026-09-01T06:00:00Z")' "${FIX}/synthetic.ndjson" \
  | bash "${DIR}/classify.sh" | bash "${DIR}/render.sh" >"${WORK}/stale.md" 2>/dev/null
if grep -qF '| [o/stalebase#11](https://github.com/o/stalebase/pull/11) | base-unverified | Not shown to be the bump' "${WORK}/stale.md"; then
  _pass "a PR red on a check the base has not re-run is not sent to fix the bump"
else
  _fail "the base-unverified row is wrong: $(grep -F 'o/stalebase#11' "${WORK}/stale.md" | head -1)"
fi
if grep -qF 'not re-checked on the base branch: build' "${WORK}/stale.md"; then
  _pass "the bucket row names the check the base branch has not re-run"
else
  _fail "the bucket row does not name the unverified check"
fi
if sed -n '/^## Not merged automatically/,/^## /p' "${body}" | grep -qF '[o/held#'; then
  _fail "a held PR is listed as not merged"
else
  _pass "a held PR is not a failure of the automatic path"
fi
nm_first="$(sed -n '/^## Not merged automatically/,/^## /p' "${body}" | grep -m1 '^| \[')"
if [[ "${nm_first}" == *"| main-red |"* ]]; then
  _pass "main-red rows come first: one fix there unblocks the repository"
else
  _fail "the first not-merged row is not main-red: ${nm_first}"
fi
first_section="$(grep -m1 '^## ' "${body}")"
if [[ "${first_section}" == "## Not merged automatically" ]]; then
  _pass "the not-merged section is the first section"
else
  _fail "the not-merged section is not first: ${first_section}"
fi
# Fresh PRs inside the deadline: no section, no false alarm.
t="$(date -u -v-1H '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null)" || t="$(date -u -d '1 hour ago' '+%Y-%m-%dT%H:%M:%SZ')"
jq -c --arg t "${t}" 'select(.repo == "o/ready") | .createdAt = $t | .updatedAt = $t' "${FIX}/synthetic.ndjson" \
  | bash "${DIR}/classify.sh" | bash "${DIR}/render.sh" >"${WORK}/fresh.md" 2>/dev/null
if grep -qF '## Not merged automatically' "${WORK}/fresh.md"; then
  _fail "an hour-old PR raised the not-merged section"
else
  _pass "a PR inside the deadline is not listed as not merged"
fi
# A failed table must say so, not print an empty table.
bash "${DIR}/classify.sh" <"${FIX}/synthetic.ndjson" | jq -c '.repo = 5' \
  | bash "${DIR}/render.sh" >"${WORK}/broken.md" 2>/dev/null
if grep -qF 'PRs were not merged automatically, but listing them failed.' "${WORK}/broken.md"; then
  _pass "a not-merged table that cannot render says so"
else
  _fail "a broken not-merged table did not report its failure"
fi

# dev-env#170: a release freeze is shown as a pause, with nothing to repair.
fzbody="${WORK}/freeze.md"
{
  jq -c 'select(.repo == "o/ready") | .repo = "f/frozen"
    | .freeze = {state: "on", path: ".github/release-freeze", release: "1.18.5"}' "${FIX}/synthetic.ndjson"
  jq -c 'select(.repo == "o/needswork") | .repo = "f/frozen-red"
    | .freeze = {state: "on", path: ".github/release-freeze", release: "1.18.5"}' "${FIX}/synthetic.ndjson"
  jq -c 'select(.repo == "o/ready") | .repo = "f/unknown"
    | .freeze = {state: "unknown", path: ".github/release-freeze", release: null}' "${FIX}/synthetic.ndjson"
} | bash "${DIR}/classify.sh" | bash "${DIR}/render.sh" --run-url "https://example/run/1" >"${fzbody}" 2>/dev/null
_fz() {
  if grep -qF "$1" "${fzbody}"; then _pass "$2"; else _fail "$2 (missing: $1)"; fi
}
_fz '| release-freeze | Nothing: auto-merge is paused for release 1.18.5.' \
  "a frozen green PR stays listed, as a pause that names the release"
_fz '| red-check | Fix the bump: a check fails on this PR. |' \
  "a frozen PR with a failed check keeps the failed check"
_fz '| freeze-unknown | The release freeze marker could not be read' \
  "an unreadable marker is reported as unknown"
frozen_rows="$(grep -F 'f/frozen#' "${fzbody}")"
if grep -qF 'Check the auto-merge caller' <<<"${frozen_rows}"; then
  _fail "a frozen PR still carries the caller repair advice"
else
  _pass "a frozen PR carries no caller repair advice"
fi

if [[ "${fail}" -eq 0 ]]; then
  echo "test-render: all assertions passed"
else
  echo "test-render: FAILURES"
fi
exit "${fail}"
