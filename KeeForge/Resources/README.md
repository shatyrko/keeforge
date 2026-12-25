# Resources Folder

Static app resources live here.

## Current Contents

- `Assets.xcassets` — colors and image assets
- `Theme.xcassets` — the design-system color tokens behind `../Views/Components/Theme.swift`; also compiled into both AutoFill extensions
- `LaunchScreen.storyboard` — launch screen UI
- `Localizable.xcstrings` — String Catalog (source language `en`, plus `de`, `fr`, `es`, `zh-Hans`, `zh-Hant`, `ja`, `it`, and `ru`) shared by the iOS and macOS app targets
- `InfoPlist.xcstrings` — localized Info.plist values (usage descriptions, bundle name) for both app targets
- `PrivacyInfo.xcprivacy` — Apple privacy manifest for both app targets (required-reason API declarations, no tracking); the extensions carry their own copy in `../../AutoFillExtension/`. Update it when adding required-reason API usage (UserDefaults, file timestamps, disk space, boot time, active keyboards) or any off-device data flow

## Passphrase Wordlist

`eff_large_wordlist.txt` is the unchanged 7,776-entry EFF Long Wordlist by Joseph Bonneau and the Electronic Frontier Foundation, downloaded from <https://www.eff.org/files/2016/07/18/eff_large_wordlist.txt>. It ships in the apps and both extensions, with no runtime download. EFF publishes original material under [CC BY 4.0](https://www.eff.org/copyright); attribution is also shown in Acknowledgments. `PasswordGenerator` skips its four hyphenated entries so word boundaries stay clear with a `-` separator, leaving 7,772 words. When updating the upstream list, verify its licensing and update the pinned digest and word counts in `PasswordGeneratorTests`.

## Common Words

`common_words.txt` holds the 116,342 passwords, words, names and keyboard habits that `PasswordPatterns` counts as easy to guess, each with its place among the most used of its kind. It comes from the dictionary of [zxcvbn-c](https://github.com/tsyrogit/zxcvbn-c), which merges the frequency lists of [zxcvbn](https://github.com/dropbox/zxcvbn), cut at place 30,000. Both are MIT-licensed; the notice is in Acknowledgments. The lines must stay sorted by byte (`LC_ALL=C sort`): the search relies on it. It ships in the apps and both extensions.

## Guidance

- Prefer asset-catalog additions over ad hoc image files.
- If a resource name is referenced from SwiftUI or tests, rename it carefully and update call sites together.
- App and extension plists plus entitlements live outside this folder; target wiring still happens through `../../project.yml` and the target-specific plist files.

## Catalog Mechanics

- Four catalogs: `Localizable.xcstrings` + `InfoPlist.xcstrings` here, mirrored under `../../AutoFillExtension/`; the same four also serve the macOS targets.
- The browser extension keeps its own messages in `../../BrowserExtension/_locales/`, outside these catalogs and `LocalizationTests`.
- Term translations and per-locale style live in `../../docs/i18n/glossary.md`.
- Adding a locale follows the checklist in `../../AGENTS.md` (Localization). Translated docs link back to root paths with `../../`; folder-local READMEs and the rest of the developer docs stay English-only.
