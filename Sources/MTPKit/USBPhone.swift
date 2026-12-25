import Foundation
import IOKit
import IOUSBHost

/// A connected device that may offer file transfer.
public struct USBPhone: Identifiable, Hashable, Sendable {
    /// The I/O registry ID. It changes every time the phone is plugged in or switches USB mode.
    public let id: UInt64
    public let name: String
    /// True when the interface calls itself MTP. Cameras use the same USB class without saying so.
    public let isMTP: Bool

    private static let appleVendorID = 0x05AC

    init?(service: io_service_t) {
        var entry: UInt64 = 0
        var raw: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryGetRegistryEntryID(service, &entry) == KERN_SUCCESS,
              IORegistryEntryCreateCFProperties(service, &raw, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let properties = raw?.takeRetainedValue() as? [String: Any] else { return nil }
        self.init(id: entry, properties: properties)
    }

    init?(id: UInt64, properties: [String: Any]) {
        func number(_ key: String) -> Int { (properties[key] as? NSNumber)?.intValue ?? -1 }
        let label = (properties["kUSBString"] as? String) ?? (properties["USB Interface Name"] as? String) ?? ""
        let interface = (number("bInterfaceClass"), number("bInterfaceSubClass"), number("bInterfaceProtocol"))
        let isStillImage = interface == (6, 1, 1)
        let isVendorSpecific = interface.0 == 255
        isMTP = label.uppercased().contains("MTP")
        // iPhones also present a still-image interface.
        guard number("idVendor") != Self.appleVendorID, isStillImage || (isVendorSpecific && isMTP) else { return nil }
        self.id = id
        let product = (properties["USB Product Name"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        let vendor = (properties["USB Vendor Name"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        name = !product.isEmpty ? product : (vendor.isEmpty ? "Android phone" : vendor)
    }

    /// Opens the phone. This can take a second, so don't call it on the main thread.
    ///
    /// If the macOS photo importer has the phone, this fails and the phone has to be replugged. Don't try to
    /// be clever here: on a Nothing A009P, killing the importer made the phone stop answering, and resetting
    /// the USB device didn't bring it back.
    public func open() throws -> MTPTransport {
        if let claimed = PhoneClaims.shared.take(id) { return claimed }
        let deadline = Date().addingTimeInterval(1)
        while true {
            let service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(id))
            guard service != 0 else { throw MTPError.disconnected }
            defer { IOObjectRelease(service) }
            do {
                return try USBTransport(service: service)
            } catch let error as MTPError {
                throw error
            } catch {
                let code = Int32(truncatingIfNeeded: (error as NSError).code)
                let owner = Self.owner(of: service)
                guard Self.mayBeInUse(code: code, hasOwner: owner != nil) else { throw MTPError.usb(code) }
                guard Date() < deadline else {
                    if let owner { throw MTPError.inUse(owner: owner.name, pid: owner.pid) }
                    throw code == kIOReturnExclusiveAccess ? MTPError.inUse(owner: "Another app", pid: 0) : MTPError.usb(code)
                }
                usleep(20_000)
            }
        }
    }

    /// Takes a phone that just appeared, before the photo importer does.
    fileprivate static func claim(_ service: io_service_t) -> MTPTransport? {
        for _ in 0..<100 {
            if let transport = try? USBTransport(service: service) { return transport }
            if owner(of: service) != nil { return nil }
            usleep(2_000)
        }
        return nil
    }

    /// IOUSBHost reports a device held by another program as a plain "internal error" (seen on macOS 27),
    /// not as "exclusive access", so the owner recorded in the I/O registry is the reliable sign.
    static func mayBeInUse(code: Int32, hasOwner: Bool) -> Bool {
        hasOwner || code == kIOReturnExclusiveAccess || code == kIOReturnInternalError
    }

    private static func owner(of service: io_service_t) -> (name: String, pid: Int32)? {
        let value = IORegistryEntryCreateCFProperty(service, "UsbExclusiveOwner" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        return (value as? String).flatMap(parseOwner)
    }

    /// Parses values such as `pid 721, usbaudiod`.
    static func parseOwner(_ text: String) -> (name: String, pid: Int32)? {
        guard text.hasPrefix("pid "), let comma = text.firstIndex(of: ","),
              let pid = Int32(text[text.index(text.startIndex, offsetBy: 4)..<comma]), pid > 0 else { return nil }
        return (text[text.index(after: comma)...].trimmingCharacters(in: .whitespaces), pid)
    }
}

/// Phones that were opened the moment they appeared and are waiting to be used.
final class PhoneClaims: @unchecked Sendable {
    static let shared = PhoneClaims()
    private let lock = NSLock()
    private var held: [UInt64: MTPTransport] = [:]
    private var known: Set<UInt64> = []

    /// True the first time a phone is seen.
    func isNew(_ id: UInt64) -> Bool { lock.withLock { known.insert(id).inserted } }
    func hold(_ transport: MTPTransport, for id: UInt64) { lock.withLock { held[id] = transport } }
    func take(_ id: UInt64) -> MTPTransport? { lock.withLock { held.removeValue(forKey: id) } }
    func forget(allExcept present: Set<UInt64>) {
        let gone = lock.withLock {
            known.formIntersection(present)
            let gone = held.filter { !present.contains($0.key) }
            gone.keys.forEach { held[$0] = nil }
            return gone
        }
        gone.values.forEach { $0.close() }
    }
}

/// Reports the connected phones whenever something is plugged in or removed.
///
/// macOS's photo importer opens every phone as soon as it appears, and only one program can have it.
/// So phones are claimed here, on a high-priority queue, before anything else is told about them.
public final class USBPhoneWatcher {
    private let port: IONotificationPortRef
    private let queue = DispatchQueue(label: "ferry.usb", qos: .userInteractive)
    private var iterators: [io_iterator_t] = []
    private let onChange: @MainActor ([USBPhone]) -> Void

    public init(onChange: @escaping @MainActor ([USBPhone]) -> Void) {
        self.onChange = onChange
        port = IONotificationPortCreate(kIOMainPortDefault)
        IONotificationPortSetDispatchQueue(port, queue)
        let context = Unmanaged.passUnretained(self).toOpaque()
        queue.sync {
            for event in [kIOFirstMatchNotification, kIOTerminatedNotification] {
                var iterator: io_iterator_t = 0
                IOServiceAddMatchingNotification(port, event, IOServiceMatching("IOUSBHostInterface"), { context, iterator in
                    USBPhoneWatcher.drain(iterator)
                    Unmanaged<USBPhoneWatcher>.fromOpaque(context!).takeUnretainedValue().update()
                }, context, &iterator)
                Self.drain(iterator) // notifications only start once the iterator is empty
                iterators.append(iterator)
            }
            update()
        }
    }

    deinit {
        iterators.forEach { IOObjectRelease($0) }
        IONotificationPortDestroy(port)
    }

    private func update() {
        let phones = Self.connected { service, phone in
            guard phone.isMTP, PhoneClaims.shared.isNew(phone.id), let transport = USBPhone.claim(service) else { return }
            PhoneClaims.shared.hold(transport, for: phone.id)
        }
        PhoneClaims.shared.forget(allExcept: Set(phones.map(\.id)))
        DispatchQueue.main.async { [onChange] in MainActor.assumeIsolated { onChange(phones) } }
    }

    private static func drain(_ iterator: io_iterator_t) {
        while case let service = IOIteratorNext(iterator), service != 0 { IOObjectRelease(service) }
    }

    static func connected(_ visit: (io_service_t, USBPhone) -> Void = { _, _ in }) -> [USBPhone] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostInterface"), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var phones: [USBPhone] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            if let phone = USBPhone(service: service) {
                visit(service, phone)
                phones.append(phone)
            }
            IOObjectRelease(service)
        }
        return phones
    }
}

/// Bulk endpoint addresses of an MTP interface.
struct MTPEndpoints: Equatable {
    var bulkIn = 0
    var bulkOut = 0
    var maxPacketSize = 0

    /// Walks a USB configuration descriptor to find the endpoints of one interface.
    init?(configuration: [UInt8], interface: UInt8) {
        var position = 0
        var inside = false
        while position + 2 <= configuration.count {
            let length = Int(configuration[position])
            guard length >= 2, position + length <= configuration.count else { break }
            switch configuration[position + 1] {
            case 4 where length >= 9:
                inside = configuration[position + 2] == interface && configuration[position + 3] == 0
            case 5 where length >= 7 && inside && configuration[position + 3] & 3 == 2:
                let address = Int(configuration[position + 2])
                let size = (Int(configuration[position + 4]) | Int(configuration[position + 5]) << 8) & 0x7FF
                if address & 0x80 != 0 { bulkIn = address } else { bulkOut = address }
                maxPacketSize = max(maxPacketSize, size)
            default: break
            }
            position += length
        }
        guard bulkIn != 0, bulkOut != 0, maxPacketSize > 0 else { return nil }
    }
}

final class USBTransport: MTPTransport {
    private let interface: IOUSBHostInterface
    private let input: IOUSBHostPipe
    private let output: IOUSBHostPipe
    private let number: UInt8
    let maxPacketSize: Int

    init(service: io_service_t) throws {
        interface = try IOUSBHostInterface(__ioService: service, options: [], queue: nil, interestHandler: nil)
        do {
            number = interface.interfaceDescriptor.pointee.bInterfaceNumber
            let configuration = interface.configurationDescriptor
            let length = Int(configuration.pointee.wTotalLength)
            let bytes = [UInt8](UnsafeRawBufferPointer(start: configuration, count: length))
            guard let endpoints = MTPEndpoints(configuration: bytes, interface: number) else { throw MTPError.notAnMTPDevice }
            input = try interface.copyPipe(withAddress: endpoints.bulkIn)
            output = try interface.copyPipe(withAddress: endpoints.bulkOut)
            maxPacketSize = endpoints.maxPacketSize
        } catch {
            interface.destroy()
            throw error
        }
    }

    func write(_ data: Data, timeout: TimeInterval) throws {
        var sent = 0
        try run(output) {
            try output.__sendIORequest(with: data.isEmpty ? nil : NSMutableData(data: data), bytesTransferred: &sent, completionTimeout: timeout)
        }
        guard sent == data.count else { throw MTPError.usb(kIOReturnUnderrun) }
    }

    func read(max: Int, timeout: TimeInterval) throws -> Data {
        guard let buffer = NSMutableData(length: max) else { throw MTPError.usb(kIOReturnNoMemory) }
        var received = 0
        try run(input) { try input.__sendIORequest(with: buffer, bytesTransferred: &received, completionTimeout: timeout) }
        return Data(bytes: buffer.bytes, count: received)
    }

    private func run(_ pipe: IOUSBHostPipe, _ request: () throws -> Void) throws {
        do { try request() } catch {
            let code = Int32(truncatingIfNeeded: (error as NSError).code)
            switch code {
            case kIOReturnTimeout, Int32(bitPattern: 0xE000_4051): // kIOUSBTransactionTimeout
                throw MTPError.timeout
            case kIOReturnNoDevice, kIOReturnNotAttached, kIOReturnNotResponding, kIOReturnAborted, kIOReturnOffline:
                throw MTPError.disconnected
            case Int32(bitPattern: 0xE000_5000), Int32(bitPattern: 0xE000_404F): // kUSBHostReturnPipeStalled, kIOUSBPipeStalled
                try? pipe.clearStall()
                throw MTPError.usb(code)
            default:
                throw MTPError.usb(code)
            }
        }
    }

    func cancel(transaction: UInt32) throws {
        var body = Data()
        body.appendLE(UInt16(0x4001))
        body.appendLE(transaction)
        let request = IOUSBDeviceRequest(bmRequestType: 0x21, bRequest: 0x64, wValue: 0, wIndex: UInt16(number), wLength: 6)
        var count = 0
        do {
            try interface.__send(request, data: NSMutableData(data: body), bytesTransferred: &count, completionTimeout: 5)
        } catch { throw MTPError.usb(Int32(truncatingIfNeeded: (error as NSError).code)) }

        // Ask for the device status until it stops reporting "busy".
        let status = IOUSBDeviceRequest(bmRequestType: 0xA1, bRequest: 0x67, wValue: 0, wIndex: UInt16(number), wLength: 32)
        for _ in 0..<50 {
            guard let reply = NSMutableData(length: 32),
                  (try? interface.__send(status, data: reply, bytesTransferred: &count, completionTimeout: 1)) != nil, count >= 4 else { break }
            var reader = ByteReader(Data(bytes: reply.bytes, count: count))
            _ = try reader.integer(UInt16.self)
            if try reader.integer(UInt16.self) == MTPResponse.ok { break }
            usleep(100_000)
        }
        try? output.clearStall()
        // Discard anything the phone had already queued.
        for _ in 0..<64 { guard (try? read(max: 16384, timeout: 0.3)) != nil else { break } }
        try? input.clearStall()
    }

    func close() { interface.destroy() }
}
