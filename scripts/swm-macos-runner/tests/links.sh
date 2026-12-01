#!/usr/bin/env bash
# Sourced by the tests: link_ok URL is true when URL names a file in this repo and a heading anchor in it (A6).

LINKS_ROOT="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
LINKS_PREFIX=https://github.com/smartwatermelon/dev-env/blob/main/

# anchors_of FILE: GitHub heading anchors, one per line: lower-case, punctuation dropped, spaces to hyphens. Skips code fences.
anchors_of() {
  awk '/^```/ { fence = !fence; next } !fence && /^#{1,6} / { print }' "$1" |
    sed -E 's/^#+[[:space:]]+//' | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9 _-]//g; s/ /-/g'
}

# link_ok URL: 0 when the file exists under LINKS_ROOT and the anchor is one of its headings.
link_ok() {
  local url="$1" path anchor
  [[ "${url}" == "${LINKS_PREFIX}"*"#"* ]] || return 1
  path="${url#"${LINKS_PREFIX}"}"
  anchor="${path#*#}"
  path="${path%%#*}"
  [[ -f "${LINKS_ROOT}/${path}" && -n "${anchor}" ]] || return 1
  anchors_of "${LINKS_ROOT}/${path}" | grep -qxF -- "${anchor}"
}
