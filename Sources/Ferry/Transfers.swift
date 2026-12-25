import Foundation
import MTPKit
import WebShare

@MainActor @Observable
final class Transfer: Identifiable {
    enum Direction { case toMac, toPhone }
    enum State: Equatable {
        case waiting, running, finished, cancelled
        case finishedWithProblems([String])
        case failed(String)
    }

    let id: UUID
    let title: String
    let direction: Direction
    var state = State.waiting
    var bytesDone: UInt64 = 0
    var bytesTotal: UInt64?
    var detail = ""
    /// What to show in Finder when finished.
    var results: [URL] = []
    var bytesPerSecond: Double?
    @ObservationIgnored var cancel: (() -> Void)?
    @ObservationIgnored private var samples: [(time: Date, bytes: UInt64)] = []

    init(id: UUID = UUID(), title: String, direction: Direction) {
        self.id = id
        self.title = title
        self.direction = direction
    }

    var isActive: Bool { state == .waiting || state == .running }
    var fraction: Double? {
        guard let bytesTotal else { return nil }
        return bytesTotal == 0 ? 0 : min(1, Double(bytesDone) / Double(bytesTotal))
    }

    func update(done: UInt64, total: UInt64?) {
        bytesDone = done
        bytesTotal = total
        let now = Date()
        samples.append((now, done))
        samples.removeAll { now.timeIntervalSince($0.time) > 4 }
        if let first = samples.first, now.timeIntervalSince(first.time) > 0.8, done >= first.bytes {
            bytesPerSecond = Double(done - first.bytes) / now.timeIntervalSince(first.time)
        }
    }
}

@MainActor @Observable
final class TransferList {
    private(set) var items: [Transfer] = []
    @ObservationIgnored private var lastUSB: Task<Void, Never>?
    @ObservationIgnored private var activity: NSObjectProtocol?

    var hasActive: Bool { items.contains(where: \.isActive) }

    func add(_ transfer: Transfer) {
        items.insert(transfer, at: 0)
        activityChanged()
    }

    func clearFinished() { items.removeAll { !$0.isActive } }

    /// Keeps the Mac awake while something is being copied.
    func activityChanged() {
        if hasActive, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Copying files")
        } else if !hasActive, let running = activity {
            ProcessInfo.processInfo.endActivity(running)
            activity = nil
        }
    }

    /// Queues a USB copy. The phone handles one at a time.
    func runUSB(title: String, direction: Transfer.Direction, session: MTPSession,
                work: @escaping @Sendable (FileCopier) async throws -> CopyResult, finished: @escaping @MainActor () -> Void) {
        let transfer = Transfer(title: title, direction: direction)
        let previous = lastUSB
        let limiter = RateLimiter(interval: 0.1)
        let copier = FileCopier(session: session) { progress in
            guard limiter.allows() else { return }
            DispatchQueue.main.async {
                guard transfer.state == .running else { return }
                transfer.update(done: progress.bytesDone, total: progress.bytesTotal)
                transfer.detail = progress.filesTotal > 1 ? "\(min(progress.filesDone + 1, progress.filesTotal)) of \(progress.filesTotal)" : ""
            }
        }
        let task = Task {
            await previous?.value
            do {
                try Task.checkCancellation()
                transfer.state = .running
                let result = try await work(copier)
                transfer.results = result.created
                transfer.bytesDone = transfer.bytesTotal ?? 0
                transfer.state = result.failures.isEmpty ? .finished : .finishedWithProblems(result.failures)
            } catch is CancellationError {
                transfer.state = .cancelled
            } catch {
                transfer.state = .failed(error.localizedDescription)
            }
            activityChanged()
            finished()
        }
        lastUSB = task
        transfer.cancel = { task.cancel() }
        add(transfer)
    }

    func update(from web: WebTransfer) {
        let transfer = items.first { $0.id == web.id } ?? {
            let new = Transfer(id: web.id, title: web.name, direction: web.direction == .toMac ? .toMac : .toPhone)
            add(new)
            return new
        }()
        transfer.update(done: web.bytesDone, total: web.bytesTotal)
        switch web.state {
        case .running: transfer.state = .running
        case .finished(let url): transfer.state = .finished; transfer.results = [url]
        case .failed(let message): transfer.state = .failed(message)
        }
        activityChanged()
    }
}

final class RateLimiter: @unchecked Sendable {
    private let lock = NSLock()
    private let interval: TimeInterval
    private var last = Date.distantPast
    init(interval: TimeInterval) { self.interval = interval }
    func allows() -> Bool {
        lock.withLock {
            let now = Date()
            guard now.timeIntervalSince(last) >= interval else { return false }
            last = now
            return true
        }
    }
}
