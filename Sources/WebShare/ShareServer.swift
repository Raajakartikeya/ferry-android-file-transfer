import Foundation
import Network

public struct SharedFile: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let size: UInt64
    public let url: URL
}

public struct WebTransfer: Sendable {
    public enum Direction: Sendable { case toMac, toPhone }
    public enum State: Sendable, Equatable { case running, finished(URL), failed(String) }
    public let id: UUID
    public let name: String
    public let direction: Direction
    public var bytesDone: UInt64
    public let bytesTotal: UInt64
    public var state: State
}

/// Serves one private page to the phone's browser. Every address contains a random code,
/// so other people on the network can't list, fetch or send files without scanning the QR code.
public actor ShareServer {
    public nonisolated let code: String
    private let macName: String
    private var saveFolder: URL
    private var files: [SharedFile] = []
    private var listener: NWListener?
    private var connections: [UUID: HTTPConnection] = [:]
    private var watchdog: Task<Void, Never>?
    private let onTransfer: @Sendable (WebTransfer) -> Void

    private static let maxConnections = 64
    private static let idleLimit: TimeInterval = 120
    private static let chunk = 1 << 20

    public init(macName: String, saveFolder: URL, onTransfer: @escaping @Sendable (WebTransfer) -> Void) {
        let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789") // no look-alike characters
        code = String((0..<12).map { _ in alphabet.randomElement()! })
        self.macName = macName
        self.saveFolder = saveFolder
        self.onTransfer = onTransfer
    }

    // MARK: Control

    /// Starts listening and returns the port. Falls back to any free port if the preferred one is taken.
    public func start(preferredPort: UInt16 = 8642) async throws -> UInt16 {
        do { return try await listen(on: NWEndpoint.Port(rawValue: preferredPort) ?? .any) } catch { return try await listen(on: .any) }
    }

    private func listen(on port: NWEndpoint.Port) async throws -> UInt16 {
        let listener = try NWListener(using: .tcp, on: port)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            Task { await self.accept(connection) }
        }
        let once = Once()
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready: once.run { continuation.resume() }
                    case .failed(let error), .waiting(let error): once.run { continuation.resume(throwing: error) }
                    case .cancelled: once.run { continuation.resume(throwing: CancellationError()) }
                    default: break
                    }
                }
                listener.start(queue: DispatchQueue(label: "ferry.listener"))
            }
        } catch {
            listener.cancel()
            throw error
        }
        self.listener = listener
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                await self?.dropIdleConnections()
            }
        }
        return listener.port?.rawValue ?? 0
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        watchdog?.cancel()
        connections.values.forEach { $0.cancel() }
        connections = [:]
    }

    public func setSaveFolder(_ url: URL) { saveFolder = url }

    @discardableResult
    public func share(_ url: URL, as name: String? = nil) throws -> SharedFile {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let file = SharedFile(id: UUID().uuidString.lowercased(), name: name ?? url.lastPathComponent, size: UInt64(size), url: url)
        files.append(file)
        return file
    }

    public func unshare(_ id: String) { files.removeAll { $0.id == id } }

    // MARK: Connections

    private func accept(_ raw: NWConnection) async {
        guard listener != nil, connections.count < Self.maxConnections else { return raw.cancel() }
        let id = UUID()
        let connection = HTTPConnection(raw)
        connections[id] = connection
        connection.start()
        do {
            while true {
                let request = try await connection.readRequest()
                guard try await handle(request, connection) else { break }
            }
        } catch HTTPError.badRequest {
            try? await connection.respond("400 Bad Request", body: Data("Bad request".utf8), close: true)
        } catch {}
        connection.cancel()
        connections[id] = nil
    }

    private func dropIdleConnections() {
        for connection in connections.values where connection.idleSeconds > Self.idleLimit { connection.cancel() }
    }

    // MARK: Requests

    /// Returns whether the connection can be used for another request.
    private func handle(_ request: HTTPRequest, _ connection: HTTPConnection) async throws -> Bool {
        let parts = request.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.first == code else {
            try await connection.respond("404 Not Found", type: "text/html; charset=utf-8", body: Data(PhonePage.expired.utf8), close: true)
            return false
        }
        let keepAlive = request.headers["connection"]?.lowercased() != "close"
        switch (request.method, parts.count > 1 ? parts[1] : "") {
        case ("GET", ""):
            // Relative addresses on the page need the trailing slash.
            guard request.path.hasSuffix("/") else {
                try await connection.respond("302 Found", headers: ["Location": "/\(code)/"], body: Data())
                return keepAlive
            }
            try await connection.respond("200 OK", type: "text/html; charset=utf-8", headers: ["Content-Security-Policy": PhonePage.policy], body: Data(PhonePage.html.utf8))
            return keepAlive
        case ("GET", "state"):
            struct State: Encodable { struct File: Encodable { let id, name: String; let size: UInt64 }; let mac: String; let files: [File] }
            let state = State(mac: macName, files: files.map { .init(id: $0.id, name: $0.name, size: $0.size) })
            try await connection.respond("200 OK", type: "application/json", body: JSONEncoder().encode(state))
            return keepAlive
        case ("GET", "file"), ("HEAD", "file"):
            guard parts.count == 3, let file = files.first(where: { $0.id == parts[2] }) else { break }
            return try await sendFile(file, request, connection) && keepAlive
        case ("PUT", "upload"):
            return try await receiveFile(request, connection) && keepAlive
        default: break
        }
        try await connection.respond("404 Not Found", body: Data("Not found".utf8), close: true)
        return false
    }

    // MARK: Mac to phone

    private func sendFile(_ file: SharedFile, _ request: HTTPRequest, _ connection: HTTPConnection) async throws -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file.url), let size = try? handle.seekToEnd() else {
            try await connection.respond("410 Gone", body: Data("This file is no longer on the Mac.".utf8), close: true)
            return false
        }
        defer { try? handle.close() }
        let encoded = file.name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "file"
        var headers = ["Accept-Ranges": "bytes", "Content-Disposition": "attachment; filename*=UTF-8''\(encoded)"]
        var range: Range<UInt64> = 0..<size
        var status = "200 OK"
        if let wanted = request.headers["range"] {
            switch Self.parseRange(wanted, size: size) {
            case .some(.some(let parsed)):
                range = parsed
                status = "206 Partial Content"
                headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(size)"
            case .some(.none):
                try await connection.respond("416 Range Not Satisfiable", headers: ["Content-Range": "bytes */\(size)"], body: Data())
                return true
            case .none: break // not understood, so send everything
            }
        }
        try await connection.respond(status, type: "application/octet-stream", headers: headers, length: UInt64(range.count))
        guard request.method == "GET" else { return true }

        var transfer = WebTransfer(id: UUID(), name: file.name, direction: .toPhone, bytesDone: 0, bytesTotal: UInt64(range.count), state: .running)
        onTransfer(transfer)
        do {
            try handle.seek(toOffset: range.lowerBound)
            while transfer.bytesDone < transfer.bytesTotal {
                let wanted = Int(min(UInt64(Self.chunk), transfer.bytesTotal - transfer.bytesDone))
                guard let data = try handle.read(upToCount: wanted), !data.isEmpty else { throw HTTPError.closed }
                try await connection.write(data)
                transfer.bytesDone += UInt64(data.count)
                onTransfer(transfer)
            }
        } catch {
            transfer.state = .failed("The phone stopped the download.")
            onTransfer(transfer)
            throw error
        }
        transfer.state = .finished(file.url)
        onTransfer(transfer)
        return true
    }

    /// nil: ignore the header. .some(nil): the range is outside the file.
    static func parseRange(_ header: String, size: UInt64) -> Range<UInt64>?? {
        guard header.hasPrefix("bytes="), !header.contains(",") else { return .none }
        let ends = header.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard ends.count == 2 else { return .none }
        if ends[0].isEmpty {
            guard let count = UInt64(ends[1]) else { return .none }
            return count == 0 || size == 0 ? .some(nil) : .some(size - min(count, size)..<size)
        }
        guard let start = UInt64(ends[0]) else { return .none }
        guard start < size else { return .some(nil) }
        if ends[1].isEmpty { return .some(start..<size) }
        guard let last = UInt64(ends[1]), last >= start else { return .none }
        return .some(start..<min(last, size - 1) + 1)
    }

    // MARK: Phone to Mac

    private func receiveFile(_ request: HTTPRequest, _ connection: HTTPConnection) async throws -> Bool {
        guard let length = request.headers["content-length"].flatMap(UInt64.init) else {
            try await connection.respond("411 Length Required", body: Data("Length required".utf8), close: true)
            return false
        }
        let name = Self.safeName(request.query["name"] ?? "")
        let folder = saveFolder
        var transfer = WebTransfer(id: UUID(), name: name, direction: .toMac, bytesDone: 0, bytesTotal: length, state: .running)

        func refuse(_ status: String, _ message: String) async throws -> Bool {
            transfer.state = .failed(message)
            onTransfer(transfer)
            try await connection.respond(status, body: Data(message.utf8), close: true)
            return false
        }

        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           free > 0, UInt64(free) < length {
            return try await refuse("507 Insufficient Storage", "There isn’t enough space on the Mac.")
        }
        let partial = folder.appendingPathComponent(".ferry-\(UUID().uuidString).part")
        guard FileManager.default.createFile(atPath: partial.path, contents: nil), let handle = try? FileHandle(forWritingTo: partial) else {
            return try await refuse("500 Internal Server Error", "The Mac can’t save to “\(folder.lastPathComponent)”.")
        }
        onTransfer(transfer)
        do {
            if request.headers["expect"]?.lowercased() == "100-continue" { try await connection.write(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)) }
            try await connection.readBody(length: length) { data in
                try handle.write(contentsOf: data)
                transfer.bytesDone += UInt64(data.count)
                onTransfer(transfer)
            }
            try handle.close()
            if let modified = request.query["modified"].flatMap(Double.init), modified > 0 {
                try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: modified / 1000)], ofItemAtPath: partial.path)
            }
            Self.markAsDownloaded(partial)
            let final = try Self.moveWithoutReplacing(partial, to: folder, name: name)
            transfer.state = .finished(final)
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: partial)
            transfer.state = .failed("The upload was interrupted.")
            onTransfer(transfer)
            throw error
        }
        onTransfer(transfer)
        try await connection.respond("201 Created", body: Data("Saved".utf8))
        return true
    }

    /// Lets macOS check apps and documents that came from the network, as it does for browser downloads.
    private static func markAsDownloaded(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Ferry", kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
        try? url.setResourceValues(values)
    }

    static func safeName(_ name: String) -> String {
        var cleaned = String(name.map { $0 == "/" || $0 == ":" || $0.unicodeScalars.contains { $0.value < 32 } ? "_" : $0 })
        while cleaned.utf8.count > 240 { cleaned.removeFirst() } // keep the extension
        if cleaned.hasPrefix(".") { cleaned = "_" + cleaned.dropFirst() }
        return cleaned.isEmpty ? "Untitled" : cleaned
    }

    private static func moveWithoutReplacing(_ source: URL, to folder: URL, name: String) throws -> URL {
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var number = 0
        while true {
            let candidate = number == 0 ? name : "\(base) (\(number))" + (ext.isEmpty ? "" : ".\(ext)")
            let target = folder.appendingPathComponent(candidate)
            do {
                try FileManager.default.moveItem(at: source, to: target)
                return target
            } catch CocoaError.fileWriteFileExists { number += 1 }
        }
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ action: () -> Void) {
        let first = lock.withLock { defer { done = true }; return !done }
        if first { action() }
    }
}
