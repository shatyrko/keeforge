#if os(macOS)
import AppKit
import Carbon.HIToolbox

/// Presses keys in the app in front. `AutoTypeEventKeyboard` is the real one; tests record.
@MainActor
protocol AutoTypeKeyboard: AnyObject {
    /// Whether macOS lets KeeForge press keys in other apps. Asking shows nothing.
    var isPermitted: Bool { get }
    /// Puts KeeForge on the list the user allows it from; macOS may show its own prompt.
    func requestPermission()
    /// Whether the user still holds a modifier key, usually from the shortcut that started this.
    var isModifierHeld: Bool { get }
    var isEscapeHeld: Bool { get }
    func keyCode(for character: Character) -> UInt16?
    func type(_ character: Character)
    func press(_ keyCode: UInt16, _ modifiers: AutoTypeModifiers)
}

/// Keyboard events through Core Graphics, which a sandboxed app may post once the user allows it
/// under Privacy & Security → Accessibility.
@MainActor
final class AutoTypeEventKeyboard: AutoTypeKeyboard {
    private static let modifierFlags: CGEventFlags = [
        .maskShift, .maskControl, .maskAlternate, .maskCommand, .maskAlphaShift, .maskSecondaryFn,
    ]

    /// Private, so a key the user holds does not reach into the events.
    private lazy var source = CGEventSource(stateID: .privateState)

    var isPermitted: Bool { CGPreflightPostEventAccess() }
    func requestPermission() { CGRequestPostEventAccess() }

    var isModifierHeld: Bool {
        CGEventSource.flagsState(.hidSystemState)
            .isDisjoint(with: [.maskShift, .maskControl, .maskAlternate, .maskCommand]) == false
    }

    var isEscapeHeld: Bool { CGEventSource.keyState(.hidSystemState, key: CGKeyCode(kVK_Escape)) }

    func type(_ character: Character) {
        for event in events(typing: character) { event.post(tap: .cgSessionEventTap) }
    }

    func press(_ keyCode: UInt16, _ modifiers: AutoTypeModifiers) {
        for event in events(pressing: keyCode, modifiers) { event.post(tap: .cgSessionEventTap) }
    }

    /// The character travels in the event itself, so the keyboard layout does not matter.
    func events(typing character: Character) -> [CGEvent] {
        let text = Array(String(character).utf16)
        return keyPress(0) { event in
            event.flags = []
            event.keyboardSetUnicodeString(stringLength: text.count, unicodeString: text)
        }
    }

    func events(pressing keyCode: UInt16, _ modifiers: AutoTypeModifiers) -> [CGEvent] {
        var wanted: CGEventFlags = []
        if modifiers.contains(.shift) { wanted.insert(.maskShift) }
        if modifiers.contains(.control) { wanted.insert(.maskControl) }
        if modifiers.contains(.option) { wanted.insert(.maskAlternate) }
        if modifiers.contains(.command) { wanted.insert(.maskCommand) }
        // Arrow and function keys come with flags of their own, which stay.
        let isFunctionKey = Self.functionKeyCodes.contains(Int(keyCode))
        return keyPress(keyCode) { event in
            let own = isFunctionKey ? event.flags.intersection([.maskSecondaryFn, .maskNumericPad]) : []
            event.flags = event.flags.subtracting(Self.modifierFlags).union(own).union(wanted)
        }
    }

    private func keyPress(_ keyCode: UInt16, configure: (CGEvent) -> Void) -> [CGEvent] {
        [true, false].compactMap { isDown in
            let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: isDown)
            event.map(configure)
            return event
        }
    }

    private static let functionKeyCodes: Set<Int> = [
        kVK_UpArrow, kVK_DownArrow, kVK_LeftArrow, kVK_RightArrow, kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown,
        kVK_ForwardDelete, kVK_Help, kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9,
        kVK_F10, kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16,
    ]

    /// Looked up in the layout macOS itself uses for shortcuts when the current one has no Latin letters.
    func keyCode(for character: Character) -> UInt16? {
        guard let input = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(input, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        let wanted = character.lowercased()
        return data.withUnsafeBytes { bytes in
            guard let layout = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return nil }
            return (UInt16(0)..<UInt16(kVK_ANSI_KeypadDecimal)).first { code in
                var deadKeys: UInt32 = 0
                var length = 0
                var units = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                                            OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeys,
                                            units.count, &length, &units)
                return status == noErr && length > 0 && String(utf16CodeUnits: units, count: length) == wanted
            }
        }
    }
}
#endif
