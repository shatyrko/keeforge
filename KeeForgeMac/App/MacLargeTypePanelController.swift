import AppKit
import Observation
import SwiftUI

/// The app's one Large Type panel: a borderless key panel centred over a database window, showing
/// a password one numbered tile per character, or a verification code's setup QR code. It is given
/// an entry's secret only after the reveal gate (`DatabaseCommands.discloseEntrySecret`) and holds it only while open. Any key,
/// click, Escape or loss of key status closes it, and so do lock, a content change, another
/// selection, its window closing and the app resigning active. Opening another replaces it.
@MainActor @Observable
final class MacLargeTypePanelController {
    static let shared = MacLargeTypePanelController()

    enum Content {
        case password
        case codeQR
        /// The password generator's suggestion, which belongs to no entry yet.
        case suggestion
    }

    struct Origin: Equatable {
        let content: Content
        /// Nil for a suggestion.
        let entryID: UUID?
        /// The session, or the generator model a suggestion comes from.
        let source: ObjectIdentifier
    }

    private struct Stamp: Equatable {
        let isUnlocked: Bool
        let lockCycleID: Int
        let contentRevision: Int
        let commandEntryID: UUID?
    }

    /// What the open panel shows; nil once it closes.
    private(set) var model: LargeTypeModel?
    /// The QR code the open panel shows instead of a password.
    private(set) var codeQR: VerificationCodeQRModel?
    private(set) var origin: Origin?
    @ObservationIgnored private(set) var panel: MacLargeTypePanel?

    @ObservationIgnored private let blockCapture: @MainActor () -> Bool
    @ObservationIgnored private let present: @MainActor (NSPanel) -> Void
    @ObservationIgnored private let notificationCenter: NotificationCenter
    @ObservationIgnored private let windowLookup: @MainActor (DatabaseViewModel) -> NSWindow?
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private let observation = MacObservation()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var lastClosed: (origin: Origin, at: Date)?

    /// Tests pass a `present` that never orders the panel front.
    init(
        blockCapture: @escaping @MainActor () -> Bool = { SettingsService.blockScreenCapture },
        present: @escaping @MainActor (NSPanel) -> Void = { $0.makeKeyAndOrderFront(nil) },
        notificationCenter: NotificationCenter = .default,
        windowLookup: @escaping @MainActor (DatabaseViewModel) -> NSWindow? = MacLargeTypePanelController.window(showing:),
        now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.now = now
        self.blockCapture = blockCapture
        self.present = present
        self.notificationCenter = notificationCenter
        self.windowLookup = windowLookup
    }

    func isShowing(_ content: Content = .password, entryID: UUID, in session: DatabaseViewModel) -> Bool {
        origin == Origin(content: content, entryID: entryID, source: ObjectIdentifier(session))
    }

    func isShowingSuggestion(of generator: PasswordGeneratorModel) -> Bool {
        origin == Self.suggestionOrigin(generator)
    }

    /// The click on the pressed button closed the panel as it took key status; it must not reopen it.
    func closedJustNow(_ content: Content = .password, entryID: UUID, in session: DatabaseViewModel) -> Bool {
        closedJustNow(Origin(content: content, entryID: entryID, source: ObjectIdentifier(session)))
    }

    private func closedJustNow(_ origin: Origin) -> Bool {
        guard let lastClosed, lastClosed.origin == origin else { return false }
        return now().timeIntervalSince(lastClosed.at) < 0.5
    }

    private static func suggestionOrigin(_ generator: PasswordGeneratorModel) -> Origin {
        Origin(content: .suggestion, entryID: nil, source: ObjectIdentifier(generator))
    }

    /// Call only from a disclosure's `disclose` closure. `window` defaults to the session's own.
    func showPassword(_ password: String, ofEntry entryID: UUID, in session: DatabaseViewModel, over window: NSWindow? = nil) {
        guard let entry = session.entry(withID: entryID) else { return }
        let title = entry.title.isEmpty ? String(localized: "(untitled)") : entry.title
        show(LargeTypeModel(title: title, fieldName: String(localized: "Password"), value: password),
             ofEntry: entryID, in: session, over: window)
    }

    func show(_ model: LargeTypeModel, ofEntry entryID: UUID, in session: DatabaseViewModel, over window: NSWindow? = nil) {
        open(.password, ofEntry: entryID, in: session, over: window) { window in
            makeTilePanel(model, over: window)
        }
    }

    /// Shows what the generator already displays, so it needs no gate. The generator closes the panel
    /// when it goes away, as on lock; `window` defaults to the generator's own, the key window.
    func showSuggestion(of generator: PasswordGeneratorModel, over window: NSWindow? = NSApp.keyWindow) {
        let origin = Self.suggestionOrigin(generator)
        guard closedJustNow(origin) == false else { return }
        close()
        guard let window, generator.suggestion.isEmpty == false else { return }
        let field = generator.options.mode == .passphrase ? String(localized: "Passphrase") : String(localized: "Password")
        let panel = makeTilePanel(
            LargeTypeModel(title: String(localized: "Password Generator"), fieldName: field, value: generator.suggestion),
            over: window
        )
        self.origin = origin
        self.panel = panel
        observeClosing(of: window)
        present(panel)
    }

    func closeSuggestion(of generator: PasswordGeneratorModel) {
        if isShowingSuggestion(of: generator) { close() }
    }

    private func makeTilePanel(_ model: LargeTypeModel, over window: NSWindow) -> MacLargeTypePanel {
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame.size ?? NSSize(width: 1280, height: 800)
        let layout = LargeTypeLayout(characterCount: model.characterCount, screen: screen)
        self.model = model
        return makePanel(
            MacLargeTypeView(model: model, layout: layout) { [weak self] in self?.close() },
            size: layout.panelSize,
            identifier: "large-type.panel", label: "\(model.title) · \(model.fieldName)", over: window
        )
    }

    /// Call only from a disclosure's `disclose` closure.
    func showCodeQR(_ model: VerificationCodeQRModel, ofEntry entryID: UUID, in session: DatabaseViewModel, over window: NSWindow? = nil) {
        open(.codeQR, ofEntry: entryID, in: session, over: window) { window in
            codeQR = model
            let view = MacCodeQRView(model: model) { [weak self] in self?.close() }
            // As tall as the captions need in the user's language.
            let size = NSHostingView(rootView: view.frame(width: MacCodeQRView.width).fixedSize()).fittingSize
            return makePanel(
                view, size: size,
                identifier: "code-qr.panel", label: "\(model.title) · \(String(localized: "Verification Code"))", over: window
            )
        }
    }

    private func open(
        _ content: Content, ofEntry entryID: UUID, in session: DatabaseViewModel, over window: NSWindow?,
        makePanel: (NSWindow) -> MacLargeTypePanel
    ) {
        close()
        guard let window = window ?? windowLookup(session), session.state == .unlocked,
              session.workspace.commandEntryID == entryID else { return }
        let stamp = Self.stamp(of: session)
        let panel = makePanel(window)
        origin = Origin(content: content, entryID: entryID, source: ObjectIdentifier(session))
        self.panel = panel
        observe(session: session, stamp: stamp, window: window)
        present(panel)
    }

    /// Drops the panel and the secret it showed.
    func close() {
        observation.cancel()
        for observer in observers { notificationCenter.removeObserver(observer) }
        observers = []
        if let panel {
            panel.onDismiss = nil
            panel.orderOut(nil)
            panel.contentView = nil
        }
        if let origin { lastClosed = (origin, now()) }
        panel = nil
        model = nil
        codeQR = nil
        origin = nil
    }

    /// The database window showing `session`, if it has one.
    static func window(showing session: DatabaseViewModel) -> NSWindow? {
        NSApp.windows.first { ($0.windowController as? DatabaseWindowController)?.session === session }
    }

    // MARK: - Layout

    /// Centred over `window`, kept on its screen.
    static func frame(for size: NSSize, over window: NSWindow) -> NSRect {
        let parent = window.frame
        var origin = NSPoint(x: parent.midX - size.width / 2, y: parent.midY - size.height / 2)
        if let visible = window.screen?.visibleFrame {
            origin.x = min(max(origin.x, visible.minX), visible.maxX - size.width)
            origin.y = min(max(origin.y, visible.minY), visible.maxY - size.height)
        }
        return NSRect(origin: origin, size: size)
    }

    // MARK: - Private

    private func makePanel(
        _ content: some View, size: NSSize, identifier: String, label: String, over window: NSWindow
    ) -> MacLargeTypePanel {
        let panel = MacLargeTypePanel(contentRect: Self.frame(for: size, over: window),
                                      styleMask: [.borderless], backing: .buffered, defer: true)
        // Set before it is first shown: the capture sweep runs only when a window becomes key.
        panel.sharingType = ScreenProtectionService.windowSharingType(blockCapture: blockCapture())
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.animationBehavior = .utilityWindow
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.isExcludedFromWindowsMenu = true
        panel.setAccessibilityIdentifier(identifier)
        panel.setAccessibilityLabel(label)
        let hosting = NSHostingView(rootView: content.modifier(MacHostingAppearance()))
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        panel.onDismiss = { [weak self] in self?.close() }
        return panel
    }

    private static func stamp(of session: DatabaseViewModel) -> Stamp {
        Stamp(isUnlocked: session.state == .unlocked, lockCycleID: session.lockCycleID,
              contentRevision: session.contentRevision, commandEntryID: session.workspace.commandEntryID)
    }

    private func observe(session: DatabaseViewModel, stamp: Stamp, window: NSWindow) {
        observation.start(reading: { [weak session] in
            session.map(Self.stamp(of:))
        }, onChange: { [weak self] current in
            if current != stamp { self?.close() }
        })
        observeClosing(of: window)
    }

    private func observeClosing(of window: NSWindow) {
        observers = [
            notificationCenter.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.close() }
            },
            notificationCenter.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.close() }
            },
        ]
    }
}

/// Borderless, yet key so it receives the keys that close it. Every key, key equivalent and mouse
/// press closes it before anything inside handles it; so does losing key status.
final class MacLargeTypePanel: NSPanel {
    var onDismiss: (@MainActor () -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown:
            dismiss()
        default:
            super.sendEvent(event)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        dismiss()
        return true
    }

    override func cancelOperation(_ sender: Any?) {
        dismiss()
    }

    override func resignKey() {
        super.resignKey()
        dismiss()
    }

    private func dismiss() {
        let dismiss = onDismiss
        onDismiss = nil
        withExtendedLifetime(self) { dismiss?() }
    }
}
