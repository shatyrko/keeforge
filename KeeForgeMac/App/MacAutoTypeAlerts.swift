import AppKit

/// Tells the user why Auto-Type did not run, and sends them to the permission it needs.
@MainActor
enum MacAutoTypeAlerts {
    private static let askedKey = "KeeForge.macAutoTypeAskedForPermission"

    struct Content: Equatable {
        let title: String
        let message: String
        var opensSettings = false
    }

    static func show(_ notice: MacAutoTypeNotice) {
        let hasAsked = UserDefaults.standard.bool(forKey: askedKey)
        guard let content = content(for: notice, hasAskedForPermission: hasAsked) else {
            NSSound.beep()
            return
        }
        let alert = NSAlert()
        alert.messageText = content.title
        alert.informativeText = content.message
        alert.addButton(withTitle: content.opensSettings ? String(localized: "Open System Settings") : String(localized: "OK"))
        if content.opensSettings { alert.addButton(withTitle: String(localized: "Cancel")) }
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn, content.opensSettings else { return }
        UserDefaults.standard.set(true, forKey: askedKey)
        // macOS lists KeeForge under Accessibility only once it has asked.
        AutoTypeEventKeyboard().requestPermission()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Nil for typing that stopped halfway: an alert would take the front from the app the user is now in.
    static func content(for notice: MacAutoTypeNotice, hasAskedForPermission: Bool) -> Content? {
        let failure = String(localized: "Couldn’t Auto-Type")
        switch notice {
        case .permissionNeeded where hasAskedForPermission:
            // Nothing tells a permission never given from one macOS dropped when a new build replaced the app.
            return Content(
                title: String(localized: "KeeForge Still Can’t Type"),
                message: String(localized: "Turn on KeeForge in System Settings > Privacy & Security > Accessibility. If it is already on there, the permission belongs to an earlier version: remove KeeForge from the list, add it again, then reopen KeeForge."),
                opensSettings: true
            )
        case .permissionNeeded:
            return Content(
                title: String(localized: "Allow KeeForge to Type?"),
                message: String(localized: "Auto-Type presses the keys of a login in another app, and macOS asks for your permission first. Turn on KeeForge in System Settings > Privacy & Security > Accessibility, then try again."),
                opensSettings: true
            )
        case .unavailable(let availability):
            return availability.unavailableReason.map { Content(title: failure, message: $0) }
        case .sequence(.unmatchedBrace):
            return Content(title: failure, message: String(localized: "This entry’s Auto-Type sequence has a brace without its pair. Nothing was typed."))
        case .sequence(.unsupported(let item)):
            return Content(title: failure, message: String(localized: "This entry’s Auto-Type sequence has a part KeeForge can’t type: \(item). Nothing was typed."))
        case .sequence(.tooLong):
            return Content(title: failure, message: String(localized: "This entry’s Auto-Type text is too long. Nothing was typed."))
        case .noTarget:
            return Content(title: failure, message: String(localized: "Click the field to type into in the other app, then come back to KeeForge and choose Auto-Type."))
        case .couldNotSwitch:
            return Content(title: failure, message: String(localized: "The other app did not come to the front. Nothing was typed."))
        case .locked:
            return Content(title: failure, message: String(localized: "The database locked when KeeForge left the front. Nothing was typed."))
        case .interrupted:
            return nil
        }
    }
}
