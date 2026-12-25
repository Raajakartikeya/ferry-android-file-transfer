import Foundation

/// Raw access to the phone's bulk endpoints.
public protocol MTPTransport: AnyObject {
    var maxPacketSize: Int { get }
    /// Sends one buffer. An empty buffer sends a zero-length packet.
    func write(_ data: Data, timeout: TimeInterval) throws
    /// Reads until `max` bytes or a short packet. `max` must be a multiple of `maxPacketSize`.
    func read(max: Int, timeout: TimeInterval) throws -> Data
    /// Tells the phone to abandon a transaction and waits until it is ready again.
    func cancel(transaction: UInt32) throws
    func close()
}

/// One MTP conversation with a phone. MTP allows a single operation at a time,
/// so everything runs on one private serial queue (USB calls block their thread).
public actor MTPSession {
    private let queue = DispatchSerialQueue(label: "ferry.mtp")
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let transport: MTPTransport
    private var transaction: UInt32 = 0
    private var inbox = Data()
    private var operations: Set<UInt16> = []

    static let bufferSize = 1 << 20
    /// Files are fetched in parts so a download can be cancelled and folders browsed meanwhile.
    public static let partSize = 4 << 20
    private var replyTimeout: TimeInterval = 30
    /// Phones flush big files to storage before answering.
    private let finishTimeout: TimeInterval = 180

    public init(transport: MTPTransport) { self.transport = transport }

    // MARK: Session

    public func open() throws -> MTPDeviceInfo {
        // A working phone answers these at once, so don't leave the user waiting for one that has jammed.
        replyTimeout = 5
        defer { replyTimeout = 30 }
        // Transaction 0 is reserved for requests outside a session.
        let info = try MTPDeviceInfo(collect(MTPOperation.getDeviceInfo, [], transaction: 0))
        guard info.operations.contains(MTPOperation.getObjectHandles) else { throw MTPError.notAnMTPDevice }
        operations = info.operations
        do {
            try perform(MTPOperation.openSession, [1], transaction: 0)
        } catch MTPError.response(MTPResponse.sessionAlreadyOpen) {
            // Left over from a program that didn't close it. Start a clean one.
            _ = try? perform(MTPOperation.closeSession, [])
            try perform(MTPOperation.openSession, [1], transaction: 0)
        }
        transaction = 0
        return info
    }

    public func close() {
        replyTimeout = 1
        _ = try? perform(MTPOperation.closeSession, [])
        transport.close()
    }

    // MARK: Browsing

    /// Empty while the phone is locked or set to charge only.
    public func storages() throws -> [MTPStorage] {
        var reader = ByteReader(try collect(MTPOperation.getStorageIDs, []))
        return try reader.array(UInt32.self).compactMap { id in
            guard id & 0xFFFF != 0 else { return nil } // an empty card slot
            return try MTPStorage(id: id, collect(MTPOperation.getStorageInfo, [id]))
        }
    }

    public func childHandles(storage: UInt32, parent: UInt32?) throws -> [UInt32] {
        var reader = ByteReader(try collect(MTPOperation.getObjectHandles, [storage, 0, parent ?? mtpRootParent]))
        return try reader.array(UInt32.self)
    }

    public func object(_ handle: UInt32) throws -> MTPObject {
        var object = try MTPObject(id: handle, collect(MTPOperation.getObjectInfo, [handle]))
        if object.size == UInt64(UInt32.max), !object.isFolder, operations.contains(MTPOperation.getObjectPropValue) {
            var reader = ByteReader(try collect(MTPOperation.getObjectPropValue, [handle, mtpObjectSizeProperty]))
            object.size = try reader.integer(UInt64.self)
        }
        return object
    }

    /// Items deleted between the two requests are skipped.
    public func children(storage: UInt32, parent: UInt32?) async throws -> [MTPObject] {
        var result: [MTPObject] = []
        for handle in try childHandles(storage: storage, parent: parent) {
            try Task.checkCancellation()
            if let item = try? object(handle, ignoringMissing: true) { result.append(item) }
        }
        return result
    }

    /// Returns nil instead of failing when the phone no longer has the item.
    public func object(_ handle: UInt32, ignoringMissing: Bool) throws -> MTPObject? {
        do { return try object(handle) } catch let error as MTPError {
            if ignoringMissing, case .response = error, !error.isFatal { return nil }
            throw error
        }
    }

    // MARK: Changing things

    public func createFolder(named name: String, storage: UInt32, parent: UInt32?) throws -> UInt32 {
        try announce(storage: storage, parent: parent, name: name, size: 0, isFolder: true, modified: nil)
    }

    public func delete(_ handle: UInt32) throws {
        try perform(MTPOperation.deleteObject, [handle, 0])
    }

    // MARK: Phone to Mac

    private var canReadParts64: Bool { operations.contains(MTPOperation.getPartialObject64) }

    public func canReadParts(size: UInt64) -> Bool {
        canReadParts64 || (operations.contains(MTPOperation.getPartialObject) && size < UInt64(UInt32.max))
    }

    public func readPart(_ handle: UInt32, offset: UInt64, count: Int) throws -> Data {
        if canReadParts64 {
            return try collect(MTPOperation.getPartialObject64,
                               [handle, UInt32(truncatingIfNeeded: offset), UInt32(offset >> 32), UInt32(count)], reserve: count)
        }
        return try collect(MTPOperation.getPartialObject, [handle, UInt32(offset), UInt32(count)], reserve: count)
    }

    /// For phones that can only send a file in one go.
    public func readWhole(_ handle: UInt32, isCancelled: @Sendable () -> Bool, receive: @Sendable (Data) throws -> Void) throws {
        var failure: Error?
        try exchange(MTPOperation.getObject, [handle], output: nil) { chunk in
            // Even after a failure the rest has to be read, or the next request would get it.
            guard failure == nil else { return }
            if isCancelled() { failure = CancellationError(); return }
            do { try receive(chunk) } catch { failure = error }
        }
        if let failure { throw failure }
    }

    // MARK: Mac to phone

    /// `next` returns up to the requested number of bytes, and fewer only at the end of the file.
    public func send(name: String, size: UInt64, modified: Date?, storage: UInt32, parent: UInt32?,
                     isCancelled: @escaping @Sendable () -> Bool,
                     next: @escaping @Sendable (Int) throws -> Data,
                     progress: @escaping @Sendable (Int) -> Void) throws -> UInt32 {
        let handle = try announce(storage: storage, parent: parent, name: name, size: size, isFolder: false, modified: modified)
        do {
            try exchange(MTPOperation.sendObject, [], output: Output(size: size) { wanted in
                if isCancelled() { throw CancellationError() }
                let chunk = try next(wanted)
                guard chunk.count == wanted else { throw MTPError.sourceChanged(name) }
                progress(chunk.count)
                return chunk
            }) { _ in }
        } catch {
            // Don't leave half a file on the phone.
            if (error as? MTPError)?.isFatal != true { try? delete(handle) }
            throw error
        }
        return handle
    }

    private func announce(storage: UInt32, parent: UInt32?, name: String, size: UInt64, isFolder: Bool, modified: Date?) throws -> UInt32 {
        let parent = parent ?? mtpRootParent
        let dataset = MTPObject.dataset(storage: storage, parent: parent, name: name, size: size, isFolder: isFolder, modified: modified)
        var remaining = dataset
        let reply = try exchange(MTPOperation.sendObjectInfo, [storage, parent], output: Output(size: UInt64(dataset.count)) { count in
            defer { remaining = Data(remaining.dropFirst(count)) }
            return Data(remaining.prefix(count))
        }) { _ in }
        guard reply.count >= 3 else { throw MTPError.malformed("no handle for new item") }
        return reply[2]
    }

    // MARK: Transactions

    private struct Output {
        var size: UInt64
        var next: (Int) throws -> Data
    }

    private func collect(_ code: UInt16, _ parameters: [UInt32], transaction: UInt32? = nil, reserve: Int = 0) throws -> Data {
        var data = Data(capacity: reserve)
        try exchange(code, parameters, transaction: transaction, output: nil) { chunk in
            guard data.count + chunk.count <= 64 << 20 else { throw MTPError.malformed("reply too large") }
            data.append(chunk)
        }
        return data
    }

    @discardableResult
    private func perform(_ code: UInt16, _ parameters: [UInt32], transaction: UInt32? = nil) throws -> [UInt32] {
        try exchange(code, parameters, transaction: transaction, output: nil) { _ in }
    }

    /// Runs one operation: command, optional data in either direction, response.
    @discardableResult
    private func exchange(_ code: UInt16, _ parameters: [UInt32], transaction fixed: UInt32? = nil,
                          output: Output?, input: (Data) throws -> Void) throws -> [UInt32] {
        let id: UInt32
        if let fixed { id = fixed } else {
            transaction = transaction >= 0xFFFF_FFFE ? 1 : transaction + 1
            id = transaction
        }
        inbox.removeAll()

        var command = MTPContainer(kind: .command, code: code, transaction: id, payload: UInt64(parameters.count * 4)).header
        for parameter in parameters { command.appendLE(parameter) }
        try transport.write(command, timeout: replyTimeout)

        if let output {
            do { try send(output, code: code, transaction: id) } catch let error where !(error is MTPError) || (error as? MTPError)?.isFatal == false {
                try transport.cancel(transaction: id)
                throw error
            }
        }
        return try receive(transaction: id, timeout: output == nil ? replyTimeout : finishTimeout, input: input)
    }

    private func send(_ output: Output, code: UInt16, transaction: UInt32) throws {
        var remaining = output.size
        var buffer = MTPContainer(kind: .data, code: code, transaction: transaction, payload: output.size).header
        var last = 0
        repeat {
            let count = Int(min(UInt64(Self.bufferSize - buffer.count), remaining))
            if count > 0 { buffer.append(try output.next(count)) }
            remaining -= UInt64(count)
            try transport.write(buffer, timeout: replyTimeout)
            last = buffer.count
            buffer = Data()
        } while remaining > 0
        // A transfer that fills its last packet needs an empty one to mark the end.
        if last % transport.maxPacketSize == 0 { try transport.write(Data(), timeout: replyTimeout) }
    }

    private func receive(transaction id: UInt32, timeout: TimeInterval, input: (Data) throws -> Void) throws -> [UInt32] {
        while true {
            // Reading a single packet first is always safe: a larger read could swallow the next container.
            var idleReads = 0
            while inbox.count < MTPContainer.headerSize {
                let packet = try transport.read(max: transport.maxPacketSize, timeout: timeout)
                idleReads = packet.isEmpty ? idleReads + 1 : 0
                guard idleReads < 8 else { throw MTPError.malformed("empty replies") }
                inbox.append(packet)
            }
            let container = try MTPContainer(header: Data(inbox.prefix(MTPContainer.headerSize)))
            inbox = Data(inbox.dropFirst(MTPContainer.headerSize))
            let isCurrent = container.transaction == id

            switch MTPContainer.Kind(rawValue: container.kind) {
            case .data:
                try readPayload(container, timeout: timeout) { if isCurrent { try input($0) } }
            case .response:
                var payload = Data()
                try readPayload(container, timeout: timeout) { payload.append($0) }
                guard isCurrent else { continue } // the tail of a cancelled operation
                guard container.code == MTPResponse.ok else { throw MTPError.response(container.code) }
                var reader = ByteReader(payload)
                return try (0..<payload.count / 4).map { _ in try reader.integer(UInt32.self) }
            default:
                throw MTPError.malformed("unknown container")
            }
        }
    }

    private func readPayload(_ container: MTPContainer, timeout: TimeInterval, deliver: (Data) throws -> Void) throws {
        let packet = transport.maxPacketSize
        if container.length == MTPContainer.unknownLength {
            if !inbox.isEmpty {
                let first = inbox
                inbox.removeAll()
                try deliver(first)
                if (first.count + MTPContainer.headerSize) % packet != 0 { return }
            }
            while true {
                let chunk = try transport.read(max: Self.bufferSize, timeout: timeout)
                if !chunk.isEmpty { try deliver(chunk) }
                if chunk.count < Self.bufferSize { return }
            }
        }
        var remaining = Int(container.length) - MTPContainer.headerSize
        while remaining > 0 {
            if inbox.isEmpty {
                let wanted = min(Self.bufferSize, (remaining + packet - 1) / packet * packet)
                inbox = try transport.read(max: wanted, timeout: timeout)
                guard !inbox.isEmpty else { throw MTPError.malformed("data ended early") }
            }
            let chunk = Data(inbox.prefix(remaining))
            inbox = Data(inbox.dropFirst(chunk.count))
            remaining -= chunk.count
            try deliver(chunk)
        }
    }
}
