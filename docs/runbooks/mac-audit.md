# Mac settings audit collector

`scripts/mac-audit/collect.sh` prints one plain-text bundle per Mac to stdout. Andrew runs it by hand with sudo on each of ASIAGO, MIMOLETTE and TILSIT. Agents later compare the three bundles. The script reads only; it changes nothing on the machine.

## Run it

```bash
( umask 077 && sudo /bin/bash scripts/mac-audit/collect.sh > ~/mac-audit-$(hostname -s).txt )
```

- The script opens, creates, and changes no file. It writes the bundle to stdout; your own shell creates the file, as you, before sudo starts. `umask 077` makes that file mode 600: the bundle holds sudoers, TCC and ssh detail.
- Progress and errors go to stderr.
- Options: `--offline`, `--timeout SECS`.
- Default timeouts: 20 s per probe and 10 s per app-signing check. `--timeout SECS` sets both.
- A bundle is complete only when its last line is `## end`. If a write to stdout fails, the script stops with an error on stderr and a non-zero exit. INT or TERM appends `## aborted` and exits non-zero.
- Without sudo it still completes. Root-only probes print `NOT READABLE (needs root)`.
- The terminal app needs Full Disk Access for the TCC databases. Without it those probes print `NOT READABLE ... (needs ... Full Disk Access ...)`.

### Network

- These probes may contact Apple: `softwareupdate -l --no-scan` and `spctl --assess` (a Gatekeeper assessment can make an online notarization or revocation check).
- `--offline` skips both.
- No other probe is known to use the network.

### As root

When `$EUID` is 0, the script hardens itself:

- `PATH` is set to `/usr/bin:/bin:/usr/sbin:/sbin:/usr/libexec`.
- `IFS`, `CDPATH`, `BASH_ENV` and `ENV` are unset.
- The `*_BIN` and `MAC_AUDIT_SYSROOT` test overrides are ignored.

A tool planted earlier in the caller's PATH therefore cannot run as root. `SUDO_USER` is trusted only if it matches `^[a-z_][a-z0-9_-]*$` and resolves with `id -u`. Otherwise the bundle says the invoking user is unknown, and probes for that user are skipped.

The test switches:

- `MAC_AUDIT_FORCE_ROOT_MODE=1` applies the same hardening without root.
- `MAC_AUDIT_PLAN_ONLY=1` prints each probe but runs none.

Both switches only make the script do less.

### Per-user probes

Some probes describe the user who runs them: `bioutil -r`, `bioutil -c`, `defaults -currentHost read com.apple.Bluetooth PrefKeyServicesEnabled`, and the target user's own TCC.db. As root the script runs these as the target user, and the bundle shows them as `$ [as uid N] ...`.

- **Target users.** The sudo caller (`SUDO_USER`, checked as above) comes first, then the console owner (`stat -f %u /dev/console`) when that is another uid. Each uid must belong to a user listed by `dscacheutil` with uid 500 or above. The header line `# per-user probes run as:` names the first target (user, uid, gid, source). A second line `# per-user probes also run as:` names the console owner when it differs (TILSIT: caller 501, console owner 502). Every per-user probe runs once per target, each as `$ [as uid N] ...`, and so do the user TCC.db read and the `launchctl print gui/<uid>` listing. Without root a different uid cannot be reached, so the header says so instead. If no user qualifies, each per-user probe prints `NOT READABLE: per-user probe not run: ...` and is not run as root. The second target is unverified on a real Mac: the tests reach it only through the stubs, where the drop to another uid fails by design.
- **How.** The pinned `/usr/bin/perl` does all of this, with no shell, `sudo`, `su` or login: it sets the groups to the user's primary gid, calls `setgid` and `setuid`, and stops unless the real and effective uid and gid match, no other group is left, and `setuid(0)` fails. It then clears the environment to `PATH=/usr/bin:/bin:/usr/sbin:/sbin` and `HOME=<the user's home>`, arms the timeout, and execs the tool. The tool path must resolve inside `/usr/bin`, `/bin`, `/usr/sbin`, `/sbin` or `/usr/libexec`. Nothing from the user's files, dotfiles or environment is read or run as root.
- **Group check.** "No other group is left" is read from the kernel group list with the raw `getgroups` system call (number 79). Every entry must be the user's primary gid. Perl's `$)` is not used: on macOS it returns the user's full directory-service group list, which can be longer than the 16-entry kernel list. `man 2 getgroups` says that list does not show what `setgroups` set. The first root run failed every per-user probe with `supplementary groups not dropped` because of this. The fix has not run as root yet.
- **Drop diagnostic.** `sudo /bin/bash scripts/mac-audit/tests/drop-diagnostic.sh` repeats the drop in a forked perl child and prints numeric ids after each step: `kernel=[...]` (the system call) and `perl=[...]` (`$)`). Before the fork it runs `/usr/bin/id -G` once as root to print the user's directory groups. The child execs nothing, reads no user file, and nothing writes a file. After `after-setuid`, `kernel` must show only the primary gid and `setuid0 ok=0`.
- **No `launchctl asuser`.** It is not used: `man launchctl` says it changes the bootstrap namespace, not the uid. `sudo` started from the user's terminal already runs in that user's bootstrap and audit session.
- **Root-only views stay root.** `bioutil -rs` (system-wide) runs as root. `launchctl list` is labelled as the system domain. The user's loaded agents come from `launchctl print gui/<uid>`. Crontabs are labelled by owner: `crontab -l -u root` and `crontab -l -u <user>` as root, `crontab -l` without root.
- **Unverified.** The drop is tested only to the caller's own uid (the test switch `MAC_AUDIT_TEST_DROP=1`, which does nothing as root). Whether `bioutil` and `defaults -currentHost` give the user's real state after the drop has not been proven on a Mac. Read those lines with that in mind, and compare once by hand without sudo.

`brew services list` is still skipped as root (`SKIPPED AS ROOT`). Homebrew is user-writable code, and a root script must not start it, even after a uid drop. Run it by hand without sudo.

A user TCC.db can fail to open in a run where the system TCC.db opens, and the cause is not known, so the hint no longer blames Full Disk Access. The read is now made as the user. The TCC.db files of other users, and every user's when no target user exists, are still read as root: their rows are file contents and do not depend on who reads them.

## Bundle format

A header of lines that start with `#` and a space comes first. It names the invoking user, says whether the script ran as root and whether it hardened itself, and shows the PATH and tool paths it used.

Next come nine sections, each started by a fixed line `## <section-id>`, in this order: `host`, `privacy-tcc`, `launch-items`, `extensions-profiles`, `security-posture`, `sharing-remote`, `sudo-ssh`, `biometrics-unlock`, `software`. Then `## summary` gives the probe counts. The last line is `## end`.

Each probe prints `$ <exact command>` (arguments shell-quoted), then `# exit: <status>`, then its output. Every output line starts with `|` and a space, so a file name or crontab line cannot pass for a header or a verdict. Control characters in names print as `?`.

When a probe does not succeed, it adds one verdict line:

- `NOT READABLE: <reason>`. Variants: `NOT READABLE (needs root)`, `command not found`, `timed out after Ns`. The reason comes from redacted text.
- `ABSENT: ...`: the file, defaults key or launchd service does not exist. The real messages were checked on ASIAGO: `launchctl print` gives `Could not find service "..." in domain for system` (exit 113), and `defaults` gives `Could not find key` or `Domain ... not found`.
- `NOT DETERMINED: <absent reason>; <why>`: the probe found nothing, but its key or source is not proven on current macOS, so "absent" proves nothing. Used for Find My (`nvram`), AirPlay Receiver, Remote Management (including the legacy VNC key) and the SMB guest key.
- `OFF (key not set): ...`: a preference domain or key that does not exist, for a setting that is off until someone turns it on (Internet Sharing, Bluetooth Sharing). The probe worked. A permission failure, a timeout or any other error still prints `NOT READABLE`.
- `STATUS: ...`: a line the script derives from earlier output. For ssh, Screen Sharing and SMB it gives the `launchctl print-disabled system` override (`enabled`, `disabled`, or not set) and whether a TCP listener holds the port (22, 5900, 445). These are on-demand services: launchd holds the socket and starts the daemon per connection, so `state = not running` does not mean off. Listener lines are also printed for port 3283 (Apple Remote Desktop) and 7000 (AirPlay Receiver; the port meaning is unverified on macOS 27).
- `NOTE: iPhone or iPad app ...`: `spctl` exit 3 with `origin=Apple iPhone OS Application Signing`. `spctl` rejects these apps on a Mac by design, so this is not a finding.
- `NOTE: not applicable: the file is not an app ...`: `spctl` exit 3 with `the code is valid but does not seem to be an app` (a script or bare binary). Gatekeeper does not assess these, so this is not a finding. A bare `rejected` with no such text is still a `FINDING`.
- `FINDING: ...`: an unsigned binary (`codesign -dv` gives `code object is not signed at all`, exit 1, checked on ASIAGO), or a Gatekeeper denial (`spctl` exit 3, per its man page).
- `NO MATCH: ...`, `SKIPPED: ...`, `SKIPPED AS ROOT: run by hand without sudo`.
- `CHECK BY HAND: ...`: no proven way to read it.

## Launch items and NOPASSWD commands

For each LaunchDaemon and LaunchAgent plist the script prints `Label`, `Program`, `BundleProgram`, `ProgramArguments:0`, `UserName`, `RunAtLoad`, `KeepAlive` and the environment keys. A LaunchDaemon with no `UserName` gets `NOTE: no UserName key: this LaunchDaemon runs as root` (launchd runs a job without it as root; per `man launchd.plist`, unverified here). Then it checks the program:

- **A plain program** gets a write check, then `codesign -dv`.
- **An interpreter or wrapper** (`bash`, `sh`, `zsh` and other shells, `lockf`, `open`, `env`, `osascript`, `python*`, `perl*`, `ruby`, `node`, `caffeinate`, `nohup`, `arch`, `nice`, `xargs`, `timeout`, `time`, `sudo`, `su`, `taskpolicy`, `sandbox-exec`, `xcrun`, `script`, `launchctl`, `chroot`) gets the write check but is not signed. The script prints the whole `ProgramArguments` array instead. An element that follows a flag named like a secret (`--token`, `--password`, `--api-key` and the like) prints as `[REDACTED: value after a secret-named flag]`, even when it looks like a path. The arguments pass the redaction filter before they are parsed, so `--token=VALUE` inside one element is masked too. Element 0 is argv[0] and is skipped. Every later element that is an absolute path gets the same checks as a plain program, so for `lockf` both the lock file and the command are checked. An element with spaces that is not an existing path is noted as a possible inline command. If no element is a path, the bundle says the real target is not determined.
- **A script** (its first two bytes are `#!`, read with `head -c 2`) is not passed to `codesign`: scripts carry no signature. The bundle prints a `NOTE: script` line instead of an "unsigned" finding.
- **The write check** runs one `stat -f '%u %g %p %N' --` on the path and each parent directory up to `/`. An entry is reported when a non-root user can change it: its owner is not root, or it is group-writable by a group other than gid 0, or anyone can write it. Each such entry prints as `FINDING: writable by non-root: ...` for a LaunchDaemon (that code runs as root) and as `NOTE: ...` for a LaunchAgent. A clean chain prints `WRITE CHECK: no non-root write access found`. If `stat` fails (a missing path, a timeout), the bundle prints `WRITE CHECK: incomplete` and never the clean line. So does a run where no `stat` line could be parsed. The check does not read ACLs and does not follow symlinks. Both are unverified gaps.

As root, each command path in a `NOPASSWD:` sudoers entry (tags such as `SETENV:` are skipped; items after a `PASSWD:` tag are not checked until a later `NOPASSWD:` tag) gets the same write check, always as `FINDING`. A space escaped with a backslash in a path is kept. An entry that is not a path (a `Cmnd_Alias` name or `ALL`) gets a `NOTE` saying it was not checked. An `#include`, `#includedir` or `@include` line that names anything other than `/etc/sudoers.d` gets a `NOTE` too: only `/etc/sudoers` and `/etc/sudoers.d` are read.

`BundleProgram` is printed with a `NOTE` that it is not checked here: it is relative to its app bundle.

## App scan

Every `.app` in `/Applications` and in each scanned user's `~/Applications` gets `codesign -dv` and, unless `--offline`, `spctl --assess`. Then the script scans the apps and programs named elsewhere in the bundle that the first pass did not cover:

- Background Task Management `URL:` and `Executable Path:` lines (`sfltool dumpbtm`, root only). A `file://` URL is decoded.
- TCC rows whose client is a path (`client_type` 1). Rows that name a bundle id are not resolved: `mdfind` could do it but is not used.
- Application Firewall `--listapps` entries.
- Launch item targets that sit inside an `.app` bundle.

A `/Users/<uid>/...` path (BTM stores the uid in place of the user name) is turned into that user's home, from the `dscacheutil` list, before the existence test. A uid that matches no listed user prints `NOT DETERMINED: the path names uid N ...`, never `STALE`. A path inside a bundle is reduced to the `.app`. Paths under `/System`, `/usr/bin`, `/usr/sbin`, `/usr/libexec`, `/bin` and `/sbin`, plist paths, and paths with `.` or `..` parts or control characters are skipped. A path that does not exist prints `STALE: path does not exist (stale record)`, unless its deepest existing parent directory cannot be searched by the script (for example another user's home without root): then it prints `NOT DETERMINED: cannot see the path`. These checks never write anything.

## Firewall allow-list and sshd key files

- **Firewall entries not on disk.** For each `socketfilterfw --listapps` entry whose path does not exist, the bundle prints `NOTE: firewall allow-list entry names a path that is not on disk` and a warning line. Do not delete such an entry on that alone. The rule can be an old path of an ad hoc signed binary (an old Homebrew Cellar version), and it can still be what allows the current version: this happened with caddy on 2026-12-02. Check which binary the rule matches before removing it. Unverified: the claim that the application firewall matches by signature rather than by path is the observed behaviour, not a documented one.
- **AuthorizedKeysFile named by sshd.** Every absolute `AuthorizedKeysFile` path in `/etc/ssh/sshd_config` and `/etc/ssh/sshd_config.d/*`, `Match` blocks included, is listed after the per-home files: `cat` through the comment-hash filter, and `ssh-keygen -l -f` with the key's comment kept (bits, fingerprint, comment, type). Those two sources are the only place a key comment is printed; emails in it are still masked. `sshd -T` shows only the global value, so it cannot show a `Match User agentro` setting. A relative path or one with `%` tokens is noted and not expanded (the home-relative default is listed per user above). Unverified: real run on a host with the agentro account.
- **Collector commit.** The header line `# collector-commit:` gives the short SHA of the checkout the script runs from, with `dirty` when `git status --porcelain` shows changes. It runs `git --no-optional-locks -c core.fsmonitor=false`, so git does not refresh the index or start a program. When git is missing, the directory is not a checkout, or git does not trust the directory (as root), the line says `unknown`. The `v2` line is the bundle format, not the version.

## What it never does

- Opens, creates, truncates, chmods or chowns a file. It has no output redirection except to stderr and `/dev/null`, and no heredoc (bash 3.2 backs a heredoc with a temp file). The tests take a snapshot of their temp dir before and after a run, and check that nothing changed.
- Runs a verb that changes state. Examples: `rm`, `mv`, `cp`, `kill`, `defaults write`, `tccutil`, or a `launchctl` verb other than `print`, `print-disabled` and `list`. The only identity change is the per-user uid drop described above. It happens inside a perl child process and ends when that probe ends. It never runs `security`, so the Keychain is never touched. It never runs `nvram -p` and never uses the `immutable=1` URI flag of `sqlite3`. In a full stubbed run the tests log every external command with its full argument vector and check each one against an allowlist of whole-line patterns. Tool flags are pinned exactly. Paths may be any path under the test temp dir, and `awk` and `grep -E` filter programs are not pinned; static checks cover those (no `system(`, `getline` or redirection).
- Runs the `brew` probe as root. That would run user-owned Ruby as root.
- Writes the Gatekeeper cache (`spctl --no-cache`) or rescans the update catalog (`softwareupdate --no-scan`). `--` goes before paths for `codesign`, `spctl`, `ls`, `cat`, `grep` and `sqlite3`. `PlistBuddy` rejects `--` (it reads it as a file name), so it gets an absolute path from a glob instead.
- Prints secrets:
  - `authorized_keys` shows the key type, whether the line has options, and `comment=hash:<8 hex digits>`: a djb2 hash of the comment, stable across runs, so keys can be told apart without printing the comment. `ssh-keygen -l -f` adds each key's bits, fingerprint and type; its comment is dropped. `~/.ssh` is listed by name only.
  - LaunchAgent and LaunchDaemon plists show `ProgramArguments` index 0 only, except for an interpreter or wrapper (see "Launch items and NOPASSWD commands"). `EnvironmentVariables` shows keys only, except `PATH`, whose value is printed because a user-writable entry is a load-path risk.
  - Every probe's output, crontab lines included, passes a redaction filter. The filter drops whole PEM blocks, from `BEGIN` to `END`. It also replaces these values with `[REDACTED]`: the value after a key named like password, passphrase, psk, token, secret, key, auth, bearer, credential or pass (followed by `=` or `:`), an `Authorization:` header, a `--flag VALUE` or `--flag=VALUE` for those names, and URL userinfo (`://user:pass@`). Plain values (`0`, `1`, `yes`, `no`, `true`, `false`, `*`) are kept, and so is a lone `(` or `{`, which opens a plist array or dict (so `AutoInstallProductKeys = (` is not masked). An `sshd -T` `PerSourcePenalties` line is exempt from the key rule (`noauth:` is a counter).
  - Also masked as `[REDACTED]`, with the label, the key type and the line kept (the audit needs to know a key or signature exists, not whose):
    - The Mac's serial number, Hardware UUID, Provisioning UDID and ECID (`Unique Chip ID (ECID)` in `bputil -d`).
    - Email addresses. ssh algorithm names ending `@openssh.com`, or ending `@libssh.org` followed by a comma, a space or the line end, are not treated as email.
    - The person's name on a personal codesign `Authority=` line (`Apple Development:`, `Apple Distribution:` and the like). The certificate kind and the team id in parentheses stay. `Developer ID Application:` and `Developer ID Installer:` lines name a vendor and are printed in full.
    - Public IP addresses, as `[REDACTED: public IP]`: IPv4 outside 10/8, 172.16/12, 192.168/16, 127/8, 169.254/16, 0/8 and 224/3 (carrier-grade NAT 100.64/10 is masked), and IPv6 global unicast (`2xxx:` or `3xxx:`). ULA, link-local and loopback addresses stay. A four-part version string that stands alone (`1.2.3.4`) is masked too; one glued to letters (`v1.2.3.4`) is not.
    - Bare tokens by prefix, anywhere in a line: `ghp_`, `gho_`, `ghs_`, `ghu_`, `github_pat_`, `xoxb-`, `xoxp-`, `xapp-`, `AKIA` plus 16 characters, `sk-` plus 20 or more, and JWT-shaped `eyJ...` strings with two dots.
  - A plan-only run (`MAC_AUDIT_PLAN_ONLY=1`) says so in the header: no probe ran, so there is no probe output.
  - Root mode also unsets `PERL5OPT`, `PERL5LIB`, `PERLLIB`, `PYTHONPATH`, `PYTHONSTARTUP`, `RUBYOPT`, `DYLD_INSERT_LIBRARIES` and `DYLD_LIBRARY_PATH`.
  - Masking is best effort. The bundle is still private: do not post it publicly.
- Reads the Find My token value. It reports only that the NVRAM variable exists.
- Sends signals. Timeout: a perl `alarm` is armed, then the tool is exec'd, so a hung tool receives SIGALRM from the OS. A grandchild process of a hung tool is not reaped.

## Apple Watch unlock

No way to read the Auto Unlock setting is proven on macOS 27.2.1 (build 26B131): `defaults domains` has no Watch domain (`com.apple.applewatch` does not exist), and `bioutil` has no Watch switch. The bundle prints `CHECK BY HAND: System Settings, Touch ID & Password, Apple Watch`. Look there on each Mac and note the result next to the bundle.

## Unverified probes

Each of these prints `NOT DETERMINED` when it finds nothing, because the key or source is not proven on macOS 27:

- Find My: `nvram fmm-mobileme-token-FMM`. Its absence has been seen to disagree with the Activation Lock line of `system_profiler`. Use the host section's Activation Lock line.
- AirPlay Receiver: `AirplayRecieverEnabled` in the user's `com.apple.controlcenter`. An absent key may mean the default. Port 7000 is shown as a hint only.
- Remote Management: `com.apple.RemoteDesktop.PrivilegedHelper` may not be the service Remote Management uses (it was absent on all three Macs on 2026-12-02); `/Library/Preferences/com.apple.RemoteManagement` is not proven either. Port 3283 is shown as a hint; on TILSIT it is held by `ARDAgent` (a per-user process).
- Legacy VNC option ("VNC viewers may control screen with password"): `VNCLegacyConnectionsEnabled` in `com.apple.RemoteManagement`. The key name comes from ARD kickstart documentation and has not been seen on a real Mac (all three bundles of 2026-12-02 lack it), so absent means nothing. The probe is always followed by `CHECK BY HAND: System Settings, General, Sharing, Remote Management (or Screen Sharing), (i), Computer Settings`.
- Internet Sharing and Bluetooth Sharing: a missing domain prints `OFF (key not set)`. That a missing key means "never turned on" is the documented default for Internet Sharing; for Bluetooth Sharing it is unverified.
- SMB guest access: `AllowGuestAccess` in `com.apple.smb.server`. The per-share `guest access` lines of `sharing -l` are the proven source.

## Probe table

"verified: yes" means the probe ran on ASIAGO (macOS 27.2.1) without sudo, inside the Claude sandbox, and returned data. "verified: no (needs root)" means root is required. "verified: no (denied here)" means the sandbox denied it, so the command is correct per its man page or usage text but unproven; read the bundle to see if it worked on real hardware. 111 probe call sites (lines that call a probe helper; the same count gave 108 before the second 2026-12 fix round); the loops over users, plists, paths and apps multiply them.

| Section | Probe | Verified |
| --- | --- | --- |
| host | `hostname`, `scutil --get ComputerName`, `sw_vers`, `uname -a`, `uptime`, `system_profiler SPHardwareDataType` | yes |
| host | `sysctl -n hw.model`, `sysctl -n kern.boottime` | no (denied here) |
| host | `dscacheutil -q user` (filtered uid >= 500), `dscacheutil -q group -a name admin` | yes |
| host | `dscl . -read /Groups/admin GroupMembership` | no (denied here) |
| host | `defaults read ...loginwindow autoLoginUser / GuestEnabled`, `sysadminctl -guestAccount status`, `sysadminctl -autologin status` | yes |
| privacy-tcc | `sqlite3 -noinit -safe -readonly ... -- "file:<TCC.db>?mode=ro"` (system and each user) | flags and read-only URI proven on ASIAGO against a scratch database (an INSERT is refused); the TCC files need root and Full Disk Access |
| launch-items | `sfltool dumpbtm` | no (needs root) |
| launch-items | `launchctl print-disabled system`, `... gui/<uid>`, `launchctl list`, `launchctl print gui/<uid>` | no (denied here) |
| host header | `stat -f %u /dev/console` (console owner uid) | no (new) |
| launch-items | `ls -la` of the three LaunchDaemons/Agents dirs, `PlistBuddy -c "Print :Label/Program/ProgramArguments:0/RunAtLoad/KeepAlive/EnvironmentVariables"` (environment keys only), `codesign -dv --verbose=2 -- <program>` | yes |
| launch-items | `PlistBuddy -c "Print :BundleProgram"`, `PlistBuddy -c "Print :ProgramArguments"` (wrappers only), `stat -f '%u %g %p %N' -- <path and parents>`, `head -c 2 -- <target>` | no (new; `stat -f` and `head -c` are read-only per their man pages) |
| sudo-ssh | write check (`stat`) of each `NOPASSWD:` command path | no (new; needs root to read sudoers) |
| launch-items | `crontab -l`, `crontab -l -u root` and `crontab -l -u <user>` (root), `ls -la /var/at/tabs` (root), `/etc/crontab`, `/etc/periodic/*`, loginwindow `LoginHook`/`LogoutHook` | partly (crontab denied here; hooks yes; `/var/at/tabs` needs root) |
| extensions-profiles | `systemextensionsctl list`, `kmutil showloaded --no-kernel-components --list-only`, `profiles list` | no (denied here) |
| extensions-profiles | `scutil --nc list`, `networksetup -listallnetworkservices` | yes (names only) |
| security-posture | `csrutil status`, `spctl --status`, `socketfilterfw --getglobalstate/--getstealthmode/--getblockall/--getallowsigned/--listapps`, `defaults read ...SoftwareUpdate`, `sysadminctl -screenLock status`, `pmset -g` | yes |
| security-posture | `csrutil authenticated-root status`, `fdesetup status` | no (denied here) |
| security-posture | per-user `askForPassword`, `askForPasswordDelay`, Lockdown Mode `LDMGlobalEnabled` | key absent here; the key names are not proven to be where macOS 27 stores the setting |
| security-posture | `bputil -d` | no (needs root) |
| security-posture | `nvram fmm-mobileme-token-FMM` (presence only) | yes (variable absent on ASIAGO; its presence meaning is unproven) |
| sharing-remote | `systemsetup -getremotelogin`, `-getremoteappleevents`, `sharing -l` | no (needs root) |
| sharing-remote | `launchctl print system/<service>` for sshd, screensharing and smbd (each followed by a `STATUS` line), and RemoteDesktop | no (denied here) |
| sharing-remote | `defaults read .../SystemConfiguration/com.apple.smb.server AllowGuestAccess`, `defaults read /Library/Preferences/com.apple.RemoteManagement` | no (new; key and file not proven on macOS 27, so absent prints `NOT DETERMINED`) |
| sharing-remote | `dscl`/`dscacheutil` for `com.apple.access_ssh`, `defaults read ...com.apple.nat` (whole file: the `Enabled` lines sit in nested dicts) | yes (`dscl` no) |
| sharing-remote | AirPlay Receiver (`AirplayRecieverEnabled`, Apple's spelling), Bluetooth Sharing (`PrefKeyServicesEnabled`) | read yes; meaning of the value unproven |
| sharing-remote | `AssetCacheManagerUtil status` | no (denied here) |
| sharing-remote | `lsof -nP -iTCP -sTCP:LISTEN`, `lsof -nP -iUDP` | partial: other users' processes need root |
| sudo-ssh | `cat /etc/sudoers`, each `/etc/sudoers.d/*` | no (needs root) |
| sudo-ssh | `ls -la /etc/sudoers.d`, `cat /etc/pam.d/sudo`, `sudo_local`, `grep -n pam_tid`, `cat /etc/ssh/sshd_config` and drop-ins, authorized_keys (type, options flag, comment hash), `ls -la ~/.ssh` | yes |
| sudo-ssh | `ssh-keygen -l -f <authorized_keys>` (bits, fingerprint, type; comment dropped) | no (new; read-only per `man ssh-keygen`: `-l` shows the fingerprint of a public key file) |
| sudo-ssh | `sshd -T` | no (needs root) |
| sudo-ssh | `cat` and `ssh-keygen -l -f` of each absolute `AuthorizedKeysFile` path from `sshd_config` and `sshd_config.d` (comment kept) | no (new; needs a host with the agentro account) |
| sharing-remote | `defaults read /Library/Preferences/com.apple.RemoteManagement VNCLegacyConnectionsEnabled`, then a by-hand line | no (new; key name unverified) |
| launch-items | `PlistBuddy -c "Print :UserName"` per plist | no (new) |
| header | `git --no-optional-locks -c core.fsmonitor=false -C <script dir> rev-parse --short HEAD` and `status --porcelain` | no (new; read-only per `man git`) |
| biometrics-unlock | `bioutil -c` | yes without sudo (count of enrolled templates); as root it now runs as the target user (unproven) |
| biometrics-unlock | `bioutil -r` (as the target user), `bioutil -rs` (root) | no (denied here) |
| biometrics-unlock | Apple Watch unlock | by hand |
| software | `softwareupdate -l --no-scan` | no (skipped by `--offline`; `--no-scan` is listed by `softwareupdate -h` on ASIAGO) |
| software | `brew services list` | not run as root (`SKIPPED AS ROOT`); run it by hand without sudo |
| software | `codesign -dv --verbose=2 -- <app>` and `spctl --assess --no-cache -vv -- <app>` for each app | codesign yes; `spctl` returned "internal error in Code Signing subsystem" in the sandbox, so unproven |

## Known gaps

- The per-user TCC.db often fails to open in a run where the system TCC.db opens. The cause is not known, so the bundle does not blame Full Disk Access. Not fixed.
- The second per-user target (console owner) has not run on a real Mac.

## Undo

There is nothing to undo. The script creates no file; your shell creates the bundle. Delete it when done; it holds sudoers contents, listening ports and key comments, so treat it as private.
