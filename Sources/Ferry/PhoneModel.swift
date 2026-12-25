import AppKit
import MTPKit

/// The phone on the USB cable and the folder being shown.
@MainActor @Observable
final class PhoneModel {
    enum Status: Equatable {
        case noPhone, connecting, locked, ready
        /// macOS's photo importer opened the phone before Ferry could.
        case importerHasIt
        /// The phone is connected but doesn't answer.
        case notAnswering
        /// Another program has the phone open.
        case blocked(owner: String, pid: Int32)
        /// A camera, or a phone set to photo transfer.
        case photoMode
        case failed(String)
    }

    private(set) var status = Status.noPhone
    private(set) var phones: [USBPhone] = []
    private(set) var current: USBPhone?
    private(set) var name = ""
    private(set) var storages: [MTPStorage] = []
    private(set) var storage: MTPStorage?
    private(set) var path: [MTPObject] = []
    private(set) var items: [MTPObject] = []
    private(set) var isLoading = false
    var selection: Set<UInt32> = []
    /// Shown as an alert.
    var problem: String?

    let transfers: TransferList
    @ObservationIgnored private var session: MTPSession?
    @ObservationIgnored private var watcher: USBPhoneWatcher?
    @ObservationIgnored private var connecting: Task<Void, Never>?
    @ObservationIgnored private var loading: Task<Void, Never>?

    init(transfers: TransferList) {
        self.transfers = transfers
        #if DEBUG
        if CommandLine.arguments.contains("--demo") {
            connect { SimulatedPhone.demo() }
            return
        }
        #endif
        watcher = USBPhoneWatcher { [weak self] in self?.phonesChanged($0) }
    }

    var folderName: String { path.last?.name ?? storage?.name ?? name }
    var selectedItems: [MTPObject] { items.filter { selection.contains($0.id) } }

    // MARK: Connecting

    private func phonesChanged(_ found: [USBPhone]) {
        // Devices that call themselves MTP are certainly phones, so they go first.
        phones = found.filter(\.isMTP) + found.filter { !$0.isMTP }
        if let current, phones.contains(current) { return }
        disconnect()
        if let next = phones.first { choose(next) }
    }

    func choose(_ phone: USBPhone) {
        disconnect()
        current = phone
        name = phone.name
        connect { try phone.open() }
    }

    func retry() { if let current { choose(current) } }

    /// Asks the program that holds the phone to quit, then connects.
    func quitBlockingApp(pid: Int32) {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return retry() }
        app.terminate()
        status = .connecting
        Task {
            for _ in 0..<30 where !app.isTerminated { try? await Task.sleep(for: .milliseconds(100)) }
            retry()
        }
    }

    /// Ends the conversation properly so the phone is ready for the next program.
    func shutDown() async {
        watcher = nil
        connecting?.cancel()
        loading?.cancel()
        let session = session
        self.session = nil
        await session?.close()
    }

    private func disconnect() {
        connecting?.cancel()
        loading?.cancel()
        if let session { Task { await session.close() } }
        session = nil
        current = nil
        name = ""
        storages = []
        storage = nil
        path = []
        items = []
        selection = []
        isLoading = false
        status = .noPhone
    }

    private func connect(_ open: @escaping @Sendable () throws -> MTPTransport) {
        status = .connecting
        let isMTP = current?.isMTP ?? true
        connecting = Task {
            var opened: MTPSession?
            do {
                // Opening blocks while it waits for other programs to let go.
                let session = try await Task.detached { MTPSession(transport: try open()) }.value
                opened = session
                let info = try await session.open()
                try Task.checkCancellation()
                self.session = session
                if !info.model.isEmpty { name = info.model }
                storages = try await session.storages()
                while storages.isEmpty {
                    status = .locked
                    try await Task.sleep(for: .seconds(1.5))
                    storages = try await session.storages()
                }
                try Task.checkCancellation()
                status = .ready
                self.open(storages[0])
            } catch {
                guard !Task.isCancelled else {
                    if self.session !== opened { await opened?.close() }
                    return
                }
                if let opened { self.session = nil; await opened.close() }
                switch error as? MTPError {
                case .inUse("ptpcamerad", _): status = isMTP ? .importerHasIt : .photoMode
                case .inUse(let owner, let pid): status = .blocked(owner: owner, pid: pid)
                case .timeout: status = .notAnswering
                default: status = .failed(error.localizedDescription)
                }
            }
        }
    }

    // MARK: Browsing

    func open(_ storage: MTPStorage) {
        self.storage = storage
        path = []
        reload()
    }

    func open(_ folder: MTPObject) {
        guard folder.isFolder else { return }
        path.append(folder)
        reload()
    }

    /// Goes to a folder in the current path. 0 is the storage itself.
    func goTo(depth: Int) {
        guard depth < path.count else { return }
        path.removeSubrange(depth...)
        reload()
    }

    func reload() {
        guard let session, let storage else { return }
        loading?.cancel()
        items = []
        selection = []
        isLoading = true
        let parent = path.last?.id
        loading = Task {
            do {
                var batch: [MTPObject] = []
                var shown = Date()
                for handle in try await session.childHandles(storage: storage.id, parent: parent) {
                    try Task.checkCancellation()
                    if let item = try await session.object(handle, ignoringMissing: true) { batch.append(item) }
                    if Date().timeIntervalSince(shown) > 0.3 {
                        try Task.checkCancellation()
                        items += batch
                        batch = []
                        shown = Date()
                    }
                }
                try Task.checkCancellation()
                items += batch
                isLoading = false
            } catch {
                guard !Task.isCancelled else { return }
                isLoading = false
                problem = error.localizedDescription
            }
        }
    }

    private func refreshIfShowing(_ folder: UInt32?, _ storage: MTPStorage) {
        if self.storage?.id == storage.id, path.last?.id == folder { reload() }
        Task {
            guard let session, let fresh = try? await session.storages(), !fresh.isEmpty else { return }
            storages = fresh
            self.storage = fresh.first { $0.id == self.storage?.id } ?? self.storage
        }
    }

    // MARK: Copying and changing

    func copyToMac(_ objects: [MTPObject], folder: URL) {
        guard let session, !objects.isEmpty else { return }
        transfers.runUSB(title: Self.title(objects.map(\.name)), direction: .toMac, session: session) {
            try await $0.download(objects, to: folder)
        } finished: {}
    }

    func copyToPhone(_ urls: [URL]) {
        guard let session, let storage, !urls.isEmpty else { return }
        let parent = path.last?.id
        let names = isLoading ? nil : items.map(\.name)
        // Another copy may add names while this one waits, so only trust the list when nothing else is running.
        let known = transfers.hasActive ? nil : names
        transfers.runUSB(title: Self.title(urls.map(\.lastPathComponent)), direction: .toPhone, session: session) {
            try await $0.upload(urls, storage: storage.id, parent: parent, existingNames: known)
        } finished: { [weak self] in self?.refreshIfShowing(parent, storage) }
    }

    /// Copies one item to a temporary place for a drag to Finder.
    func export(_ object: MTPObject, completion: @escaping @Sendable (URL?, Error?) -> Void) {
        guard let session else { return completion(nil, MTPError.disconnected) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Ferry-\(UUID().uuidString)")
        let result = Exported()
        transfers.runUSB(title: object.name, direction: .toMac, session: session) {
            var copied = try await $0.download([object], to: folder)
            result.url = copied.created.first
            copied.created = [] // temporary, so there is nothing to show in Finder
            return copied
        } finished: {
            completion(result.url, result.url == nil ? CocoaError(.fileReadUnknown) : nil)
            // The receiver has copied the file by the time the handler returns.
            try? FileManager.default.removeItem(at: folder)
        }
    }

    func createFolder(named name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let session, let storage, !name.isEmpty else { return }
        let parent = path.last?.id
        guard !items.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            problem = "“\(name)” already exists in this folder."
            return
        }
        guard name.rangeOfCharacter(from: CharacterSet(charactersIn: "\\/:*?\"<>|")) == nil else {
            problem = "Folder names on Android can’t contain \\ / : * ? \" < > |"
            return
        }
        Task {
            do { _ = try await session.createFolder(named: name, storage: storage.id, parent: parent) } catch { problem = error.localizedDescription }
            refreshIfShowing(parent, storage)
        }
    }

    func delete(_ objects: [MTPObject]) {
        guard let session, let storage else { return }
        let parent = path.last?.id
        Task {
            for object in objects {
                do { try await session.delete(object.id) } catch {
                    problem = "“\(object.name)” couldn’t be deleted. \(error.localizedDescription)"
                    break
                }
            }
            refreshIfShowing(parent, storage)
        }
    }

    private static func title(_ names: [String]) -> String { names.count == 1 ? names[0] : "\(names.count) items" }
}

private final class Exported: @unchecked Sendable { var url: URL? }
