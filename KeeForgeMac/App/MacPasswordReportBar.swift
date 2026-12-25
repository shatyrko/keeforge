import AppKit

/// The password report's controls between the list's header and its rows: which
/// problems to list, each with its count.
final class MacPasswordReportBar: NSView {
    let scopeButton = NSPopUpButton(frame: .zero, pullsDown: false)
    var onScope: (@MainActor (PasswordReport.Scope) -> Void)?

    init() {
        super.init(frame: .zero)
        scopeButton.controlSize = .small
        scopeButton.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        scopeButton.target = self
        scopeButton.action = #selector(chooseScope(_:))
        scopeButton.setAccessibilityLabel(String(localized: "Problems to Show"))
        scopeButton.setAccessibilityIdentifier("password-report.scope")
        for scope in PasswordReport.Scope.allCases {
            scopeButton.addItem(withTitle: scope.title)
            scopeButton.lastItem?.representedObject = scope.rawValue
        }
        scopeButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scopeButton)
        NSLayoutConstraint.activate([
            scopeButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            scopeButton.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
            scopeButton.topAnchor.constraint(equalTo: topAnchor),
            scopeButton.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func update(_ report: PasswordReport, session: DatabaseViewModel, isEnabled: Bool) {
        scopeButton.isEnabled = isEnabled
        for (scope, item) in zip(PasswordReport.Scope.allCases, scopeButton.itemArray) {
            item.badge = NSMenuItemBadge(count: report.count(scope, in: session))
            if scope == report.scope { scopeButton.select(item) }
        }
    }

    @objc private func chooseScope(_ sender: Any?) {
        guard let scope = (scopeButton.selectedItem?.representedObject as? String).flatMap(PasswordReport.Scope.init(rawValue:)) else { return }
        onScope?(scope)
    }
}
