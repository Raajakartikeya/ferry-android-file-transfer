import Foundation

public struct CopyProgress: Sendable {
    public var bytesDone: UInt64 = 0
    /// Nil while folders are still being counted.
    public var bytesTotal: UInt64?
    public var filesDone = 0
    public var filesTotal = 0
    public var currentFile = ""
}

public struct CopyResult: Sendable {
    /// Top-level items created on the Mac. Empty for uploads.
    public var created: [URL] = []
    public var filesCopied = 0
    /// One message for each file that could not be copied.
    public var failures: [String] = []
}

/// Copies files and folders between the phone and the Mac. Existing items are never replaced.
public struct FileCopier: Sendable {
    let session: MTPSession
    let report: @Sendable (CopyProgress) -> Void

    public init(session: MTPSession, report: @escaping @Sendable (CopyProgress) -> Void) {
        self.session = session
        self.report = report
    }

    // MARK: Phone to Mac

    private struct Download {
        var object: MTPObject
        var folder: URL
    }

    public func download(_ objects: [MTPObject], to destination: URL) async throws -> CopyResult {
        var progress = CopyProgress()
        var result = CopyResult()
        var files: [Download] = []
        let manager = FileManager.default
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)

        var folders: [(object: MTPObject, url: URL)] = []
        for object in objects {
            if object.isFolder {
                let url = Self.makeFolder(named: object.name, in: destination)
                try manager.createDirectory(at: url, withIntermediateDirectories: false)
                result.created.append(url)
                folders.append((object, url))
            } else {
                files.append(Download(object: object, folder: destination))
            }
        }
        while let (folder, url) = folders.popLast() {
            for child in try await session.children(storage: folder.storage, parent: folder.id) {
                try Task.checkCancellation()
                if child.isFolder {
                    let childURL = Self.makeFolder(named: child.name, in: url)
                    try manager.createDirectory(at: childURL, withIntermediateDirectories: false)
                    folders.append((child, childURL))
                } else {
                    files.append(Download(object: child, folder: url))
                }
            }
            progress.filesTotal = files.count
            report(progress)
        }

        progress.filesTotal = files.count
        progress.bytesTotal = files.reduce(0) { $0 + $1.object.size }
        report(progress)
        try Self.checkSpace(at: destination, needed: progress.bytesTotal ?? 0)

        for file in files {
            try Task.checkCancellation()
            progress.currentFile = file.object.name
            let start = progress.bytesDone
            let snapshot = progress
            do {
                let url = try await download(file) { bytes in
                    var now = snapshot
                    now.bytesDone = start + bytes
                    report(now)
                }
                result.filesCopied += 1
                if file.folder == destination { result.created.append(url) }
            } catch let error where !Self.stopsEverything(error) {
                result.failures.append("\(file.object.name): \(error.localizedDescription)")
            }
            progress.bytesDone = start + file.object.size
            progress.filesDone += 1
            report(progress)
        }
        return result
    }

    private func download(_ file: Download, progress: @escaping @Sendable (UInt64) -> Void) async throws -> URL {
        let object = file.object
        let partial = file.folder.appendingPathComponent(".ferry-\(UUID().uuidString).part")
        let output = try LockedFile(creating: partial)
        do {
            if object.size == 0 {
                // Nothing to fetch.
            } else if await session.canReadParts(size: object.size) {
                var offset: UInt64 = 0
                while offset < object.size {
                    try Task.checkCancellation()
                    let count = Int(min(UInt64(MTPSession.partSize), object.size - offset))
                    let data = try await session.readPart(object.id, offset: offset, count: count)
                    guard !data.isEmpty else { throw MTPError.sourceChanged(object.name) }
                    try output.write(data)
                    offset += UInt64(data.count)
                    progress(offset)
                }
            } else {
                let cancelled = CancelFlag()
                try await withTaskCancellationHandler {
                    try await session.readWhole(object.id, isCancelled: { cancelled.isSet }) { data in
                        try output.write(data)
                        progress(output.count)
                    }
                } onCancel: { cancelled.set() }
            }
            guard output.count == object.size else { throw MTPError.sourceChanged(object.name) }
            try output.close()
            if let modified = object.modified {
                try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: partial.path)
            }
            let final = Self.uniqueURL(for: Self.macName(object.name), in: file.folder)
            try FileManager.default.moveItem(at: partial, to: final)
            return final
        } catch {
            try? output.close()
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
    }

    // MARK: Mac to phone

    private struct Upload {
        var url: URL
        var name: String
        var size: UInt64
        var modified: Date?
        /// Index into the list of folders to create, or nil for the destination itself.
        var folder: Int?
    }

    /// `existingNames` avoids listing the destination again when the caller already knows it.
    public func upload(_ urls: [URL], storage: UInt32, parent: UInt32?, existingNames: [String]? = nil) async throws -> CopyResult {
        var progress = CopyProgress()
        var result = CopyResult()
        var folders: [(name: String, parent: Int?)] = []
        var files: [Upload] = []
        var taken: [Int?: Set<String>] = [:]

        let present: [String]
        if let existingNames { present = existingNames } else {
            present = try await session.children(storage: storage, parent: parent).map(\.name)
        }
        taken[nil] = Set(present.map(Self.comparable))

        func scan(_ url: URL, into folder: Int?) throws {
            try Task.checkCancellation()
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
            guard url.lastPathComponent != ".DS_Store" else { return }
            let name = Self.uniqueName(Self.phoneName(url.lastPathComponent)) { taken[folder, default: []].contains(Self.comparable($0)) }
            if values.isDirectory == true {
                taken[folder, default: []].insert(Self.comparable(name))
                folders.append((name, folder))
                let index = folders.count - 1
                for child in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) {
                    try scan(child, into: index)
                }
            } else if values.isRegularFile == true {
                taken[folder, default: []].insert(Self.comparable(name))
                files.append(Upload(url: url, name: name, size: UInt64(values.fileSize ?? 0), modified: values.contentModificationDate, folder: folder))
            } else {
                result.failures.append("\(url.lastPathComponent): links and special files can’t be copied.")
            }
        }
        for url in urls { try scan(url, into: nil) }

        progress.filesTotal = files.count
        progress.bytesTotal = files.reduce(0) { $0 + $1.size }
        report(progress)
        if let space = try await session.storages().first(where: { $0.id == storage }), space.freeSpace < progress.bytesTotal ?? 0 {
            throw MTPError.response(0x200C)
        }

        var handles: [UInt32] = []
        for folder in folders {
            try Task.checkCancellation()
            handles.append(try await session.createFolder(named: folder.name, storage: storage, parent: folder.parent.map { handles[$0] } ?? parent))
        }

        for file in files {
            try Task.checkCancellation()
            progress.currentFile = file.name
            let start = progress.bytesDone
            let snapshot = progress
            do {
                let input = try LockedFile(reading: file.url)
                defer { try? input.close() }
                let cancelled = CancelFlag()
                _ = try await withTaskCancellationHandler {
                    try await session.send(name: file.name, size: file.size, modified: file.modified, storage: storage,
                                           parent: file.folder.map { handles[$0] } ?? parent,
                                           isCancelled: { cancelled.isSet },
                                           next: { try input.read($0) },
                                           progress: { _ in
                        var now = snapshot
                        now.bytesDone = start + input.count
                        report(now)
                    })
                } onCancel: { cancelled.set() }
                result.filesCopied += 1
            } catch let error where !Self.stopsEverything(error) {
                result.failures.append("\(file.name): \(error.localizedDescription)")
            }
            progress.bytesDone = start + file.size
            progress.filesDone += 1
            report(progress)
        }
        return result
    }

    // MARK: Names

    private static func stopsEverything(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let error = error as? MTPError { return error.isFatal }
        let cocoa = error as NSError
        return cocoa.domain == NSCocoaErrorDomain && cocoa.code == NSFileWriteOutOfSpaceError
    }

    /// Names come from the phone, so they must not be able to point outside the chosen folder.
    static func macName(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "\0", with: "")
        return cleaned.isEmpty || cleaned == "." || cleaned == ".." ? "Untitled" : cleaned
    }

    /// Android's shared storage rejects these characters.
    static func phoneName(_ name: String) -> String {
        String(name.precomposedStringWithCanonicalMapping.map { "\\/:*?\"<>|".contains($0) || $0.asciiValue.map { $0 < 32 } == true ? "_" : $0 })
    }

    static func comparable(_ name: String) -> String { name.precomposedStringWithCanonicalMapping.lowercased() }

    static func uniqueName(_ name: String, isTaken: (String) -> Bool) -> String {
        guard isTaken(name) else { return name }
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var number = 1
        while true {
            let candidate = "\(base) (\(number))" + (ext.isEmpty ? "" : ".\(ext)")
            if !isTaken(candidate) { return candidate }
            number += 1
        }
    }

    static func uniqueURL(for name: String, in folder: URL) -> URL {
        folder.appendingPathComponent(uniqueName(name) {
            (try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent($0).path)) != nil
        })
    }

    private static func makeFolder(named name: String, in folder: URL) -> URL { uniqueURL(for: macName(name), in: folder) }

    private static func checkSpace(at url: URL, needed: UInt64) throws {
        guard let free = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
              free > 0, UInt64(free) < needed else { return }
        throw CocoaError(.fileWriteOutOfSpace)
    }
}

/// A flag the USB thread can check while the task that set it is waiting.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// A file handle that is handed between the copy task and the USB thread.
final class LockedFile: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private var bytes: UInt64 = 0

    init(creating url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteNoPermission) }
        handle = try FileHandle(forWritingTo: url)
    }

    init(reading url: URL) throws { handle = try FileHandle(forReadingFrom: url) }

    var count: UInt64 { lock.withLock { bytes } }

    func write(_ data: Data) throws {
        try lock.withLock { try handle.write(contentsOf: data); bytes += UInt64(data.count) }
    }

    /// Returns fewer bytes than asked for only at the end of the file.
    func read(_ wanted: Int) throws -> Data {
        try lock.withLock {
            var data = Data()
            while data.count < wanted, let chunk = try handle.read(upToCount: wanted - data.count), !chunk.isEmpty { data.append(chunk) }
            bytes += UInt64(data.count)
            return data
        }
    }

    func close() throws { try lock.withLock { try handle.close() } }
}
