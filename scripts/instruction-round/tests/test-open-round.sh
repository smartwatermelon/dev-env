#!/usr/bin/env bash
# open-round.sh opens one round issue, or comments on the open one. Stub gh emulates body-search tokenization; issues are files.
set -uo pipefail
unset CDPATH
unset BASH_ENV GH_TOKEN GH_HOST GITHUB_TOKEN
# An exported gh function shadows the stub; Claude Code sessions export one.
unset -f gh

HERE="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${HERE}/../open-round.sh"
WORK="${TMPDIR:-/tmp}/ir-test-$$"
BIN="${WORK}/bin"
mkdir -p "${BIN}"
trap 'rm -rf "${WORK}"' EXIT

fail=0
_pass() { echo "  PASS: $1"; }
_fail() { echo "  FAIL: $1" >&2; fail=1; }

cat >"${BIN}/gh" <<'STUB'
#!/usr/bin/env bash
[[ "${STUB_FAIL-}" == "$1 $2" ]] && { echo "boom" >&2; exit 1; }
case "$1 $2" in
  "issue list")
    term=""; prev=""
    for a in "$@"; do [[ "${prev}" == "--search" ]] && term="${a}"; prev="${a}"; done
    if [[ "${term}" == *"<!--"* || "${term}" == *":v1"* ]]; then exit 0; fi
    for f in "${STUB_STATE}"/*; do
      [[ -f "${f}" ]] || continue
      if [[ -n "${term}" ]] && ! grep -q 'instruction-round' "${f}"; then continue; fi
      basename "${f}"
    done ;;
  "issue view") cat "${STUB_STATE}/$3" ;;
  "issue create") echo "CREATE $*" >>"${STUB_LOG}"; echo "https://github.com/o/r/issues/99" ;;
  "issue comment") echo "COMMENT $3" >>"${STUB_LOG}" ;;
  *) echo "unexpected gh $*" >>"${STUB_LOG}"; exit 1 ;;
esac
STUB
chmod +x "${BIN}/gh"

new_case() { # $1 = case name; sets a fresh state dir and call log
  export STUB_STATE="${WORK}/$1/state" STUB_LOG="${WORK}/$1/log"
  mkdir -p "${STUB_STATE}"
  : >"${STUB_LOG}"
}
run() { PATH="${BIN}:${PATH}" ROUND_MONTH=2026-12 bash "${SCRIPT}" o/r 2>"${WORK}/err"; }

echo "no open round: creates one"
new_case a
out="$(run)"
rc=$?
if [[ "${rc}" -eq 0 ]] && grep -q '^CREATE' "${STUB_LOG}" \
  && grep -q 'Instruction round 2026-12' "${STUB_LOG}" && [[ "${out}" == created* ]]; then
  _pass "created"
else
  _fail "expected one create (rc=${rc}, out=${out})"
fi

echo "open round: comments, creates none"
new_case b
printf '<!-- instruction-round:v1 -->\nbody\n' >"${STUB_STATE}/12"
run >/dev/null
rc=$?
if [[ "${rc}" -eq 0 ]] && grep -q '^COMMENT 12' "${STUB_LOG}" && ! grep -q '^CREATE' "${STUB_LOG}"; then
  _pass "commented only"
else
  _fail "expected comment on 12 and no create (rc=${rc})"
fi

echo "look-alike text in an unrelated issue: not the round"
new_case c
printf 'Mentions instruction-round and nothing else\n' >"${STUB_STATE}/5"
printf 'unrelated\n' >"${STUB_STATE}/6"
run >/dev/null
rc=$?
if [[ "${rc}" -eq 0 ]] && grep -q '^CREATE' "${STUB_LOG}" && ! grep -q '^COMMENT' "${STUB_LOG}"; then
  _pass "created despite look-alike"
else
  _fail "look-alike treated as round (rc=${rc})"
fi

echo "gh failure: non-zero with a clear message"
for step in "issue list" "issue create"; do
  new_case "d-${step// /-}"
  STUB_FAIL="${step}" run >/dev/null
  rc=$?
  if [[ "${rc}" -ne 0 ]] && grep -q 'open-round.sh:' "${WORK}/err" && ! grep -q '^CREATE' "${STUB_LOG}"; then
    _pass "${step} failure exits ${rc}"
  else
    _fail "${step} failure not reported (rc=${rc})"
  fi
done
new_case e
printf '<!-- instruction-round:v1 -->\n' >"${STUB_STATE}/12"
STUB_FAIL="issue comment" run >/dev/null
rc=$?
if [[ "${rc}" -ne 0 ]] && grep -q 'failed to comment' "${WORK}/err"; then
  _pass "comment failure exits ${rc}"
else
  _fail "comment failure not reported (rc=${rc})"
fi

exit "${fail}"
