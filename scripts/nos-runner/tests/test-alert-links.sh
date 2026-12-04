#!/usr/bin/env bash
# A6: every runbook link the supervisor and updater send as an ntfy Click header names a file in this repo and a heading in it.
set -uo pipefail
unset CDPATH

HERE="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(CDPATH='' cd "${HERE}/../../.." && pwd)"
BASE="https://github.com/smartwatermelon/dev-env/blob/main/"
fail=0
_pass() { echo "  PASS: $1"; }
_fail() { echo "  FAIL: $1" >&2; fail=1; }

# anchors FILE: one GitHub anchor per Markdown heading outside code fences (lower case, punctuation dropped, spaces to hyphens).
anchors() {
  awk '/^```/ { f = !f; next } !f && /^#{1,6} / { sub(/^#+ /, ""); print }' "$1" |
    tr '[:upper:]' '[:lower:]' | sed -e 's/[^a-z0-9 _-]//g' -e 's/ /-/g'
}

echo "-- anchor rule"
rule="$(printf '## 10. The container service does not answer\n## 2. Store the supervisor key in the Keychain\n' >"${TMPDIR:-/tmp}/links-$$.md" &&
  anchors "${TMPDIR:-/tmp}/links-$$.md")"
/bin/rm -f "${TMPDIR:-/tmp}/links-$$.md"
want="$(printf '10-the-container-service-does-not-answer\n2-store-the-supervisor-key-in-the-keychain')"
if [[ "${rule}" == "${want}" ]]; then _pass "anchor rule matches the spec's anchors"; else _fail "anchor rule (got '${rule}')"; fi

echo "-- links"
links="$(grep -ohE "${BASE}[A-Za-z0-9_./-]+#[a-z0-9_-]+" "${HERE}/../supervisor.sh" "${HERE}/../update.sh" | sort -u)"
n="$(printf '%s\n' "${links}" | grep -c . || true)"
# 12 supervisor pages share 7 links (L-GATEWAY, L-CANARY, L-HOLDER, L-FOREIGN and L-STUCK open section 13).

# The updater's link to section 5 is also L-IMAGE's: 7 in all.
if [[ "${n}" -eq 7 ]]; then _pass "7 distinct links found"; else _fail "links found: ${n}, want 7"; fi
while IFS= read -r url; do
  [[ -n "${url}" ]] || continue
  rest="${url#"${BASE}"}"
  file="${rest%%#*}"
  anchor="${rest#*#}"
  if [[ ! -f "${REPO}/${file}" ]]; then
    _fail "${url}: no file ${file}"
    continue
  fi
  if grep -qxF -- "${anchor}" <<<"$(anchors "${REPO}/${file}")"; then _pass "${file}#${anchor}"; else _fail "${url}: no heading for #${anchor}"; fi
done <<<"${links}"

echo "-- a missing heading fails"
if grep -qxF -- "99-no-such-section" <<<"$(anchors "${REPO}/docs/runbooks/nos-runner.md")"; then
  _fail "known-bad anchor was found"
else
  _pass "known-bad anchor is not found"
fi

exit "${fail}"
