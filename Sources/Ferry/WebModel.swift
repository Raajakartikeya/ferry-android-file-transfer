import AppKit
import CoreImage.CIFilterBuiltins
import Network
import WebShare

/// Wi-Fi sharing: the address to scan and the files offered to the phone.
@MainActor @Observable
final class WebModel {
    enum Status: Equatable { case off, starting, on, failed(String) }

    private(set) var status = Status.off
    private(set) var address: String?
    private(set) var files: [SharedFile] = []
    /// Folders being compressed before they can be offered.
    private(set) var preparing: [String] = []
    var problem: String?

    private let transfers: TransferList
    @ObservationIgnored private var server: ShareServer?
    @ObservationIgnored private var port: UInt16 = 0
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private let archives = FileManager.default.temporaryDirectory.appendingPathComponent("Ferry-shared-\(UUID().uuidString)")

    init(transfers: TransferList) {
        self.transfers = transfers
        monitor.pathUpdateHandler = { [weak self] _ in DispatchQueue.main.async { self?.address = LocalNetwork.address() } }
        monitor.start(queue: DispatchQueue(label: "ferry.network"))
    }

    var url: String? {
        guard status == .on, let address, let server else { return nil }
        return "http://\(address):\(port)/\(server.code)/"
    }

    func start(saveFolder: URL) {
        guard status != .on, status != .starting else { return }
        status = .starting
        let transfers = transfers
        let server = ShareServer(macName: Host.current().localizedName ?? "your Mac", saveFolder: saveFolder) { update in
            DispatchQueue.main.async { transfers.update(from: update) }
        }
        Task {
            do {
                port = try await server.start()
                self.server = server
                address = LocalNetwork.address()
                status = .on
            } catch {
                status = .failed(error.localizedDescription)
            }
        }
    }

    func stop() {
        guard let server else { return }
        self.server = nil
        files = []
        status = .off
        try? FileManager.default.removeItem(at: archives)
        Task { await server.stop() }
    }

    func setSaveFolder(_ url: URL) { if let server { Task { await server.setSaveFolder(url) } } }

    func share(_ urls: [URL]) {
        guard let server else { return }
        for url in urls {
            Task {
                do {
                    if try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                        let name = url.lastPathComponent + ".zip"
                        preparing.append(name)
                        defer { preparing.removeAll { $0 == name } }
                        let folder = archives.appendingPathComponent(UUID().uuidString)
                        let archive = try await Task.detached { try Self.compress(url, into: folder, name: name) }.value
                        guard self.server === server else { return }
                        files.append(try await server.share(archive))
                    } else {
                        files.append(try await server.share(url))
                    }
                } catch {
                    problem = "“\(url.lastPathComponent)” couldn’t be added. \(error.localizedDescription)"
                }
            }
        }
    }

    func unshare(_ file: SharedFile) {
        files.removeAll { $0.id == file.id }
        if file.url.path.hasPrefix(archives.path) { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
        if let server { Task { await server.unshare(file.id) } }
    }

    /// The system makes a zip of a folder when it is read "for uploading".
    private nonisolated static func compress(_ url: URL, into folder: URL, name: String) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent(name)
        var coordination: NSError?
        var outcome: Result<Void, Error> = .success(())
        NSFileCoordinator().coordinate(readingItemAt: url, options: .forUploading, error: &coordination) { zip in
            outcome = Result { try FileManager.default.copyItem(at: zip, to: target) }
        }
        if let coordination { throw coordination }
        try outcome.get()
        return target
    }

    static func qrCode(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 12, y: 12)),
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}
