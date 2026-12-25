import AppKit

/// Fills the menus that list entry types: File ▸ New Entry of Type, Edit ▸ Set Type, the toolbar's
/// add menu and the entry rows' Set Type. An item carries the type's id, empty for Login.
@MainActor
final class MacEntryTypeMenu: NSObject, NSMenuDelegate {
    /// The menu bar's submenus ask the window that answers their items.
    static let newEntry = MacEntryTypeMenu(action: #selector(DatabaseWindowController.newEntryOfType(_:)))
    static let setType = MacEntryTypeMenu(action: #selector(DatabaseWindowController.setTypeOfSelection(_:)))

    private let action: Selector

    private init(action: Selector) {
        self.action = action
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let controller = NSApp.target(forAction: action, to: nil, from: nil) as? DatabaseWindowController,
              controller.session.state == .unlocked else { return }
        Self.fill(menu, session: controller.session, action: action, target: nil)
    }

    static func fill(_ menu: NSMenu, session: DatabaseViewModel, action: Selector, target: AnyObject?) {
        func add(_ title: String, _ id: String, _ icon: MacSidebarIcon) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = target
            item.representedObject = id
            item.identifier = NSUserInterfaceItemIdentifier("entry-type.\(id.isEmpty ? "login" : id)")
            item.image = MacSidebarCellView.image(for: icon, emphasized: false)
            menu.addItem(item)
        }
        add(String(localized: "Login"), "", .symbol(DatabaseCollection.logins.systemImage))
        let customIcons = session.currentMeta?.customIcons ?? [:]
        let types = session.visibleEntryTypes
        if types.isEmpty == false { menu.addItem(.separator()) }
        for type in types {
            add(type.displayName, type.id, type.customIconUUID.flatMap { customIcons[$0] }.map {
                .custom($0, standardIconID: type.iconID)
            } ?? .standard(type.iconID))
        }
    }
}

extension NSMenuItem {
    /// Nil inside for Login; nil when the item names a type the database no longer has.
    @MainActor
    func entryType(in session: DatabaseViewModel) -> EntryType?? {
        guard let id = representedObject as? String else { return nil }
        if id.isEmpty { return .some(nil) }
        return session.entryTypeCatalog.type(withID: id).map { .some($0) }
    }
}
