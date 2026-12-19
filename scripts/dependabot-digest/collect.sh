#!/usr/bin/env bash
# Collect open Dependabot PRs for one owner and classify each into the bucket
# that says what a human must actually do about it.
#
# Usage: collect.sh <owner>
# Reads:  GH_TOKEN (must be able to read PRs for <owner>, including private repos)
# Writes: one JSON object per PR to stdout, newline-delimited.
#
# Exits non-zero, naming the owner, when the owner cannot be read at all. A
# token that has silently lost private-repo access still answers `gh search`
# successfully while returning only public results, so the caller must verify
# visibility separately (see verify_private_visibility below) — "the search
# worked" is not evidence the search was complete.
set -uo pipefail
unset CDPATH

owner="${1-}"
if [[ -z "${owner}" ]]; then
  echo "collect.sh: usage: collect.sh <owner>" >&2
  exit 2
fi

HERE="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# dev-env#170: only a repository in release-freeze.tsv is asked for its
# marker. The same file name elsewhere is not a policy.
freeze_file="${DIGEST_RELEASE_FREEZE:-${HERE}/release-freeze.tsv}"
declare -A FREEZE_PATH=()
declare -A FREEZE_CACHE=()
if [[ ! -r "${freeze_file}" ]]; then
  echo "collect.sh: cannot read ${freeze_file}" >&2
  exit 1
fi
freeze_n=0
while IFS= read -r freeze_line || [[ -n "${freeze_line}" ]]; do
  freeze_n=$((freeze_n + 1))
  [[ "${freeze_line}" =~ ^[[:space:]]*(#|$) ]] && continue
  # Never a partial load: a dropped row would turn a pause into a false alarm.
  if [[ ! "${freeze_line}" =~ ^([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)$'\t'(\.github/[A-Za-z0-9_./-]+)$ ]] \
    || [[ "${BASH_REMATCH[2]}" == *..* ]]; then
    echo "collect.sh: ${freeze_file##*/} line ${freeze_n}: want owner/repo<TAB>.github/<marker path>" >&2
    exit 1
  fi
  FREEZE_PATH["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
done <"${freeze_file}"

# Every field the classifier reads, in one GraphQL call per PR. isRequired is
# only meaningful here: `gh pr view --json statusCheckRollup` returns
# isRequired: null for every check (measured 2026-09-11), which would make a
# red non-required check indistinguishable from a red required one. That is
# the distinction the whole digest turns on, so it must come from GraphQL.
# Quoted heredoc: the $owner / $repo / $number below are GraphQL variables,
# bound by the -F flags at the call site, and must reach the server unexpanded.
read -r -d '' pr_detail_query <<'GRAPHQL'
query($owner:String!, $repo:String!, $number:Int!) {
  repository(owner:$owner, name:$repo) {
    pullRequest(number:$number) {
      number title createdAt updatedAt isDraft
      mergeable mergeStateStatus headRefOid reviewDecision
      autoMergeRequest { enabledAt }
      labels(first:20) { nodes { name } }
      commits(last:1) { nodes { commit { statusCheckRollup { contexts(first:100) { nodes {
        ... on CheckRun { name conclusion status completedAt isRequired(pullRequestNumber:$number) }
        ... on StatusContext { context state createdAt isRequired(pullRequestNumber:$number) }
      } } } } } }
    }
  }
}
GRAPHQL

# A token stripped of private-repo access degrades silently: `gh search prs`
# returns 0 and lists only public PRs. Assert we can see a repo we know is
# private, so an incomplete digest fails loudly instead of reading as "clean".
verify_private_visibility() {
  local probe="$1"
  [[ -z "${probe}" ]] && return 0
  # Probe `commits`, not `repos/<name>`. Repository metadata answers under the
  # Metadata permission alone, so a metadata probe passes for a token that
  # cannot read a single commit — and the survey reads every PR's checks
  # through `pullRequest.commits`. Measured 2026-09-11: this probe passed on
  # nightowlstudiollc while every PR detail read returned FORBIDDEN, which is
  # exactly the silent incompleteness it exists to prevent.
  if ! gh api "repos/${probe}/commits?per_page=1" --jq '.[0].sha' >/dev/null 2>&1; then
    echo "collect.sh: ${owner}: cannot read commits on private probe repo ${probe};" \
      "token lacks the access this survey needs, so results would be silently incomplete" >&2
    return 1
  fi
  return 0
}

probe="${DIGEST_PRIVATE_PROBE-}"
verify_private_visibility "${probe}" || exit 1

search_json="$(gh search prs \
  --author app/dependabot --state open --owner "${owner}" \
  --limit 100 --json repository,number 2>/dev/null)"
rc=$?
if [[ "${rc}" -ne 0 ]]; then
  echo "collect.sh: ${owner}: PR search failed (exit ${rc})" >&2
  exit 1
fi
if ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"${search_json}"; then
  echo "collect.sh: ${owner}: PR search returned a non-array body" >&2
  exit 1
fi

# Checks already failing on a repo's default branch. A PR whose only failures
# also fail on main is not broken by its own content — it inherited someone
# else's red. Measured cost of not knowing this: five amelia-boone PRs sat red
# for days behind an unrelated audit gate, and nothing distinguished them from
# genuinely broken ones (dev-env#120).
#
# Queried once per repo and cached, since several PRs usually share a repo.
declare -A BASE_RED_CACHE=()
declare -A BASE_CHECKS_CACHE=()

# Quoted heredocs for the same reason as above: GraphQL variables and jq
# expressions must reach their interpreters unexpanded by the shell.
read -r -d '' base_red_query <<'GRAPHQL'
query($owner:String!, $repo:String!) {
  repository(owner:$owner, name:$repo) {
    defaultBranchRef { target { ... on Commit { statusCheckRollup {
      contexts(first:100) { nodes {
        ... on CheckRun { name conclusion completedAt }
        ... on StatusContext { context state createdAt }
      } } } } } }
  }
}
GRAPHQL

read -r -d '' base_red_filter <<'JQ'
[.data.repository.defaultBranchRef.target.statusCheckRollup.contexts.nodes[]?
 | select((.conclusion // .state) as $c
     | $c == "FAILURE" or $c == "ERROR" or $c == "TIMED_OUT"
       or $c == "CANCELLED" or $c == "STARTUP_FAILURE")
 | (.name // .context)]
JQ

# Every check on the default-branch head, with the time it last finished. A
# pass on main proves nothing about a PR failure from days later: an audit
# check fails when a new advisory is published, and a release-age check passes
# once time goes by, with no new commit (dev-env#331). classify.sh needs the
# time to tell a fresh pass from a stale one, and an absent check from a green
# one. For a name that occurs more than once, the latest result wins.
read -r -d '' base_checks_filter <<'JQ'
[.data.repository.defaultBranchRef.target.statusCheckRollup.contexts.nodes[]?
 | select((.name // .context) != null)
 | {name: (.name // .context), conclusion: (.conclusion // .state),
    at: (.completedAt // .createdAt)}]
| group_by(.name)
| map(sort_by(.at // "") | last)
| map({key: .name, value: {conclusion, at}}) | from_entries
JQ

# Sets base_red and base_checks for one repo. It runs in the main shell, not
# in $(...): a subshell would lose the cache, and every PR would query again.
load_base() {
  local nwo="$1" o="${1%%/*}" r="${1#*/}"
  if [[ -n "${BASE_RED_CACHE[${nwo}]-}" ]]; then
    base_red="${BASE_RED_CACHE[${nwo}]}"
    base_checks="${BASE_CHECKS_CACHE[${nwo}]}"
    return 0
  fi
  local raw out checks
  raw="$(gh api graphql -f query="${base_red_query}" \
    -F owner="${o}" -F repo="${r}" 2>/dev/null)"
  out="$(jq -c "${base_red_filter}" 2>/dev/null <<<"${raw}")"
  checks="$(jq -c "${base_checks_filter}" 2>/dev/null <<<"${raw}")"
  # An unreadable or malformed answer must not masquerade as "main is green",
  # which would relabel inherited red as the PR's own fault. Emit null so the
  # renderer can say the base state is unknown.
  if [[ -z "${out}" ]] || ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"${out}"; then
    out='null'
  fi
  if [[ "${out}" == 'null' || -z "${checks}" ]] \
    || ! jq -e 'type == "object"' >/dev/null 2>&1 <<<"${checks}"; then
    checks='null'
  fi
  BASE_RED_CACHE["${nwo}"]="${out}"
  BASE_CHECKS_CACHE["${nwo}"]="${checks}"
  base_red="${out}"
  base_checks="${checks}"
}

# Sets freeze; null if not listed. Any 200 is on, as in the caller.
# Only a 404 is off. Main shell, for the cache.
load_freeze() {
  local nwo="$1" path body err rc=0 release=""
  if [[ -n "${FREEZE_CACHE[${nwo}]-}" ]]; then
    freeze="${FREEZE_CACHE[${nwo}]}"
    return 0
  fi
  path="${FREEZE_PATH[${nwo}]-}"
  if [[ -z "${path}" ]]; then
    freeze='null'
  else
    err="$(mktemp)"
    body="$(gh api "repos/${nwo}/contents/${path}" 2>"${err}")" || rc=$?
    if [[ "${rc}" -eq 0 ]]; then
      # The first line names the release. It goes into a Markdown table, so
      # anything but a plain version-like word is dropped, not shown.
      release="$(jq -r 'select(type == "object" and .encoding == "base64")
        | .content | gsub("\\s"; "") | @base64d | split("\n")[0]' <<<"${body}" 2>/dev/null)"
      [[ "${release}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$ ]] || release=""
      freeze="$(jq -cn --arg p "${path}" --arg r "${release}" \
        '{state: "on", path: $p, release: (if $r == "" then null else $r end)}')"
    elif grep -q 'HTTP 404' "${err}"; then
      freeze="$(jq -cn --arg p "${path}" '{state: "off", path: $p, release: null}')"
    else
      echo "collect.sh: ${nwo}: could not read ${path}; release freeze state unknown" >&2
      freeze="$(jq -cn --arg p "${path}" '{state: "unknown", path: $p, release: null}')"
    fi
    rm -f "${err}"
    [[ -n "${freeze}" ]] || freeze='{"state":"unknown","path":null,"release":null}'
  fi
  FREEZE_CACHE["${nwo}"]="${freeze}"
}

# Materialize the PR list before looping. Reading it from a process
# substitution would hide a jq failure: the loop would simply run zero times
# and the owner would report an empty queue, which is indistinguishable from
# having no open PRs and is the precise way this tool could lie.
pr_list="$(jq -r '.[] | [.repository.nameWithOwner, .number] | @tsv' <<<"${search_json}")"
pr_list_rc=$?
if [[ "${pr_list_rc}" -ne 0 ]]; then
  echo "collect.sh: ${owner}: could not parse the PR search result (jq exit ${pr_list_rc})" >&2
  exit 1
fi

while IFS=$'\t' read -r nwo number; do
  [[ -z "${nwo}" ]] && continue
  repo="${nwo#*/}"
  load_base "${nwo}"
  load_freeze "${nwo}"
  # Keep stderr: GraphQL reports the reason a read failed (a permission the
  # token lacks, a rate limit, a repo it cannot see), and that reason is the
  # only thing that makes this failure diagnosable. Discarding it once cost an
  # hour of guessing at token grants on 2026-09-11.
  detail_err="$(mktemp)"
  # Capture the exit status on its own line: testing $? after a [[ ]] would
  # read the test's status, not gh's.
  detail="$(gh api graphql \
    -f query="${pr_detail_query}" \
    -F owner="${owner}" -F repo="${repo}" -F number="${number}" 2>"${detail_err}")"
  detail_rc=$?
  if [[ "${detail_rc}" -ne 0 ]] \
    || ! jq -e '.data.repository.pullRequest' >/dev/null 2>&1 <<<"${detail}"; then
    echo "collect.sh: ${nwo}#${number}: could not read PR detail (exit ${detail_rc})" >&2
    # GraphQL returns errors in the body with HTTP 200, so both streams matter.
    if [[ -s "${detail_err}" ]]; then
      # gh concatenates one copy of the message per GraphQL error, so a single
      # refused permission prints the same sentence eleven times on one line.
      # The graphql line below already reports the count, so truncate here
      # rather than repeat it.
      detail_err_text="$(tr '\n' ' ' <"${detail_err}" | cut -c1-200)"
      echo "collect.sh:   stderr: ${detail_err_text}" >&2
    fi
    # Parenthesize each alternative: `+` binds tighter than `//`, so
    # `.type // "?" + ": " + .message` parses as `.type // ("?: " + .message)`
    # and yields a bare "FORBIDDEN" with the message dropped — exactly the
    # detail this block exists to print. Verified against a sample error body.
    # Collapse repeats: one refused permission yields one error per context,
    # and eleven identical lines bury the one fact that matters. Group by
    # type+message, report the first path and how many followed it.
    gql_errors="$(jq -r '.errors // []
      | group_by((.type // "?") + " " + (.message // "?"))
      | map((.[0].type // "?") + " at "
            + (((.[0].path // []) | map(tostring) | join(".")))
            + (if length > 1 then " (and \(length - 1) more)" else "" end)
            + ": " + (.[0].message // "?"))
      | join("; ")' <<<"${detail}" 2>/dev/null)"
    if [[ -n "${gql_errors}" && "${gql_errors}" != "null" ]]; then
      echo "collect.sh:   graphql: ${gql_errors}" >&2
    fi
    rm -f "${detail_err}"
    exit 1
  fi
  rm -f "${detail_err}"
  # A context that comes back as an empty object is an access failure wearing
  # the shape of a result. GitHub returns the rollup with HTTP 200 and the
  # right totalCount, then nulls every CheckRun the token may not read —
  # measured 2026-09-11, where 11 of 12 contexts were null while only the
  # StatusContext survived. Mapped naively that becomes "no failing checks and
  # no required checks", which classifies a PR with seven red builds as
  # ready-to-merge and lists it as safe to merge. Refuse instead: an
  # unreadable check is not an absent one.
  # A readable context always carries a name (CheckRun) or a context
  # (StatusContext). A nulled one carries neither, and arrives as `{}`.
  nulled="$(jq '[.data.repository.pullRequest.commits.nodes[0].commit.statusCheckRollup.contexts.nodes[]?
                 | select((.name // .context) == null)] | length' <<<"${detail}" 2>/dev/null)"
  if [[ -n "${nulled}" && "${nulled}" != "null" && "${nulled}" -gt 0 ]]; then
    echo "collect.sh: ${nwo}#${number}: ${nulled} check(s) returned null —" \
      "the token can see that checks exist but not what they say." \
      "The credential cannot read check runs: a fine-grained token never can" \
      "(github.com/orgs/community/discussions/129512), and an app installation" \
      "cannot if it lacks Checks: read. This survey would under-report failures" \
      "rather than fail. Refusing to continue." >&2
    exit 1
  fi
  jq -c --arg nwo "${nwo}" --argjson base_red "${base_red}" \
    --argjson base_checks "${base_checks}" --argjson freeze "${freeze}" '
    .data.repository.pullRequest as $pr
    | ([$pr.commits.nodes[0].commit.statusCheckRollup.contexts.nodes[]?
        | {name: (.name // .context),
           conclusion: (.conclusion // .state),
           status: (.status // "COMPLETED"),
           at: (.completedAt // .createdAt),
           required: (.isRequired == true)}]) as $checks
    | {repo: $nwo, number: $pr.number, title: $pr.title,
       createdAt: $pr.createdAt, updatedAt: $pr.updatedAt,
       isDraft: $pr.isDraft, mergeable: $pr.mergeable,
       mergeStateStatus: $pr.mergeStateStatus, headRefOid: $pr.headRefOid,
       reviewDecision: $pr.reviewDecision,
       autoMerge: ($pr.autoMergeRequest != null),
       labels: [$pr.labels.nodes[]?.name],
       baseRed: $base_red,
       baseChecks: $base_checks,
       freeze: $freeze,
       checks: $checks}
  ' <<<"${detail}"
done <<<"${pr_list}"
