# YubiKey hardware checklist

Run this once per release that changes YubiKey code (`HardwareKey*`, `YubiKeyOTPHID`, `MacYubiKeyHID`, `ChallengeResponseKey`, the unlock and master-key screens). Automated tests cover everything else (`KeeForge/Services/Security/AGENTS.md`, Tests). This list covers only what needs a real key: Core NFC, IOKit and Input Monitoring, and a real touch.

Use a YubiKey 5 with HMAC-SHA1 challenge-response on slot 2, set to require touch (`ykman otp chalresp --touch --generate 2`), and slot 1 empty. You also need a KeePassXC database protected by that key (KDBX 4), and one created by KeePassXC 2.7 as KDBX 3.1.

Always test with a copy of a database, never the only one.

## Before relying on a YubiKey
- [ ] Program a second YubiKey with the same secret (`ykman otp chalresp --touch 2 <secret>`, on each key), or store the secret safely. A slot's secret cannot be read back.
- [ ] Open the test database with each of the two keys, one plugged in at a time.

## Self-built Mac app (signed without a team)
- [ ] First use asks for Input Monitoring. Allow KeeForge, quit and reopen it; the unlock then works.
- [ ] Install a newer build. If KeeForge says access is not allowed although it is on in the list, remove it there with the minus button, allow it again and reopen.

## Mac and KeePassXC on Linux, same key
- [ ] KeePassXC creates a database with password and YubiKey; KeeForge opens it, edits and saves; KeePassXC opens the result.
- [ ] KeeForge creates one (File > New Database…, Hardware key: slot 2); KeePassXC opens it.
- [ ] Database Settings > Master Key: add the key to a password-only copy, then remove it; KeePassXC opens both results.
- [ ] Save in KeePassXC while the file is open in KeeForge with nothing unsaved, then return to KeeForge: a notice offers "Open with YubiKey", and a touch shows the new version.
- [ ] The same with an unsaved edit in KeeForge: saving reports a conflict, "Merge Changes" asks for a touch and both edits are in the file. Repeat with the key unplugged: nothing is lost and "Save as Conflict Copy" works.
- [ ] Both keys plugged in: "More Than One YubiKey".
- [ ] Lock (Command-L) while the key flashes: it stops flashing.

## Mac (all builds)
- [ ] First unlock asks for Input Monitoring once. After you allow it, the picker shows "YubiKey via USB, Slot 1 (Not Set Up)" and "Slot 2 (Touch Required)".
- [ ] Unlock with slot 2: the key flashes, a touch unlocks, and Touch ID re-unlock (not in a self-built app) asks for the key again.
- [ ] Cancel during the flash: the key stops flashing and the unlock page returns.
- [ ] Unplug the key during the flash: "YubiKey Disconnected", with retry available.
- [ ] Slot 1: "YubiKey Slot Not Set Up".
- [ ] Edit, save, quit, then reopen in KeePassXC with the same key.
- [ ] Mac AutoFill in Safari (not in a self-built app): unlocks with a touch, fills, and offers no save.
- [ ] The KDBX 3.1 database opens read-only.

## iPhone (NFC)
- [ ] Unlock by holding the key to the top of the phone, then edit and save; KeePassXC opens the saved file.
- [ ] Change Master Key to add the key to a password-only database, then remove it; KeePassXC opens both results.
