# Transfer

**Scope:** export files of other password managers, read into the preview `PasswordImportViewModel` shows. The rules that span services are in `../AGENTS.md`.

## Ownership

- `PasswordImportFile`: size limits, recognizing the format from the content (never the file name), and the preview.
- `ProtonPassImporter`, `BitwardenImporter`, `OnePasswordImporter`, `CSVTableImporter`: one format each. `ApplePasswordsCSVImporter` stays in `../../Models`, where iOS uses it alone.
- `ImportedEntry` and `ImportCollector`: what every importer fills in, field naming, attachments, and what the preview tells the user.
- `ZipArchiveReader`: archives in memory.

## Invariants

- Nothing is dropped silently. A value without a home becomes a custom field, protected when the source hides it or the importer does not know it; what cannot be imported is a skipped row or a `PasswordImportNotice`.
- An item holding a KeePass placeholder is refused, never resolved or altered.
- Archives are never extracted to disk. Sizes are checked before inflating, and entry names only select data; they are never used as paths.
- The file, its text and the archive's contents stay in memory, and only while the preview is open.
- The formats follow the exporting apps' published source. Check there before changing a key.

## Tests

`PasswordExportImportTests.swift` (formats, `ZipArchiveReaderTests`, `EntryImportBatchTests`) with made-up exports in the real layouts; `PasswordImportTests` for the Apple format and the view model.
