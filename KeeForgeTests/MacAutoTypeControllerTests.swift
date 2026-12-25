#if os(macOS)
import AppKit
import Carbon.HIToolbox
import CryptoKit
import KDBXXML
import XCTest
@testable import KeeForge

/// Auto-Type against a real session, with the keyboard, the other apps and time replaced: no key is posted.
@MainActor
final class MacAutoTypeControllerTests: XCTestCase {
    private let target: pid_t = 4_242
    private var keyboard = RecordingKeyboard()
    private var gate = SecretAccessGateHarness(gracePeriod: .alwaysAsk)
    private var frontApp: pid_t = 0
    private var activated: [pid_t] = []
    private var appsRefuseTheFront = false
    private var slept = Duration.zero
    private var onSleep: () -> Void = {}
    private var notices: [MacAutoTypeNotice] = []
    private var switches = 0
    private var aborts = 0
    private var returnsToTarget: Bool?

    // MARK: - Typing

    func testTypesTheLoginIntoTheAppThatWasInFront() async throws {
        let (session, entry) = try await makeSession()
        let controller = makeController()
        XCTAssertEqual(controller.commandTitle, String(localized: "Auto-Type"))
        controller.appDidActivate(target, isRegular: true)
        controller.appDidActivate(99, isRegular: false)
        controller.appDidActivate(ProcessInfo.processInfo.processIdentifier, isRegular: true)

        XCTAssertEqual(controller.commandTitle, String(localized: "Auto-Type into \("Terminal")"))
        await type(entry, in: session, with: controller)

        XCTAssertEqual(keyboard.typed, "me⇥s3cret{⏎")
        XCTAssertEqual(activated, [target], "Neither an agent nor KeeForge itself is where the user was")
        XCTAssertEqual(gate.promptReasons.count, 1, "The login waits on the device-owner gate")
        XCTAssertEqual([switches, aborts], [1, 0])
        XCTAssertEqual(notices, [])
    }

    func testTheEntrysOwnSequenceIsTypedWithItsValues() async throws {
        let (session, entry) = try await makeSession(
            autoType: "<DefaultSequence>{TITLE} {URL} {NOTES} {S:PIN} {REF:U@T:Mail} {T-CONV:/{TITLE}/upper/} {S:Gone}{USERNAME}</DefaultSequence>"
        ) {
            $0.url = "example.org"
            $0.notes = "n"
            $0.customFields = ["PIN": "12"]
            $0.protectedStringKeys = ["PIN"]
        }
        await type(entry, in: session, target: target)
        XCTAssertEqual(keyboard.typed, "Mail example.org n 12 me MAIL me")
    }

    func testAnUnknownItemTypesNothing() async throws {
        let (session, entry) = try await makeSession(autoType: "<DefaultSequence>{USERNAME}{BEEP {TITLE}}</DefaultSequence>")
        await type(entry, in: session, target: target)
        XCTAssertEqual(notices, [.sequence(.unsupported("{BEEP {TITLE}}"))])
        XCTAssertEqual(keyboard.typed, "")
        XCTAssertEqual([switches, aborts], [0, 1])
        XCTAssertEqual(activated, [])
    }

    func testACodeIsTypedAndAnEntryWithoutOneSkipsIt() async throws {
        let sequence = "<DefaultSequence>{USERNAME}{TOTP}</DefaultSequence>"
        let (session, entry) = try await makeSession(autoType: sequence)
        await type(entry, in: session, target: target)
        XCTAssertEqual(keyboard.typed, "me")

        let key = try XCTUnwrap(session.sessionKey)
        var coded = entry
        coded.totpConfig = TOTPConfig(secret: try .encrypt("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ", using: key))
        XCTAssertEqual(session.autoTypeValue(of: "{TOTP}", for: coded, at: Date(timeIntervalSince1970: 59)), "287082")
    }

    func testAResolvedValueIsNeverReadAsKeys() async throws {
        let (session, entry) = try await makeSession { $0.username = "{TITLE}{TAB}^a+{ENTER}{{}" }
        await type(entry, in: session, target: target)
        XCTAssertEqual(keyboard.typed, "Mail{TAB}^a+{ENTER}{{}⇥s3cret{⏎")
        XCTAssertEqual(notices, [])
    }

    // MARK: - Refusals

    func testNothingIsTypedWithoutThePermission() async throws {
        let (session, entry) = try await makeSession()
        keyboard.isPermitted = false
        await type(entry, in: session, target: target)
        XCTAssertEqual(notices, [.permissionNeeded])
        XCTAssertEqual(keyboard.typed, "")
        XCTAssertEqual(gate.promptReasons, [], "No authentication for something that cannot run")
        XCTAssertEqual(returnsToTarget, false, "System Settings stays in front")
        XCTAssertEqual(keyboard.permissionRequests, 0, "Asking macOS is the alert's step")
    }

    func testADeclinedPromptTypesNothingAndHandsFocusBack() async throws {
        let (session, entry) = try await makeSession()
        gate.promptSucceeds = false
        await type(entry, in: session, target: target)
        XCTAssertEqual(keyboard.typed, "")
        XCTAssertEqual(notices, [])
        XCTAssertEqual([switches, aborts], [0, 1])
        XCTAssertEqual(returnsToTarget, true)
    }

    func testAutoTypeTurnedOffTypesNothing() async throws {
        let (session, entry) = try await makeSession(autoType: "<Enabled>False</Enabled>")
        await type(entry, in: session, target: target)
        XCTAssertEqual(notices, [.unavailable(.disabledForEntry)])
        XCTAssertEqual(keyboard.typed, "")
    }

    func testWithoutAnotherAppThereIsNowhereToType() async throws {
        let (session, entry) = try await makeSession()
        await type(entry, in: session)
        XCTAssertEqual(notices, [.noTarget])
        XCTAssertEqual(gate.promptReasons, [])
    }

    func testAnAppThatNeverComesForwardGetsNothing() async throws {
        let (session, entry) = try await makeSession()
        appsRefuseTheFront = true
        await type(entry, in: session, target: target)
        XCTAssertEqual(notices, [.couldNotSwitch])
        XCTAssertEqual(keyboard.typed, "")
        XCTAssertGreaterThanOrEqual(slept, MacAutoTypeController.activationTimeout)
    }

    func testADatabaseThatLocksOnTheWayTypesNothing() async throws {
        let (session, entry) = try await makeSession()
        onSleep = { session.lockRequest(force: true) }
        await type(entry, in: session, target: target)
        XCTAssertEqual(notices, [.locked])
        XCTAssertEqual(keyboard.typed, "")
    }

    // MARK: - Stopping halfway

    func testTypingStopsWhenAnotherAppComesForward() async throws {
        let (session, entry) = try await makeSession()
        keyboard.onKey = { [unowned self] in if keyboard.typed == "me⇥s3" { frontApp = 7 } }
        await type(entry, in: session, target: target)
        XCTAssertEqual(keyboard.typed, "me⇥s3")
        XCTAssertEqual(notices, [.interrupted])
    }

    func testTypingStopsWhenTheDatabaseLocks() async throws {
        let (session, entry) = try await makeSession()
        keyboard.onKey = { [unowned self] in if keyboard.typed == "me" { session.lockRequest(force: true) } }
        await type(entry, in: session, target: target)
        XCTAssertEqual(keyboard.typed, "me")
        XCTAssertEqual(notices, [.interrupted])
    }

    func testEscapeStopsTypingEvenDuringAWait() async throws {
        let (session, entry) = try await makeSession(autoType: "<DefaultSequence>a{DELAY 5000}b</DefaultSequence>")
        var naps = 0
        keyboard.onKey = { [unowned self] in
            onSleep = { [unowned self] in
                naps += 1
                keyboard.isEscapeHeld = naps == 3
            }
        }
        await type(entry, in: session, target: target)
        XCTAssertEqual(keyboard.typed, "a")
        XCTAssertEqual(notices, [.interrupted])
        XCTAssertLessThan(slept, .seconds(1))
    }

    func testTheShortcutsModifiersAreReleasedFirst() async throws {
        let (session, entry) = try await makeSession()
        keyboard.isModifierHeld = true
        var naps = 0
        onSleep = { [unowned self] in
            naps += 1
            XCTAssertEqual(keyboard.typed.isEmpty, naps <= 5)
            if naps == 5 { keyboard.isModifierHeld = false }
        }
        await type(entry, in: session, target: target)
        XCTAssertEqual(keyboard.typed, "me⇥s3cret{⏎")
    }

    func testOnlyOneLoginIsTypedAtATime() async throws {
        let (session, entry) = try await makeSession()
        let controller = makeController()
        let first = controller.type(entryID: entry.id, in: session, target: target)
        XCTAssertNil(controller.type(entryID: entry.id, in: session, target: target))
        await first?.value
        XCTAssertEqual(keyboard.typed, "me⇥s3cret{⏎")
    }

    // MARK: - What the user is told

    func testTheAlertSaysWhenThePermissionMayBeStale() throws {
        let first = try XCTUnwrap(MacAutoTypeAlerts.content(for: .permissionNeeded, hasAskedForPermission: false))
        let later = try XCTUnwrap(MacAutoTypeAlerts.content(for: .permissionNeeded, hasAskedForPermission: true))
        XCTAssertTrue(first.opensSettings && later.opensSettings)
        XCTAssertNotEqual(first.message, later.message)
        XCTAssertNil(MacAutoTypeAlerts.content(for: .interrupted, hasAskedForPermission: true),
                     "An alert would take the front from the app the user went to")
        let unsupported = MacAutoTypeAlerts.content(for: .sequence(.unsupported("{BEEP}")), hasAskedForPermission: true)
        XCTAssertEqual(unsupported?.message.contains("{BEEP}"), true)
    }

    // MARK: - The keyboard

    func testTheRealKeyboardFindsTheKeysOfShortcuts() throws {
        let keyboard = AutoTypeEventKeyboard()
        let codes = "abcdefghijklmnopqrstuvwxyz".map { keyboard.keyCode(for: $0) }
        XCTAssertFalse(codes.contains(nil))
        XCTAssertEqual(Set(codes).count, 26)
        XCTAssertEqual(keyboard.keyCode(for: "A"), keyboard.keyCode(for: "a"))
        XCTAssertNil(keyboard.keyCode(for: "ж"))
    }

    /// The real events, handed to text fields of an own window instead of posted.
    func testTheRealEventsFillFieldsWhateverTheLayout() throws {
        let keyboard = AutoTypeEventKeyboard()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let name = NSTextField(frame: NSRect(x: 0, y: 50, width: 300, height: 24))
        let password = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        name.stringValue = "left over"
        for field in [name, password] { window.contentView?.addSubview(field) }
        name.nextKeyView = password
        XCTAssertTrue(window.makeFirstResponder(name))

        let plan = try AutoTypePlan(sequence: "{CLEARFIELD}{USERNAME}{TAB}{PASSWORD}{LEFT}+{LEFT}x",
                                    value: { name, _ in name == "{USERNAME}" ? "Ünï жシ👨‍👩‍👧+a" : "p{W^d" },
                                    keyCode: keyboard.keyCode)
        for action in plan.actions {
            let events = switch action {
            case .type(let character): keyboard.events(typing: character)
            case .press(let code, let modifiers): keyboard.events(pressing: code, modifiers)
            case .wait, .keyDelay: [CGEvent]()
            }
            XCTAssertEqual(events.map(\.type), [.keyDown, .keyUp])
            for event in events where event.type == .keyDown {
                let received = try XCTUnwrap(NSEvent(cgEvent: event))
                // Posting fills in what a key without text of its own stands for; an event never posted needs it here.
                window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: received.modifierFlags, timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: received.characters ?? "",
                    charactersIgnoringModifiers: received.charactersIgnoringModifiers ?? "", isARepeat: false,
                    keyCode: received.keyCode
                )))
            }
        }

        XCTAssertEqual(name.stringValue, "Ünï жシ👨‍👩‍👧+a")
        XCTAssertEqual(password.stringValue, "p{Wxd", "Shift and Left select the character x replaces")
    }

    // MARK: - Support

    private func type(_ entry: KPEntry, in session: DatabaseViewModel, target: pid_t? = nil,
                      with controller: MacAutoTypeController? = nil) async {
        let controller = controller ?? makeController()
        await controller.type(entryID: entry.id, in: session, target: target,
                              willSwitch: { self.switches += 1 }, didAbort: {
                                  self.aborts += 1
                                  self.returnsToTarget = $0
                              })?.value
    }

    private func makeController() -> MacAutoTypeController {
        let controller = MacAutoTypeController(keyboard: keyboard, desktop: MacAutoTypeDesktop(
            isInFront: { [unowned self] in frontApp == $0 },
            activate: { [unowned self] in
                activated.append($0)
                if appsRefuseTheFront == false { frontApp = $0 }
            },
            activateKeeForge: {},
            appName: { $0 == 4_242 ? "Terminal" : nil },
            sleep: { [unowned self] in
                slept += $0
                onSleep()
            }
        ))
        controller.onNotice = { [unowned self] in notices.append($0) }
        return controller
    }

    private func makeSession(
        autoType: String? = nil, configure: (inout KPEntry) -> Void = { _ in }
    ) async throws -> (DatabaseViewModel, KPEntry) {
        let key = SymmetricKey(size: .bits256)
        var entry = KPEntry(title: "Mail", username: "me", password: try .encrypt("s3cret{", using: key))
        if let autoType {
            entry.unknownXML = OpaqueXMLNodes(nodes: [.init(insertionIndex: 0, xml: "<AutoType>\(autoType)</AutoType>")])
        }
        configure(&entry)
        let root = KPGroup(name: "Root", groups: [KPGroup(name: "Work", entries: [entry])])
        let session = try await TestDatabaseSupport.makeUnlockedSession(root: root, key: key, secretAccess: gate.gate,
                                                                        bundle: Bundle(for: Self.self))
        addTeardownBlock { @MainActor in session.lockRequest(force: true) }
        return (session, entry)
    }
}

/// Writes down what it is told to press: ⇥ for Tab, ⏎ for Return.
@MainActor
final class RecordingKeyboard: AutoTypeKeyboard {
    var isPermitted = true
    var isModifierHeld = false
    var isEscapeHeld = false
    var onKey: () -> Void = {}
    private(set) var permissionRequests = 0
    private(set) var typed = ""

    func requestPermission() { permissionRequests += 1 }
    func keyCode(for character: Character) -> UInt16? { nil }

    func type(_ character: Character) {
        typed.append(character)
        onKey()
    }

    func press(_ keyCode: UInt16, _ modifiers: AutoTypeModifiers) {
        typed += [kVK_Tab: "⇥", kVK_Return: "⏎"][Int(keyCode)] ?? "?"
        onKey()
    }
}
#endif
