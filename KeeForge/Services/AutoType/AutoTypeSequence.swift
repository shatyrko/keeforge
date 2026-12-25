#if os(macOS)
import Carbon.HIToolbox
import Foundation

struct AutoTypeModifiers: OptionSet, Hashable, Sendable {
    let rawValue: Int
    static let shift = AutoTypeModifiers(rawValue: 1)
    static let control = AutoTypeModifiers(rawValue: 2)
    static let option = AutoTypeModifiers(rawValue: 4)
    static let command = AutoTypeModifiers(rawValue: 8)
}

/// A KeePass Auto-Type sequence, such as `{USERNAME}{TAB}{PASSWORD}{ENTER}`, split into its items.
///
/// The syntax is what KeePassXC reads on a Mac: `+` Shift, `^` Control, `%` Option and `#` Command
/// apply to the next key or character only, and parentheses and `~` are plain characters.
struct AutoTypeSequence: Equatable, Sendable {
    enum Item: Equatable, Sendable {
        case character(Character, AutoTypeModifiers)
        /// A virtual key code, pressed `count` times.
        case key(UInt16, AutoTypeModifiers, count: Int)
        case wait(milliseconds: Int)
        case keyDelay(milliseconds: Int)
        case clearField
        /// Anything else in braces, as written, for the value lookup.
        case placeholder(String)
    }

    enum ParseError: Error, Equatable {
        case unmatchedBrace
        /// A repeat count or a delay past its limit.
        case outOfRange(String)
    }

    static let maximumRepeatCount = 100
    static let maximumWait = 10_000
    static let maximumKeyDelay = 500

    let items: [Item]

    init(parsing text: String) throws(ParseError) {
        var items: [Item] = []
        var rest = Substring(text)
        while let first = rest.first {
            var modifiers: AutoTypeModifiers = []
            // A modifier sign with nothing after it is a plain character.
            while let sign = rest.first, let modifier = Self.modifierSigns[sign], rest.count > 1 {
                modifiers.insert(modifier)
                rest.removeFirst()
            }
            let next = rest.first ?? first
            guard next == "{" else {
                guard next != "}" else { throw .unmatchedBrace }
                items.append(.character(next, modifiers))
                rest.removeFirst()
                continue
            }
            let braced = try Self.bracedItem(at: rest)
            rest = rest[braced.endIndex...]
            if let item = try Self.item(String(braced), modifiers) { items.append(item) }
        }
        self.items = items
    }

    private static let modifierSigns: [Character: AutoTypeModifiers] = [
        "+": .shift, "^": .control, "%": .option, "#": .command,
    ]

    /// The text from `{` to its own closing brace; `{{}` and `{}}` are the braces themselves.
    private static func bracedItem(at text: Substring) throws(ParseError) -> Substring {
        if text.hasPrefix("{{}") || text.hasPrefix("{}}") { return text.prefix(3) }
        var depth = 0
        for index in text.indices {
            if text[index] == "{" { depth += 1 }
            if text[index] == "}" { depth -= 1 }
            if depth == 0 { return text[...index] }
        }
        throw .unmatchedBrace
    }

    private static func item(_ braced: String, _ modifiers: AutoTypeModifiers) throws(ParseError) -> Item? {
        let body = String(braced.dropFirst().dropLast())
        var name = body.lowercased()
        var count: Int?
        if let space = body.lastIndex(of: " "), let number = Int(body[body.index(after: space)...]), number >= 0 {
            name = body[..<space].trimmingCharacters(in: .whitespaces).lowercased()
            count = number
        }

        if let key = keys[name] {
            let count = count ?? 1
            guard count <= maximumRepeatCount else { throw .outOfRange(braced) }
            return .key(UInt16(key), modifiers, count: count)
        }
        if let character = characters[name], count == nil {
            return .character(character, modifiers)
        }
        if name == "delay", let count {
            guard count <= maximumWait else { throw .outOfRange(braced) }
            return .wait(milliseconds: count)
        }
        if name.hasPrefix("delay="), let delay = Int(name.dropFirst("delay=".count)) {
            guard (0...maximumKeyDelay).contains(delay) else { throw .outOfRange(braced) }
            return .keyDelay(milliseconds: delay)
        }
        if name == "clearfield" { return .clearField }
        // KeePass's comment, `{C:…}`.
        if name.hasPrefix("c:") { return nil }
        return .placeholder(braced)
    }

    private static let characters: [String: Character] = [
        "{": "{", "}": "}", "(": "(", ")": ")", "[": "[", "]": "]", "+": "+", "%": "%", "^": "^", "~": "~", "#": "#",
        "leftbrace": "{", "rightbrace": "}", "leftparen": "(", "rightparen": ")",
        "add": "+", "subtract": "-", "multiply": "*", "divide": "/",
        "numpad0": "0", "numpad1": "1", "numpad2": "2", "numpad3": "3", "numpad4": "4",
        "numpad5": "5", "numpad6": "6", "numpad7": "7", "numpad8": "8", "numpad9": "9",
    ]

    private static let keys: [String: Int] = [
        "tab": kVK_Tab, "enter": kVK_Return, "space": kVK_Space, "esc": kVK_Escape,
        "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
        "backspace": kVK_Delete, "bs": kVK_Delete, "bksp": kVK_Delete,
        "delete": kVK_ForwardDelete, "del": kVK_ForwardDelete,
        "home": kVK_Home, "end": kVK_End, "pgup": kVK_PageUp, "pgdn": kVK_PageDown, "pgdown": kVK_PageDown,
        // A Mac keyboard has Help where others have Insert.
        "insert": kVK_Help, "ins": kVK_Help, "help": kVK_Help,
        "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6, "f7": kVK_F7,
        "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12, "f13": kVK_F13,
        "f14": kVK_F14, "f15": kVK_F15, "f16": kVK_F16,
    ]
}

/// What typing a sequence comes down to, with every value looked up: nothing in it can fail.
struct AutoTypePlan: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        /// Typed as itself, whatever the keyboard layout.
        case type(Character)
        case press(UInt16, AutoTypeModifiers)
        case wait(milliseconds: Int)
        case keyDelay(milliseconds: Int)
    }

    enum PlanError: Error, Equatable {
        case unmatchedBrace
        /// The item as the sequence writes it, never a value.
        case unsupported(String)
        case tooLong
    }

    /// The value of a placeholder such as `{USERNAME}` or `{S:PIN}`, given as written, for a moment
    /// `after` seconds from now; nil for one it does not know.
    typealias ValueLookup = (_ placeholder: String, _ after: TimeInterval) -> String?

    static let defaultKeyDelay = 20
    static let maximumLength = 5_000

    private(set) var actions: [Action] = []

    /// `keyCode` answers which key types a character, for a shortcut such as `#a`.
    init(sequence: String, value: ValueLookup, keyCode: (Character) -> UInt16?) throws(PlanError) {
        let items: [AutoTypeSequence.Item]
        do {
            items = try AutoTypeSequence(parsing: sequence).items
        } catch {
            switch error {
            case .unmatchedBrace: throw .unmatchedBrace
            case .outOfRange(let item): throw .unsupported(item)
            }
        }

        var elapsed = 0
        var keyDelay = Self.defaultKeyDelay
        for item in items {
            let start = actions.count
            switch item {
            case .character(let character, let modifiers):
                if modifiers.isEmpty {
                    actions.append(.type(character))
                } else {
                    guard let code = keyCode(character) else { throw .unsupported(String(character)) }
                    actions.append(.press(code, modifiers))
                }
            case .key(let code, let modifiers, let count):
                actions += Array(repeating: .press(code, modifiers), count: count)
            case .wait(let milliseconds):
                actions.append(.wait(milliseconds: milliseconds))
                elapsed += milliseconds
                continue
            case .keyDelay(let milliseconds):
                actions.append(.keyDelay(milliseconds: milliseconds))
                keyDelay = milliseconds
                continue
            case .clearField:
                actions += [
                    .press(UInt16(kVK_LeftArrow), .command),
                    .press(UInt16(kVK_RightArrow), [.command, .shift]),
                    .press(UInt16(kVK_Delete), []),
                ]
            case .placeholder(let placeholder):
                guard let value = value(placeholder, TimeInterval(elapsed) / 1000) else { throw .unsupported(placeholder) }
                guard value.count <= Self.maximumLength else { throw .tooLong }
                actions += value.map(Self.action(typing:))
            }
            elapsed += (actions.count - start) * keyDelay
            guard actions.count <= Self.maximumLength else { throw .tooLong }
        }
    }

    private static func action(typing character: Character) -> Action {
        if character.isNewline { return .press(UInt16(kVK_Return), []) }
        return character == "\t" ? .press(UInt16(kVK_Tab), []) : .type(character)
    }
}
#endif
