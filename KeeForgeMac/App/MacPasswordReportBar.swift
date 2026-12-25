import AppKit

/// The password report's controls between the list's header and its rows: which
/// problems to list, each with its count, and the check for leaks with how far
/// it got.
final class MacPasswordReportBar: NSView {
    let scopeButton = NSPopUpButton(frame: .zero, pullsDown: false)
    /// Check for Leaks…, or Cancel while the check runs.
    let leakButton = NSButton(title: "", target: nil, action: nil)
    let leakField = NSTextField(wrappingLabelWithString: "")
    var onScope: (@MainActor (PasswordReport.Scope) -> Void)?
    var onCheckLeaks: (@MainActor () -> Void)?
    var onCancelLeakCheck: (@MainActor () -> Void)?
    private var isCheckingLeaks = false

    init() {
        super.init(frame: .zero)
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .small))
        scopeButton.controlSize = .small
        scopeButton.font = font
        scopeButton.target = self
        scopeButton.action = #selector(chooseScope(_:))
        scopeButton.setAccessibilityLabel(String(localized: "Problems to Show"))
        scopeButton.setAccessibilityIdentifier("password-report.scope")
        for scope in PasswordReport.Scope.allCases {
            scopeButton.addItem(withTitle: scope.title)
            scopeButton.lastItem?.representedObject = scope.rawValue
        }
        leakButton.controlSize = .small
        leakButton.font = font
        leakButton.bezelStyle = .push
        leakButton.target = self
        leakButton.action = #selector(checkOrCancel(_:))
        leakButton.setAccessibilityIdentifier("password-report.check-leaks")
        leakField.font = .systemFont(ofSize: NSFont.smallSystemFontSize - 1)
        leakField.textColor = .secondaryLabelColor
        // As the list's footer: a fixed wrap width keeps layout to one pass.
        leakField.preferredMaxLayoutWidth = 220
        leakField.setAccessibilityIdentifier("password-report.leak-status")

        let stack = NSStackView(views: [scopeButton, leakButton, leakField])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func update(_ report: PasswordReport, leaks: PasswordReport.LeakSummary, session: DatabaseViewModel, isEnabled: Bool) {
        scopeButton.isEnabled = isEnabled
        for (scope, item) in zip(PasswordReport.Scope.allCases, scopeButton.itemArray) {
            item.badge = NSMenuItemBadge(count: report.count(scope, in: session))
            if scope == report.scope { scopeButton.select(item) }
        }
        isCheckingLeaks = leaks.isRunning
        leakButton.title = leaks.isRunning ? String(localized: "Cancel") : String(localized: "Check for Leaks…")
        leakButton.isEnabled = leaks.isRunning || (isEnabled && leaks.total > 0 && report.isChecking(session) == false)
        leakField.stringValue = Self.status(leaks)
    }

    /// Never says more than the answers do: what is unchecked is counted, not taken as safe.
    static func status(_ leaks: PasswordReport.LeakSummary) -> String {
        if leaks.isRunning { return String(localized: "Checking for leaks: \(leaks.checked) of \(leaks.total)") }
        let counted = String(localized: "Checked for leaks: \(leaks.checked) of \(leaks.total)")
        if let failure = leaks.failure { return String(localized: "\(counted). The check stopped: \(failure)") }
        return leaks.checked == 0 ? String(localized: "Not checked for leaks") : counted
    }

    @objc private func chooseScope(_ sender: Any?) {
        guard let scope = (scopeButton.selectedItem?.representedObject as? String).flatMap(PasswordReport.Scope.init(rawValue:)) else { return }
        onScope?(scope)
    }

    @objc private func checkOrCancel(_ sender: Any?) {
        if isCheckingLeaks { onCancelLeakCheck?() } else { onCheckLeaks?() }
    }
}
