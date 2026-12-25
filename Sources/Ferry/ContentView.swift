import SwiftUI

struct ContentView: View {
    @Bindable var model: AppModel

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { model.section }, set: { if let new = $0 { model.section = new } } as (AppModel.Section?) -> Void)) {
                Label {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("USB cable")
                        Text(usbSummary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                } icon: { Image(systemName: "cable.connector") }
                .tag(AppModel.Section.usb)
                Label {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Wi-Fi")
                        Text(model.web.status == .on ? "On" : "Off").font(.caption).foregroundStyle(.secondary)
                    }
                } icon: { Image(systemName: "wifi") }
                .tag(AppModel.Section.wifi)
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 280)
            .safeAreaInset(edge: .bottom) { SaveFolderView(model: model) }
        } detail: {
            VStack(spacing: 0) {
                switch model.section {
                case .usb: PhoneView(model: model, phone: model.phone)
                case .wifi: WebShareView(model: model, web: model.web)
                }
                if !model.transfers.items.isEmpty {
                    Divider()
                    TransfersView(transfers: model.transfers)
                }
            }
        }
    }

    private var usbSummary: String {
        switch model.phone.status {
        case .noPhone: "No phone connected"
        case .connecting: "Connecting…"
        default: model.phone.name
        }
    }
}

private struct SaveFolderView: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Save files from phone to").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button { NSWorkspace.shared.open(model.saveFolder) } label: {
                    Label(FileManager.default.displayName(atPath: model.saveFolder.path), systemImage: "folder").lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .help("Open \(model.saveFolder.path)")
                Spacer(minLength: 8)
                Button("Change…") { model.chooseSaveFolder() }.controlSize(.small)
            }
        }
        .padding(12)
    }
}

/// Centered message for when there is nothing to list.
struct Notice<Actions: View>: View {
    let icon: String
    let title: String
    let message: String
    @ViewBuilder var actions: Actions

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: icon)
        } description: {
            Text(message).frame(maxWidth: 420)
        } actions: { actions }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct TransfersView: View {
    let transfers: TransferList

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Transfers").font(.headline)
                Spacer()
                Button("Clear Finished") { transfers.clearFinished() }
                    .controlSize(.small)
                    .disabled(transfers.items.allSatisfy(\.isActive))
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(transfers.items) { TransferRow(transfer: $0) }
                }
            }
            .frame(height: min(CGFloat(transfers.items.count) * 46, 150))
        }
        .background(.bar)
    }
}

private struct TransferRow: View {
    let transfer: Transfer
    @LocalState private var showsProblems = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: transfer.direction == .toMac ? "arrow.down.to.line" : "arrow.up.to.line")
                .foregroundStyle(.secondary).frame(width: 18)
                .accessibilityLabel(transfer.direction == .toMac ? "To Mac" : "To phone")
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(transfer.title).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(summary).font(.callout).monospacedDigit().foregroundStyle(isProblem ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary)).lineLimit(1)
                        .help(summary)
                }
                if transfer.state == .running {
                    if let fraction = transfer.fraction { ProgressView(value: fraction) } else { ProgressView().progressViewStyle(.linear) }
                }
            }
            action.frame(width: 24)
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
    }

    private var isProblem: Bool {
        switch transfer.state { case .failed, .finishedWithProblems: true; default: false }
    }

    @ViewBuilder private var action: some View {
        switch transfer.state {
        case .waiting, .running:
            if let cancel = transfer.cancel {
                Button("Cancel", systemImage: "xmark.circle.fill", action: cancel).labelStyle(.iconOnly).buttonStyle(.borderless).help("Cancel")
            }
        case .finishedWithProblems(let problems):
            Button("Show problems", systemImage: "info.circle") { showsProblems = true }.labelStyle(.iconOnly).buttonStyle(.borderless)
                .popover(isPresented: $showsProblems) {
                    ScrollView { Text(problems.joined(separator: "\n")).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding() }
                        .frame(width: 380, height: 180)
                }
        case .finished where transfer.direction == .toMac && !transfer.results.isEmpty:
            Button("Show in Finder", systemImage: "magnifyingglass.circle.fill") { NSWorkspace.shared.activateFileViewerSelecting(transfer.results) }
                .labelStyle(.iconOnly).buttonStyle(.borderless).help("Show in Finder")
        default: EmptyView()
        }
    }

    private var summary: String {
        switch transfer.state {
        case .waiting: return "Waiting"
        case .cancelled: return "Cancelled"
        case .finished: return "Done · " + Format.bytes(transfer.bytesTotal ?? 0)
        case .finishedWithProblems(let problems): return problems.count == 1 ? "1 file wasn’t copied" : "\(problems.count) files weren’t copied"
        case .failed(let message): return message
        case .running:
            guard let total = transfer.bytesTotal else { return "Counting files…" }
            var parts = [transfer.detail, "\(Format.bytes(transfer.bytesDone)) of \(Format.bytes(total))"]
            if let speed = transfer.bytesPerSecond { parts.append(Format.bytes(UInt64(speed)) + "/s") }
            return parts.filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }
}

enum Format {
    static func bytes(_ count: UInt64) -> String { Int64(clamping: count).formatted(.byteCount(style: .file)) }
}
