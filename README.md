# Cask Upgrader

A small native Mac app that runs `brew upgrade --cask --greedy` and shows what is happening.
Not affiliated with Homebrew.

## Why use it?
If you install your Mac apps with Homebrew, `brew upgrade --cask --greedy` keeps all of them current, including apps that normally update themselves (Chrome, Slack, Zoom…). Cask Upgrader puts that command in a window, so you can see and control what happens:

- **See before you upgrade.** It lists every outdated app with its old and new version. Untick anything you want to leave alone.
- **Follow the progress.** A progress bar shows how far along it is ("3 of 7 · upgrading firefox"), with a tick or cross per app and a live log. The log is also saved to a file, for when something fails.
- **Password prompts just work.** When an app needs your admin password, you get a normal macOS password box instead of a stuck Terminal prompt. The password goes straight to `sudo` and is never stored.
- **No false alarms from fonts.** Fonts and other casks without a version number always look "outdated" to Homebrew. The app puts them in their own group, unticked, so they don't get in the way.

**Trade-offs, honestly:**
- One Terminal command does the same job. This app adds visibility and convenience, not new powers.
- Progress counts apps, not megabytes. Homebrew doesn't report an overall percentage.
- The app isn't signed by Apple or notarized, so you build it yourself from source. It takes about a minute (see below).

## What it does
1. On launch it runs `brew update` (you can untick this) and then `brew outdated --cask --greedy --json=v2`.
2. It lists every outdated app with installed version → new version. Untick any you want to skip.
3. **Upgrade** runs `brew upgrade --cask --greedy <the ticked casks>`, so brew upgrades exactly what the list shows.
4. While it runs you see a progress bar (*3 of 7 · upgrading firefox*), the current step (fetching, installing…), a tick or cross per app, and the full colour-coded log.
5. At the end you get a summary (upgraded, failed, time taken). The log is saved to `~/Library/Logs/CaskUpgrader/`.

**Casks without a version number** (most fonts use `version :latest`) are always reported as outdated by `brew outdated --greedy`, even right after reinstalling. The app lists them in a separate "No version info" group, unticked by default. Tick them if you want to reinstall them.

**Password prompts:** some casks (Zoom, Office, drivers…) need an admin password. The app sets `SUDO_ASKPASS` to a small helper (`askpass.sh`), so Homebrew runs `sudo -A` and macOS shows a normal password dialog. Your password goes straight to `sudo`; the app never sees, stores or logs it. Cancel (or no answer within 3 minutes) makes only that cask fail. A wrong password is asked again, up to 3 times.

**Stop** sends Ctrl-C to Homebrew, like in Terminal. Stopping mid-install can leave that one app half-updated; run the upgrade again to fix it. Stopping during `brew update` can take up to 10 seconds.

## Build and install (about 1 minute)
Needs macOS 13 Ventura or newer and the Xcode Command Line Tools (Homebrew already installed these).
The app is ad-hoc signed and not notarized, which is why you build it yourself rather than download a binary.

```bash
git clone https://github.com/johvande/cask-upgrader.git
cd cask-upgrader
bash build.sh --install          # builds and copies to /Applications (quits a running copy first)
open "/Applications/Cask Upgrader.app"
```
Use `bash build.sh` without `--install` to build in place only.

## Files
| File | Purpose |
|---|---|
| `CaskUpgrader.swift` | The whole app (SwiftUI, one file) |
| `askpass.sh` | Password dialog helper, bundled inside the app |
| `build.sh` | Compiles, makes the `.app`, signs it locally, optionally installs |

## Known limits
- Progress is per app, not per byte. Homebrew does not report an overall percentage, and it hides download progress when not run in a terminal.
- A few casks open their own installer window or ask questions; those still need you to click through.
- `--greedy` includes apps that update themselves (Chrome, Slack…), so the list is usually longer than plain `brew upgrade`.
- Saved logs contain your app list and home-folder paths (your username). Review a log before posting it publicly.

## Licence
MIT. See `LICENSE`.
