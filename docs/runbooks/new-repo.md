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

So the hooks stop a local repo from giving GitHub its first `main` commit.
If you commit on a side branch and push that to an empty GitHub repo, the side
branch becomes the default branch and there is no `main` to open a PR against.
The only way past the hooks is the emergency bypass in
`~/.claude/docs/HUMAN-BYPASS.md` ("Committing Directly to Main"). It is for
emergencies, not for this.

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

   For a `nightowlstudiollc` repo, run it this way from your own terminal:

   ```bash
   env -u GH_TOKEN_NOS ~/Developer/github-workflows/new-repo.sh nightowlstudiollc/<name>
   ```

   Interactive shells load `GH_TOKEN_NOS` from the Keychain, and the `gh`
   wrapper uses that fine-grained token for every `nightowlstudiollc` call.
   That token cannot create a repo from a template: the plain command stops
   with `Resource not accessible by personal access token
   (cloneTemplateRepository)`. `gh auth status` does not show this token; it
   shows the keyring login. With the variable removed for the one command,
   `gh` uses the keyring login, and the script completes (seen 2026-12-24).

2. Clone it.

   ```bash
   gh repo clone <owner>/<name> ~/Developer/<name>
   ```

   You are now on `main`, with the template's files, linked to GitHub
   (`origin` is set). The clone prints a few lines about `.claude/`. That is
   the scaffold hook, not an error: the template's `.gitignore` already
   ignores `.claude/`, so `git status` is clean.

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

   A `nightowlstudiollc` repo has the `review` merge policy, which needs the
   `main` ruleset: do owner follow-up 1 before this merge. If `gh pr merge`
   prints `Not merged`, use the merge button on the PR page.

## What the script gives you, and the CI gap

`new-repo.sh` creates the repo from `smartwatermelon/repo-template`, so the
repo starts with these files:

- `.github/workflows/standards-check.yml`
- `.github/workflows/dependabot-auto-merge.yml`
- `.github/dependabot.yml` (GitHub Actions bumps, daily, 3-day cooldown)
- `.github/CODEOWNERS`, `CLAUDE.md`, `README.md`, `.gitignore`

It then sets four repo settings a template cannot carry: workflows may
approve PRs (the auto-merge gate needs this), delete branch on merge,
Dependabot alerts, and Dependabot security updates.

**The gap: the repo has no CI workflow for its own code.** The two workflows
above are the standard callers; neither one builds or tests the project. The
script's closing message says the Dependabot auto-merge gate merges nothing
until the repo has a CI workflow with a code check job. Until you add one,
Dependabot PRs stay open and nothing tests your changes.

Add the CI workflow (a file under `.github/workflows/` with a job that runs
the project's tests or lint) in the first PR, or in the next one. It is owner
follow-up 2 below.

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

Do not try to link that folder. Move it aside first, because step 2 clones
to the same path:

```bash
mv ~/Developer/<name> ~/Developer/<name>.old
```

Then do steps 1 to 3 above, and copy your files into the new clone. Here
`<old-folder>` is `~/Developer/<name>.old`:

```bash
rsync -a --exclude .git --exclude .claude --exclude .gitignore \
  <old-folder>/ ~/Developer/<name>/
```

The trailing `/` on `<old-folder>/` matters. The command leaves the clone's
`.git` and `.gitignore` alone. A file of yours with the same name as a
template file (`README.md`, `CLAUDE.md`) replaces the template's copy. If the
old folder's `.gitignore` has lines you need beyond `.claude/`, add them to
the clone's `.gitignore` by hand.

Continue from step 4. Keep the old folder until the PR is merged.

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
