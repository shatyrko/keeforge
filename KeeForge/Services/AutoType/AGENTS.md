# Auto-Type

**Scope:** typing an entry's login into the app in front, macOS only. Every file here is `#if os(macOS)` and excluded from the iOS target in `../../../project.yml`; none is on the AutoFill allow-lists.

## Ownership

- `AutoTypeSequence.swift`: the KeePass sequence syntax as KeePassXC reads it on a Mac (`AutoTypeSequence`), and the keys it comes down to (`AutoTypePlan`). Pure.
- `AutoTypeSettings.swift`: which sequence an entry has, or why it has none, read from the entry's `AutoType` and its groups' `DefaultAutoTypeSequence` and `EnableAutoType`. Those stay opaque XML that the writer emits unchanged; nothing here writes them. `DatabaseViewModel.autoTypeValue(of:for:at:)` is the one value lookup, through `FieldReferenceResolver`.
- `AutoTypeKeyboard.swift`: the seam to Core Graphics keyboard events, and the permission for them.
- `MacAutoTypeController.swift`: one request at a time, from the gate to the last key. `MacAutoTypeController.shared` serves the main menu, the entry row menu and the quick search; its notices are shown by `../../../KeeForgeMac/App/MacAutoTypeAlerts.swift`.

## Invariants

- Values are read only after the session's `SecretAccessGate`, with the lock cycle and content rechecked. They live in the plan until the typing ends and go nowhere else: no clipboard, no log, no notice. A notice may name the sequence's own item, never a value.
- A plan is complete before the target comes forward: an item KeeForge does not know refuses the whole sequence. A value is typed as text and never read as a sequence.
- Before every key, and during every wait, the target must be in front with no KeeForge panel holding the keyboard, the same unlock must still hold with no lock pending, and Escape must be up. Otherwise the typing stops; it never resumes.
- Characters travel as Unicode in the event, so the keyboard layout does not matter; events come from a private source, so a modifier the user still holds does not reach into them.
- No window titles: the Accessibility API is closed to a sandboxed app, so an entry's window associations are ignored. Posting events is allowed after `CGRequestPostEventAccess`. macOS ties that permission to the app's signature, so an ad-hoc signed build loses it with every new build.
- Tests never post an event: they use a recording `AutoTypeKeyboard`, or hand the real events to a window of their own.

## Tests

`AutoTypeSequenceTests` (syntax, plan, settings), `MacAutoTypeControllerTests` (gate, refusals, stopping, the real events), and the quick search's part in `MacQuickAccessControllerTests`.
