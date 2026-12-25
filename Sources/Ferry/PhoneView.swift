import MTPKit
import SwiftUI
import UniformTypeIdentifiers

struct PhoneView: View {
    let model: AppModel
    @Bindable var phone: PhoneModel
    @LocalState private var order = [KeyPathComparator(\MTPObject.name, comparator: .localizedStandard)]
    @LocalState private var filter = ""
    @LocalState private var isNamingFolder = false
    @LocalState private var folderName = ""
    @LocalState private var deleting: [MTPObject] = []
    @LocalState private var isDropTarget = false

    var body: some View {
        content
            .navigationTitle(phone.status == .ready ? phone.folderName : "USB cable")
            .alert("Something went wrong", isPresented: Binding(get: { phone.problem != nil }, set: { if !$0 { phone.problem = nil } })) {
                Button("OK") {}
            } message: { Text(phone.problem ?? "") }
    }

    @ViewBuilder private var content: some View {
        switch phone.status {
        case .noPhone:
            Notice(icon: "cable.connector", title: "Connect your Android phone",
                   message: "Plug it in with a USB cable and unlock it. Then tap the USB notification on the phone and choose File transfer.") {}
        case .connecting:
            ProgressView("Connecting to \(phone.name.isEmpty ? "phone" : phone.name)…").frame(maxWidth: .infinity, maxHeight: .infinity)
        case .locked:
            Notice(icon: "lock", title: "Unlock \(phone.name)",
                   message: "The phone shares its files only while it’s unlocked and its USB setting is File transfer. This page updates by itself.") {}
        case .photoMode:
            Notice(icon: "camera", title: "\(phone.name) is sharing photos only",
                   message: "On an Android phone, tap the USB notification and choose File transfer.") {
                Button("Try Again") { phone.retry() }
            }
        case .importerHasIt, .notAnswering:
            Notice(icon: "cable.connector", title: "Unplug the phone and plug it in again",
                   message: "Leave Ferry open while you do this, so it can reach the phone before macOS’s photo importer does. Then unlock the phone and choose File transfer. If you see this again, restart the phone.") {}
        case .blocked(let owner, let pid):
            Notice(icon: "exclamationmark.triangle", title: "\(owner) is using the phone",
                   message: "Only one app can use the phone at a time. Quit \(owner) to connect here.") {
                if NSRunningApplication(processIdentifier: pid) != nil {
                    Button("Quit \(owner)") { phone.quitBlockingApp(pid: pid) }.buttonStyle(.borderedProminent)
                }
                Button("Try Again") { phone.retry() }
            }
        case .failed(let message):
            Notice(icon: "exclamationmark.triangle", title: "Couldn’t connect to \(phone.name)", message: message) {
                Button("Try Again") { phone.retry() }
            }
        case .ready: browser
        }
    }

    private var rows: [MTPObject] {
        let shown = filter.isEmpty ? phone.items : phone.items.filter { $0.name.localizedCaseInsensitiveContains(filter) }
        let sorted = shown.sorted(using: order)
        return sorted.filter(\.isFolder) + sorted.filter { !$0.isFolder }
    }

    private var browser: some View {
        VStack(spacing: 0) {
            Table(of: MTPObject.self, selection: $phone.selection, sortOrder: $order) {
                TableColumn("Name", value: \.name, comparator: .localizedStandard) { item in
                    Label { Text(item.name).lineLimit(1).truncationMode(.middle) } icon: {
                        Image(systemName: Self.icon(item)).foregroundStyle(item.isFolder ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    }
                }
                TableColumn("Size", value: \.size) { item in
                    Text(item.isFolder ? "–" : Format.bytes(item.size)).monospacedDigit().foregroundStyle(.secondary)
                }.width(min: 70, ideal: 90, max: 120)
                TableColumn("Modified", value: \.sortDate) { item in
                    Text(item.modified?.formatted(date: .abbreviated, time: .shortened) ?? "–").foregroundStyle(.secondary)
                }.width(min: 120, ideal: 170, max: 220)
            } rows: {
                ForEach(rows) { item in
                    TableRow(item).itemProvider { provider(for: item) }
                }
            }
            .contextMenu(forSelectionType: UInt32.self) { ids in
                let chosen = phone.items.filter { ids.contains($0.id) }
                if chosen.count == 1, chosen[0].isFolder { Button("Open") { open(chosen[0]) } }
                if !chosen.isEmpty {
                    Button("Copy to Mac") { phone.copyToMac(chosen, folder: model.saveFolder) }
                    Divider()
                    Button("Delete…", role: .destructive) { deleting = chosen }
                }
            } primaryAction: { ids in
                let chosen = phone.items.filter { ids.contains($0.id) }
                if chosen.count == 1, chosen[0].isFolder { open(chosen[0]) } else { phone.copyToMac(chosen, folder: model.saveFolder) }
            }
            .dropDestination(for: URL.self) { urls, _ in
                let files = urls.filter(\.isFileURL)
                phone.copyToPhone(files)
                return !files.isEmpty
            } isTargeted: { isDropTarget = $0 }
            .overlay {
                if isDropTarget { RoundedRectangle(cornerRadius: 8).strokeBorder(.tint, lineWidth: 3).padding(4).allowsHitTesting(false) }
                if rows.isEmpty {
                    if phone.isLoading { ProgressView("Reading folder…") } else if filter.isEmpty {
                        ContentUnavailableView("This folder is empty", systemImage: "folder", description: Text("Drag files here to copy them to the phone.")).allowsHitTesting(false)
                    } else { ContentUnavailableView.search(text: filter).allowsHitTesting(false) }
                }
            }
            Divider()
            pathBar
        }
        .searchable(text: $filter, prompt: "Filter this folder")
        .toolbar { toolbar }
        .alert("New Folder", isPresented: $isNamingFolder) {
            TextField("Name", text: $folderName)
            Button("Create") { phone.createFolder(named: folderName) }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(deleting.count == 1 ? "Delete “\(deleting[0].name)” from the phone?" : "Delete \(deleting.count) items from the phone?",
                            isPresented: Binding(get: { !deleting.isEmpty }, set: { if !$0 { deleting = [] } })) {
            Button("Delete", role: .destructive) { phone.delete(deleting) }
        } message: { Text("You can’t undo this. Folders are deleted with everything inside them.") }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button("Back", systemImage: "chevron.left") { filter = ""; phone.goTo(depth: phone.path.count - 1) }
                .disabled(phone.path.isEmpty).keyboardShortcut(.upArrow, modifiers: .command).help("Go to the enclosing folder")
        }
        ToolbarItemGroup {
            Button("New Folder", systemImage: "folder.badge.plus") { folderName = ""; isNamingFolder = true }.help("Create a folder on the phone")
            Button("Delete", systemImage: "trash") { deleting = phone.selectedItems }.disabled(phone.selection.isEmpty).help("Delete from the phone")
            Button("Refresh", systemImage: "arrow.clockwise") { phone.reload() }.help("Refresh this folder")
        }
        ToolbarItemGroup {
            Button { phone.copyToPhone(AppModel.chooseFiles(message: "Choose files or folders to copy to “\(phone.folderName)” on the phone.")) } label: {
                Label("Add Files…", systemImage: "arrow.up.to.line").labelStyle(.titleAndIcon)
            }.help("Copy files from this Mac to the phone")
            Button { phone.copyToMac(phone.selectedItems, folder: model.saveFolder) } label: {
                Label("Copy to Mac", systemImage: "arrow.down.to.line").labelStyle(.titleAndIcon)
            }.disabled(phone.selection.isEmpty).help("Copy the selected items to \(model.saveFolder.lastPathComponent)")
        }
    }

    private var pathBar: some View {
        HStack(spacing: 6) {
            if phone.phones.count > 1 {
                Picker("Phone", selection: Binding(get: { phone.current }, set: { if let new = $0 { phone.choose(new) } })) {
                    ForEach(phone.phones) { Text($0.name).tag(Optional($0)) }
                }.labelsHidden().fixedSize()
            }
            if phone.storages.count > 1 {
                Picker("Storage", selection: Binding(get: { phone.storage?.id ?? 0 }, set: { id in phone.storages.first { $0.id == id }.map(phone.open) })) {
                    ForEach(phone.storages) { Text($0.name).tag($0.id) }
                }.labelsHidden().fixedSize()
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    crumb(phone.storage?.name ?? "", depth: 0)
                    ForEach(Array(phone.path.enumerated()), id: \.element.id) { index, folder in
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                        crumb(folder.name, depth: index + 1)
                    }
                }
            }
            if phone.isLoading, !phone.items.isEmpty { ProgressView().controlSize(.small) }
            Text(status).font(.callout).foregroundStyle(.secondary).monospacedDigit().fixedSize()
        }
        .padding(.horizontal, 12).frame(height: 32)
    }

    private func crumb(_ name: String, depth: Int) -> some View {
        Button(name) { filter = ""; phone.goTo(depth: depth) }.buttonStyle(.plain).disabled(depth == phone.path.count)
    }

    private var status: String {
        let count = phone.selection.isEmpty ? "\(phone.items.count) items" : "\(phone.selection.count) of \(phone.items.count) selected"
        return phone.storage.map { "\(count) · \(Format.bytes($0.freeSpace)) free" } ?? count
    }

    private func open(_ folder: MTPObject) { filter = ""; phone.open(folder) }

    /// Fetches the file from the phone only when it is dropped somewhere.
    private func provider(for item: MTPObject) -> NSItemProvider? {
        let provider = NSItemProvider()
        provider.suggestedName = item.name
        let type = item.isFolder ? UTType.folder : UTType(filenameExtension: (item.name as NSString).pathExtension) ?? .data
        provider.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { completion in
            DispatchQueue.main.async { phone.export(item) { completion($0, false, $1) } }
            return nil
        }
        return provider
    }

    private static func icon(_ item: MTPObject) -> String {
        if item.isFolder { return "folder.fill" }
        guard let type = UTType(filenameExtension: (item.name as NSString).pathExtension) else { return "doc" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .audiovisualContent) { return type.conforms(to: .audio) ? "music.note" : "film" }
        if type.conforms(to: .archive) { return "doc.zipper" }
        return type.conforms(to: .text) || type.conforms(to: .pdf) ? "doc.text" : "doc"
    }
}

extension MTPObject { var sortDate: Date { modified ?? .distantPast } }
