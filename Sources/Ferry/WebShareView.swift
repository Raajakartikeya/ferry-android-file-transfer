import SwiftUI
import WebShare

struct WebShareView: View {
    let model: AppModel
    @Bindable var web: WebModel
    @LocalState private var isDropTarget = false

    var body: some View {
        content
            .navigationTitle("Wi-Fi")
            .toolbar { if web.status == .on { Button("Turn Off") { web.stop() }.help("Stop sharing and disconnect phones") } }
            .alert("Something went wrong", isPresented: Binding(get: { web.problem != nil }, set: { if !$0 { web.problem = nil } })) {
                Button("OK") {}
            } message: { Text(web.problem ?? "") }
    }

    @ViewBuilder private var content: some View {
        switch web.status {
        case .off:
            Notice(icon: "wifi", title: "Transfer over Wi-Fi",
                   message: "Your phone and this Mac need to be on the same network. You’ll scan a code with the phone’s camera, and there’s nothing to install.") {
                Button("Turn On") { web.start(saveFolder: model.saveFolder) }.buttonStyle(.borderedProminent).controlSize(.large)
            }
        case .starting: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            Notice(icon: "exclamationmark.triangle", title: "Wi-Fi transfer couldn’t start", message: message) {
                Button("Try Again") { web.start(saveFolder: model.saveFolder) }
            }
        case .on:
            if let url = web.url { sharing(url) } else {
                Notice(icon: "wifi.slash", title: "This Mac isn’t on a network", message: "Join the same Wi-Fi network as your phone. The code appears as soon as you’re connected.") {}
            }
        }
    }

    private func sharing(_ url: String) -> some View {
        HStack(alignment: .top, spacing: 28) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Scan with your phone’s camera").font(.headline)
                if let code = WebModel.qrCode(url) {
                    Image(nsImage: code).interpolation(.none).resizable().frame(width: 210, height: 210)
                        .padding(10).background(.white, in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityLabel("QR code for \(url)")
                }
                Text("Or type this address in the phone’s browser:").font(.callout).foregroundStyle(.secondary)
                HStack {
                    Text(url).font(.callout.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Button("Copy address", systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(url, forType: .string)
                    }.labelStyle(.iconOnly).buttonStyle(.borderless).help("Copy address")
                }
                Text("Anyone with this address can send files to this Mac and download the files listed here. The connection isn’t encrypted, so use a network you trust.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: 250)
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Files for your phone").font(.headline)
                    Spacer()
                    Button("Add Files…") { web.share(AppModel.chooseFiles(message: "Choose files to offer to the phone. Folders are sent as zip files.")) }
                }
                List {
                    ForEach(web.files) { file in
                        HStack {
                            Text(file.name).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(Format.bytes(file.size)).foregroundStyle(.secondary).monospacedDigit()
                            Button("Remove \(file.name)", systemImage: "xmark.circle.fill") { web.unshare(file) }.labelStyle(.iconOnly).buttonStyle(.borderless).help("Stop offering this file")
                        }
                    }
                    ForEach(web.preparing, id: \.self) { name in
                        HStack { Text(name); Spacer(); ProgressView().controlSize(.small); Text("Compressing…").foregroundStyle(.secondary) }
                    }
                }
                .listStyle(.bordered(alternatesRowBackgrounds: false))
                .overlay {
                    if web.files.isEmpty, web.preparing.isEmpty {
                        ContentUnavailableView("Drag files here", systemImage: "arrow.down.doc", description: Text("They appear on the phone’s page, ready to download.")).allowsHitTesting(false)
                    }
                    if isDropTarget { RoundedRectangle(cornerRadius: 8).strokeBorder(.tint, lineWidth: 3).allowsHitTesting(false) }
                }
                .dropDestination(for: URL.self) { urls, _ in
                    let files = urls.filter(\.isFileURL)
                    web.share(files)
                    return !files.isEmpty
                } isTargeted: { isDropTarget = $0 }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
