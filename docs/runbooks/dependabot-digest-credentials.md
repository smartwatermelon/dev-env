# Dependabot digest: GitHub App credentials

The `Dependabot Digest` workflow (`.github/workflows/dependabot-digest.yml`)
reads open Dependabot pull requests across all three owners and rewrites one
issue in `smartwatermelon/dev-env` describing the queue. It authenticates as a
GitHub App, `dependabot-digest-swm`, and mints one short-lived installation
token per owner on each run with `actions/create-github-app-token`.

**These steps are yours, not an agent's.** Creating an app, generating its key
and installing a secret are human operations.

## Why a GitHub App and not a fine-grained PAT

A fine-grained PAT has no Checks permission at all
(<https://github.com/orgs/community/discussions/129512>), so it cannot read
GitHub Actions results on a private repository however it is scoped. GitHub
does not error: it answers `statusCheckRollup` with HTTP 200 and the correct
`totalCount`, then nulls every CheckRun. Measured 2026-09-11 on
`nightowlstudiollc/kebab-tax-netlify#280`, 11 of 12 contexts came back null, so
seven failing builds read as "1 failing check". An app does have Checks, and
one installation per owner covers all three owners, which a PAT cannot.
`collect.sh` still refuses any rollup with a nulled context, which is the
proof that this path works: a published digest means every check was read.

## The app

- **Name**: `dependabot-digest-swm`, installed on `smartwatermelon`,
  `nightowlstudiollc` and `twistedmelonman`, **All repositories** each.
- **Repository permissions**, all read-only: Checks, Contents, Metadata,
  Pull requests, Commit statuses, Administration. Nothing else. Webhook
  inactive. Administration is there for three sections. CodeQL:
  `GET repos/{owner}/{repo}/code-scanning/default-setup` needs
  Administration: read (GitHub's "Permissions required for GitHub Apps"
  table; dev-env#166, approved 2026-10-21). Dependabot alerts:
  `GET repos/{owner}/{repo}/vulnerability-alerts` needs the same grant
  (`X-Accepted-GitHub-Permissions: administration=read`, seen on
  2026-10-21). Dependabot security updates:
  `GET repos/{owner}/{repo}/automated-security-fixes` needs it too (same
  header, seen 2026-10-30; dev-env#228). Removing it breaks all three. The
  workflow asks for it
  when it mints each token. GitHub rejects a token request for a
  permission the installation has not granted, so accept the grant on all
  three installations before the workflow runs.
- The private key lives in 1Password vault `Automation`, item `DIGEST_APP`
  (fields `client_id`, `private_key`). Use the attached
  `dependabot-digest-swm.2026-10-01.private-key.pem`, not the `private_key`
  field: 1Password flattens a pasted PEM to one line, which is unusable.

## Install the secrets

Both go on `smartwatermelon/dev-env` as repository secrets, because that is
where the workflow runs:

```bash
gh secret set DIGEST_APP_CLIENT_ID --repo smartwatermelon/dev-env
op read "op://Automation/DIGEST_APP/dependabot-digest-swm.2026-10-01.private-key.pem" \
  | gh secret set DIGEST_APP_PRIVATE_KEY --repo smartwatermelon/dev-env
```

The first command prompts for the client ID. The second pipes the key file
straight from 1Password, so its line breaks survive.

Repository secrets rather than org secrets, deliberately: `dev-env` is the only
repo that runs this, and org-level secrets do not reach private repos on the
free plan (see `docs/token-rotation.md`). The key does not expire, so there is
no rotation row to add; rotate it by generating a new key on the app's page.

## Verify

First capture what the answer should be, using your own credentials as the
reference. Your local `gh` login can read all three owners, so this is the
known-good result the workflow must reproduce:

```bash
bash scripts/dependabot-digest/run-digest.sh --dry-run > /tmp/digest-local.md
grep -c '^| ' /tmp/digest-local.md   # rows in the queue table
```

Then trigger a run by hand — a scheduled workflow only runs on the default
branch, so this is also how the very first digest gets created:

```bash
gh workflow run dependabot-digest.yml --repo smartwatermelon/dev-env
sleep 30
gh run list --workflow dependabot-digest.yml --repo smartwatermelon/dev-env --limit 1
```

**Do not trigger a second run within a few minutes of the first.** The digest
finds its issue partly through GitHub's body-search index, which lags creation
by an unbounded amount. A second run landing before the index catches up is
covered by an unindexed issue listing, but there is no reason to lean on the
fallback while verifying.

Then compare the published issue against the local reference:

```bash
gh issue list --repo smartwatermelon/dev-env --search 'dependabot-digest in:body' --state open
gh issue view <number> --repo smartwatermelon/dev-env --json body --jq '.body' > /tmp/digest-ci.md
diff /tmp/digest-local.md /tmp/digest-ci.md
```

Differences in counts and timestamps are expected — the queue moves between the
two runs. What must **not** differ is which owners appear. An installation that
is missing from one owner, or limited to selected repositories, can still
return an empty result set rather than an error.

The comparison, not the green run, is the evidence. A green run means the
scripts did not crash; only the diff shows the workflow saw the same fleet you
can see. The collector's private-repo probe catches a credential that lost private
access, but it cannot catch one that was scoped to the wrong owner.

## Workflow standard

The digest's "Workflow standard" section checks every live repository for the
standard caller workflows and `.github/dependabot.yml`. Two tracked files drive it:

- `scripts/dependabot-digest/workflow-standard.json`: the standard, copied from
  `smartwatermelon/repo-template`. It names the required caller files, the
  floating tag each reusable workflow must be called at, and the `dependabot.yml`
  properties. When the template or a floating tag changes, edit this file.
- `scripts/dependabot-digest/workflow-exceptions.tsv`: the repositories excused
  from it. A repository that is off the standard and not listed here appears in
  the daily digest under "Off the standard and not excepted".

To add an exception, add one line with four fields separated by single tabs:
`owner/repo`, scope, reason, and the date of the decision (`YYYY-MM-DD`). The
scopes are `all` (no standard set expected), `dependabot-schedule` (an interval
other than daily), and `canary-pin:<caller path>` (that caller may pin an exact
tag; a pin behind the floating tag is still flagged). The header of the file
repeats this. Check the file with `bash scripts/dependabot-digest/exceptions.sh`;
the test suite also checks it, so a malformed row fails CI. If a malformed list
reaches `main`, the section reads "Not checked" and the run fails after publishing.

The digest also lists stale rows: a repository that is archived or gone, or a
partial scope that no longer waives anything. Remove those rows.

The reads need only `Contents: read`. A repository whose files cannot be read
shows as "could not be read", never as conforming. `dependabot.yml` is parsed with
`yq`, which hosted runners ship.

## Release freeze

A repository can stop its Dependabot auto-merge during a release. Its caller
workflow skips the merge job while a marker file is on the default branch.
Without help, the digest reports each green PR there as `not-attempted` and
tells you to repair the caller (dev-env#170).

`scripts/dependabot-digest/release-freeze.tsv` lists the repositories that
work this way, one row each: `owner/repo`, a tab, the marker path. For a
listed repository the digest reads the marker on the default branch:

| Marker read | Green PR past the deadline is reported as |
| --- | --- |
| Found | `release-freeze`: paused, with the release name from the marker's first line |
| Not found (404) | `not-attempted`, as before |
| Any other failure | `freeze-unknown`: a pause is not confirmed |

A freeze changes only that one reason. A PR with a failed check, a conflict or
a gate label keeps its own reason, and a red default branch is still reported.
Frozen PRs stay in the "Not merged automatically" table and in the ntfy push,
so a freeze that nobody removed stays visible.

Add a row only after you read the repository's `dependabot-auto-merge.yml` and
confirm that the merge job is skipped while the marker exists. A file with the
same name in a repository that is not listed means nothing to the digest.

## If the digest goes stale

GitHub disables scheduled workflows in public repositories after 60 days with
no repository activity. The digest issue carries its own generation timestamp
for this reason: a date more than a day or two old means the schedule stopped,
not that the queue is quiet. Re-enable it with `gh workflow enable
dependabot-digest.yml --repo smartwatermelon/dev-env`.
