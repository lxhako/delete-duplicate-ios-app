# Windows update manager

Requirements: Python 3.10+ with Tkinter (included with standard Windows Python), GitHub CLI, Sideloadly and an authenticated GitHub account with access to this private repository.

## One-time setup (PowerShell)

```powershell
winget install --id GitHub.cli --exact
```

Reopen PowerShell after installing GitHub CLI. Then:

```powershell
gh auth login --hostname github.com --git-protocol https --web
gh auth status
cd "$env:USERPROFILE\Desktop\delete-duplicate-ios-app"
git pull --ff-only origin main
python update_manager.py
```

The updater uses GitHub CLI authentication; it never asks for or stores your Apple ID password or GitHub token. No Python packages need to be installed.

Leave automatic check/download enabled. Select **Launch when I sign in to Windows** if desired. Keep the updater running or minimized; closing it stops the checks. The startup entry launches the script from its current location, so do not move the repository without disabling and re-enabling startup.

The updater checks the successful main-branch ios-ipa.yml runs, downloads the named IPA artifact using GitHub CLI and validates the included SHA-256 checksum. It keeps builds in %LOCALAPPDATA%\DuplicateCleanerUpdater\builds. A checksum detects corruption, not a compromised repository or workflow. Old downloaded builds are retained for manual rollback. GitHub's artifacts expire after 14 days; if the current build is unavailable, rerun its workflow.

## Installing updates

Finish or cancel active scans before updating. Click **Show verified IPA**, drag the selected IPA into Sideloadly and install using the same Apple account, signing team and bundle ID as the current application. Click **Mark installed** only after Sideloadly confirms success. Installed build tracking is manual, not read from your phone. Build numbers correspond to GitHub workflow runs, not the iOS marketing version. An updater-only repository commit can also generate a new IPA with unchanged iOS code.

To enable wireless installation, pair your iPhone with the PC over USB, trust the computer, and enable Wi-Fi synchronization in iTunes or the supported Apple device-management software. Confirm the Wi-Fi device appears in Sideloadly after unplugging. Keep both devices on the same network and enable Sideloadly automatic refresh for signing renewal.

The updater does not click Sideloadly buttons, silently install IPAs, manage signing credentials or bypass iOS permissions. Sideloadly handles signing and automatic renewal independently. The updater cannot tell whether a scan is running on the iPhone.

## Disable the updater

Uncheck startup and automatic downloads, then close the window. You can remove downloaded files from %LOCALAPPDATA%\DuplicateCleanerUpdater when no update is in progress.
