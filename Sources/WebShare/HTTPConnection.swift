import Foundation
import Network

struct HTTPRequest {
    var method: String
    var path: String                 // percent-encoded, without the query
    var query: [String: String]
    var headers: [String: String]    // lowercased names

    init?(head: Data) {
        guard let text = String(data: head, encoding: .utf8) else { return nil }
        var lines = text.components(separatedBy: "\r\n")
        let parts = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1."), parts[1].hasPrefix("/"),
              let components = URLComponents(string: String(parts[1])) else { return nil }
        method = String(parts[0])
        path = components.percentEncodedPath
        query = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { first, _ in first }
        headers = [:]
        for line in lines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
    }
}

enum HTTPError: Error { case closed, badRequest }

/// Minimal HTTP/1.1 over one TCP connection. Bodies are streamed, never held in memory.
final class HTTPConnection: @unchecked Sendable {
    private let connection: NWConnection
    private var buffer = Data()
    private let lock = NSLock()
    private var lastActivity = Date()

    init(_ connection: NWConnection) { self.connection = connection }

    func start() { connection.start(queue: DispatchQueue(label: "ferry.http")) }
    func cancel() { connection.cancel() }

    var idleSeconds: TimeInterval { lock.withLock { Date().timeIntervalSince(lastActivity) } }
    private func touch() { lock.withLock { lastActivity = Date() } }

    private func receive(max: Int) async throws -> Data {
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: max) { data, _, _, error in
                if let data, !data.isEmpty { continuation.resume(returning: data) } else { continuation.resume(throwing: error ?? HTTPError.closed) }
            }
        }
        touch()
        return data
    }

    func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
        touch()
    }

    func readRequest() async throws -> HTTPRequest {
        let end = Data("\r\n\r\n".utf8)
        while true {
            if let range = buffer.range(of: end) {
                let head = Data(buffer[..<range.lowerBound])
                buffer = Data(buffer[range.upperBound...])
                guard let request = HTTPRequest(head: head) else { throw HTTPError.badRequest }
                return request
            }
            guard buffer.count < 32_768 else { throw HTTPError.badRequest }
            buffer.append(try await receive(max: 16_384))
        }
    }

    func readBody(length: UInt64, _ deliver: (Data) throws -> Void) async throws {
        var remaining = length
        while remaining > 0 {
            if buffer.isEmpty { buffer = try await receive(max: 1 << 20) }
            let chunk = Data(buffer.prefix(Int(min(UInt64(buffer.count), remaining))))
            buffer = Data(buffer.dropFirst(chunk.count))
            remaining -= UInt64(chunk.count)
            try deliver(chunk)
        }
    }

    func respond(_ status: String, type: String = "text/plain; charset=utf-8", headers: [String: String] = [:], length: UInt64, close: Bool = false) async throws {
        var head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(length)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        if close { head += "Connection: close\r\n" }
        try await write(Data((head + "\r\n").utf8))
    }

    func respond(_ status: String, type: String = "text/plain; charset=utf-8", headers: [String: String] = [:], body: Data, close: Bool = false) async throws {
        try await respond(status, type: type, headers: headers, length: UInt64(body.count), close: close)
        if !body.isEmpty { try await write(body) }
    }
}
