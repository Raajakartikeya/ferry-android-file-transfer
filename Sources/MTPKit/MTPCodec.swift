import Foundation

/// Operation codes. The 0x95xx codes are Android's extensions.
enum MTPOperation {
    static let getDeviceInfo: UInt16 = 0x1001
    static let openSession: UInt16 = 0x1002
    static let closeSession: UInt16 = 0x1003
    static let getStorageIDs: UInt16 = 0x1004
    static let getStorageInfo: UInt16 = 0x1005
    static let getObjectHandles: UInt16 = 0x1007
    static let getObjectInfo: UInt16 = 0x1008
    static let getObject: UInt16 = 0x1009
    static let deleteObject: UInt16 = 0x100B
    static let sendObjectInfo: UInt16 = 0x100C
    static let sendObject: UInt16 = 0x100D
    static let getPartialObject: UInt16 = 0x101B
    static let getObjectPropValue: UInt16 = 0x9803
    static let getPartialObject64: UInt16 = 0x95C1
}

enum MTPResponse {
    static let ok: UInt16 = 0x2001
    static let sessionAlreadyOpen: UInt16 = 0x201E
}

enum MTPFormat {
    static let undefined: UInt16 = 0x3000
    static let folder: UInt16 = 0x3001
}

let mtpObjectSizeProperty: UInt32 = 0xDC04
let mtpRootParent: UInt32 = 0xFFFF_FFFF

public enum MTPError: Error, Equatable, LocalizedError {
    /// The phone answered with an MTP error code.
    case response(UInt16)
    /// The phone sent something that does not follow the protocol.
    case malformed(String)
    case timeout
    case disconnected
    case usb(Int32)
    /// Another process has the phone open.
    case inUse(owner: String, pid: Int32)
    case notAnMTPDevice
    case sourceChanged(String)

    /// True when the connection itself is unusable, so later files would fail too.
    public var isFatal: Bool {
        switch self {
        case .response(let code): return code == 0x2003 || code == 0x200C || code == 0x2013
        case .sourceChanged: return false
        default: return true
        }
    }

    public var errorDescription: String? {
        switch self {
        case .response(let code):
            switch code {
            case 0x2003: return "The phone closed the connection. Unplug it and plug it in again."
            case 0x2005: return "The phone doesn’t support this action."
            case 0x2009: return "This item is no longer on the phone. Refresh the folder."
            case 0x200C: return "The phone’s storage is full."
            case 0x200D: return "This item is write-protected."
            case 0x200E: return "The phone’s storage is read-only."
            case 0x200F: return "The phone denied access to this item."
            case 0x2013: return "The phone’s storage isn’t available. Unlock the phone and try again."
            case 0x2019: return "The phone is busy. Try again in a moment."
            case 0xA809: return "The file is too large for the phone’s storage."
            default: return "The phone reported an error (0x\(String(code, radix: 16)))."
            }
        case .malformed(let what): return "The phone sent an unexpected reply (\(what)). Reconnect it and try again."
        case .timeout: return "The phone stopped responding. Unlock it, then reconnect the cable."
        case .disconnected: return "The phone was disconnected."
        case .usb(let code): return "USB error 0x\(String(UInt32(bitPattern: code), radix: 16)). Reconnect the cable and try again."
        case .inUse(let owner, _): return "\(owner) is using the phone."
        case .notAnMTPDevice: return "This device doesn’t offer file transfer."
        case .sourceChanged(let name): return "“\(name)” changed while it was being copied."
        }
    }
}

// MARK: - Little-endian reading and writing

struct ByteReader {
    private let bytes: [UInt8]
    private var position = 0

    init(_ data: Data) { bytes = [UInt8](data) }

    mutating func integer<T: FixedWidthInteger>(_ type: T.Type = T.self) throws -> T {
        let size = MemoryLayout<T>.size
        guard position + size <= bytes.count else { throw MTPError.malformed("short data") }
        var value: T = 0
        for i in 0..<size { value |= T(truncatingIfNeeded: bytes[position + i]) << T(8 * i) }
        position += size
        return value
    }

    mutating func array<T: FixedWidthInteger>(_ type: T.Type = T.self) throws -> [T] {
        let count = Int(try integer(UInt32.self))
        guard count <= (bytes.count - position) / MemoryLayout<T>.size else { throw MTPError.malformed("bad list length") }
        return try (0..<count).map { _ in try integer(T.self) }
    }

    /// A length byte (counting the terminator) followed by UTF-16.
    mutating func string() throws -> String {
        let count = Int(try integer(UInt8.self))
        var units = try (0..<count).map { _ in try integer(UInt16.self) }
        if let end = units.firstIndex(of: 0) { units.removeSubrange(end...) }
        return String(decoding: units, as: UTF16.self)
    }
}

extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    mutating func appendMTPString(_ string: String) {
        guard !string.isEmpty else { return append(0) }
        let units = Array(string.utf16.prefix(254))
        append(UInt8(units.count + 1))
        for unit in units { appendLE(unit) }
        appendLE(UInt16(0))
    }
}

// MARK: - Containers

struct MTPContainer {
    enum Kind: UInt16 { case command = 1, data, response, event }
    static let headerSize = 12
    /// Used when a file is too big for the 32-bit length field.
    static let unknownLength: UInt32 = 0xFFFF_FFFF

    var length: UInt32
    var kind: UInt16
    var code: UInt16
    var transaction: UInt32

    init(kind: Kind, code: UInt16, transaction: UInt32, payload: UInt64) {
        let total = payload + UInt64(Self.headerSize)
        length = total >= UInt64(Self.unknownLength) ? Self.unknownLength : UInt32(total)
        self.kind = kind.rawValue
        self.code = code
        self.transaction = transaction
    }

    init(header: Data) throws {
        var reader = ByteReader(header)
        length = try reader.integer()
        kind = try reader.integer()
        code = try reader.integer()
        transaction = try reader.integer()
        guard length >= UInt32(Self.headerSize) else { throw MTPError.malformed("bad container") }
    }

    var header: Data {
        var data = Data(capacity: Self.headerSize)
        data.appendLE(length); data.appendLE(kind); data.appendLE(code); data.appendLE(transaction)
        return data
    }
}

// MARK: - Datasets

public struct MTPDeviceInfo: Sendable {
    public var manufacturer = ""
    public var model = ""
    public var serialNumber = ""
    var operations: Set<UInt16> = []

    init(_ data: Data) throws {
        var r = ByteReader(data)
        _ = try r.integer(UInt16.self)      // standard version
        _ = try r.integer(UInt32.self)      // vendor extension id
        _ = try r.integer(UInt16.self)      // vendor extension version
        _ = try r.string()                  // vendor extension description
        _ = try r.integer(UInt16.self)      // functional mode
        operations = Set(try r.array(UInt16.self))
        for _ in 0..<4 { _ = try r.array(UInt16.self) } // events, properties, capture and playback formats
        manufacturer = try r.string()
        model = try r.string()
        _ = try r.string()                  // device version
        serialNumber = try r.string()
    }
}

public struct MTPStorage: Identifiable, Hashable, Sendable {
    public var id: UInt32
    public var name: String
    public var capacity: UInt64
    public var freeSpace: UInt64
    public var isWritable: Bool

    init(id: UInt32, _ data: Data) throws {
        var r = ByteReader(data)
        self.id = id
        _ = try r.integer(UInt16.self)      // storage type
        _ = try r.integer(UInt16.self)      // filesystem type
        isWritable = try r.integer(UInt16.self) == 0
        capacity = try r.integer()
        freeSpace = try r.integer()
        _ = try r.integer(UInt32.self)      // free object count
        let description = try r.string()
        let label = (try? r.string()) ?? ""
        name = !description.isEmpty ? description : (label.isEmpty ? "Storage" : label)
    }
}

public struct MTPObject: Identifiable, Hashable, Sendable {
    public var id: UInt32
    public var storage: UInt32
    public var parent: UInt32
    public var name: String
    public var size: UInt64
    public var isFolder: Bool
    public var modified: Date?

    init(id: UInt32, _ data: Data) throws {
        var r = ByteReader(data)
        self.id = id
        storage = try r.integer()
        isFolder = try r.integer(UInt16.self) == MTPFormat.folder
        _ = try r.integer(UInt16.self)      // protection
        size = UInt64(try r.integer(UInt32.self))
        _ = try r.integer(UInt16.self)      // thumbnail format
        for _ in 0..<6 { _ = try r.integer(UInt32.self) } // thumbnail and image dimensions
        parent = try r.integer()
        _ = try r.integer(UInt16.self)      // association type
        _ = try r.integer(UInt32.self)      // association description
        _ = try r.integer(UInt32.self)      // sequence number
        name = try r.string()
        let captured = (try? r.string()) ?? ""
        let changed = (try? r.string()) ?? ""
        modified = MTPDate.parse(changed) ?? MTPDate.parse(captured)
    }

    /// The dataset sent before uploading a file or creating a folder.
    static func dataset(storage: UInt32, parent: UInt32, name: String, size: UInt64, isFolder: Bool, modified: Date?) -> Data {
        var d = Data()
        d.appendLE(storage)
        d.appendLE(isFolder ? MTPFormat.folder : MTPFormat.undefined)
        d.appendLE(UInt16(0))
        d.appendLE(UInt32(clamping: size))
        d.appendLE(UInt16(0))
        for _ in 0..<6 { d.appendLE(UInt32(0)) }
        d.appendLE(parent == mtpRootParent ? 0 : parent)
        d.appendLE(UInt16(isFolder ? 1 : 0))
        d.appendLE(UInt32(0))
        d.appendLE(UInt32(0))
        d.appendMTPString(name)
        d.appendMTPString("")
        d.appendMTPString(modified.map(MTPDate.format) ?? "")
        d.appendMTPString("")
        return d
    }
}

enum MTPDate {
    private static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = format
        return f
    }
    private static let local = formatter("yyyyMMdd'T'HHmmss")
    private static let zoned = formatter("yyyyMMdd'T'HHmmssXX")

    static func format(_ date: Date) -> String { local.string(from: date) }

    /// `YYYYMMDDThhmmss`, optionally followed by tenths and a time zone.
    static func parse(_ text: String) -> Date? {
        guard text.count >= 15 else { return nil }
        let base = String(text.prefix(15))
        let zone = text.dropFirst(15).drop { $0 == "." || $0.isNumber }
        return zone.isEmpty ? local.date(from: base) : zoned.date(from: base + zone)
    }
}
