#!/usr/bin/env bash
# Usage: exceptions.sh [file]. Prints the workflow exception list as JSON.
# Any bad row exits 1, naming each bad line.
set -uo pipefail
unset CDPATH

HERE="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Default: $DIGEST_WORKFLOW_EXCEPTIONS, else the tracked list here.
file="${1:-${DIGEST_WORKFLOW_EXCEPTIONS:-${HERE}/workflow-exceptions.tsv}}"

if [[ ! -r "${file}" ]]; then
  echo "exceptions.sh: cannot read ${file}" >&2
  exit 1
fi

# Never a partial load: it would misjudge repos.
errors=0
bad() {
  echo "exceptions.sh: ${file##*/} line $1: $2" >&2
  errors=$((errors + 1))
}

# Scopes: all, dependabot-schedule, canary-pin:<caller path>. standards.sh
# names the same scopes in each finding it can waive.
scope_re='^(all|dependabot-schedule|canary-pin:\.github/workflows/[A-Za-z0-9_.-]+\.ya?ml)$'
repo_re='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'
date_re='^[0-9]{4}-[0-9]{2}-[0-9]{2}$'

declare -A seen=()
declare -A has_all=()
declare -A has_part=()
rows=()
n=0
while IFS= read -r line || [[ -n "${line}" ]]; do
  n=$((n + 1))
  [[ "${line}" =~ ^[[:space:]]*(#|$) ]] && continue
  IFS=$'\t' read -r -a f <<<"${line}"
  # read -a collapses empty fields, so count the tabs too.
  tabs="${line//[!$'\t']/}"
  if [[ "${#tabs}" -ne 3 || "${#f[@]}" -ne 4 ]]; then
    bad "${n}" "want 4 tab-separated fields (repo, scope, reason, date), found ${#f[@]}"
    continue
  fi
  repo="${f[0]}" scope="${f[1]}" reason="${f[2]}" date="${f[3]}"
  [[ "${repo}" =~ ${repo_re} ]] || { bad "${n}" "repo '${repo}' is not owner/name"; continue; }
  [[ "${scope}" =~ ${scope_re} ]] || { bad "${n}" "unknown scope '${scope}'"; continue; }
  [[ -n "${reason//[[:space:]]/}" ]] || { bad "${n}" "no reason given"; continue; }
  [[ "${date}" =~ ${date_re} ]] || { bad "${n}" "date '${date}' is not YYYY-MM-DD"; continue; }
  key="${repo,,}"
  if [[ -n "${seen[${key}|${scope}]-}" ]]; then
    bad "${n}" "${repo} ${scope} repeats line ${seen[${key}|${scope}]}"
    continue
  fi
  seen["${key}|${scope}"]="${n}"
  if [[ "${scope}" == "all" ]]; then has_all["${key}"]="${n}"; else has_part["${key}"]="${n}"; fi
  row="$(jq -cn --arg r "${repo}" --arg s "${scope}" --arg why "${reason}" --arg d "${date}" --argjson l "${n}" \
    '{repo: $r, scope: $s, reason: $why, date: $d, line: $l}' 2>/dev/null)"
  [[ -n "${row}" ]] || { bad "${n}" "could not encode the row"; continue; }
  rows+=("${row}")
done <"${file}"

# "all" already waives everything; a partial row beside it would never be read.
for key in "${!has_all[@]}"; do
  if [[ -n "${has_part[${key}]-}" ]]; then
    bad "${has_part[${key}]}" "${key} also has scope all on line ${has_all[${key}]}; drop one"
  fi
done

if [[ "${errors}" -gt 0 ]]; then
  echo "exceptions.sh: ${errors} bad line(s); the exception list was not loaded" >&2
  exit 1
fi
if [[ "${#rows[@]}" -eq 0 ]]; then
  echo '[]'
else
  printf '%s\n' "${rows[@]}" | jq -cs '.'
fi
