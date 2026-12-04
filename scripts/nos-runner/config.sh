#!/bin/bash
# Sourced by supervisor.sh: defaults; each value can be overridden from the environment.

_nos_conf_dir="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

: "${NOS_ORG:=nightowlstudiollc}"
: "${NOS_SLOTS:=2}"
: "${NOS_CPUS:=4}"
: "${NOS_MEMORY:=4g}"
: "${NOS_MIN_FREE_GB:=20}"
: "${NOS_LABEL:=mimolette}"
: "${NOS_APP_ID:=5703224}"
: "${NOS_INSTALLATION_ID:=180668548}"
: "${NOS_INTERVAL:=30}"
: "${NOS_CONTAINER_TIMEOUT:=60}"

# Seconds of failure before the one page per incident (rules v2, A2). A failed updater reload pages with the L-START text (A8).
: "${NOS_PAGE_AFTER_S:=3600}"

# Seconds to wait for the updater job to go after bootout, when the supervisor reloads it (A8).
: "${NOS_RELOAD_WAIT_S:=60}"

# Seconds a runner may wait idle for a job before its slot is restarted; 0 disables. A JIT runner idle too long goes stale (dev-env#297).
: "${NOS_IDLE_MAX_S:=3600}"

# Worst-case seconds from SIGTERM to exit. Task 5 sets the plist ExitTimeOut above this.
: "${NOS_SHUTDOWN_MAX_S:=1030}"

# 1030 s = rest of the pass in progress 470 (2 idle stops x 150 + NOS_RUNNER 110 + 2 DELETEs 60) + shutdown 560.

# Shutdown: token 30 + NOS_RUNNER GET/PATCH/POST 90 + ntfy 20 + ls 60 + 2 slots x (GET 30 + stop 60 + ls 60 + DELETE 30).

# curl calls cap at 30 s (ntfy 20 s) and container calls at 60 s. A normal shutdown takes a few seconds.
: "${NOS_STATE_DIR:=${HOME}/.local/state/nos-runner}"

# Gateway check and ordered rebuild (incident 2026-12-02). NOS_GW: the Linux VMs' gateway; empty turns both off.

# NOS_PEER_GW: the macOS runner's gateway on this host; empty means there is no macOS runner to wait for.
: "${NOS_GW=192.168.64.1}"
: "${NOS_PEER_GW=192.168.65.1}"
# Shared with the macOS supervisor (SWM_NET_DIR): this job's rebuild request and the macOS runner's answer.
: "${NOS_NET_DIR:=${HOME}/.local/state/runner-net}"
# A rebuild follows NOS_GW_MISS_PASSES fault passes within NOS_GW_MISS_WINDOW_S: a missing gateway on either side.

# Not "in a row": a VM start between passes can move the shared bridge from one side to the other (drill 2026-12-03).
: "${NOS_GW_MISS_PASSES:=3}"
# The supervisor widens the window to at least 2 x NOS_GW_MISS_PASSES x NOS_INTERVAL.
: "${NOS_GW_MISS_WINDOW_S:=900}"
# Then at most NOS_GW_REPAIR_MAX rebuilds per NOS_GW_REPAIR_WINDOW_S.
: "${NOS_GW_REPAIR_MAX:=2}"
: "${NOS_GW_REPAIR_WINDOW_S:=86400}"
# Longest wait for the macOS runner to let go (over its 6-hour job limit); longest wait for the gateway after the restart.
: "${NOS_GW_DRAIN_MAX_S:=25200}"
: "${NOS_GW_UP_S:=600}"
# A macOS supervisor with no answer this long after the drain began: its runner VM is stopped (once per rebuild).
: "${NOS_PEER_ANSWER_S:=120}"
# A drain that still waits this long after it began sends one L-STUCK page (a normal drain ends in about 3 minutes).
: "${NOS_GW_DRAIN_PAGE_S:=600}"
# Holder VM: one small permanent Linux VM, so the Linux network never has zero VMs. Not a runner: no token, no JIT.

# Any value but 1 turns it off; the supervisor then stops a holder it finds. It runs the runner image with sleep.
: "${NOS_HOLDER:=1}"
: "${NOS_HOLDER_CPUS:=1}"
: "${NOS_HOLDER_MEMORY:=1g}"
# Failed holder tries in a row before one L-HOLDER page; until then the runner VMs wait, after it they start anyway.
: "${NOS_HOLDER_START_TRIES:=3}"
# After a failed move of the holder to a new image, the next try waits this long (the updater checks every 600 s).
: "${NOS_HOLDER_SWAP_RETRY_S:=600}"
# Canary: every NOS_CANARY_EVERY_S the holder checks its gateway, DNS and GitHub from inside; 0 turns it off.

# NOS_CANARY_FAIL_PASSES failed checks in a row, each while the host reached GitHub, move jobs to GitHub-hosted runners.
: "${NOS_CANARY_EVERY_S:=60}"
: "${NOS_CANARY_TIMEOUT_S:=20}"
: "${NOS_CANARY_FAIL_PASSES:=3}"
: "${NOS_PF_OK_FILE:=/var/run/nos-runner-pf.ok}"
: "${NOS_DISK_PATH:=${HOME}}"
: "${NTFY_BASE:=https://ntfy.sh}"

: "${SHA256SUM_BIN:=sha256sum}"
: "${SHASUM_BIN:=shasum}"

# _nos_sha256 [FILE]: GNU sha256sum when present, else macOS shasum -a 256. Both print "<hex>  <name>".
_nos_sha256() {
  if command -v "${SHA256SUM_BIN}" >/dev/null 2>&1; then "${SHA256SUM_BIN}" "$@"; else "${SHASUM_BIN}" -a 256 "$@"; fi
}

# _nos_image_hash DIR: first 12 hex of a SHA-256 over "<digest>  <relative name>" for each file, in C sort order.
_nos_image_hash() {
  local files f d list=""
  files="$(cd "$1" && find . -type f)" || return 1
  files="$(LC_ALL=C sort <<<"${files}")" || return 1
  [[ -n "${files}" ]] || return 1
  while IFS= read -r f; do
    d="$(_nos_sha256 "$1/${f}")" || return 1
    list="${list}${d%% *}  ${f}"$'\n'
  done <<<"${files}"
  d="$(printf '%s' "${list}" | _nos_sha256)" || return 1
  d="${d:0:12}"
  [[ "${d}" =~ ^[0-9a-f]{12}$ ]] || return 1
  printf '%s' "${d}"
}

# Tag = runner version + hash of image/, so any image change builds a new tag. Without image/ (libexec), read image.tag.
if [[ -z "${NOS_IMAGE:-}" ]]; then
  _nos_rv="$(sed -n 's/^ARG RUNNER_VERSION=//p' "${_nos_conf_dir}/image/Containerfile" 2>/dev/null)"
  if [[ -n "${_nos_rv}" ]] && _nos_h="$(_nos_image_hash "${_nos_conf_dir}/image")"; then NOS_IMAGE="nos-runner:${_nos_rv}-${_nos_h}"; fi
fi
if [[ -z "${NOS_IMAGE:-}" && ! -d "${_nos_conf_dir}/image" && -f "${_nos_conf_dir}/image.tag" ]]; then
  _nos_t="$(sed -n 1p "${_nos_conf_dir}/image.tag")"
  if [[ "${_nos_t}" =~ ^nos-runner:[0-9.]+-[0-9a-f]{12}$ ]]; then NOS_IMAGE="${_nos_t}"; fi
fi
: "${NOS_IMAGE:=}"
