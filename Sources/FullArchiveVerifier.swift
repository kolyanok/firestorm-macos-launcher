import Foundation

/// Read-only resume checks. Workers always join before any download or write
/// begins, and a cancelled check can never become an incomplete archive.
enum FullArchiveVerifier {
    struct Job {
        let number: Int
        let bytes: Int64
    }

    struct Progress {
        let checkedBytes: Int64
        let totalBytes: Int64
        let completed: Int
        let total: Int
        let workers: Int
        let bytesPerSecond: Double
    }

    static func workerCount(for directory: URL) -> Int {
        let internalVolume = try? directory.resourceValues(forKeys: [.volumeIsInternalKey]).volumeIsInternal
        return min(max(1, ProcessInfo.processInfo.activeProcessorCount), internalVolume == true ? 4 : 2)
    }

    static func run<Value>(jobs: [Job], workers: Int, cancellation: InstallCancellation,
                           shouldStop: @escaping (Error) -> Bool = { _ in false },
                           verify: @escaping (Job, @escaping (UInt64, UInt64) -> Void) throws -> Value,
                           progress: @escaping (Progress) -> Void) throws -> [Int: Result<Value, Error>] {
        try cancellation.check()
        guard Set(jobs.map(\.number)).count == jobs.count,
              jobs.allSatisfy({ $0.bytes >= 0 && $0.bytes <= 0x40000000 }) else {
            throw LauncherFailure("Invalid parallel archive verification jobs.")
        }
        guard !jobs.isEmpty else { return [:] }
        let session = Session<Value>(jobs: jobs, workers: min(4, max(1, min(workers, jobs.count))),
                                     cancellation: cancellation, shouldStop: shouldStop, progress: progress)
        session.report(force: true)
        DispatchQueue.concurrentPerform(iterations: session.workers) { _ in
            while let job = session.claim() {
                autoreleasepool {
                    let result = Result { try verify(job) { checked, _ in session.update(job, checked: checked) } }
                    session.finish(job, result: result)
                }
            }
        }
        // No worker or progress callback outlives this call, even on pause.
        try cancellation.check()
        session.report(force: true)
        return session.results
    }

    private final class Session<Value>: @unchecked Sendable {
        let workers: Int
        let jobs: [Job]
        let cancellation: InstallCancellation
        let shouldStop: (Error) -> Bool
        let progress: (Progress) -> Void
        private let lock = NSLock()
        private let callbackLock = NSLock()
        private let began = Date()
        private var lastReport = Date.distantPast
        private var next = 0
        private var stopped = false
        private var checked: [Int: Int64] = [:]
        private var completed = 0
        private var values: [Int: Result<Value, Error>] = [:]
        private let totalBytes: Int64

        init(jobs: [Job], workers: Int, cancellation: InstallCancellation,
             shouldStop: @escaping (Error) -> Bool, progress: @escaping (Progress) -> Void) {
            self.jobs = jobs; self.workers = workers; self.cancellation = cancellation; self.progress = progress
            self.shouldStop = shouldStop
            totalBytes = jobs.reduce(0) { $0 + $1.bytes }
        }

        func claim() -> Job? {
            lock.lock(); defer { lock.unlock() }
            guard !stopped, !cancellation.isCancelled, next < jobs.count else { return nil }
            let job = jobs[next]; next += 1
            return job
        }

        func update(_ job: Job, checked bytes: UInt64) {
            lock.lock()
            checked[job.number] = max(checked[job.number] ?? 0, Int64(min(bytes, UInt64(job.bytes))))
            lock.unlock()
            report()
        }

        func finish(_ job: Job, result: Result<Value, Error>) {
            let stop: Bool
            if case .failure(let error) = result { stop = shouldStop(error) } else { stop = false }
            lock.lock()
            values[job.number] = result
            completed += 1
            stopped = stopped || stop
            lock.unlock()
            report()
        }

        var results: [Int: Result<Value, Error>] {
            lock.lock(); defer { lock.unlock() }; return values
        }

        func report(force: Bool = false) {
            // Callbacks are serialized and snapshots taken in delivery order.
            // Never call client code while holding the worker state lock.
            callbackLock.lock(); defer { callbackLock.unlock() }
            let now = Date()
            guard force || now.timeIntervalSince(lastReport) >= 0.25 else { return }
            lastReport = now
            lock.lock()
            let bytes = checked.values.reduce(0, +)
            let item = Progress(checkedBytes: bytes, totalBytes: totalBytes, completed: completed,
                                total: jobs.count, workers: workers,
                                bytesPerSecond: Double(bytes) / max(0.1, now.timeIntervalSince(began)))
            lock.unlock()
            progress(item)
        }
    }
}
