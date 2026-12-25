#if DEBUG
import Foundation

/// An in-memory phone for tests and for trying the interface without hardware (`--demo`).
///
/// It works on individual USB packets, so mistakes in packet handling that would hang a real
/// phone (a missing zero-length packet, an oversized read) show up as timeouts here.
public final class SimulatedPhone: MTPTransport, @unchecked Sendable {
    public struct Item {
        public var name: String
        public var parent: UInt32
        public var data: Data?          // nil for folders
        public var reportedSize: UInt64?
        public var modified = "20260131T101530"
    }

    public let maxPacketSize: Int
    public var items: [UInt32: Item] = [:]
    public var isLocked = false
    public var supportsParts = true
    /// Older Android versions send the 12-byte header as its own packet.
    public var sendsHeaderAlone = false
    public var freeSpace: UInt64 = 64_000_000_000
    /// Handles whose contents can't be read.
    public var unreadable: Set<UInt32> = []
    public var secondsPerMegabyte = 0.0
    /// Pulls the cable after this many more transfers.
    public var disconnectAfter: Int?
    public private(set) var cancelledTransactions: [UInt32] = []

    private var nextHandle: UInt32 = 1
    private var outgoing: [Data] = []       // packets waiting for the Mac
    private var incoming = Data()           // the transfer being received
    private var command: (code: UInt16, transaction: UInt32, parameters: [UInt32])?
    private var pendingFile: UInt32?
    private var sessionOpen = false

    public init(maxPacketSize: Int = 512) { self.maxPacketSize = maxPacketSize }

    @discardableResult
    public func add(_ name: String, parent: UInt32 = 0, data: Data? = nil, reportedSize: UInt64? = nil) -> UInt32 {
        defer { nextHandle += 1 }
        items[nextHandle] = Item(name: name, parent: parent, data: data, reportedSize: reportedSize)
        return nextHandle
    }

    public func item(named name: String) -> Item? { items.values.first { $0.name == name } }

    // MARK: Transport

    private func tick(_ bytes: Int) throws {
        if let left = disconnectAfter {
            guard left > 0 else { throw MTPError.disconnected }
            disconnectAfter = left - 1
        }
        if secondsPerMegabyte > 0 { usleep(UInt32(Double(bytes) / 1_048_576 * secondsPerMegabyte * 1_000_000)) }
    }

    public func write(_ data: Data, timeout: TimeInterval) throws {
        try tick(data.count)
        incoming.append(data)
        if data.isEmpty || data.count % maxPacketSize != 0 {
            let transfer = incoming
            incoming = Data()
            try handle(transfer)
        }
    }

    public func read(max: Int, timeout: TimeInterval) throws -> Data {
        precondition(max > 0 && max % maxPacketSize == 0, "reads must be whole packets")
        var result = Data()
        while result.count < max {
            guard !outgoing.isEmpty else { throw MTPError.timeout }
            let packet = outgoing.removeFirst()
            result.append(packet)
            if packet.count < maxPacketSize { break }
        }
        try tick(result.count)
        return result
    }

    public func cancel(transaction: UInt32) throws {
        cancelledTransactions.append(transaction)
        incoming = Data()
        command = nil
        outgoing = []
    }

    public func close() {}

    // MARK: Phone side

    private func queue(_ transfer: Data) {
        var rest = transfer[...]
        repeat {
            outgoing.append(Data(rest.prefix(maxPacketSize)))
            rest = rest.dropFirst(maxPacketSize)
        } while !rest.isEmpty
        if transfer.count % maxPacketSize == 0, !transfer.isEmpty { outgoing.append(Data()) }
    }

    private func reply(_ payload: Data) {
        guard let command else { return }
        let header = MTPContainer(kind: .data, code: command.code, transaction: command.transaction, payload: UInt64(payload.count)).header
        if sendsHeaderAlone { queue(header); if !payload.isEmpty { queue(payload) } } else { queue(header + payload) }
    }

    private func respond(_ code: UInt16 = MTPResponse.ok, _ parameters: [UInt32] = []) {
        guard let command else { return }
        var data = MTPContainer(kind: .response, code: code, transaction: command.transaction, payload: UInt64(parameters.count * 4)).header
        parameters.forEach { data.appendLE($0) }
        queue(data)
        self.command = nil
    }

    private func handle(_ transfer: Data) throws {
        let container = try MTPContainer(header: Data(transfer.prefix(12)))
        let payload = Data(transfer.dropFirst(12))
        if container.kind == MTPContainer.Kind.command.rawValue {
            var reader = ByteReader(payload)
            let parameters = try (0..<payload.count / 4).map { _ in try reader.integer(UInt32.self) }
            command = (container.code, container.transaction, parameters)
            if ![MTPOperation.sendObjectInfo, MTPOperation.sendObject].contains(container.code) { run(container.code, parameters) }
        } else {
            guard let command, command.code == container.code, Int(container.length) == transfer.count else { throw MTPError.malformed("simulated phone: bad data phase") }
            try receive(command.code, command.parameters, payload)
        }
    }

    private func run(_ code: UInt16, _ p: [UInt32]) {
        if code != MTPOperation.getDeviceInfo, code != MTPOperation.openSession, !sessionOpen { return respond(0x2003) }
        var d = Data()
        switch code {
        case MTPOperation.getDeviceInfo:
            var operations: [UInt16] = [0x1001, 0x1002, 0x1003, 0x1004, 0x1005, 0x1007, 0x1008, 0x1009, 0x100B, 0x100C, 0x100D, 0x9803]
            if supportsParts { operations += [0x101B, 0x95C1] }
            d.appendLE(UInt16(100)); d.appendLE(UInt32(6)); d.appendLE(UInt16(100))
            d.appendMTPString("microsoft.com: 1.0; android.com: 1.0;")
            d.appendLE(UInt16(0))
            d.appendLE(UInt32(operations.count)); operations.forEach { d.appendLE($0) }
            for _ in 0..<4 { d.appendLE(UInt32(0)) }
            ["Google", "Pixel (simulated)", "1.0", "SIM0001"].forEach { d.appendMTPString($0) }
            reply(d); respond()
        case MTPOperation.openSession:
            if sessionOpen { return respond(MTPResponse.sessionAlreadyOpen) }
            sessionOpen = true; respond()
        case MTPOperation.closeSession:
            sessionOpen = false; respond()
        case MTPOperation.getStorageIDs:
            d.appendLE(UInt32(isLocked ? 0 : 1)); if !isLocked { d.appendLE(UInt32(0x0001_0001)) }
            reply(d); respond()
        case MTPOperation.getStorageInfo:
            d.appendLE(UInt16(3)); d.appendLE(UInt16(2)); d.appendLE(UInt16(0))
            d.appendLE(UInt64(128_000_000_000)); d.appendLE(freeSpace); d.appendLE(UInt32(1 << 30))
            d.appendMTPString("Internal shared storage"); d.appendMTPString("")
            reply(d); respond()
        case MTPOperation.getObjectHandles:
            let parent = p[2] == mtpRootParent ? 0 : p[2]
            let handles = items.filter { $0.value.parent == parent }.keys.sorted()
            d.appendLE(UInt32(handles.count)); handles.forEach { d.appendLE($0) }
            reply(d); respond()
        case MTPOperation.getObjectInfo:
            guard let item = items[p[0]] else { return respond(0x2009) }
            d.appendLE(UInt32(0x0001_0001)); d.appendLE(item.data == nil ? MTPFormat.folder : MTPFormat.undefined); d.appendLE(UInt16(0))
            d.appendLE(UInt32(clamping: item.reportedSize ?? UInt64(item.data?.count ?? 0)))
            d.appendLE(UInt16(0)); for _ in 0..<6 { d.appendLE(UInt32(0)) }
            d.appendLE(item.parent); d.appendLE(UInt16(item.data == nil ? 1 : 0)); d.appendLE(UInt32(0)); d.appendLE(UInt32(0))
            [item.name, "", item.modified, ""].forEach { d.appendMTPString($0) }
            reply(d); respond()
        case MTPOperation.getObjectPropValue:
            guard let item = items[p[0]], p[1] == mtpObjectSizeProperty else { return respond(0x2009) }
            d.appendLE(item.reportedSize ?? UInt64(item.data?.count ?? 0))
            reply(d); respond()
        case MTPOperation.getObject:
            guard let data = items[p[0]]?.data else { return respond(0x2009) }
            guard !unreadable.contains(p[0]) else { return respond(0x200F) }
            reply(data); respond()
        case MTPOperation.getPartialObject64:
            guard let data = items[p[0]]?.data else { return respond(0x2009) }
            guard !unreadable.contains(p[0]) else { return respond(0x200F) }
            let part = Data(data.dropFirst(Int(p[1]) | Int(p[2]) << 32).prefix(Int(p[3])))
            reply(part); respond(MTPResponse.ok, [UInt32(part.count)])
        case MTPOperation.deleteObject:
            guard items[p[0]] != nil else { return respond(0x2009) }
            remove(p[0]); respond()
        default: respond(0x2005)
        }
    }

    private func remove(_ handle: UInt32) {
        items.filter { $0.value.parent == handle }.keys.forEach(remove)
        items[handle] = nil
    }

    private func receive(_ code: UInt16, _ p: [UInt32], _ payload: Data) throws {
        if code == MTPOperation.sendObject {
            guard let handle = pendingFile else { return respond(0x2015) }
            items[handle]?.data = payload
            pendingFile = nil
            return respond()
        }
        let info = try MTPObject(id: 0, payload)
        let parent = p[1] == mtpRootParent ? 0 : p[1]
        guard info.size <= freeSpace else { return respond(0x200C) }
        // Like Android, refuse a name that is already used.
        guard !items.values.contains(where: { $0.parent == parent && $0.name.lowercased() == info.name.lowercased() }) else { return respond(0x2002) }
        let handle = add(info.name, parent: parent, data: info.isFolder ? nil : Data())
        if let modified = info.modified { items[handle]?.modified = MTPDate.format(modified) }
        if !info.isFolder { pendingFile = handle }
        respond(MTPResponse.ok, [p[0], p[1], handle])
    }

    /// A phone with some believable contents.
    public static func demo() -> SimulatedPhone {
        let phone = SimulatedPhone()
        let camera = phone.add("Camera", parent: phone.add("DCIM"))
        for i in 1...40 { phone.add(String(format: "IMG_20260%d%02d_%06d.jpg", i % 9 + 1, i % 28 + 1, i * 7919), parent: camera, data: Data(count: 1_500_000 + i * 41_000)) }
        phone.add("VID_20260704_201502.mp4", parent: camera, data: Data(count: 60_000_000))
        let documents = phone.add("Documents")
        phone.add("Boarding pass.pdf", parent: documents, data: Data("Boarding pass".utf8))
        phone.add("Notes.txt", parent: documents, data: Data("Hello from the simulated phone\n".utf8))
        for name in ["Download", "Movies", "Music", "Pictures"] { phone.add(name) }
        phone.secondsPerMegabyte = 0.03
        return phone
    }
}
#endif
