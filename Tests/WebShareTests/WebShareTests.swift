import Foundation
import Testing
@testable import WebShare

private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [WebTransfer] = []
    func add(_ item: WebTransfer) { lock.withLock { items.append(item) } }
    var last: WebTransfer? { lock.withLock { items.last } }
}

private struct Fixture {
    let folder: URL
    let server: ShareServer
    let base: URL
    let log = Log()

    init() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-web-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        server = ShareServer(macName: "Test Mac", saveFolder: folder.appendingPathComponent("in"), onTransfer: log.add)
        let port = try await server.start(preferredPort: 0)
        base = URL(string: "http://127.0.0.1:\(port)/\(server.code)/")!
    }

    var received: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("in").path)) ?? []).sorted() }
    func finish() async { await server.stop(); try? FileManager.default.removeItem(at: folder) }

    func request(_ path: String, method: String = "GET", headers: [String: String] = [:], body: Data? = nil) async throws -> (Int, Data, HTTPURLResponse) {
        var request = URLRequest(url: path.isEmpty ? base : URL(string: path, relativeTo: base)!)
        request.httpMethod = method
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let (data, response) = body == nil ? try await URLSession.shared.data(for: request) : try await URLSession.shared.upload(for: request, from: body!)
        let http = response as! HTTPURLResponse
        return (http.statusCode, data, http)
    }
}

private func random(_ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) }) }

@Suite struct Server {
    @Test func servesThePageOnlyWithTheCode() async throws {
        let f = try await Fixture()
        let page = try await f.request("")
        #expect(page.0 == 200 && String(decoding: page.1, as: UTF8.self).contains("Send files to Mac"))
        for path in ["/", "/state", "/wrongcode/state", "/wrongcode/upload?name=x"] { #expect(try await f.request(path).0 == 404) }
        #expect(try await f.request("/wrongcode/upload?name=x", method: "PUT", body: random(10)).0 == 404)
        #expect(f.received.isEmpty)
        await f.finish()
    }

    @Test(arguments: [0, 1, 70_000, 5_000_000]) func receivesFiles(size: Int) async throws {
        let f = try await Fixture()
        let name = "Foto ñ 😀 & 100%.jpg"
        let query = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        #expect(try await f.request("upload?name=\(query)&modified=1700000000000", method: "PUT", body: random(size)).0 == 201)
        #expect(try await f.request("upload?name=\(query)", method: "PUT", body: random(3)).0 == 201)
        #expect(f.received == ["Foto ñ 😀 & 100% (1).jpg", name].sorted())
        let url = f.folder.appendingPathComponent("in/\(name)")
        #expect(try Data(contentsOf: url) == random(size))
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date == Date(timeIntervalSince1970: 1_700_000_000))
        if case .finished = f.log.last?.state {} else { Issue.record("not finished") }
        await f.finish()
    }

    @Test func sendsFilesAndRanges() async throws {
        let f = try await Fixture()
        let data = random(3_000_000)
        let url = f.folder.appendingPathComponent("Résumé \"v2\".pdf")
        try data.write(to: url)
        let file = try await f.server.share(url)
        let state = try await f.request("state")
        #expect(String(decoding: state.1, as: UTF8.self).contains("\"size\":3000000"))
        let whole = try await f.request("file/\(file.id)")
        #expect(whole.0 == 200 && whole.1 == data)
        #expect(whole.2.value(forHTTPHeaderField: "Content-Disposition")?.contains("\"") == false)
        let part = try await f.request("file/\(file.id)", headers: ["Range": "bytes=2999990-"])
        #expect(part.0 == 206 && part.1 == data.suffix(10))
        #expect(try await f.request("file/\(file.id)", headers: ["Range": "bytes=3000000-"]).0 == 416)
        await f.server.unshare(file.id)
        #expect(try await f.request("file/\(file.id)").0 == 404)
        await f.finish()
    }

    @Test(.timeLimit(.minutes(1))) func interruptedUploadLeavesNothing() async throws {
        let f = try await Fixture()
        let socket = Socket(port: f.base.port!)
        socket.send("PUT /\(f.server.code)/upload?name=half HTTP/1.1\r\nHost: x\r\nContent-Length: 1000000\r\n\r\npartial")
        while f.log.last?.bytesDone != 7 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(f.received.count == 1) // the hidden partial file
        socket.close()
        while f.log.last?.state == .running { try await Task.sleep(for: .milliseconds(10)) }
        #expect(f.received.isEmpty)
        await f.finish()
    }

    @Test func survivesGarbage() async throws {
        let f = try await Fixture()
        for text in ["\r\n\r\n", "GET\r\n\r\n", "GET /%zz HTTP/1.1\r\n\r\n", "\u{0}\u{1}\r\n\r\n", String(repeating: "a", count: 40_000)] {
            let socket = Socket(port: f.base.port!)
            socket.send(text)
            #expect(socket.receive().hasPrefix("HTTP/1.1 4"))
            socket.close()
        }
        #expect(try await f.request("state").0 == 200)
        await f.finish()
    }
}

@Suite struct Rules {
    @Test func namesStayInsideTheFolder() {
        #expect(ShareServer.safeName("../../x") == "_._.._x")
        #expect(ShareServer.safeName("..") == "_.")
        #expect(ShareServer.safeName(".zshrc") == "_zshrc")
        #expect(ShareServer.safeName("") == "Untitled")
        #expect(ShareServer.safeName(String(repeating: "é", count: 300) + ".jpg").hasSuffix(".jpg"))
    }

    @Test func ranges() {
        #expect(ShareServer.parseRange("bytes=0-0", size: 10) == .some(0..<1))
        #expect(ShareServer.parseRange("bytes=5-99", size: 10) == .some(5..<10))
        #expect(ShareServer.parseRange("bytes=-3", size: 10) == .some(7..<10))
        #expect(ShareServer.parseRange("bytes=10-", size: 10) == .some(nil))
        #expect(ShareServer.parseRange("bytes=0-18446744073709551615", size: 10) == .some(0..<10))
        #expect(ShareServer.parseRange("lines=1-2", size: 10) == .none)
    }

    @Test func picksTheRealNetwork() {
        #expect(LocalNetwork.best([("utun3", "10.8.0.2"), ("bridge100", "192.168.64.1"), ("en5", "169.254.1.1"), ("en1", "192.168.1.9"), ("en0", "192.168.1.5")]) == "192.168.1.5")
        #expect(LocalNetwork.best([]) == nil)
    }
}

/// A plain blocking socket, for requests URLSession refuses to make.
private struct Socket {
    let descriptor: Int32
    init(port: Int) {
        descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var limit = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    }
    func send(_ text: String) { let bytes = Array(text.utf8); _ = Darwin.send(descriptor, bytes, bytes.count, 0) }
    func receive() -> String {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = recv(descriptor, &buffer, buffer.count, 0)
        return String(decoding: buffer.prefix(max(0, count)), as: UTF8.self)
    }
    func close() { Darwin.close(descriptor) }
}
