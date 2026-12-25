import Foundation
import Testing
@testable import MTPKit

private func bytes(_ count: Int) -> Data {
    var state: UInt64 = 0x9E37_79B9_7F4A_7C15 &+ UInt64(count)
    var data = Data(capacity: count + 8)
    while data.count < count { state = state &* 6364136223846793005 &+ 1442695040888963407; data.appendLE(state) }
    return Data(data.prefix(count))
}

private func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func connect(_ phone: SimulatedPhone) async throws -> (MTPSession, MTPStorage) {
    let session = MTPSession(transport: phone)
    _ = try await session.open()
    return (session, try #require(try await session.storages().first))
}

/// Lengths around the points where USB packets and 1 MB buffers fill up exactly.
private let awkwardSizes = [0, 1, 499, 500, 501, 512, 1011, 1012, 1013, 1 << 20, (1 << 20) - 12, (1 << 20) - 13, (4 << 20) - 12, 4 << 20, (4 << 20) + 500, 9_000_001]

@Suite struct Browsing {
    @Test(arguments: [false, true], [512, 1024]) func listsStorageAndFolders(headerAlone: Bool, packet: Int) async throws {
        let phone = SimulatedPhone(maxPacketSize: packet)
        phone.sendsHeaderAlone = headerAlone
        let dcim = phone.add("DCIM")
        phone.add("ünï 😀.jpg", parent: dcim, data: bytes(1234))
        // Enough handles for replies of many different lengths.
        for i in 0..<400 { phone.add("f\(i)", parent: dcim, data: Data()) }
        let (session, storage) = try await connect(phone)
        #expect(storage.name == "Internal shared storage")
        #expect(storage.isWritable)
        let root = try await session.children(storage: storage.id, parent: nil)
        #expect(root.map(\.name) == ["DCIM"])
        #expect(root[0].isFolder)
        let children = try await session.children(storage: storage.id, parent: dcim)
        #expect(children.count == 401)
        #expect(children[0].name == "ünï 😀.jpg")
        #expect(children[0].size == 1234)
        #expect(children[0].modified == MTPDate.parse("20260131T101530"))
    }

    @Test func readsSizesOverFourGigabytes() async throws {
        let phone = SimulatedPhone()
        let handle = phone.add("big.mp4", data: Data(), reportedSize: 6_000_000_000)
        let (session, _) = try await connect(phone)
        #expect(try await session.object(handle).size == 6_000_000_000)
    }

    @Test func lockedPhoneHasNoStorage() async throws {
        let phone = SimulatedPhone()
        phone.isLocked = true
        let session = MTPSession(transport: phone)
        _ = try await session.open()
        #expect(try await session.storages().isEmpty)
    }

    @Test func recoversASessionLeftOpen() async throws {
        let phone = SimulatedPhone()
        _ = try await connect(phone)
        _ = try await connect(phone)
    }
}

@Suite struct Copying {
    @Test(arguments: [true, false], [false, true]) func roundTripsAwkwardSizes(parts: Bool, headerAlone: Bool) async throws {
        let phone = SimulatedPhone()
        phone.supportsParts = parts
        phone.sendsHeaderAlone = headerAlone
        let (session, storage) = try await connect(phone)
        let copier = FileCopier(session: session) { _ in }
        let source = try temporaryFolder(), destination = try temporaryFolder()
        defer { [source, destination].forEach { try? FileManager.default.removeItem(at: $0) } }
        for size in awkwardSizes { try bytes(size).write(to: source.appendingPathComponent("\(size).bin")) }

        let up = try await copier.upload(awkwardSizes.map { source.appendingPathComponent("\($0).bin") }, storage: storage.id, parent: nil)
        #expect(up.filesCopied == awkwardSizes.count && up.failures.isEmpty)
        for size in awkwardSizes { #expect(phone.item(named: "\(size).bin")?.data == bytes(size), "upload \(size)") }

        let down = try await copier.download(try await session.children(storage: storage.id, parent: nil), to: destination)
        #expect(down.filesCopied == awkwardSizes.count && down.failures.isEmpty)
        for size in awkwardSizes { #expect(try Data(contentsOf: destination.appendingPathComponent("\(size).bin")) == bytes(size), "download \(size)") }
    }

    @Test func copiesFolderTreesBothWays() async throws {
        let phone = SimulatedPhone()
        let (session, storage) = try await connect(phone)
        let copier = FileCopier(session: session) { _ in }
        let source = try temporaryFolder(), destination = try temporaryFolder()
        defer { [source, destination].forEach { try? FileManager.default.removeItem(at: $0) } }
        let trip = source.appendingPathComponent("Trip")
        try FileManager.default.createDirectory(at: trip.appendingPathComponent("a/b/empty"), withIntermediateDirectories: true)
        try bytes(700).write(to: trip.appendingPathComponent("a/b/deep.bin"))
        try bytes(5).write(to: trip.appendingPathComponent("top.bin"))
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: trip.appendingPathComponent("top.bin").path)

        _ = try await copier.upload([trip], storage: storage.id, parent: nil)
        let result = try await copier.download(try await session.children(storage: storage.id, parent: nil), to: destination)
        #expect(result.created.map(\.lastPathComponent) == ["Trip"])
        let copy = destination.appendingPathComponent("Trip")
        #expect(try Data(contentsOf: copy.appendingPathComponent("a/b/deep.bin")) == bytes(700))
        #expect(FileManager.default.fileExists(atPath: copy.appendingPathComponent("a/b/empty").path))
        let attributes = try FileManager.default.attributesOfItem(atPath: copy.appendingPathComponent("top.bin").path)
        #expect(attributes[.modificationDate] as? Date == date)
    }

    @Test func neverReplacesExistingFiles() async throws {
        let phone = SimulatedPhone()
        let (session, storage) = try await connect(phone)
        let copier = FileCopier(session: session) { _ in }
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let photo = folder.appendingPathComponent("photo.jpg")
        try bytes(10).write(to: photo)
        phone.add("PHOTO.jpg", data: bytes(99))
        _ = try await copier.upload([photo], storage: storage.id, parent: nil)
        #expect(phone.item(named: "PHOTO.jpg")?.data == bytes(99))
        #expect(phone.item(named: "photo (1).jpg")?.data == bytes(10))

        let handle = phone.add("photo.jpg", parent: phone.add("other"), data: bytes(50))
        let result = try await copier.download([try await session.object(handle)], to: folder)
        #expect(result.created.map(\.lastPathComponent) == ["photo (1).jpg"])
        #expect(try Data(contentsOf: photo) == bytes(10))
    }

    @Test func phoneNamesCannotEscapeTheFolder() async throws {
        let phone = SimulatedPhone()
        let handles = [phone.add("../../evil", data: bytes(3)), phone.add("..", data: bytes(4))]
        let (session, _) = try await connect(phone)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var objects: [MTPObject] = []
        for handle in handles { objects.append(try await session.object(handle)) }
        _ = try await FileCopier(session: session) { _ in }.download(objects, to: folder)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == [".._.._evil", "Untitled"])
        #expect(FileCopier.phoneName("a:b?.txt") == "a_b_.txt")
    }

    @Test func oneUnreadableFileDoesNotStopTheRest() async throws {
        let phone = SimulatedPhone()
        let bad = phone.add("bad", data: bytes(10)), good = phone.add("good", data: bytes(10))
        phone.unreadable = [bad]
        let (session, _) = try await connect(phone)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = try await FileCopier(session: session) { _ in }.download([try await session.object(bad), try await session.object(good)], to: folder)
        #expect(result.failures.count == 1 && result.filesCopied == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["good"])
    }

    @Test func refusesUploadsThatDoNotFit() async throws {
        let phone = SimulatedPhone()
        phone.freeSpace = 100
        let (session, storage) = try await connect(phone)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("x")
        try bytes(101).write(to: file)
        await #expect(throws: MTPError.response(0x200C)) { try await FileCopier(session: session) { _ in }.upload([file], storage: storage.id, parent: nil) }
        #expect(phone.items.isEmpty)
    }
}

@Suite struct Interrupting {
    @Test func cancelledUploadLeavesNothingAndConnectionStillWorks() async throws {
        let phone = SimulatedPhone()
        let (session, storage) = try await connect(phone)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("big")
        try bytes(12 << 20).write(to: file)
        let box = TaskBox()
        let task = Task {
            try await FileCopier(session: session) { if $0.bytesDone > 3 << 20 { box.cancel() } }.upload([file], storage: storage.id, parent: nil)
        }
        box.set(task)
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(phone.items.isEmpty)
        #expect(phone.cancelledTransactions.count == 1)
        #expect(try await session.storages().count == 1)
    }

    @Test(arguments: [true, false]) func cancelledDownloadLeavesNothing(parts: Bool) async throws {
        let phone = SimulatedPhone()
        phone.supportsParts = parts
        let handle = phone.add("big", data: bytes(12 << 20))
        let (session, _) = try await connect(phone)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let object = try await session.object(handle)
        let box = TaskBox()
        let task = Task { try await FileCopier(session: session) { if $0.bytesDone > 3 << 20 { box.cancel() } }.download([object], to: folder) }
        box.set(task)
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        #expect(try await session.storages().count == 1)
    }

    @Test func unpluggingStopsAndCleansUp() async throws {
        let phone = SimulatedPhone()
        let handle = phone.add("big", data: bytes(12 << 20))
        let (session, _) = try await connect(phone)
        let object = try await session.object(handle)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        phone.disconnectAfter = 9
        await #expect(throws: MTPError.disconnected) { try await FileCopier(session: session) { _ in }.download([object], to: folder) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }
}

/// Cancels a task from inside its own progress callback.
private final class TaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (() -> Void)?
    private var wanted = false
    func set<T>(_ task: Task<T, Error>) { lock.withLock { action = { task.cancel() }; if wanted { action?() } } }
    func cancel() { lock.withLock { wanted = true; action?() } }
}

@Suite struct Detection {
    private func properties(_ vendor: Int, _ interface: (Int, Int, Int), _ label: String) -> [String: Any] {
        ["idVendor": vendor, "bInterfaceClass": interface.0, "bInterfaceSubClass": interface.1, "bInterfaceProtocol": interface.2,
         "kUSBString": label, "USB Product Name": "Pixel 9"]
    }

    @Test func recognisesPhonesOnly() {
        #expect(USBPhone(id: 1, properties: properties(0x18D1, (6, 1, 1), "MTP"))?.isMTP == true)
        #expect(USBPhone(id: 1, properties: properties(0x04E8, (255, 255, 0), "MTP"))?.name == "Pixel 9")
        #expect(USBPhone(id: 1, properties: properties(0x04A9, (6, 1, 1), ""))?.isMTP == false) // camera
        #expect(USBPhone(id: 1, properties: properties(0x05AC, (6, 1, 1), "PTP")) == nil)       // iPhone
        #expect(USBPhone(id: 1, properties: properties(0x18D1, (255, 66, 1), "ADB Interface")) == nil)
        #expect(USBPhone(id: 1, properties: properties(0x046D, (3, 1, 1), "Keyboard")) == nil)
    }

    @Test func parsesOwner() {
        #expect(USBPhone.parseOwner("pid 721, usbaudiod")! == ("usbaudiod", 721))
        #expect(USBPhone.parseOwner("nonsense") == nil)
    }

    @Test func treatsInternalErrorAsInUse() {
        let internalError = Int32(bitPattern: 0xE000_02C9), noDevice = Int32(bitPattern: 0xE000_02C0)
        #expect(USBPhone.mayBeInUse(code: internalError, hasOwner: false))
        #expect(USBPhone.mayBeInUse(code: noDevice, hasOwner: true))
        #expect(!USBPhone.mayBeInUse(code: noDevice, hasOwner: false))
    }

    @Test func findsBulkEndpoints() {
        // Configuration, ADB interface with its own bulk endpoints, then MTP.
        let descriptor: [UInt8] = [9, 2, 62, 0, 2, 1, 0, 0x80, 250,
                                   9, 4, 0, 0, 2, 255, 66, 1, 0, 7, 5, 0x81, 2, 0, 2, 0, 7, 5, 0x01, 2, 0, 2, 0,
                                   9, 4, 1, 0, 3, 6, 1, 1, 5, 7, 5, 0x82, 2, 0, 2, 0, 7, 5, 0x02, 2, 0, 2, 0, 7, 5, 0x83, 3, 28, 0, 6]
        let endpoints = MTPEndpoints(configuration: descriptor, interface: 1)
        #expect(endpoints?.bulkIn == 0x82 && endpoints?.bulkOut == 0x02 && endpoints?.maxPacketSize == 512)
        #expect(MTPEndpoints(configuration: descriptor, interface: 5) == nil)
    }
}
