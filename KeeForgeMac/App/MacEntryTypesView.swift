import AppKit
import SwiftUI

/// Manage Types: a native list with add, remove and edit under it, replaced by the form while a
/// type is being added or edited.
struct MacEntryTypesView: View {
    @Bindable var model: MacEntryTypesModel

    var body: some View {
        Group {
            if model.form != nil {
                MacEntryTypeForm(model: model)
            } else {
                list
            }
        }
        .disabled(model.session.isSaving)
        .alert(
            model.pendingRemoval.map(MacEntryTypesModel.removalTitle) ?? "",
            isPresented: Binding(get: { model.pendingRemoval != nil }, set: { _ in }),
            presenting: model.pendingRemoval
        ) { _ in
            Button("Remove", role: .destructive) { model.confirmRemoval() }
                .accessibilityIdentifier("types.remove.confirm")
            Button("Cancel", role: .cancel) { model.cancelRemoval() }
        } message: { type in
            Text(model.removalMessage(type))
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Checked types appear in the sidebar and in the New Entry menu.")
                .font(.callout)
                .foregroundStyle(.secondary)
            List(model.rows, selection: $model.selectedRowID) { row in
                HStack(spacing: 8) {
                    Toggle(row.title, isOn: Binding(get: { row.isShown }, set: { model.setShown($0, row) }))
                        .labelsHidden()
                        .disabled(row.ownType != nil || model.canEdit == false)
                        .accessibilityIdentifier("types.shown.\(row.id)")
                    MacEntryTypeIcon(icon: row.icon)
                    Text(row.title).lineLimit(1)
                    Spacer()
                    Text(row.count, format: .number).foregroundStyle(.secondary).monospacedDigit()
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("types.row.\(row.id)")
            }
            .listStyle(.bordered)
            .alternatingRowBackgrounds()
            .contextMenu(forSelectionType: String.self) { _ in } primaryAction: { ids in
                if let type = model.rows.first(where: { ids.contains($0.id) })?.type { model.edit(type) }
            }
            .accessibilityIdentifier("types.list")
            if let error = model.errorMessage {
                Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                ControlGroup {
                    Button { model.addType() } label: { Label("New Type…", systemImage: "plus") }
                        .accessibilityIdentifier("types.add")
                        .help("New Type…")
                    Button { model.selectedRow.map(model.remove) } label: { Label("Remove", systemImage: "minus") }
                        .disabled(model.selectedRow.map { $0.ownType == nil && $0.isShown == false } ?? true)
                        .accessibilityIdentifier("types.remove")
                        .help("Remove")
                }
                .labelStyle(.iconOnly)
                .fixedSize()
                Button("Edit…") { model.selectedRow?.type.map(model.edit) }
                    .disabled(model.selectedRow?.type == nil)
                    .accessibilityIdentifier("types.edit")
                Spacer()
                Button("Done") { model.done() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("types.done")
            }
            .disabled(model.canEdit == false)
        }
    }
}

private struct MacEntryTypeIcon: View {
    let icon: MacSidebarIcon

    var body: some View {
        Group {
            switch icon {
            case .custom(let data, let iconID):
                if let image = NSImage(data: data) {
                    Image(nsImage: image).resizable().scaledToFit()
                } else {
                    StandardIconView(iconID: iconID)
                }
            case .standard(let iconID): StandardIconView(iconID: iconID)
            case .symbol(let name): Image(systemName: name)
            case .tag, .recycleBin: EmptyView()
            }
        }
        .frame(width: 18, height: 18)
        .foregroundStyle(.tint)
        .accessibilityHidden(true)
    }
}

/// Name, icon and the ordered fields of one type.
private struct MacEntryTypeForm: View {
    @Bindable var model: MacEntryTypesModel
    @State private var isChoosingIcon = false
    @FocusState private var isNameFocused: Bool

    private var form: Binding<MacEntryTypesModel.Form> {
        // The form's rows outlive it by one update while the sheet goes back to the list.
        Binding(get: { model.form ?? .init(nil) }, set: { if model.form != nil { model.form = $0 } })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Button { isChoosingIcon = true } label: {
                    MacEntryTypeIcon(icon: icon).frame(width: 26, height: 26)
                }
                .help("Choose Icon")
                .accessibilityLabel(Text("Choose Icon"))
                .accessibilityIdentifier("type-edit.icon")
                .popover(isPresented: $isChoosingIcon, arrowEdge: .bottom) { iconGrid }
                TextField("Name", text: form.name, prompt: Text("Type Name"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .focused($isNameFocused)
                    .accessibilityIdentifier("type-edit.name")
            }
            Text("Fields").font(.headline)
            List {
                ForEach(form.fields) { $field in
                    fieldRow($field)
                }
                .onMove { source, destination in form.wrappedValue.fields.move(fromOffsets: source, toOffset: destination) }
            }
            .listStyle(.bordered)
            .accessibilityIdentifier("type-edit.fields")
            HStack {
                Button { form.wrappedValue.fields.append(.init()) } label: { Label("Add Field", systemImage: "plus") }
                    .accessibilityIdentifier("type-edit.add-field")
                Text("Drag to change the order. Entries keep the values of fields you remove.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let error = model.errorMessage {
                Text(error)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("type-edit.error")
            }
            HStack {
                Spacer()
                Button("Cancel") { model.endForm() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("type-edit.cancel")
                Button("Save") { model.saveForm() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.canEdit == false
                        || form.wrappedValue.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("type-edit.save")
            }
        }
        .onAppear { Task { @MainActor in isNameFocused = true } }
    }

    private var icon: MacSidebarIcon {
        if let id = form.wrappedValue.customIconUUID, let data = model.session.currentMeta?.customIcons[id] {
            return .custom(data, standardIconID: form.wrappedValue.iconID)
        }
        return .standard(form.wrappedValue.iconID)
    }

    private func fieldRow(_ field: Binding<MacEntryTypesModel.FieldRow>) -> some View {
        let row = field.wrappedValue
        let index = form.wrappedValue.fields.firstIndex { $0.id == row.id } ?? 0
        return HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary).accessibilityHidden(true)
            TextField("Field Name", text: field.label, prompt: Text("Field Name"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("type-edit.field.name.\(index)")
            Picker("Kind", selection: field.kind) {
                ForEach(EntryType.Field.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .frame(width: 140)
            .accessibilityIdentifier("type-edit.field.kind.\(index)")
            Toggle("Protected", isOn: row.isAlwaysProtected ? .constant(true) : field.isProtected)
                .disabled(row.kind == .divider || row.isAlwaysProtected)
                .accessibilityIdentifier("type-edit.field.protected.\(index)")
            MacDetailIconButton(systemImage: "minus.circle", label: String(localized: "Remove Field"), tone: Theme.State.danger) {
                form.wrappedValue.fields.removeAll { $0.id == row.id }
            }
            .accessibilityIdentifier("type-edit.field.remove.\(index)")
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: Text("Move Up")) { move(index, by: -1) }
        .accessibilityAction(named: Text("Move Down")) { move(index, by: 1) }
    }

    private func move(_ index: Int, by offset: Int) {
        let count = form.wrappedValue.fields.count
        guard (0..<count).contains(index), (0..<count).contains(index + offset) else { return }
        form.wrappedValue.fields.swapAt(index, index + offset)
    }

    private var iconGrid: some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(34), spacing: 6), count: 8), spacing: 6) {
                ForEach(KPEntry.standardIconNames.keys.sorted(), id: \.self) { id in
                    let isSelected = form.wrappedValue.customIconUUID == nil && form.wrappedValue.iconID == id
                    Button {
                        form.wrappedValue.iconID = id
                        form.wrappedValue.customIconUUID = nil
                        isChoosingIcon = false
                    } label: {
                        StandardIconView(iconID: id)
                            .font(.title3)
                            .frame(width: 34, height: 34)
                            .background(isSelected ? Color.accentColor.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("type-edit.icon.\(id)")
                }
            }
            .padding(12)
        }
        .frame(width: 344, height: 300)
    }
}
