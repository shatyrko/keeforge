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
- A local database is reloaded as soon as another program changed its file, with
  nothing unsaved and no editor open, keeping selection, search and scroll position.
- Two copies of a database with different attachments can be merged.
- An entry changed in both copies is merged field by field, not taken whole from one.
- File ▸ Merge From File… merges another database file into the open one (Mac).
- A file moved into Syncthing's `.stversions` counts as deleted.
- A write-protected database file is refused before a save starts.
- Large list changes reload the list instead of animating row by row.
- YubiKey challenge-response on the Mac over USB, taken from an upstream draft
  and reviewed: unlock, save, create, change the master key, and merge or reload
  a file KeePassXC saved meanwhile.
- YubiKey over USB on the Mac, from upstream's draft pull request 349 with
  further fixes: unlock, save, create, and add or remove the key.
- Merge From File…, merging when attachments differ, combining edits of one
  entry made on two devices, and showing another program's save at once.
- Steam codes, a verification code as a QR code, Ed25519 and RSA passkeys, and
  the other KeePass placeholders.
- Favorites, deleting old versions, own images as icons, and a manual order.
- Entry types in the sidebar, shared with KeePassWM, with own types.
- SSH keys with a passphrase, a question before the SSH agent signs, Auto-Type,
  and Large Type that fills the screen, also from the password generator.
- Search in custom fields, and in one field at a time (`user:`, `url:`, `tag:`).
- A password report for weak, reused and expiring passwords (Mac), and a strength
  rating that knows common words and patterns, as KeePassXC's does.
- A check for leaked passwords with Have I Been Pwned, only on request (Mac).
- Import Passwords… reads Proton Pass, Bitwarden, 1Password and any CSV file (Mac).
- Export Unencrypted… writes a readable CSV, HTML or KeePass XML file (Mac).
- Four fixes from upstream's main branch after 1.24.0.

## Building the Mac app

Start the "Release Mac app" workflow (`.github/workflows/build-mac.yml`) by hand
on `main`. It builds the app, runs the unit tests and, when both succeed,
publishes a release with the app. `project-self-built.yml` describes that build: it is
signed without an Apple team, so Touch ID unlock, system AutoFill, the browser
extension link and saved WebDAV or FTP passwords do not work in it. A YubiKey
does, once KeeForge is allowed under System Settings > Privacy & Security >
Input Monitoring. macOS ties that permission to one exact build, so expect to
remove KeeForge from the list and allow it again after an update.

## Taking updates from upstream

By hand, after reading the changes: `git fetch upstream`, then merge or
cherry-pick. `upstream` is never merged automatically.
