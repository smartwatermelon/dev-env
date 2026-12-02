#!/usr/bin/env bash
# Run every test-*.sh in this directory; exit non-zero if any fails.
set -uo pipefail
unset CDPATH
# EUID-GUARD-BEGIN
# As root collect.sh sets HARDEN=1 and ignores the BIN stubs, so the real tools would run. Refuse before anything else.
if [ "${EUID}" = "0" ]; then
  echo "refusing to run the mac-audit tests as root (EUID 0): the stubs are ignored and real tools would run" >&2
  exit 1
fi
# EUID-GUARD-END
dir="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fail=0
for t in "${dir}"/test-*.sh; do
  echo "== ${t##*/}"
  if ! /bin/bash "${t}"; then fail=1; fi
done
exit "${fail}"
