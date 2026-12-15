# Agent read-only ssh account (agentro): install, use, undo

Agents used to ssh in as `andrewrich`, so they landed as an admin and could change anything.
`agentro` is a second account for them. It can read the owner's home folder and query his
services, but it cannot write, delete, signal his processes or use sudo outside one gate.
It mitigates "agents can do anything"; it is not a sandbox.

| Can | Cannot |
|---|---|
| Read the owner's home, including `0600` files | Write, delete, rename or chmod his files |
| Run `git log`, `git status`, `git diff` in his repos | Commit, pull or change a repo |
| Query launchd, `container` and pf through the gate | Start, stop or change a service |
| Read anything world-readable on the system | Use sudo for anything else |
| Read system diagnostic reports and the system log through the gate | Read any other root-only file |

It cannot read these credential paths: `~/.ssh`, `~/.gnupg`, `~/.aws`, `~/.docker`,
`~/.wrangler`, `~/.sentryclirc`, `~/Library/Preferences/{.wrangler,netlify}`, `~/.netrc`, `~/.npmrc`, `~/.config/{gh,gh-app-keys,op,.wrangler,nos-runner}`,
`~/.config/bash/secrets.sh`, `~/.config/claude-code/secrets.op`, `~/.claude/.credentials.json`,
`~/.claude/{daemon,sessions,ide,bridge-spawn}`, `~/.semgrep/settings.yml`, `~/Library/Keychains` and the 1Password
group container. With those it could act as the owner. The list is `AGENT_RO_DENY` in
`scripts/agent-ro/config.sh`.

Design evidence: four spikes on MIMOLETTE, 2026-11-13 (dev-env PR for this runbook).

## 1. Make a key on each machine agents ssh from

On ASIAGO, for example. The key has no passphrase, so agents can use it with no 1Password prompt.
A stolen key gives read access only.

```bash
ssh-keygen -t ed25519 -N '' -C agentro@ASIAGO -f ~/.ssh/id_ed25519_agentro
scp ~/.ssh/id_ed25519_agentro.pub mimolette.local:agentro-asiago.pub
```

## 2. Install on the target

On the target (MIMOLETTE first), from an up-to-date dev-env clone. One `--pubkey` per source machine.
`--from` is optional: addresses or CIDRs that may use the keys.

```bash
sudo /bin/bash ~/.local/share/dev-env/scripts/agent-ro/install.sh --pubkey ~/agentro-asiago.pub
```

The installer:

1. Creates the hidden user `agentro` with its own group, or adopts an existing one. It refuses an admin `agentro`.
2. Installs the gate, the sweep and `config.sh`, root-owned, in `/usr/local/libexec/agent-ro`.
3. Checks the `--pubkey` files. It does not install them yet (step 8).
4. Adds the sshd drop-in `/etc/ssh/sshd_config.d/200-agent-ro.conf`: key only, no TTY, no forwarding.
   It checks `sshd -t` and that `sshd -T` for the owner is unchanged; on any failure it removes the file.
5. Adds `/etc/sudoers.d/agent-ro` (the gate only), checked with `visudo -cf` first.
6. Applies the read and no-write ACLs to the whole home (1–3 minutes), then loads the sweep LaunchDaemon.
   If any deny fails, the install stops. If only the allow pass fails on some entries (TCC folders), it warns.
   This run also repairs ACLs that an older sweep damaged (section 5).
7. Runs a self-test as `agentro`.
8. Writes the key list to `/etc/ssh/agent-ro/authorized_keys` (root-owned, every key `restrict`).

If any step fails, including a FAIL line in the self-test, the installer removes the key list, so no agent can log in.

Re-running is safe. Without `--pubkey`, it keeps the installed keys.

## 3. Add the ssh alias on each source machine

In `~/.ssh/config`. The alias must not match the `mimolette.local` block, so the ssh wrapper's
1Password lookups and keychain unlock never run for it.

```text
Host mimolette-ro
    HostName mimolette.local
    User agentro
    IdentityFile ~/.ssh/id_ed25519_agentro
    IdentitiesOnly yes
    IdentityAgent none
```

Check: `ssh mimolette-ro 'id; ls ~andrewrich | head -3'`.

## 4. How agents use it

```bash
ssh mimolette-ro 'tail -20 ~andrewrich/.local/state/claude-config/deploy.log'
ssh mimolette-ro 'git -C ~andrewrich/.local/share/claude-config log --oneline -1'
ssh mimolette-ro 'sudo -n /usr/local/libexec/agent-ro/gate help'
ssh mimolette-ro 'sudo -n /usr/local/libexec/agent-ro/gate container ls'
ssh mimolette-ro 'sudo -n /usr/local/libexec/agent-ro/gate launchctl-print gui/501/com.nightowlstudio.nos-runner'
ssh mimolette-ro 'sudo -n /usr/local/libexec/agent-ro/gate diag-ls'
ssh mimolette-ro 'sudo -n /usr/local/libexec/agent-ro/gate diag-cat "SFA-rootNetworking.json_2026-12-15-063854_MiMOLETTE.diag"'
ssh mimolette-ro 'sudo -n /usr/local/libexec/agent-ro/gate diag-spindump "shutdown_stall_2026-12-15-075356_MiMOLETTE.shutdownStall"'
ssh mimolette-ro 'sudo -n /usr/local/libexec/agent-ro/gate log-show-last 30m "process == \"kernel\""'
ssh mimolette-ro 'sudo -n /usr/local/libexec/agent-ro/gate log-show-range "2026-12-15 07:00:00" "2026-12-15 08:00:00"'
```

Anything that changes state still needs the owner's own login.

## 5. ACL layout

The sweep keeps these agentro entries. An inherited entry is one an item got from its folder when it was made.

| Item | agentro entries |
|---|---|
| The home folder | Explicit read and no-write, both inheritable. New items inherit them. |
| A folder made in the home | The inherited read and no-write pair, plus an explicit no-write that does not inherit. |
| A folder from the first install | The explicit inheritable pair only. The sweep keeps it. |
| A file | An explicit no-write, and read (inherited or explicit). |
| A credential folder | An explicit inheritable read deny. |
| A credential file | An explicit read deny. |

Every item gets its own explicit no-write. An inherited deny does not beat a local entry such as
`everyone allow write` on the item; an explicit deny does.

A folder must never hold two inheritable agentro sets (explicit and inherited). Its new items then inherit
four entries out of canonical order, and each later `chmod +a` on them fails (dev-env#345). The old sweep
made such folders. The allow pass now reads folder ACLs, one `ls -led` per batch, and changes only folders
that are wrong. Files still get `chmod +a` in batches.

Repair: for an item out of canonical order, or a folder with two inheritable sets, the sweep removes
agentro's entries only, then adds the target set. It uses `chmod -N` if every entry is agentro's, else
`chmod -a#` by index, highest first. Other entries stay, in their order. The deny pass repairs a credential
item the same way. If the other entries are out of order, the read deny goes in at position 0.

The first `--full` after this fix repairs every damaged item. A damaged folder costs 4 chmod calls, in
batches. A damaged file costs one `ls` and 3 chmod calls, one file at a time. About 40,000 items were
damaged on 2026-12-15, so expect the run to take longer than the usual 4 minutes. Each repaired item's
ctime changes, so backups and git rescan it once. Re-run `install.sh` after the update: it installs the
new sweep and runs `--full`.

## 6. Known gaps

- A folder moved into the home keeps its old ACL until the next allow pass, at most 24 hours later.
  That pass gives it the inheritable pair and walks its old contents. A file moved in alone also waits for that pass.
- The sweep touches only what changed since its last pass, because each `chmod +a` changes a file's ctime
  and git, watchers and backups rescan on that. Only the install and `--full` walk the whole home.
- A folder with a third-party inheritable allow entry can give its new items an ACL out of canonical order.
  The next allow pass repairs them.
- If an item's other entries are out of canonical order, the sweep cannot add read; it logs an error.
  The no-write and read denies still go in, at position 0.
- A folder whose name has a newline is skipped and logged as an error.
- Only one sweep runs at a time (lock: `~/.local/state/agent-ro/lock`). A 10-minute run that finds another sweep logs a skip and exits 0. A `--full` run exits 3 and does nothing, and `install.sh` stops with a message: re-run it when the other sweep ends. The lock is a kernel file lock (`lockf`), so it ends when its sweep ends, even after a crash.
- A credential file that a tool replaces loses its deny entry until the next sweep, at most 10 minutes later.
  A credential directory (such as `~/.ssh`) does not have this gap.
- The sweep skips `~/Library/CloudStorage` and `~/Library/Mobile Documents` (iCloud): walking them stalls.
- Folders under macOS privacy control (TCC) may refuse the sweep. Without the read ACL, agentro cannot read them.
  The sweep exits 4 for this, and their error count is in the sweep log.
- The gate's `launchctl print` shows each job's environment variables. A token set in a plist's
  `EnvironmentVariables` is readable by agentro. Keep tokens out of plists, or accept this.
- A deny path that is a symlink denies its target when the target is in the home; otherwise the sweep logs it.
- The deny list covers the common credentials, not every one (for example `.env` files in repos).
  It mitigates; it does not guarantee.
- Keychain items cannot be read.

- The system log and `/Library/Logs/DiagnosticReports` can hold private data from any process. The gate verbs `diag-ls`, `diag-cat`, `diag-spindump`, `log-show-last` and `log-show-range` let agentro read them.

- The gate refuses a report name that is a symlink or has a path part, because it runs as root. `diag-spindump` runs `spindump -i <file> -noFile -noBinary`, so it prints text and writes no file.

Sweep log: `~/Library/Logs/agent-ro-sweep.log`. Last errors: `~/.local/state/agent-ro/last-errors`.
Errors of the last whole walk (`--full` or install): `~/.local/state/agent-ro/last-full-errors`. The 10-minute runs do not empty it.

## 7. Undo

```bash
sudo /bin/bash ~/.local/share/dev-env/scripts/agent-ro/uninstall.sh --yes
```

This removes every file the installer wrote, then the user, its home and its group.
The ACL entries stay on the owner's files. They name the deleted user's unique ID, so they grant nothing.
Remove the `Host *-ro` alias and the key on each source machine by hand.
