# Start a new repo (GitHub first, then clone)

**The rule: do not run `git init`. Create the repo on GitHub from the
template, then clone it.** The clone is the link between the local repo and
the GitHub repo; there is no separate "associate" step.

For `smartwatermelon` and `nightowlstudiollc` repos. About 5 minutes.

## Why local-first does not work here

Three things on this machine make "`git init`, commit, add a remote, push"
fail:

- `git init` puts you on `main` (`init.defaultBranch = main`).
- The global `pre-commit` hook blocks every commit on `main`, the first one
  included: `Direct commits to 'main' are not allowed. Create a branch first.`
- The global `pre-push` hook blocks every push to `main`:
  `Direct pushes to 'main' are not allowed. Push a branch and open a PR.`

So a local repo can never give GitHub its first `main` commit. If you commit
on a side branch and push that to an empty GitHub repo, the side branch
becomes the default branch and there is no `main` to open a PR against.

A repo made from the template gets its first `main` commit on GitHub's side.
After that, every change is a branch and a PR, the same as in every other
repo.

## Steps

Replace `<owner>` and `<name>` in each command.

1. Create the repo on GitHub.

   ```bash
   ~/Developer/github-workflows/new-repo.sh <owner>/<name>
   ```

   Default visibility is public for `smartwatermelon` and private for
   `nightowlstudiollc`. Add `--public` or `--private` to change it. The script
   creates the repo from `smartwatermelon/repo-template` and turns on the
   standard settings.

2. Clone it.

   ```bash
   git clone git@github.com:<owner>/<name>.git ~/Developer/<name>
   ```

   You are now on `main`, with the template's files, linked to GitHub. The
   clone prints a few lines about `.claude/` and may add an `.editorconfig`.
   That is the scaffold hook, not an error.

3. Make a branch. Do this before you edit anything.

   ```bash
   cd ~/Developer/<name>
   git switch -c feat/first-content
   ```

   Any name works except `main` and `master`. The pattern in use is
   `<type>/<short-description>`, where `<type>` is a commit type such as
   `feat`, `fix`, `docs` or `chore`.

4. Add your files, commit and push.

   ```bash
   git add <file> <file>
   git commit -m "feat: add first content"
   git push
   ```

   The commit message must be a Conventional Commit (`<type>: <description>`).
   A plain `git push` is enough: `push.autoSetupRemote` sets the upstream.

5. Open the PR, and merge it when CI is green.

   ```bash
   gh pr create --fill
   gh pr merge <number> --squash --delete-branch
   ```

## Owner follow-ups

`new-repo.sh` prints these when it finishes. It cannot do them.

1. Apply the standard `main` ruleset to the repo. Only the owner's personal
   account may write rulesets. The script names the `claude-wrapper` ruleset
   (id 12712615) as the model.
2. Add a CI workflow with a code check job. The Dependabot auto-merge gate
   merges nothing without one.
3. If the repo needs review mode, add it to the merge-lock policy.
4. Optional: add `standards-check / run-standards-check` as a required status
   check.

## I already ran `git init` in a folder

Do not try to link that folder. Do steps 1 to 3 above, copy your files into
the new clone, then continue from step 4. When the PR is merged, delete the
old folder.

This drops the old folder's commits. If that folder has history you must
keep, this runbook does not cover it: ask before you do anything.

## Not covered

- `twistedmelonman` (personal account) repos. `new-repo.sh` refuses that
  owner.
- Bringing in a repo that already has history.

## Sources

- `new-repo.sh` and the "New-repo bootstrap script" section of the README in
  `smartwatermelon/github-workflows`.
- `git/config`, `git/hooks/pre-commit` and `git/hooks/pre-push` in
  `smartwatermelon/dotfiles`.
