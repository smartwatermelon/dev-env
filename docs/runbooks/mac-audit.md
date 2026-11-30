# Mac settings audit collector

`scripts/mac-audit/collect.sh` writes one plain-text bundle per Mac. Andrew runs it by hand with sudo on each of ASIAGO, MIMOLETTE and TILSIT. Agents later compare the three bundles. The script reads only; it changes nothing on the machine.

## Run it

```bash
sudo /bin/bash scripts/mac-audit/collect.sh [--out FILE] [--offline] [--timeout SECS]
```

- Default output: `~<invoking user>/mac-audit-<hostname>-<YYYYMMDD>.txt`. Mode 600, owned by the invoking user.
- `--offline` skips `softwareupdate -l`, the only probe that contacts the network (Apple).
- `--timeout SECS` sets the per-probe timeout (default 20 s; the app signing checks use the same value).
- Without sudo it still completes. Root-only probes print `NOT READABLE (needs root)`.
- The terminal app needs Full Disk Access for the TCC databases. Without it those probes print `NOT READABLE ... (needs ... Full Disk Access ...)`.
- Run `bioutil -r`, `bioutil -rs` and `brew services list` once by hand WITHOUT sudo too: under sudo they describe root, not Andrew.

## Bundle format

Nine sections, each started by a fixed line `## <section-id>` in this order: `host`, `privacy-tcc`, `launch-items`, `extensions-profiles`, `security-posture`, `sharing-remote`, `sudo-ssh`, `biometrics-unlock`, `software`. A final `## end` section has the probe counts.

Each probe prints `$ <exact command>`, `# exit: <status>`, the output, and, when it did not succeed, one verdict line:

- `NOT READABLE: <reason>` (also `NOT READABLE (needs root)`, `command not found`, `timed out after Ns`).
- `ABSENT: key or value is not set` (a `defaults` key that does not exist).
- `UNSIGNED: ...`, `NO MATCH: ...`, `SKIPPED: ...`.
- `CHECK BY HAND: ...` (no proven way to read it).

## What it never does

- Writes any file except the one `--out` bundle (umask 077).
- Runs a verb that changes state: no `rm`, `mv`, `cp`, `kill`, `defaults write`, `tccutil`, `launchctl` verb beyond `print`, `print-disabled`, `list`, no `security` (the Keychain is never touched), `sqlite3` always `-readonly`. The test suite greps the script for these.
- Prints key bodies (authorized_keys shows type and comment only), private key contents (`~/.ssh` is listed by name only), tokens or Wi-Fi passwords. Every probe's output passes a redaction filter that replaces lines matching `password|passphrase|psk|token|secret` followed by `=` or `:`, and PEM key lines.
- Reads the Find My token value. It reports only that the NVRAM variable exists.
- Timeout: a perl `alarm` is armed, then the tool is exec'd, so a hung tool receives SIGALRM from the OS. The script sends no signals. A grandchild process of a hung tool is not reaped.

## Apple Watch unlock

No way to read the Auto Unlock setting is proven on macOS 27.2.1 (build 26B131): `defaults domains` has no Watch domain (`com.apple.applewatch` does not exist), and `bioutil` has no Watch switch. The bundle prints `CHECK BY HAND: System Settings > Touch ID & Password > Apple Watch`. Look there on each Mac and note the result next to the bundle.

## Probe table

"verified: yes" means the probe ran on ASIAGO (macOS 27.2.1) without sudo, inside the Claude sandbox, and returned data. "verified: no (needs root)" means root is required. "verified: no (denied here)" means the sandbox denied it, so the command is correct per its man page or usage text but unproven; read the bundle to see if it worked on real hardware. 94 probe call sites; the loops over users and plists multiply them.

| Section | Probe | Verified |
| --- | --- | --- |
| host | `hostname`, `scutil --get ComputerName`, `sw_vers`, `uname -a`, `uptime`, `system_profiler SPHardwareDataType` | yes |
| host | `sysctl -n hw.model`, `sysctl -n kern.boottime` | no (denied here) |
| host | `dscacheutil -q user` (filtered uid >= 500), `dscacheutil -q group -a name admin` | yes |
| host | `dscl . -read /Groups/admin GroupMembership` | no (denied here) |
| host | `defaults read ...loginwindow autoLoginUser / GuestEnabled`, `sysadminctl -guestAccount status`, `sysadminctl -autologin status` | yes |
| privacy-tcc | `sqlite3 -readonly ... TCC.db` (system and each user) | no (needs root and Full Disk Access) |
| launch-items | `sfltool dumpbtm` | no (needs root) |
| launch-items | `launchctl print-disabled system`, `... gui/<uid>`, `launchctl list` | no (denied here) |
| launch-items | `ls -la` of the three LaunchDaemons/Agents dirs, `PlistBuddy -c "Print :Label/Program/ProgramArguments/RunAtLoad/KeepAlive"`, `codesign -dv` of the program | yes |
| launch-items | `crontab -l`, `crontab -l -u <user>` (root), `ls -la /var/at/tabs` (root), `/etc/crontab`, `/etc/periodic/*`, loginwindow `LoginHook`/`LogoutHook` | partly (crontab denied here; hooks yes; `/var/at/tabs` needs root) |
| extensions-profiles | `systemextensionsctl list`, `kmutil showloaded --no-kernel-components --list-only`, `profiles list` | no (denied here) |
| extensions-profiles | `scutil --nc list`, `networksetup -listallnetworkservices` | yes (names only) |
| security-posture | `csrutil status`, `spctl --status`, `socketfilterfw --getglobalstate/--getstealthmode/--getblockall/--getallowsigned/--listapps`, `defaults read ...SoftwareUpdate`, `softwareupdate --schedule`, `sysadminctl -screenLock status`, `pmset -g` | yes |
| security-posture | `csrutil authenticated-root status`, `fdesetup status` | no (denied here) |
| security-posture | per-user `askForPassword`, `askForPasswordDelay`, Lockdown Mode `LDMGlobalEnabled` | key absent here; the key names are not proven to be where macOS 27 stores the setting |
| security-posture | `bputil -d` | no (needs root) |
| security-posture | `nvram fmm-mobileme-token-FMM` (presence only) | yes (variable absent on ASIAGO; its presence meaning is unproven) |
| sharing-remote | `systemsetup -getremotelogin`, `-getremoteappleevents`, `sharing -l` | no (needs root) |
| sharing-remote | `launchctl print system/<service>` for sshd, screensharing, smbd, RemoteDesktop | no (denied here) |
| sharing-remote | `dscl`/`dscacheutil` for `com.apple.access_ssh`, `defaults read ...com.apple.nat` (Enabled lines only) | yes (`dscl` no) |
| sharing-remote | AirPlay Receiver (`AirplayRecieverEnabled`, Apple's spelling), Bluetooth Sharing (`PrefKeyServicesEnabled`) | read yes; meaning of the value unproven |
| sharing-remote | `AssetCacheManagerUtil status` | no (denied here) |
| sharing-remote | `lsof -nP -iTCP -sTCP:LISTEN`, `lsof -nP -iUDP` | partial: other users' processes need root |
| sudo-ssh | `cat /etc/sudoers`, each `/etc/sudoers.d/*` | no (needs root) |
| sudo-ssh | `ls -la /etc/sudoers.d`, `cat /etc/pam.d/sudo`, `sudo_local`, `grep -n pam_tid`, `cat /etc/ssh/sshd_config` and drop-ins, authorized_keys (type/comment only), `ls -la ~/.ssh` | yes |
| sudo-ssh | `sshd -T` | no (needs root) |
| biometrics-unlock | `bioutil -c` | yes (count of enrolled templates; 0 on ASIAGO for uid 501) |
| biometrics-unlock | `bioutil -r`, `bioutil -rs` | no (denied here) |
| biometrics-unlock | Apple Watch unlock | by hand |
| software | `softwareupdate -l` | no (skipped by `--offline`, needs network) |
| software | `brew services list` | yes (as a normal user; brew refuses root) |
| software | `codesign -dv` and `spctl -a -vv` for each app | codesign yes; `spctl -a -vv` returned "internal error in Code Signing subsystem" in the sandbox, so unproven |

## Undo

There is nothing to undo. Delete the bundle file when done; it holds sudoers contents, listening ports and key comments, so treat it as private.
