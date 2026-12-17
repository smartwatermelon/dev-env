# ntfy desktop alerts (ASIAGO and MIMOLETTE)

On 2026-12-16 two runner pages reached the phone and nobody saw them: at the
desk, Andrew looks at the Macs, not the phone (dev-env#352, follow-up 3). This
tool shows the same ntfy pushes on the Macs' screens. The senders (runner
supervisors, watchdog Worker, site monitor, Dependabot digest) do not change.

**Scope: ASIAGO and MIMOLETTE only. TILSIT is out of scope by the owner's
decision (2026-12-16).**

## What it does

A LaunchAgent (`com.smartwatermelon.ntfy-desktop`) runs
`scripts/ntfy-desktop/subscribe.sh` as the login user. The script keeps one
`curl` stream open to `https://ntfy.sh/<topic>/json` and, for each message:

| Push | ntfy priority | What the Mac shows |
| --- | --- | --- |
| Page | 4 or 5 | A banner with the `Sosumi` sound, plus an alert window that stays until you click it. If the push has a link (ntfy `Click`), the alert has an **Open link** button. |
| Quiet notice ("fixed") | 1 to 3 | A banner with no sound. A link is printed in the banner text. |

- The title is the push's own title, or "Runner alert" when it has none (the
  runner pushes have none).
- A push received late (after sleep or a lost network) ends with
  "(sent HH:MM)".
- Each push shows once. The script keeps the ids it showed in
  `~/.local/state/ntfy-desktop/seen`, so a reconnect does not show old pushes
  again.
- After sleep or a network loss, the script reconnects and asks ntfy for what
  it missed, back to at most 12 hours (ntfy.sh keeps messages about 12 hours).
  A dead stream is found when no data comes for 120 seconds; ntfy sends a
  keepalive about every 45 seconds.
- The first start shows nothing from before the install.

Everything it needs ships with macOS: `/bin/bash`, `/usr/bin/curl`,
`/usr/bin/jq`, `/usr/bin/osascript`. Nothing is installed with Homebrew.

## The topic file

The topic is the secret: anyone who knows it can read and post. The script
reads it from `~/.config/ntfy-desktop/env`, mode 600, one line:

```text
NTFY_TOPIC=<topic>
```

The script refuses to start if the file is missing, has no `NTFY_TOPIC` line,
or is readable by anyone but you. The topic goes to `curl` on stdin, so it is
not in `ps`. It is never written to the plist or the log.

Optional lines in the same file:

| Line | Values | Default |
| --- | --- | --- |
| `NTFY_DESKTOP_QUIET=` | `show` (silent banner) or `skip` (show nothing) | `show` |
| `NTFY_DESKTOP_PAGE_STYLE=` | `alert` (banner + alert window) or `banner` (banner with sound only) | `alert` |
| `NTFY_DESKTOP_CATCHUP_S=` | seconds to look back after a reconnect | `43200` (12 hours) |

After you change this file, restart the agent:
`launchctl kickstart -k gui/$(id -u)/com.smartwatermelon.ntfy-desktop`.

## Install on MIMOLETTE

The runner supervisors already keep the topic in `~/.config/nos-runner/env`.
When `~/.config/ntfy-desktop/env` does not exist, the installer copies only the
`NTFY_TOPIC` line from that file into a new mode-600 file. It prints nothing
of the topic.

The clone at `~/.local/share/dev-env` is kept on `origin/main` by the runner
updater. Check that it has this change, then install:

```bash
ls /Users/andrewrich/.local/share/dev-env/scripts/ntfy-desktop/install.sh
/bin/bash /Users/andrewrich/.local/share/dev-env/scripts/ntfy-desktop/install.sh
```

If `ls` says the file does not exist, the clone is behind. Wait for the
updater, or see `docs/runbooks/nos-runner.md` section 9.

If the installer says `no ~/.config/ntfy-desktop/env`, the runner env file has
no topic line. Create the file as in the ASIAGO steps below, with the topic
from wherever you keep it.

## Install on ASIAGO

1. Copy the topic from MIMOLETTE. This prints nothing. Change
   `mimolette.local` if you reach MIMOLETTE by another name.

   ```bash
   (umask 077 && mkdir -p ~/.config/ntfy-desktop && ssh mimolette.local "grep -m1 '^NTFY_TOPIC=' ~/.config/nos-runner/env" >~/.config/ntfy-desktop/env)
   chmod 600 ~/.config/ntfy-desktop/env
   grep -c '^NTFY_TOPIC=' ~/.config/ntfy-desktop/env
   ```

   The last command must print `1`.

2. Install from your clone, after it has this change (`git -C
   /Users/andrewrich/Developer/dev-env pull` on `main`):

   ```bash
   /bin/bash /Users/andrewrich/Developer/dev-env/scripts/ntfy-desktop/install.sh
   ```

Run the installer again at any time. When the installed copy is current and
loaded, it does nothing. When the script or plist changed, it reloads the agent.

## System Settings (both Macs)

The banners come from `osascript`. macOS shows them under **Script Editor** in
System Settings > Notifications (on some versions the entry is **osascript**).

1. Send a test push (next section). If macOS asks whether Script Editor may
   send notifications, click **Allow**.
2. In System Settings > Notifications > Script Editor, turn on **Allow
   notifications** and **Play sound for notifications**.
3. Optional: set the style to **Persistent** (called **Alerts** on older
   versions) so quiet banners also stay until dismissed.

The alert window for pages does not depend on these settings: it is a window,
not a notification, so Focus and Do Not Disturb should not hide it (not yet
proven on these Macs). The banner and its sound do follow Focus.

## Test

This sends one page to the topic. It reaches the phone and both Macs. The
topic is read from the file, not typed:

```bash
topic="$(sed -n 's/^NTFY_TOPIC=//p' ~/.config/ntfy-desktop/env | sed -n 1p)"
printf 'url = "https://ntfy.sh/%s"\n' "${topic}" | curl -fsS -K - -H "Priority: 4" -H "Title: ntfy-desktop test" -H "Click: https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/ntfy-desktop.md" -d "Test page from $(hostname -s). Click Open link, then check the log." >/dev/null
unset topic
```

You should hear the sound, see a banner, and see an alert window with
**Open link** and **OK**. **Open link** opens this runbook in the browser.

For a quiet notice, send the same with `-H "Priority: 2"`: a banner, no sound,
no alert window.

## Log

```bash
tail -n 20 ~/Library/Logs/ntfy-desktop.log
launchctl print gui/$(id -u)/com.smartwatermelon.ntfy-desktop | grep -E 'state|last exit'
```

Each push logs `shown id=<id> class=<page|quiet> priority=<n>`. A reconnect logs
`stream closed (curl exit <n>); reconnecting`, or `no data for 120 s;
reconnecting` when the stream went silent (after sleep). A start logs `started` with
the settings in use. Errors start with `error:`. The log never contains the
topic or the message text.

## Uninstall

```bash
/bin/bash /Users/andrewrich/Developer/dev-env/scripts/ntfy-desktop/install.sh --uninstall
```

On MIMOLETTE use the clone at `/Users/andrewrich/.local/share/dev-env`. This
stops the agent and removes its plist and its copy of the script. It keeps
`~/.config/ntfy-desktop/env` (the topic) and `~/.local/state/ntfy-desktop`.
Delete those by hand if you want them gone.

## Known gaps

- Not proven live until the first install: that `osascript` banners and alert
  windows show from a LaunchAgent, that the alert comes to the front over
  other windows, that the sound plays, which app name System Settings lists,
  and that **Open link** opens the browser.
- After the Mac wakes, a page sent during sleep can take up to about 2.5
  minutes to show: up to 120 seconds to find the dead stream, then the
  reconnect.
- The alerts show only while you are logged in to the Mac's screen. They do
  not show on the lock screen.
- Each Mac shows its own alert. Dismissing it on one Mac does not dismiss it on
  the other or on the phone.
- Pages are not repeated. If you dismiss an alert without reading it, it is
  gone; the log and the phone still have it. Repeating pages is a separate
  decision (dev-env#352).
- One topic only. A sender that uses a different topic is not shown.
- The log has no rotation. It grows by one line per push and per reconnect.
