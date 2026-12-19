#!/usr/bin/env bash
# Read collect.sh output (newline-delimited JSON, one PR per line) on stdin and
# sort each PR into the bucket that names what a human must do about it.
#
# Usage: classify.sh < prs.ndjson > classified.ndjson
#
# The bucket mirrors the gate the user's merges actually pass through —
# ~/.claude/hooks/pre-merge-review.sh — NOT GitHub branch protection. The two
# differ, and the difference is the whole point: measured 2026-09-11, all four
# of the fleet's long-stalled PRs are MERGEABLE with every REQUIRED check green,
# so a bucket built on `isRequired` alone would have told the user to merge PRs
# whose builds genuinely fail. The hook is stricter, and it is what will run.
#
# Hook gates this reproduces (read from the hook, 2026-09-11):
#   - NEUTRAL on a REQUIRED check blocks, except the Netlify and Seer
#     prefixes below. Other NEUTRAL is advisory (claude-config#726).
#   - CHANGES_REQUESTED review decision blocks.          [hook lines 587-628]
#
# One hook gate is deliberately NOT predicted: the AI pre-merge analysis can
# return BLOCK_MERGE on content grounds. No static classifier can anticipate
# that, so "ready-to-merge" here means "passes the mechanical gates", never
# "will merge". The renderer must say so rather than let the bucket imply it.
#
# Buckets, in the order a human should act on them:
#
#   ready-to-merge   Mechanical gates pass. The AI review still has a vote.
#   update-branch    Mergeable but BEHIND its base; needs a rebase first.
#   conflicted       DIRTY: a real conflict only Dependabot can resolve.
#   needs-work       A REQUIRED check failed: genuinely needs code changes.
#   hook-blocked     GitHub would merge this, but pre-merge-review.sh will
#                    refuse it (a blocking NEUTRAL, or requested changes).
#   advisory-red     GitHub would merge and the hook allows it, but non-required
#                    checks are failing. Merging is possible and probably wrong.
#   waiting-on-ci    Required checks still queued or running.
#   held             A human labelled it to stay put, or it is a draft.
#
# notMerged (dev-env#228): open DIGEST_STALE_HOURS or more, or gate-labeled.
#
# base-unverified: main passed the check, but over DIGEST_BASE_FRESH_HOURS (6) before the PR failed (dev-env#331).

# Not run on main (absent, SKIPPED, NEUTRAL, PENDING, in flight): the PR owns it. PR-only checks cannot be re-run on main.
#
# release-freeze: paused on purpose (dev-env#170). Replaces only not-attempted.
# freeze-unknown: marker unreadable, so not shown as paused.
set -uo pipefail
unset CDPATH

# Labels meaning "a human deliberately parked this". These win over any
# computed bucket, so the digest never nags about a PR someone chose to hold.
hold_labels='["hold","on-hold","do-not-merge","blocked","wip"]'

# Check-name prefixes whose NEUTRAL the hook does not treat as blocking. Kept
# byte-identical to the hook's own list; if the hook's list changes, this must.
neutral_ok='["Pages changed","Header rules","Redirect rules","Seer"]'

# dev-env#228: a Dependabot PR open this long is an auto-merge failure.
stale_hours="${DIGEST_STALE_HOURS:-6}"
if [[ ! "${stale_hours}" =~ ^[0-9]+$ ]]; then
  echo "classify.sh: DIGEST_STALE_HOURS must be a whole number, got '${stale_hours}'" >&2
  exit 2
fi

fresh_hours="${DIGEST_BASE_FRESH_HOURS:-6}"
if [[ ! "${fresh_hours}" =~ ^[0-9]+$ ]]; then
  echo "classify.sh: DIGEST_BASE_FRESH_HOURS must be a whole number, got '${fresh_hours}'" >&2
  exit 2
fi

# Buffer the input so the record count can be compared before and after. jq
# drops any record whose expression raises, and does so without a non-zero exit
# or a message — so "classified 3 of 4 PRs" would otherwise look like success.
# The whole value of this digest is that nothing goes unseen; losing a PR
# silently is the one failure it must not have.
input="$(cat)"

# grep -c exits 1 when it matches nothing and 2 when it cannot read: an empty
# queue is a legitimate state, an unreadable one is not, so the two must not be
# collapsed. A here-string always supplies a trailing newline, so empty input
# still presents one (blank) line to grep.
in_count="$(grep -c . <<<"${input}")"
in_rc=$?
if [[ "${in_rc}" -gt 1 ]]; then
  echo "classify.sh: could not read the input stream (grep exit ${in_rc})" >&2
  exit 1
fi
[[ -z "${in_count}" ]] && in_count=0

# Nothing in, nothing out — and specifically not the single newline that
# printf would otherwise emit, which downstream counts would read as one PR.
if [[ "${in_count}" -eq 0 ]]; then
  exit 0
fi

output="$(jq -c --argjson hold "${hold_labels}" --argjson neutral_ok "${neutral_ok}" \
  --argjson stale_hours "${stale_hours}" --argjson fresh_hours "${fresh_hours}" '
  # A check counts as failed only on a conclusive negative. SKIPPED and NEUTRAL
  # are deliberately absent: SKIPPED means the job chose not to run, and NEUTRAL
  # is handled separately because the hook treats it as blocking rather than as
  # a failure (CodeQL returns NEUTRAL for "could not compare", not "found a
  # problem" — verified on twistedmelonman/personify#75).
  def failed: .conclusion as $c
    | ($c == "FAILURE" or $c == "TIMED_OUT" or $c == "CANCELLED"
       or $c == "STARTUP_FAILURE" or $c == "ERROR");

  # Still running. StatusContexts (Netlify previews) report an in-flight run as
  # state PENDING or EXPECTED with no separate status field, so those must be
  # caught here or an in-flight deploy would silently read as passed.
  def pending: (.status != "COMPLETED")
    or (.conclusion == null)
    or (.conclusion == "PENDING") or (.conclusion == "EXPECTED");

  # Does this NEUTRAL check block the hook? Only a required one does.
  def neutral_blocks: (.conclusion == "NEUTRAL")
    and (.required == true)
    and (.name as $n | any($neutral_ok[]; . as $p | $n | startswith($p)) | not);

  . as $pr
  # A check with no name is one the token could not read, not one that passed.
  # GitHub serves statusCheckRollup with HTTP 200 and the right totalCount,
  # then nulls every CheckRun a fine-grained token lacks Checks: read for —
  # which cannot be granted to one at all
  # (github.com/orgs/community/discussions/129512). Counting those as absent
  # turns seven red builds into "nothing failing" and puts the PR in
  # ready-to-merge. collect.sh refuses such a response outright; this is the
  # second line of defence, in the component that decides what is safe.
  | ([.checks[] | select((.name // null) == null)]) as $unreadable
  | ([.checks[] | select(.required)]) as $req
  | ([$req[] | select(failed)]) as $req_failed
  | ([$req[] | select(pending)]) as $req_pending
  | ([.checks[] | select(.required | not) | select(failed)]) as $advisory_failed
  | ([.checks[] | select(neutral_blocks)]) as $neutral_blocking
  | ([.labels[] | select(. as $l | $hold | index($l))]) as $held_by
  | (.reviewDecision == "CHANGES_REQUESTED") as $changes_requested

  | .ageDays = (((now - (.createdAt | fromdateiso8601)) / 86400) | floor)
  | .ageHours = (((now - (.createdAt | fromdateiso8601)) / 3600) | floor)
  | .staleDays = (((now - (.updatedAt | fromdateiso8601)) / 86400) | floor)
  | .requiredCount = ($req | length)
  # Deduplicate: a matrix job reports one check per leg under a single name
  # ("Code standards & build (24)" appears twice on amelia-boone), and listing
  # the same name repeatedly makes a two-failure PR look like a seven-failure
  # one.
  | .blockingFailures = ([$req_failed[].name] | unique)
  | .advisoryFailures = ([$advisory_failed[].name] | unique)

  # Split failures into those the PR inherited from an already-red default
  # branch and those it owns. baseRed == null means the base state could not be
  # read; in that case claim nothing rather than blame every failure on the PR.
  | (($req_failed + $advisory_failed) | map(.name) | unique) as $all_failed
  | .baseRed as $base_red
  | .baseRedKnown = ($base_red != null)
  | .inheritedFailures = (
      if $base_red == null then []
      else [$all_failed[] | select($base_red | index(.))] end)
  # Unverified: only a stale SUCCESS on main. Not run there: own. No baseChecks (old record): own.
  | (.baseChecks // null) as $base_checks
  | (($req_failed + $advisory_failed)
     | group_by(.name) | map({key: .[0].name, value: (map(.at // null) | max)})
     | from_entries) as $failed_at
  | ([$all_failed[]
      | select($base_red != null and $base_checks != null)
      | select(($base_red | index(.)) | not)
      | . as $n
      | ($base_checks[$n] // null) as $bc
      | select($bc != null and $bc.conclusion == "SUCCESS")
      | ($bc.at // null) as $b
      | ($failed_at[$n] // null) as $p
      | select($b == null
          or ((($p // (now | todate)) | fromdateiso8601) - ($b | fromdateiso8601)
              > $fresh_hours * 3600))]) as $unverified
  | .unverifiedFailures = $unverified
  | .ownFailures = (
      if $base_red == null then $all_failed
      else [$all_failed[]
            | select(($base_red | index(.)) | not)
            | select(. as $n | $unverified | index($n) | not)] end)
  | .hookBlockers = (
      [$neutral_blocking[] | "NEUTRAL: " + .name]
      + (if $changes_requested then ["review: CHANGES_REQUESTED"] else [] end))

  | .unreadableChecks = ($unreadable | length)
  | .bucket = (
      if ($held_by | length) > 0 or .isDraft then "held"
      # Unreadable checks outrank every other signal: nothing below can be
      # trusted when the check data is known to be incomplete.
      elif ($unreadable | length) > 0 then "checks-unreadable"
      elif ($req_failed | length) > 0 then "needs-work"
      elif .mergeStateStatus == "DIRTY" or .mergeable == "CONFLICTING" then "conflicted"
      elif ($req_pending | length) > 0 then "waiting-on-ci"
      elif (.hookBlockers | length) > 0 then "hook-blocked"
      elif .mergeStateStatus == "BEHIND" then "update-branch"
      elif ($advisory_failed | length) > 0 then "advisory-red"
      elif .mergeable == "MERGEABLE" then "ready-to-merge"
      else "waiting-on-ci"
      end)

  # dev-env#228: the v3 gate labels a PR it will not merge (contract on
  # the issue). Unlabeled: reason from state. Held is parked, not failed.
  | ([.labels[] | select(startswith("dependabot-blocked:")) | ltrimstr("dependabot-blocked:")]
     | first // null) as $gate_reason
  | (any(.labels[]; . == "dependabot-blocked" or startswith("dependabot-blocked:"))) as $gate_blocked
  | .gateReason = $gate_reason
  | (if (.freeze | type) == "object" then .freeze.state else null end) as $freeze_state
  | .notMerged = (.bucket != "held" and ($gate_blocked or .ageHours >= $stale_hours))
  | (if .bucket == "needs-work" or .bucket == "advisory-red" then
       (if .baseRedKnown and (.ownFailures | length) == 0 and (.inheritedFailures | length) > 0
          then "main-red"
        elif .baseRedKnown and (.ownFailures | length) == 0 and (.unverifiedFailures | length) > 0
          then "base-unverified"
        else "red-check" end)
     else null end) as $red_reason
  | .notMergedReason = (
      if .notMerged | not then null
      # The gate labels red-check without looking at the base branch. When
      # this script can show the base is red, or cannot show the PR is at
      # fault, its own reason is the better one (dev-env#331).
      elif $gate_reason == "red-check" and ($red_reason == "main-red" or $red_reason == "base-unverified")
        then $red_reason
      elif $gate_reason != null then $gate_reason
      elif $gate_blocked then "unknown"
      elif .bucket == "checks-unreadable" then "cannot-evaluate"
      elif $red_reason != null then $red_reason
      elif .bucket == "conflicted" then "conflicted"
      elif .bucket == "update-branch" then "behind"
      elif .bucket == "hook-blocked" then "hook-blocked"
      elif .bucket == "ready-to-merge" and $freeze_state == "on" then "release-freeze"
      elif .bucket == "ready-to-merge" and $freeze_state == "unknown" then "freeze-unknown"
      elif .bucket == "ready-to-merge" then "not-attempted"
      else "still-running" end)

  # Why this PR is not already merged by the auto-merge workflow. State only
  # what was computed from the title, never a guess: the workflow declines
  # majors and multi-dependency groups by policy, but a title that does not
  # parse is reported as unclassified rather than asserted to be a major.
  # `capture` raises an error when the pattern does not match, and an erroring
  # record is dropped from the output stream entirely — a digest that silently
  # loses PRs is worse than no digest. Grouped-update titles ("bump the npm
  # group across 1 directory with 8 updates") do not match, so this is the
  # common path, not an edge case. `?//` supplies null instead of erroring.
  | (.title | capture("bump (?<dep>[^ ]+) from (?<from>[0-9][^ ]*) to (?<to>[0-9][^ ]*)")? // null) as $bump
  | .whyManual = (
      if .autoMerge then "auto-merge armed"
      elif (.title | test("group across|with [0-9]+ updates")) then "grouped update"
      elif $bump == null then "unclassified (title does not parse)"
      elif (($bump.from | split(".")[0]) != ($bump.to | split(".")[0]))
        then "major: " + $bump.dep + " " + ($bump.from | split(".")[0]) + "→" + ($bump.to | split(".")[0])
      # A patch or minor that did not auto-merge is itself a finding: policy
      # says it should have. Name that rather than shrug, but do not guess at
      # the cause — it is recorded in the auto-merge workflow run logs.
      elif $freeze_state == "on" then
        "auto-merge paused" + (if (.freeze.release // null) != null
          then " for release " + .freeze.release else " by the release freeze" end)
      else "patch/minor that did not auto-merge — check the workflow run"
      end)
' <<<"${input}")"
jq_rc=$?

out_count="$(grep -c . <<<"${output}")"
out_rc=$?
if [[ "${out_rc}" -gt 1 ]]; then
  echo "classify.sh: could not count the classified records (grep exit ${out_rc})" >&2
  exit 1
fi
[[ -z "${output}" || -z "${out_count}" ]] && out_count=0

if [[ "${jq_rc}" -ne 0 ]]; then
  echo "classify.sh: jq failed (exit ${jq_rc})" >&2
  exit 1
fi
if [[ "${out_count}" -ne "${in_count}" ]]; then
  echo "classify.sh: classified ${out_count} of ${in_count} PRs —" \
    "${in_count} in, ${out_count} out. Some record raised an error and was" \
    "dropped; the digest would be incomplete. Refusing to emit it." >&2
  exit 1
fi

printf '%s\n' "${output}"
