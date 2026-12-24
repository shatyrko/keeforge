# About this fork

A modified version of [KeeForge](https://github.com/KeeForge/KeeForge), based on
release 1.24.0 and changed since December 2026. The license is unchanged (GPLv3).
For the official app, use the App Store or the upstream releases.

## Changes

- No automatic updates: the direct-download build definition with Sparkle is gone.
- Every verification code field is kept when saving, including a second code
  beside `otp` and KeeTrayTOTP Steam settings.
- Copied secrets stay on this Mac instead of following Universal Clipboard.
- Reading or filling a password asks for authentication again after 30 seconds
  by default, not never.
- An automatic lock that finds an entry or group half edited saves it and locks
  after 60 seconds without an answer.
- An open menu no longer holds back the inactivity lock.
- A local database is reloaded when another program changed its file, on
  returning to the app and with nothing unsaved.
- A file moved into Syncthing's `.stversions` counts as deleted.
- A write-protected database file is refused before a save starts.
- Large list changes reload the list instead of animating row by row.
- Three fixes from upstream's main branch after 1.24.0.

## Building the Mac app

`.github/workflows/build-mac.yml` builds it on GitHub and keeps it as the
`KeeForge-mac` artifact. `project-self-built.yml` describes that build: it is
signed without an Apple team, so Touch ID unlock, system AutoFill, the browser
extension link and saved WebDAV or FTP passwords do not work in it.

## Taking updates from upstream

By hand, after reading the changes: `git fetch upstream`, then merge or
cherry-pick. `upstream` is never merged automatically.
