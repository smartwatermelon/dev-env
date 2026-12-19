#!/usr/bin/env bash
# Usage: standards.sh <owner>. One JSON record per repo: annotations,
# protection, CodeQL, alerts, security updates, workflow standard.
set -uo pipefail
unset CDPATH
HERE="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

owner="${1-}"
if [[ -z "${owner}" ]]; then
  echo "standards.sh: usage: standards.sh <owner>" >&2
  exit 2
fi

# Match the reusable job name only: callers may name their job differently.
read -r -d '' pick_run <<'JQ'
[.check_runs[]
 | select(.app.slug == "github-actions")
 | select(.name == "run-standards-check"
          or (.name | endswith(" / run-standards-check")))]
| sort_by(.id) | last
JQ

# Nulled entries or a short page mean the list cannot be trusted.
read -r -d '' runs_sane <<'JQ'
(.check_runs | type == "array")
and (.total_count | type == "number")
and (.total_count <= (.check_runs | length))
and all(.check_runs[]; (.id | type == "number") and (.name | type == "string"))
JQ

emit() {
  # emit <repo> <state> <detail> [source] [run_url] [annotations_json] [run_at]
  local line
  line="$(jq -cn --arg owner "${owner}" --arg repo "$1" --arg state "$2" \
    --arg detail "$3" --arg source "${4-}" --arg url "${5-}" \
    --argjson ann "${6:-[]}" --arg runAt "${7-}" \
    --arg rulesAt "${RULES_AT}" --arg rulesErr "${RULES_ERR}" \
    --argjson prot "${PROT_JSON:-null}" --argjson cq "${CQ_JSON:-null}" \
    --argjson al "${ALERTS_JSON:-null}" --argjson sf "${SF_JSON:-null}" \
    --argjson ci "${CI_JSON:-null}" --argjson wf "${WF_JSON:-null}" \
    '{owner: $owner, repo: (if $repo == "" then null else $repo end),
      state: $state, detail: $detail,
      source: (if $source == "" then null else $source end),
      runUrl: (if $url == "" then null else $url end),
      runAt: (if $runAt == "" then null else $runAt end),
      rulesAt: (if $rulesAt == "" then null else $rulesAt end),
      rulesErr: (if $rulesErr == "" then null else $rulesErr end),
      annotations: $ann, protection: $prot, codeql: $cq, alerts: $al,
      securityUpdates: $sf, branchCi: $ci, workflows: $wf}' 2>/dev/null)"
  # If jq fails, the repo must still appear. Every setting is unknown.
  if [[ -z "${line}" ]]; then
    printf '{"owner":"%s","repo":"%s","state":"unreadable","detail":"could not encode the result","source":null,"runUrl":null,"runAt":null,"rulesAt":null,"rulesErr":null,"annotations":[],"protection":null,"codeql":null,"alerts":null,"securityUpdates":null,"branchCi":null,"workflows":null}\n' \
      "${owner}" "$1"
    return 0
  fi
  printf '%s\n' "${line}"
}

# Callers run api in a subshell, so the failure reason goes to a file.
ERRF="$(mktemp)"
RUNS_BODY="$(mktemp)"
trap 'rm -f "${ERRF}" "${RUNS_BODY}"' EXIT
api() {
  : >"${ERRF}"
  gh api "$@" 2>"${ERRF}"
}
# emit_err <repo> <state> <what failed> <fallback reason> [source] [run_url]
emit_err() {
  local why
  why="$(last_err "$4")"
  emit "$1" "$2" "$3: ${why}" "${5-}" "${6-}"
}
set_err() { printf '%s' "$1" >"${ERRF}"; }
last_err() {
  local e
  e="$(tr '\n' ' ' <"${ERRF}" | cut -c1-160)"
  printf '%s' "${e:-$1}"
}

# Commit date of the rules tag; older runs predate the rules. On failure
# RULES_ERR says why, so the digest reports it.
RULES_REPO="smartwatermelon/github-workflows"
RULES_TAG="standards-check-v1"
RULES_AT=""
RULES_ERR=""
resolve_rules_at() {
  local pair kind sha date hops=0
  if ! pair="$(api "repos/${RULES_REPO}/git/ref/tags/${RULES_TAG}" --jq '.object.type + " " + .object.sha')"; then
    RULES_ERR="cannot read tag ${RULES_TAG}: $(last_err "no detail")"
    return 0
  fi
  kind="${pair%% *}"
  sha="${pair##* }"
  # An annotated tag points at a tag object; dereference it to the commit.
  while [[ "${kind}" == "tag" && "${hops}" -lt 3 ]]; do
    hops=$((hops + 1))
    if ! pair="$(api "repos/${RULES_REPO}/git/tags/${sha}" --jq '.object.type + " " + .object.sha')"; then
      RULES_ERR="cannot dereference tag ${RULES_TAG}: $(last_err "no detail")"
      return 0
    fi
    kind="${pair%% *}"
    sha="${pair##* }"
  done
  if [[ "${kind}" != "commit" || ! "${sha}" =~ ^[0-9a-f]{40}$ ]]; then
    RULES_ERR="tag ${RULES_TAG} does not resolve to a commit"
    return 0
  fi
  if ! date="$(api "repos/${RULES_REPO}/commits/${sha}" --jq '.commit.committer.date')" \
    || [[ ! "${date}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
    RULES_ERR="cannot read the date of ${sha:0:7}: $(last_err "malformed date")"
    return 0
  fi
  RULES_AT="${date}"
}
resolve_rules_at

# Prints the commit's standards-check run, or nothing. Returns 1 if unreadable.
run_on_commit() {
  local nwo="$1" sha="$2" body pages
  : >"${RUNS_BODY}"
  # Every page: a head that dispatched workflows land on carries more than
  # 100 runs, and one page then reads as a short list (dev-env#170).
  if ! pages="$(api --paginate --slurp "repos/${nwo}/commits/${sha}/check-runs?per_page=100")"; then
    return 1
  fi
  # A run added between two page reads can show twice: keep one per id.
  # A bad page fails runs_sane below.
  body="$(jq -c '{total_count: .[0].total_count,
    check_runs: ([.[].check_runs[]] | unique_by(.id))}' <<<"${pages}" 2>/dev/null)"
  # Kept for probe_branch_ci, which judges every run on the same head.
  printf '%s' "${body}" >"${RUNS_BODY}"
  if ! jq -e "${runs_sane}" >/dev/null 2>&1 <<<"${body}"; then
    set_err "check-run list for ${sha:0:7} is incomplete or nulled"
    return 1
  fi
  jq -c "${pick_run} // empty" <<<"${body}"
}

# dev-env#211: prints "state<TAB>detail". A withheld or odd field is
# unreadable, never a finding or a clean result.
read -r -d '' prot_verdict <<'JQ'
def std: . == "run-standards-check" or endswith(" / run-standards-check");
if (.protected | type) != "boolean" then "unreadable\tthe branch reports no protected flag"
elif .protected == false then "unprotected\tthe default branch has no protection"
else .protection as $p | $p.required_status_checks as $rsc
  | if ($rsc.contexts | type) != "array"
       or (all($rsc.contexts[]; type == "string") | not)
       or ($p.enabled | type) != "boolean"
       or ($rsc.enforcement_level | type) != "string"
    then "unreadable\tprotected, but the protection settings are not readable"
    elif $p.enabled == false or $rsc.enforcement_level == "off"
    then "protected-no-standards\tprotected, but no required check is enforced"
    elif any($rsc.contexts[]; std) then "required\t"
    elif ($rsc.contexts | length) == 0
    then "protected-no-standards\tprotected, but requires no status checks"
    else "protected-no-standards\trequires only: " + ($rsc.contexts | join(", "))
    end
end
JQ

# Rulesets can require the check too. Input: slurped rules/branches pages;
# $cs/$cd: classic verdict. A malformed rule is unreadable.
read -r -d '' rules_verdict <<'JQ'
def std: . == "run-standards-check" or endswith(" / run-standards-check");
def rsc_ok: (.parameters | type) == "object"
  and (.parameters.required_status_checks | type) == "array"
  and all(.parameters.required_status_checks[]; type == "object" and (.context | type) == "string");
if type != "array" or (all(.[]; type == "array") | not) then "unreadable\tthe ruleset rules response is malformed"
else [.[][]] as $r
  | if all($r[]; type == "object" and (.type | type) == "string"
           and (.type != "required_status_checks" or rsc_ok)) | not
    then "unreadable\tthe ruleset rules response is malformed"
    else [$r[] | select(.type == "required_status_checks") | .parameters.required_status_checks[].context] as $ctx
      | if any($ctx[]; std) then "required\t"
        elif $cs == "unreadable" or ($r | length) == 0 then $cs + "\t" + $cd
        elif $cs == "unprotected" then
          if ($ctx | length) == 0
          then "protected-no-standards\tprotected by rulesets, but they require no status checks"
          else "protected-no-standards\trulesets require only: " + ($ctx | unique | join(", "))
          end
        elif ($ctx | length) == 0 then $cs + "\t" + $cd
        elif ($cco | length) == 0 then $cs + "\trulesets require only: " + ($ctx | unique | join(", "))
        else $cs + "\trequires only: " + ($cco + $ctx | unique | join(", "))
        end
    end
end
JQ
# The 403 body for rulesets on a private repo of a free plan (live
# capture 2026-11-20, smartwatermelon/claude-config-backup).
RS_NO_PLAN='Upgrade to GitHub Pro or make this repository public to enable this feature.'

# Unprotected by decision, so counted, not flagged. Classes, not repo names.
# Each reason carries its decision date; the digest prints it.
declare -A EXEMPT_REASON=(
  [fork]="a fork is not ours to govern (decided 2026-10-21, dev-env#211)"
  [smartwatermelon-private]="a private smartwatermelon repo is unprotected by need (decided 2026-10-12, dev-env#85)"
  [twistedmelonman-private]="a GitHub Free user account cannot protect a private repo (decided 2026-10-21, dev-env#211)"
)
# Not exempt: private nightowlstudiollc repos. NOS keeps Team; protection
# there is required (decided 2026-10-15, dev-env#144).
exempt_class() {
  local nwo="$1" fork="$2" private="$3"
  if [[ "${fork}" == "true" ]]; then
    echo fork
  elif [[ "${private}" == "true" ]]; then
    case "${nwo%%/*}" in
      smartwatermelon) echo smartwatermelon-private ;;
      twistedmelonman) echo twistedmelonman-private ;;
      *) ;;
    esac
  fi
}

PROT_JSON=""
set_prot() {
  # set_prot <state> <detail> [exempt class]
  PROT_JSON="$(jq -cn --arg s "$1" --arg d "$2" --arg c "${3-}" \
    '{state: $s, detail: (if $d == "" then null else $d end),
      exemptClass: (if $c == "" then null else $c end)}' 2>/dev/null)"
  if [[ -z "${PROT_JSON}" ]]; then
    PROT_JSON='{"state":"unreadable","detail":"could not encode the protection result","exemptClass":null}'
  fi
}

# Sets PROT_JSON for one repo. Never fails: a failed read is a state.
probe_protection() {
  local nwo="$1" branch="$2" fork="$3" private="$4" body="" verdict state detail cls="" rules why cco
  if ! body="$(api "repos/${nwo}/branches/${branch}")"; then
    state=unreadable
    detail="cannot read branch ${branch}: $(last_err "no detail")"
  else
    verdict="$(jq -r "${prot_verdict}" <<<"${body}" 2>/dev/null)"
    state="${verdict%%$'\t'*}"
    detail="${verdict#*$'\t'}"
  fi
  case "${state}" in
    required) ;;
    unprotected | protected-no-standards | unreadable)
      # Classic protection is not the whole answer: read the rulesets too.
      # Only metadata: read is needed. A failed read never clears a gap.
      if ! rules="$(api --paginate --slurp "repos/${nwo}/rules/branches/${branch}?per_page=100")"; then
        why="$(last_err "no detail")"
        # A private repo on a free plan cannot have rulesets: the classic
        # verdict is the whole answer. Both signals, as for CodeQL.
        if [[ "${why}" == *"(HTTP 403)"* && "${private}" == "true" ]] \
          && jq -e --arg m "${RS_NO_PLAN}" '(if type == "array" then .[0] else . end)
               | type == "object" and .message == $m' >/dev/null 2>&1 <<<"${rules}"; then
          :
        elif [[ "${state}" != "unreadable" ]]; then
          state=unreadable
          detail="cannot read ruleset rules for ${branch}: ${why}"
        fi
      else
        # The checks classic protection enforces, so one list names both.
        cco="$(jq -c 'if .protection.enabled == true
            and .protection.required_status_checks.enforcement_level != "off"
          then [.protection.required_status_checks.contexts[] | strings] else [] end' \
          <<<"${body}" 2>/dev/null)"
        [[ "${state}" == "protected-no-standards" && -n "${cco}" ]] || cco='[]'
        verdict="$(jq -r --arg cs "${state}" --arg cd "${detail}" --argjson cco "${cco}" \
          "${rules_verdict}" <<<"${rules}" 2>/dev/null)"
        if [[ "${verdict}" == *$'\t'* ]]; then
          state="${verdict%%$'\t'*}"
          detail="${verdict#*$'\t'}"
        else
          state=unreadable
          detail="the ruleset rules response is malformed"
        fi
      fi
      ;;
    *) ;;
  esac
  case "${state}" in
    required | protected-no-standards | unreadable) ;;
    unprotected)
      # Exemption needs both flags; guessing would hide a real gap.
      if [[ "${fork}" != "true" ]] \
        && [[ "${fork}" != "false" || ! "${private}" =~ ^(true|false)$ ]]; then
        state=unreadable
        detail="unprotected, but the repository listing gave no fork or private flag, so exemption cannot be decided"
      else
        cls="$(exempt_class "${nwo}" "${fork}" "${private}")"
        if [[ -n "${cls}" ]]; then
          state=exempt
          # A class with no reason must not crash the survey under set -u.
          detail="${EXEMPT_REASON[${cls}]-no reason recorded}"
        fi
      fi
      ;;
    *)
      state=unreadable
      detail="the branch response is malformed"
      ;;
  esac
  set_prot "${state}" "${detail}" "${cls}"
}

# dev-env#166: CodeQL default setup. Exempt classes are counted, not
# flagged. A private repo without paid Code Security is NOT exempt.
declare -A CQ_EXEMPT_REASON=(
  [fork]="a fork is not ours to scan (decided 2026-10-21, dev-env#166)"
  [no-supported-language]="GitHub detects no language default setup can scan (2026-10-19, dev-env#166)"
)
# The 403 body when the paid product is off. Any other 403 is a token gap.
# Matched on the body: stderr can carry noise.
CQ_NO_PRODUCT='^(Code|Advanced) Security must be enabled for this repository to use code scanning\.$'

# Prints "state<TAB>detail". An odd field is unreadable, never a result.
read -r -d '' cq_verdict <<'JQ'
if type != "object" then "unreadable\tthe default-setup response is malformed"
elif .state == "configured" then "configured\t"
elif .state != "not-configured" then "unreadable\tunknown default-setup state: " + (.state | tostring)
elif (.languages | type) != "array" then "unreadable\tnot configured, and no language list was returned"
elif (.languages | length) == 0 then "no-language\t"
else "not-configured\tdefault setup is off; languages: " + (.languages | map(tostring) | join(", "))
end
JQ

CQ_JSON=""
set_cq() {
  # set_cq <state> <detail> [exempt class] [substitute] [substitute detail]
  CQ_JSON="$(jq -cn --arg s "$1" --arg d "$2" --arg c "${3-}" \
    --arg sub "${4-}" --arg subd "${5-}" \
    '{state: $s, detail: (if $d == "" then null else $d end),
      exemptClass: (if $c == "" then null else $c end),
      substitute: (if $sub == "" then null else $sub end),
      substituteDetail: (if $subd == "" then null else $subd end)}' 2>/dev/null)"
  if [[ -z "${CQ_JSON}" ]]; then
    CQ_JSON='{"state":"unreadable","detail":"could not encode the CodeQL result","exemptClass":null,"substitute":null,"substituteDetail":null}'
  fi
}
set_cq_exempt() { set_cq exempt "${CQ_EXEMPT_REASON[$1]-no reason recorded}" "$1"; }

# Code Security is not bought (2026-10-21, dev-env#166). Semgrep CE,
# called from this path, is the substitute.
SG_PATH=".github/workflows/semgrep-scan.yml"
# A job-level or step-level uses: line, so a commented-out one does not count.
SG_USES='(^|\n)[ \t]*(-[ \t]+)?uses:[ \t]*["'"'"']?smartwatermelon/github-workflows/\.github/workflows/semgrep-scan\.yml@'

# Prints "semgrep|none|unreadable<TAB>detail". Only a 404 is none.
read -r -d '' sg_verdict <<'JQ'
if type != "object" then "unreadable\tthe contents response is malformed"
elif .type != "file" then "unreadable\tthe path is not a file: " + (.type | tostring)
elif .encoding != "base64" or (.content | type) != "string"
then "unreadable\tthe file content is not readable (encoding: " + (.encoding | tostring) + ")"
else (try (.content | gsub("\\s"; "") | @base64d) catch null) as $text
  | if ($text | type) != "string" then "unreadable\tthe file content could not be decoded"
    elif ($text | test($uses)) then "semgrep\t"
    else "none\tthe file exists but does not call the reusable semgrep-scan.yml workflow"
    end
end
JQ

probe_semgrep() {
  local nwo="$1" body why verdict
  if ! body="$(api "repos/${nwo}/contents/${SG_PATH}")"; then
    why="$(last_err "no detail")"
    why="${why%"${why##*[![:space:]]}"}"
    # The repo just answered the default-setup read, so 404 means no file.
    # Both signals, as for the paywall 403: status line and body.
    if [[ "${why}" == *"(HTTP 404)"* ]] \
      && jq -e 'type == "object" and .status == "404"' >/dev/null 2>&1 <<<"${body}"; then
      printf 'none\t'
    else
      printf 'unreadable\tcannot read %s: %s' "${SG_PATH}" "${why}"
    fi
    return 0
  fi
  verdict="$(jq -r --arg uses "${SG_USES}" "${sg_verdict}" <<<"${body}" 2>/dev/null)"
  case "${verdict%%$'\t'*}" in
    semgrep | none | unreadable) printf '%s' "${verdict}" ;;
    *) printf 'unreadable\tthe contents response is malformed' ;;
  esac
}

# Sets CQ_JSON for one repo. Never fails: a failed read is a state.
probe_codeql() {
  local nwo="$1" fork="$2" private="$3" body why msg verdict state detail sg
  if ! body="$(api "repos/${nwo}/code-scanning/default-setup")"; then
    why="$(last_err "no detail")"
    msg="$(jq -r 'if type == "object" then .message // "" else "" end' <<<"${body}" 2>/dev/null)"
    # Only the exact product message, on a repo the listing says is
    # private: a public repo has no paywall to explain it.
    if [[ "${why}" == *"(HTTP 403)"* && "${msg}" =~ ${CQ_NO_PRODUCT} \
      && "${private}" == "true" ]]; then
      sg="$(probe_semgrep "${nwo}")"
      [[ "${sg}" == *$'\t'* ]] || sg=$'unreadable\tthe Semgrep probe returned no result'
      set_cq no-code-security "${msg}" "" "${sg%%$'\t'*}" "${sg#*$'\t'}"
    else
      set_cq unreadable "cannot read default setup: ${why}"
    fi
    return 0
  fi
  verdict="$(jq -r "${cq_verdict}" <<<"${body}" 2>/dev/null)"
  state="${verdict%%$'\t'*}"
  detail="${verdict#*$'\t'}"
  case "${state}" in
    configured | unreadable) set_cq "${state}" "${detail}" ;;
    no-language) set_cq_exempt no-supported-language ;;
    not-configured)
      # A fork is exempt; without a fork flag, exemption cannot be decided.
      if [[ "${fork}" == "true" ]]; then
        set_cq_exempt fork
      elif [[ "${fork}" != "false" ]]; then
        set_cq unreadable "not configured, but the repository listing gave no fork flag, so exemption cannot be decided"
      else
        set_cq not-configured "${detail}"
      fi
      ;;
    *) set_cq unreadable "the default-setup response is malformed" ;;
  esac
}

# Dependabot security alerts: 204 is on; 404 with this exact body message is
# off (live capture 2026-10-21). Both need Administration: read.
AL_OFF_MSG='Vulnerability alerts are disabled.'

# Exempt classes are counted, not flagged. Only forks; private is no reason.
declare -A AL_EXEMPT_REASON=(
  [fork]="a fork is not ours to govern (decided 2026-10-21)"
)

ALERTS_JSON=""
set_alerts() {
  # set_alerts <state> <detail> [exempt class]
  ALERTS_JSON="$(jq -cn --arg s "$1" --arg d "$2" --arg c "${3-}" \
    '{state: $s, detail: (if $d == "" then null else $d end),
      exemptClass: (if $c == "" then null else $c end)}' 2>/dev/null)"
  if [[ -z "${ALERTS_JSON}" ]]; then
    ALERTS_JSON='{"state":"unreadable","detail":"could not encode the alerts result","exemptClass":null}'
  fi
}

# Sets ALERTS_JSON for one repo; a failed read is a state.
# A bare 404 hides what a token cannot see: never off.
probe_alerts() {
  local nwo="$1" fork="$2" body why
  if ! body="$(api "repos/${nwo}/vulnerability-alerts")"; then
    why="$(last_err "no detail")"
    why="${why%"${why##*[![:space:]]}"}"
    # Both signals, as for Semgrep: the status line and the exact body message.
    if [[ "${why}" == *"(HTTP 404)"* ]] \
      && jq -e --arg m "${AL_OFF_MSG}" 'type == "object" and .status == "404" and .message == $m' \
        >/dev/null 2>&1 <<<"${body}"; then
      # A fork is exempt; without a fork flag, exemption cannot be decided.
      if [[ "${fork}" == "true" ]]; then
        set_alerts exempt "${AL_EXEMPT_REASON[fork]}" fork
      elif [[ "${fork}" != "false" ]]; then
        set_alerts unreadable "alerts are off, but the repository listing gave no fork flag, so exemption cannot be decided"
      else
        set_alerts off "Dependabot security alerts are turned off"
      fi
    else
      set_alerts unreadable "cannot read the alerts setting: ${why}"
    fi
    return 0
  fi
  # 204 has no body. Anything else is not the documented answer.
  if [[ -n "${body//[[:space:]]/}" ]]; then
    set_alerts unreadable "the alerts read returned an unexpected body"
  else
    set_alerts on ""
  fi
}

# dev-env#228: security updates. Only 200 with enabled false is off; the
# real off answer is not captured, so any other status is unreadable.
SF_JSON=""
set_secfix() {
  # set_secfix <state> <detail> [exempt class]
  SF_JSON="$(jq -cn --arg s "$1" --arg d "$2" --arg c "${3-}" \
    '{state: $s, detail: (if $d == "" then null else $d end),
      exemptClass: (if $c == "" then null else $c end)}' 2>/dev/null)"
  if [[ -z "${SF_JSON}" ]]; then
    SF_JSON='{"state":"unreadable","detail":"could not encode the security-updates result","exemptClass":null}'
  fi
}

# Prints "state<TAB>detail". An odd field is unreadable, never a result.
read -r -d '' sf_verdict <<'JQ'
if type != "object" or (.enabled | type) != "boolean"
then "unreadable\tthe security-updates response is malformed"
elif .enabled == false then "off\tDependabot security updates are turned off"
elif (.paused | type) != "boolean" then "unreadable\ton, but the paused flag is missing"
elif .paused then "paused\tDependabot security updates are paused"
else "on\t"
end
JQ

# Sets SF_JSON for one repo; a failed read is a state.
probe_secfix() {
  local nwo="$1" fork="$2" body why verdict state detail
  if ! body="$(api "repos/${nwo}/automated-security-fixes")"; then
    why="$(last_err "no detail")"
    why="${why%"${why##*[![:space:]]}"}"
    set_secfix unreadable "cannot read the security-updates setting: ${why}"
    return 0
  fi
  verdict="$(jq -r "${sf_verdict}" <<<"${body}" 2>/dev/null)"
  state="${verdict%%$'\t'*}"
  detail="${verdict#*$'\t'}"
  case "${state}" in
    on | unreadable) set_secfix "${state}" "${detail}" ;;
    off | paused)
      # A fork is exempt; without a fork flag, exemption cannot be decided.
      if [[ "${fork}" == "true" ]]; then
        set_secfix exempt "${AL_EXEMPT_REASON[fork]}" fork
      elif [[ "${fork}" != "false" ]]; then
        set_secfix unreadable "security updates are ${state}, but the repository listing gave no fork flag, so exemption cannot be decided"
      else
        set_secfix "${state}" "${detail}"
      fi
      ;;
    *) set_secfix unreadable "the security-updates response is malformed" ;;
  esac
}

# dev-env#229 decision D: is the default branch head red?
CI_JSON=""
set_ci() {
  # set_ci <state> <detail> [failing json array]
  CI_JSON="$(jq -cn --arg s "$1" --arg d "$2" --argjson f "${3:-[]}" \
    '{state: $s, detail: (if $d == "" then null else $d end), failing: $f}' 2>/dev/null)"
  if [[ -z "${CI_JSON}" ]]; then
    CI_JSON='{"state":"unreadable","detail":"could not encode the branch CI result","failing":[]}'
  fi
}

# Latest run per name decides. Cancelled is not red:
# a newer run usually superseded it.
# A Dependabot update job is not branch CI, and a failed one
# cannot be re-run.
read -r -d '' ci_runs_verdict <<'JQ'
[.check_runs[] | select((.name == "Dependabot" and .app.slug == "github-actions") | not)]
| [group_by(.name)[] | max_by(.id)]
| {total: length,
   red: [.[] | select(.status == "completed"
     and (.conclusion | IN("failure", "timed_out", "action_required", "startup_failure"))) | .name],
   pending: [.[] | select(.status != "completed") | .name]}
JQ

# Combined status: Netlify and other status contexts. Already latest per context.
read -r -d '' ci_status_verdict <<'JQ'
if (.statuses | type) != "array" then error("bad shape") else
{total: (.statuses | length),
 red: [.statuses[] | select(.state == "failure" or .state == "error") | .context],
 pending: [.statuses[] | select(.state == "pending") | .context]}
end
JQ

# Sets CI_JSON from RUNS_BODY and the status read.
# No runs and no statuses is "none", never green.
probe_branch_ci() {
  local nwo="$1" head="$2" runs_ok="$3" runs="" stat="" why="" body names
  if [[ "${runs_ok}" == "1" ]] && jq -e "${runs_sane}" >/dev/null 2>&1 <"${RUNS_BODY}"; then
    runs="$(jq -c "${ci_runs_verdict}" <"${RUNS_BODY}" 2>/dev/null)"
  fi
  [[ -z "${runs}" ]] && why="check runs unreadable"
  if body="$(api "repos/${nwo}/commits/${head}/status")"; then
    stat="$(jq -c "${ci_status_verdict}" <<<"${body}" 2>/dev/null)"
  fi
  [[ -z "${stat}" ]] && why="${why:+${why}; }statuses unreadable"
  local both failing pending total
  both="$(jq -cs '{red: ([.[].red[]] | unique), pending: ([.[].pending[]] | unique),
    total: ([.[].total] | add)}' <<<"${runs}${stat}" 2>/dev/null)"
  failing="$(jq -c '.red' <<<"${both}" 2>/dev/null)"
  pending="$(jq -r '.pending | length' <<<"${both}" 2>/dev/null)"
  total="$(jq -r '.total // 0' <<<"${both}" 2>/dev/null)"
  # Red from either source is red even if the other was unreadable.
  if [[ -n "${failing}" && "${failing}" != "[]" ]]; then
    names="$(jq -r 'join(", ")' <<<"${failing}" 2>/dev/null)" || names="(names unreadable)"
    set_ci red "head ${head:0:7}: ${names}" "${failing}"
  elif [[ -n "${why}" ]]; then
    set_ci unreadable "head ${head:0:7}: ${why}"
  elif [[ "${pending}" != "0" ]]; then
    set_ci pending "head ${head:0:7}: ${pending} still running"
  elif [[ "${total}" == "0" ]]; then
    set_ci none "no checks ran on head ${head:0:7}"
  else
    set_ci green ""
  fi
}

# Workflow standard, from workflow-standard.json. render.sh applies the
# exceptions, since it sees every owner.
WF_SPEC="$(jq -ce '
  select((.reusableRepo | type) == "string"
    and (.floatingTags | type) == "object" and all(.floatingTags[]; type == "string")
    and (.requiredCallers | type) == "array"
    and all(.requiredCallers[]; (.path | type) == "string" and (.workflow | type) == "string")
    and (.dependabot | type) == "object"
    and all(.dependabot.ecosystem, .dependabot.interval, .dependabot.ignore; type == "string")
    and (.dependabot.cooldownDays | type) == "number")' "${HERE}/workflow-standard.json" 2>/dev/null)" || WF_SPEC=""
WF_REUSE="$(jq -r '.reusableRepo // ""' <<<"${WF_SPEC:-null}" 2>/dev/null)"
WF_JSON=""
WF_WHY=""
WF_TEXT="$(mktemp)"
trap 'rm -f "${ERRF}" "${RUNS_BODY}" "${WF_TEXT}"' EXIT
WF_TAGS=""
WF_TAGS_ERR=""
PIN_RESULT=""
declare -A PIN_CACHE=()

set_wf_unreadable() {
  WF_JSON="$(jq -cn --arg d "$1" '{state: "unreadable", detail: $d, findings: []}' 2>/dev/null)"
  [[ -n "${WF_JSON}" ]] || WF_JSON='{"state":"unreadable","detail":"could not encode the workflow result","findings":[]}'
}

# Prints {text} or {err} for one contents response.
read -r -d '' wf_decode <<'JQ'
if type != "object" then {err: "the contents response is malformed"}
elif .type != "file" then {err: ("the path is not a file: " + (.type | tostring))}
elif .encoding != "base64" or (.content | type) != "string"
then {err: ("the file content is not readable (encoding: " + (.encoding | tostring) + ")")}
else (try (.content | gsub("\\s"; "") | @base64d) catch null) as $text
  | if ($text | type) == "string" then {text: $text} else {err: "the file content could not be decoded"} end
end
JQ

# get_file <nwo> <path>: decoded text into WF_TEXT. 1: absent (404, both
# signals, as for Semgrep). 2: unreadable, reason in WF_WHY.
get_file() {
  local body why out
  if ! body="$(api "repos/$1/contents/$2")"; then
    why="$(last_err "no detail")"
    why="${why%"${why##*[![:space:]]}"}"
    if [[ "${why}" == *"(HTTP 404)"* ]] \
      && jq -e 'type == "object" and .status == "404"' >/dev/null 2>&1 <<<"${body}"; then
      return 1
    fi
    WF_WHY="cannot read $2: ${why}"
    return 2
  fi
  out="$(jq -c "${wf_decode}" <<<"${body}" 2>/dev/null)"
  if ! jq -e -j '.text' >"${WF_TEXT}" 2>/dev/null <<<"${out}"; then
    WF_WHY="cannot read $2: $(jq -r '.err // "the contents response is malformed"' <<<"${out:-null}" 2>/dev/null)"
    return 2
  fi
  return 0
}

# Tag name -> commit, read once per run and only if a caller pins an exact tag.
load_tags() {
  [[ -n "${WF_TAGS}${WF_TAGS_ERR}" ]] && return 0
  local body
  if ! body="$(api --paginate --slurp "repos/${WF_REUSE}/tags?per_page=100")"; then
    WF_TAGS_ERR="cannot list the tags of ${WF_REUSE}: $(last_err "no detail")"
    return 0
  fi
  WF_TAGS="$(jq -c 'if type == "array" and all(.[]; type == "array")
      and all(.[][]; (.name | type) == "string" and (.commit.sha | type) == "string")
    then [.[][] | {(.name): .commit.sha}] | add // {} else error("bad shape") end' <<<"${body}" 2>/dev/null)"
  [[ -n "${WF_TAGS}" ]] || WF_TAGS_ERR="the tag list of ${WF_REUSE} is malformed"
}

# pin_state <workflow> <exact tag>: PIN_RESULT ok|behind|diverged|missing
# against the floating tag; 1 if unknown.
pin_state() {
  local wf="$1" ref="$2" floating fsha psha status key="$1@$2"
  if [[ -n "${PIN_CACHE[${key}]-}" ]]; then
    PIN_RESULT="${PIN_CACHE[${key}]}"
    return 0
  fi
  load_tags
  if [[ -n "${WF_TAGS_ERR}" ]]; then
    WF_WHY="${WF_TAGS_ERR}"
    return 1
  fi
  floating="$(jq -r --arg w "${wf}" '.floatingTags[$w] // ""' <<<"${WF_SPEC}")"
  fsha="$(jq -r --arg t "${floating}" '.[$t] // ""' <<<"${WF_TAGS}")"
  psha="$(jq -r --arg t "${ref}" '.[$t] // ""' <<<"${WF_TAGS}")"
  if [[ ! "${fsha}" =~ ^[0-9a-f]{40}$ ]]; then
    WF_WHY="the floating tag ${floating} is not in the tag list of ${WF_REUSE}"
    return 1
  fi
  if [[ ! "${psha}" =~ ^[0-9a-f]{40}$ ]]; then
    PIN_RESULT=missing
  elif [[ "${psha}" == "${fsha}" ]]; then
    PIN_RESULT=ok
  elif ! status="$(api "repos/${WF_REUSE}/compare/${fsha}...${psha}" --jq '.status')"; then
    WF_WHY="cannot compare ${ref} with ${floating}: $(last_err "no detail")"
    return 1
  else
    case "${status}" in
      ahead | identical) PIN_RESULT=ok ;;
      behind | diverged) PIN_RESULT="${status}" ;;
      *)
        WF_WHY="comparing ${ref} with ${floating} gave an unknown status: ${status}"
        return 1
        ;;
    esac
  fi
  PIN_CACHE["${key}"]="${PIN_RESULT}"
  return 0
}

# One finding per gap; .waiver names the exception scope that waives it.
read -r -d '' wf_findings <<'JQ'
def f(k; w; m): {kind: k, waiver: w, message: m};
. as $x | $spec as $s | $s.dependabot as $w
| [ ($s.requiredCallers[] | . as $r
     | if ($x.files | index($r.path)) == null then f("missing"; null; "no " + $r.path)
       elif any($x.callers[]; .path == $r.path and .workflow == $r.workflow) | not
       then f("missing"; null; $r.path + " does not call " + $r.workflow + ".yml from " + $s.reusableRepo)
       else empty end),
    ($x.callers[] | . as $c | ($s.floatingTags[$c.workflow] // null) as $ft
     | if $ft == null then f("unknown-workflow"; null; $c.path + " calls " + $c.workflow + ".yml, which the standard does not list")
       elif $c.pin == "floating" then empty
       elif $c.pin == "other" then f("wrong-ref"; null; $c.path + " calls @" + $c.ref + ", expected @" + $ft)
       elif $c.pin == "missing" then f("wrong-ref"; null; $c.path + " calls @" + $c.ref + ", a tag that does not exist")
       else f("exact-pin"; "canary-pin:" + $c.path; $c.path + " pins exact tag " + $c.ref + " instead of " + $ft),
         (if $c.pin == "behind" then f("behind"; null; $c.path + ": " + $c.ref + " is behind " + $ft)
          elif $c.pin == "diverged" then f("behind"; null; $c.path + ": " + $c.ref + " has diverged from " + $ft)
          else empty end)
       end),
    (if $x.dependabot.state == "missing" then f("missing"; null; "no .github/dependabot.yml")
     else $x.dependabot.path as $p | $x.dependabot.entries as $e
     | [$e[] | select(.ecosystem == $w.ecosystem)] as $gha
     | [$e[] | select((.interval | tostring) != $w.interval)] as $iv
     | [$e[] | select((.days | tostring) != ($w.cooldownDays | tostring))] as $cd
     | (if ($gha | length) == 0 then f("dependabot"; null; $p + " has no " + $w.ecosystem + " entry") else empty end),
       (if any($gha[]; (.ignores | index($w.ignore)) == null)
        then f("dependabot"; null; $p + ": the " + $w.ecosystem + " entry does not ignore " + $w.ignore) else empty end),
       (if ($iv | length) > 0 then f("dependabot-schedule"; "dependabot-schedule";
          $p + ": schedule.interval " + ($iv | map(.interval | tostring) | unique | join("/")) + " on "
          + ($iv | length | tostring) + " of " + ($e | length | tostring) + " entries, expected " + $w.interval)
        else empty end),
       (if ($cd | length) > 0 then f("dependabot"; null;
          $p + ": cooldown.default-days " + ($cd | map(.days | tostring) | unique | join("/")) + " on "
          + ($cd | length | tostring) + " of " + ($e | length | tostring) + " entries, expected "
          + ($w.cooldownDays | tostring))
        else empty end)
     end)
  ]
JQ

# Sets WF_JSON for one repo. Never fails: a failed read is a state.
probe_workflows() {
  local nwo="$1" listing why files list path rc found callers='[]' more wf ref wf_re pinned=() line dep facts out
  if [[ -z "${WF_SPEC}" || -z "${WF_REUSE}" ]]; then
    set_wf_unreadable "workflow-standard.json is missing or malformed"
    return 0
  fi
  if ! listing="$(api "repos/${nwo}/contents/.github/workflows")"; then
    why="$(last_err "no detail")"
    why="${why%"${why##*[![:space:]]}"}"
    if [[ "${why}" == *"(HTTP 404)"* ]] \
      && jq -e 'type == "object" and .status == "404"' >/dev/null 2>&1 <<<"${listing}"; then
      files='[]'
    else
      set_wf_unreadable "cannot list .github/workflows: ${why}"
      return 0
    fi
  elif ! files="$(jq -c 'if type == "array" and all(.[]; (.type | type) == "string" and (.path | type) == "string")
      then [.[] | select(.type == "file" and (.path | test("\\.ya?ml$"))) | .path] else error("bad shape") end' \
      <<<"${listing}" 2>/dev/null)" || [[ -z "${files}" ]]; then
    set_wf_unreadable "the .github/workflows listing is malformed"
    return 0
  fi

  if ! list="$(jq -r '.[]' <<<"${files}" 2>/dev/null)"; then
    set_wf_unreadable "could not list the workflow files"
    return 0
  fi
  while IFS= read -r path; do
    [[ -z "${path}" ]] && continue
    get_file "${nwo}" "${path}"
    rc=$?
    if [[ "${rc}" -ne 0 ]]; then
      [[ "${rc}" -eq 1 ]] && WF_WHY="${path} was listed but could not be found"
      set_wf_unreadable "${WF_WHY}"
      return 0
    fi
    # Job- or step-level uses: lines only, so a commented-out one does not count.
    if ! more="$(jq -Rsc --arg p "${path}" --arg repo "${WF_REUSE}" '
        ("^[ \\t]*(-[ \\t]+)?uses:[ \\t]*[\"'"'"']?" + ($repo | gsub("\\."; "\\."))
         + "/\\.github/workflows/(?<wf>[A-Za-z0-9_.-]+)\\.ya?ml@(?<ref>[^\"'"'"'\\s#]+)") as $re
        | [split("\n")[] | capture($re)? | {path: $p, workflow: .wf, ref: .ref}]' <"${WF_TEXT}" 2>/dev/null)" \
      || ! callers="$(jq -cn --argjson a "${callers}" --argjson b "${more}" '$a + $b' 2>/dev/null)"; then
      set_wf_unreadable "could not read the uses: lines of ${path}"
      return 0
    fi
  done <<<"${list}"

  # Classify each caller's ref: floating, other, or an exact tag of the family.
  pinned=()
  if ! list="$(jq -r '.[] | [.workflow, .ref] | @tsv' <<<"${callers}" 2>/dev/null)"; then
    set_wf_unreadable "could not list the workflow callers"
    return 0
  fi
  while IFS=$'\t' read -r wf ref; do
    [[ -z "${wf}" ]] && continue
    found="$(jq -r --arg w "${wf}" '.floatingTags[$w] // ""' <<<"${WF_SPEC}")"
    if [[ -z "${found}" ]]; then
      line=unknown
    elif [[ "${ref}" == "${found}" ]]; then
      line=floating
    else
      wf_re="${wf//./\\.}"
      if [[ "${ref}" =~ ^${wf_re}[/-]v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        if ! pin_state "${wf}" "${ref}"; then
          set_wf_unreadable "${WF_WHY}"
          return 0
        fi
        line="${PIN_RESULT}"
      else
        line=other
      fi
    fi
    pinned+=("${line}")
  done <<<"${list}"
  if ! callers="$(jq -c --args '[., $ARGS.positional] | transpose | map(.[0] + {pin: .[1]})' \
      "${pinned[@]}" <<<"${callers}" 2>/dev/null)" \
    || ! jq -e --argjson n "${#pinned[@]}" 'length == $n and all(.[]; (.pin | type) == "string")' \
      >/dev/null 2>&1 <<<"${callers}"; then
    set_wf_unreadable "could not classify the workflow callers"
    return 0
  fi

  dep='{"state":"missing"}'
  for path in .github/dependabot.yml .github/dependabot.yaml; do
    get_file "${nwo}" "${path}"
    rc=$?
    [[ "${rc}" -eq 1 ]] && continue
    if [[ "${rc}" -eq 2 ]]; then
      set_wf_unreadable "${WF_WHY}"
      return 0
    fi
    if ! command -v yq >/dev/null 2>&1; then
      set_wf_unreadable "yq is not installed, so ${path} was not read"
      return 0
    fi
    # Mirrors check-dependabot-drift.sh in github-workflows.
    if ! out="$(yq -p yaml -o json -I0 '[(.updates // [])[] | {
          "ecosystem": (.["package-ecosystem"] // "?"),
          "directory": (.directory // ((.directories // []) | join(","))),
          "interval": (.schedule.interval // "(missing)"),
          "days": (.cooldown["default-days"] // "(missing)"),
          "ignores": [((.ignore // [])[] | .["dependency-name"])]}]' <"${WF_TEXT}" 2>/dev/null)" \
      || ! dep="$(jq -c --arg p "${path}" 'if type == "array" and all(.[]; type == "object" and (.ecosystem | type) == "string")
          then {state: "read", path: $p, entries: .} else error("bad shape") end' <<<"${out}" 2>/dev/null)"; then
      set_wf_unreadable "${path} could not be parsed"
      return 0
    fi
    break
  done

  facts="$(jq -cn --argjson f "${files}" --argjson c "${callers}" --argjson d "${dep}" \
    '{files: $f, callers: $c, dependabot: $d}' 2>/dev/null)"
  if ! out="$(jq -c --argjson spec "${WF_SPEC}" "${wf_findings}" <<<"${facts:-null}" 2>/dev/null)" \
    || ! WF_JSON="$(jq -cn --argjson fs "${out}" '{state: "read", detail: null, findings: $fs}' 2>/dev/null)" \
    || [[ -z "${WF_JSON}" ]]; then
    set_wf_unreadable "could not judge the workflow files"
  fi
  return 0
}

survey_repo() {
  local nwo="$1" branch="$2" head pulls pr pr_head run source ann count url runs_ok=1
  if ! head="$(api "repos/${nwo}/commits/${branch}" --jq '.sha')" \
    || [[ ! "${head}" =~ ^[0-9a-f]{40}$ ]]; then
    set_ci unreadable "cannot read the head of ${branch}"
    emit_err "${nwo}" unreadable "cannot read the head of ${branch}" "no sha returned"
    return 0
  fi

  local runs_err=""
  run="$(run_on_commit "${nwo}" "${head}")" || { runs_ok=0; runs_err="$(last_err "no detail")"; }
  # Next, before another run_on_commit or api call: RUNS_BODY and ERRF are this head's.
  probe_branch_ci "${nwo}" "${head}" "${runs_ok}"
  if [[ "${runs_ok}" == "0" ]]; then
    emit "${nwo}" unreadable "cannot read check runs on ${branch} head ${head:0:7}: ${runs_err}"
    return 0
  fi
  source="${branch} head ${head:0:7}"

  if [[ -z "${run}" ]]; then
    if ! pulls="$(api "repos/${nwo}/commits/${head}/pulls")" \
      || ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"${pulls}"; then
      emit_err "${nwo}" unreadable "cannot read the pull request for ${branch} head ${head:0:7}" "non-array body"
      return 0
    fi
    # Only the PR whose merge produced this commit vetted it.
    pr="$(jq -c --arg sha "${head}" '[.[] | select(.merge_commit_sha == $sha and .merged_at != null)] | first // empty' <<<"${pulls}" 2>/dev/null)"
    if [[ -z "${pr}" ]]; then
      emit "${nwo}" no-pr "${branch} head ${head:0:7} has no standards-check run and was not produced by a merged pull request" "${source}"
      return 0
    fi
    pr_head="$(jq -r '.head.sha // empty' <<<"${pr}")"
    source="#$(jq -r '.number' <<<"${pr}"), merged as ${branch} head ${head:0:7}"
    if [[ ! "${pr_head}" =~ ^[0-9a-f]{40}$ ]]; then
      emit "${nwo}" unreadable "pull request for ${head:0:7} has no readable head commit" "${source}"
      return 0
    fi
    if ! run="$(run_on_commit "${nwo}" "${pr_head}")"; then
      emit_err "${nwo}" unreadable "cannot read check runs on PR head ${pr_head:0:7}" "no detail" "${source}"
      return 0
    fi
    if [[ -z "${run}" ]]; then
      emit "${nwo}" no-run "no standards-check run on ${branch} head ${head:0:7} or on the head of the PR that produced it" "${source}"
      return 0
    fi
  fi

  url="$(jq -r '.html_url // ""' <<<"${run}")"
  local status run_id run_at
  run_at="$(jq -r '.completed_at // .started_at // ""' <<<"${run}")"
  status="$(jq -r '.status' <<<"${run}")"
  run_id="$(jq -r '.id' <<<"${run}")"
  if [[ "${status}" != "completed" ]]; then
    emit "${nwo}" in-progress "latest run has not completed, so its annotations are partial" "${source}" "${url}"
    return 0
  fi

  count="$(jq -r '.output.annotations_count // empty' <<<"${run}")"
  if [[ ! "${count}" =~ ^[0-9]+$ ]]; then
    emit "${nwo}" unreadable "run reports no annotation count" "${source}" "${url}"
    return 0
  fi
  if ! ann="$(api --paginate --slurp "repos/${nwo}/check-runs/${run_id}/annotations?per_page=100")"; then
    emit_err "${nwo}" unreadable "cannot read annotations" "no detail" "${source}" "${url}"
    return 0
  fi
  # Fewer annotations than the run reports means some were withheld.
  ann="$(jq -c --argjson want "${count}" '
    (add // []) as $all
    | if all($all[]; (.annotation_level | type == "string") and (.message | type == "string"))
         and ($all | length) >= $want
      then [$all[] | select(.annotation_level == "warning" or .annotation_level == "notice")
            | {level: .annotation_level, path: (.path // ""),
               line: (.start_line // null), message: .message}]
      else "short" end' <<<"${ann}" 2>/dev/null)"
  if [[ -z "${ann}" ]] || ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"${ann}"; then
    emit "${nwo}" unreadable "annotations are incomplete or malformed (run reports ${count})" "${source}" "${url}"
    return 0
  fi
  emit "${nwo}" ok "" "${source}" "${url}" "${ann}" "${run_at}"
}

# The installation list is exactly the set of repos this token can read.
if ! repos="$(api --paginate --slurp "installation/repositories?per_page=100")" \
  || ! repo_list="$(jq -r '
      if type == "array" and all(.[]; (.repositories | type == "array"))
         and ([.[].repositories[]] | length) >= (.[0].total_count // 0)
      then [.[].repositories[]] | sort_by(.full_name)[]
           | [.full_name, (.archived | tostring), (.fork | tostring),
              (.private | tostring), (.default_branch // "")] | @tsv
      else error("bad shape") end' <<<"${repos}" 2>/dev/null)"; then
  emit_err "" unlisted "cannot list the repositories this token can read" "unexpected response shape"
  exit 0
fi
if [[ -z "${repo_list}" ]]; then
  emit "" unlisted "the token can read no repositories, so nothing was checked"
  exit 0
fi

# The branch is last: tab is whitespace to read, so an empty field in the
# middle would shift the ones after it.
while IFS=$'\t' read -r nwo archived fork private branch; do
  [[ -z "${nwo}" ]] && continue
  PROT_JSON=""
  CQ_JSON=""
  ALERTS_JSON=""
  SF_JSON=""
  CI_JSON=""
  WF_JSON=""
  if [[ "${archived}" == "true" ]]; then
    emit "${nwo}" archived "archived; not surveyed"
  elif [[ -z "${branch}" ]]; then
    set_prot unreadable "no default branch reported"
    # Default setup, alerts and security updates are per repo, so all are read.
    probe_codeql "${nwo}" "${fork}" "${private}"
    probe_alerts "${nwo}" "${fork}"
    probe_secfix "${nwo}" "${fork}"
    probe_workflows "${nwo}"
    emit "${nwo}" unreadable "no default branch reported"
  else
    probe_protection "${nwo}" "${branch}" "${fork}" "${private}"
    probe_codeql "${nwo}" "${fork}" "${private}"
    probe_alerts "${nwo}" "${fork}"
    probe_secfix "${nwo}" "${fork}"
    probe_workflows "${nwo}"
    survey_repo "${nwo}" "${branch}"
  fi
done <<<"${repo_list}"
