#!/usr/bin/env bash
# Open this month's instruction round issue, or comment on the open one. Usage: open-round.sh <owner/repo>; needs GH_TOKEN.
set -uo pipefail
unset CDPATH

repo="${1-}"
if [[ -z "${repo}" ]]; then
  echo "open-round.sh: usage: open-round.sh <owner/repo>" >&2
  exit 2
fi

here="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
template="${here}/round-template.md"
marker='<!-- instruction-round:v1 -->'
month="${ROUND_MONTH:-$(date -u +%Y-%m)}"
title="Instruction round ${month}"

if [[ ! -f "${template}" ]] || ! grep -qF "${marker}" "${template}"; then
  echo "open-round.sh: template ${template} is missing or lacks the ${marker} marker;" \
    "the next run could not find the issue and would open a duplicate" >&2
  exit 1
fi

# Search a bare token, then verify the marker: body search tokenizes the marker away. A failed query must fail the run, not mean no round.
searched="$(gh issue list --repo "${repo}" --state open --limit 100 \
  --search 'instruction-round in:body' --json number --jq '.[].number' 2>/dev/null)"
rc=$?
if [[ "${rc}" -ne 0 ]]; then
  echo "open-round.sh: could not search issues in ${repo} (exit ${rc});" \
    "refusing to continue, since a new issue could duplicate an open round" >&2
  exit 1
fi
listed="$(gh issue list --repo "${repo}" --state open --limit 50 \
  --json number --jq '.[].number' 2>/dev/null)"
rc=$?
if [[ "${rc}" -ne 0 ]]; then
  echo "open-round.sh: could not list issues in ${repo} (exit ${rc});" \
    "refusing to continue, since a new issue could duplicate an open round" >&2
  exit 1
fi

existing=""
while read -r number; do
  [[ -z "${number}" ]] && continue
  body_text="$(gh issue view "${number}" --repo "${repo}" --json body --jq '.body' 2>/dev/null)"
  rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    echo "open-round.sh: could not read ${repo}#${number} (exit ${rc})" >&2
    exit 1
  fi
  if grep -qF "${marker}" <<<"${body_text}"; then
    existing="${number}"
    break
  fi
done < <(printf '%s\n%s\n' "${searched}" "${listed}" | sort -un)

tmp="$(mktemp)"
trap 'rm -f "${tmp}"' EXIT

if [[ -n "${existing}" ]]; then
  {
    echo "A new instruction round was due (${month}), but this round is still open."
    echo "No new issue was opened. Finish this round and close it, or start the next by hand."
    [[ -n "${RUN_URL-}" ]] && echo "Run: ${RUN_URL}"
  } >"${tmp}"
  if gh issue comment "${existing}" --repo "${repo}" --body-file "${tmp}" >/dev/null 2>&1; then
    echo "commented on ${repo}#${existing}"
    exit 0
  fi
  echo "open-round.sh: failed to comment on ${repo}#${existing}" >&2
  exit 1
fi

sed "s/{{MONTH}}/${month}/g" "${template}" >"${tmp}"
if ! gh issue create --repo "${repo}" --title "${title}" --body-file "${tmp}" >"${tmp}.out" 2>/dev/null \
  || [[ ! -s "${tmp}.out" ]]; then
  rm -f "${tmp}.out"
  echo "open-round.sh: failed to create the round issue in ${repo}" >&2
  exit 1
fi
echo "created $(cat "${tmp}.out")"
rm -f "${tmp}.out"
