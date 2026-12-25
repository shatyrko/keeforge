#if os(macOS)
import AppKit

/// Why nothing, or not everything, was typed.
enum MacAutoTypeNotice: Equatable {
    case permissionNeeded
    case unavailable(AutoTypeSettings.Availability)
    case sequence(AutoTypePlan.PlanError)
    /// No other app has been in front since KeeForge started.
    case noTarget
    case couldNotSwitch
    /// The database locked before the first key, as when it locks on leaving KeeForge.
    case locked
    /// Another app came forward, the database locked or the user pressed Escape halfway.
    case interrupted
}

/// What Auto-Type needs to know and do about the other apps on screen.
@MainActor
struct MacAutoTypeDesktop {
    /// Whether keys pressed now go to this app: it is in front, and no KeeForge panel over it has the keyboard.
    var isInFront: (pid_t) -> Bool
    var activate: (pid_t) -> Void
    var activateKeeForge: () -> Void
    var appName: (pid_t) -> String?
    var sleep: (Duration) async -> Void

    static let live = MacAutoTypeDesktop(
        isInFront: { NSWorkspace.shared.frontmostApplication?.processIdentifier == $0 && NSApp.keyWindow == nil },
        activate: { processID in
            guard let app = NSRunningApplication(processIdentifier: processID) else { return }
            if NSApp.isActive { NSApp.yieldActivation(to: app) }
            app.activate()
        },
        activateKeeForge: { NSApp.activate() },
        appName: { NSRunningApplication(processIdentifier: $0)?.localizedName },
        sleep: { try? await Task.sleep(for: $0) }
    )
}

/// Types an entry's login into the app that was in front before KeeForge, by pressing its keys.
///
/// The values are read only behind the device-owner gate, and before every key the target must
/// still be in front and the database unlocked, or the typing stops there. A sequence with an
/// item KeeForge cannot type is refused as a whole.
@MainActor
final class MacAutoTypeController {
    static let shared = MacAutoTypeController()

    static let activationTimeout: Duration = .seconds(2)
    static let modifierTimeout: Duration = .seconds(2)
    /// Between the app coming forward and the first key, for its window to take the keyboard back.
    static let settleDelay: Duration = .milliseconds(200)
    private static let pollInterval: Duration = .milliseconds(20)

    var onNotice: (MacAutoTypeNotice) -> Void = { _ in }
    /// The last other app in front: where the main window's command types.
    private(set) var previousApp: pid_t?

    private let keyboard: any AutoTypeKeyboard
    private let desktop: MacAutoTypeDesktop
    private var observer: NSObjectProtocol?
    private var task: Task<Void, Never>?

    init(keyboard: any AutoTypeKeyboard = AutoTypeEventKeyboard(), desktop: MacAutoTypeDesktop = .live) {
        self.keyboard = keyboard
        self.desktop = desktop
    }

    func start() {
        guard observer == nil else { return }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let processID = app.processIdentifier
            // Where the permission is given is not where the user was working.
            let isRegular = app.activationPolicy == .regular && app.bundleIdentifier != "com.apple.systempreferences"
            MainActor.assumeIsolated { self?.appDidActivate(processID, isRegular: isRegular) }
        }
    }

    /// Agents without a Dock icon, the system's authentication prompt among them, are not where the user was working.
    func appDidActivate(_ processID: pid_t, isRegular: Bool) {
        guard isRegular, processID != ProcessInfo.processInfo.processIdentifier else { return }
        previousApp = processID
    }

    /// The main window's command, naming the app it types into.
    var commandTitle: String {
        guard let previousApp, let name = desktop.appName(previousApp) else { return String(localized: "Auto-Type") }
        return String(localized: "Auto-Type into \(name)")
    }

    /// Nil while another request is still being answered or typed. `willSwitch` runs once the login
    /// may be typed and before the target comes forward. `didAbort` runs when that never happens, with
    /// whether the front may go back to the target: not while the user is sent to give the permission.
    @discardableResult
    func type(
        entryID: UUID,
        in session: DatabaseViewModel,
        target: pid_t? = nil,
        willSwitch: @escaping @MainActor () -> Void = {},
        didAbort: @escaping @MainActor (_ returnsToTarget: Bool) -> Void = { _ in }
    ) -> Task<Void, Never>? {
        guard task == nil else { return nil }
        let target = target ?? previousApp
        let task = Task {
            defer { self.task = nil }
            guard let target, let plan = await self.plan(entryID: entryID, in: session, target: target) else {
                if target == nil { onNotice(.noTarget) }
                didAbort(keyboard.isPermitted)
                return
            }
            willSwitch()
            await run(plan, into: target, isUnlocked: Self.unlockCheck(session))
        }
        self.task = task
        return task
    }

    private static func unlockCheck(_ session: DatabaseViewModel) -> @MainActor () -> Bool {
        let lockCycleID = session.lockCycleID
        return { session.state == .unlocked && session.lockCycleID == lockCycleID && session.isLockPending == false }
    }

    /// The keys to press, after the device-owner gate; nil once a notice or a declined prompt has ended it.
    private func plan(entryID: UUID, in session: DatabaseViewModel, target: pid_t) async -> AutoTypePlan? {
        let isUnlocked = Self.unlockCheck(session)
        let contentRevision = session.contentRevision
        guard isUnlocked(), let entry = session.entry(withID: entryID) else { return nil }
        let availability = session.autoTypeAvailability(for: entry)
        guard case .sequence(let sequence) = availability else {
            onNotice(.unavailable(availability))
            return nil
        }
        guard keyboard.isPermitted else {
            onNotice(.permissionNeeded)
            return nil
        }
        if session.secretAccess.requiresAuthentication {
            // LocalAuthentication only prompts for the active app.
            desktop.activateKeeForge()
            do {
                try await session.secretAccess.authenticate(reason: String(localized: "Type this login into another app"))
            } catch {
                return nil
            }
        }
        guard isUnlocked(), session.contentRevision == contentRevision else { return nil }
        let now = Date()
        do {
            return try AutoTypePlan(
                sequence: sequence,
                value: { session.autoTypeValue(of: $0, for: entry, at: now.addingTimeInterval($1)) },
                keyCode: keyboard.keyCode
            )
        } catch {
            onNotice(.sequence(error))
            return nil
        }
    }

    private func run(_ plan: AutoTypePlan, into target: pid_t, isUnlocked: @escaping @MainActor () -> Bool) async {
        desktop.activate(target)
        guard await wait(upTo: Self.activationTimeout, until: { desktop.isInFront(target) }) else {
            onNotice(isUnlocked() ? .couldNotSwitch : .locked)
            return
        }
        await desktop.sleep(Self.settleDelay)
        _ = await wait(upTo: Self.modifierTimeout) { keyboard.isModifierHeld == false }
        guard isUnlocked() else {
            onNotice(.locked)
            return
        }

        let mayContinue = { self.desktop.isInFront(target) && isUnlocked() && self.keyboard.isEscapeHeld == false }
        var keyDelay = AutoTypePlan.defaultKeyDelay
        for action in plan.actions {
            guard mayContinue() else {
                onNotice(.interrupted)
                return
            }
            switch action {
            case .type(let character):
                keyboard.type(character)
                await desktop.sleep(.milliseconds(keyDelay))
            case .press(let keyCode, let modifiers):
                keyboard.press(keyCode, modifiers)
                await desktop.sleep(.milliseconds(keyDelay))
            case .keyDelay(let milliseconds):
                keyDelay = milliseconds
            case .wait(let milliseconds):
                _ = await wait(upTo: .milliseconds(milliseconds)) { mayContinue() == false }
            }
        }
    }

    /// Whether `condition` came true within `limit`.
    private func wait(upTo limit: Duration, until condition: () -> Bool) async -> Bool {
        var waited = Duration.zero
        while condition() == false {
            guard waited < limit else { return false }
            let step = min(Self.pollInterval, limit - waited)
            await desktop.sleep(step)
            waited += step
        }
        return true
    }
}
#endif
