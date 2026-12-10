import Foundation

/// Synthetic read-only jobs exercise the concurrency contract without touching
/// a game install, network transfer, or the user's external SSD.
enum FullArchiveVerifierTests {
    private enum ProbeError: Error { case rejected(Int), barrierTimedOut }

    private final class Barrier: @unchecked Sendable {
        private let condition = NSCondition()
        private let target: Int
        private var arrived = 0
        init(_ target: Int) { self.target = target }
        func meet() throws {
            condition.lock(); defer { condition.unlock() }
            arrived += 1
            condition.broadcast()
            let deadline = Date().addingTimeInterval(5)
            while arrived < target {
                guard condition.wait(until: deadline) else { throw ProbeError.barrierTimedOut }
            }
        }
    }

    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var active = 0
        private var maximum = 0
        private var started: [Int] = []
        private var ended: [Int] = []
        private var callbackActive = 0
        private var maximumCallbacks = 0
        private var snapshots: [FullArchiveVerifier.Progress] = []
        func begin(_ number: Int) {
            lock.lock(); defer { lock.unlock() }
            active += 1; maximum = max(maximum, active); started.append(number)
        }
        func end(_ number: Int) {
            lock.lock(); defer { lock.unlock() }
            active -= 1; ended.append(number)
        }
        func record(_ progress: FullArchiveVerifier.Progress, hold: TimeInterval = 0) {
            lock.lock()
            callbackActive += 1; maximumCallbacks = max(maximumCallbacks, callbackActive)
            snapshots.append(progress)
            lock.unlock()
            if hold > 0 { Thread.sleep(forTimeInterval: hold) }
            lock.lock(); callbackActive -= 1; lock.unlock()
        }
        var state: (active: Int, maximum: Int, started: [Int], ended: [Int], maximumCallbacks: Int,
                    snapshots: [FullArchiveVerifier.Progress]) {
            lock.lock(); defer { lock.unlock() }
            return (active, maximum, started, ended, maximumCallbacks, snapshots)
        }
    }

    static func run() throws -> Int {
        var checks = 0
        func expect(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
            checks += 1
            if try !value() { throw LauncherFailure("Parallel archive verification test failed: " + message) }
        }
        func rejects(_ message: String, _ body: () throws -> Void) throws {
            checks += 1
            do { try body() } catch { return }
            throw LauncherFailure("Parallel archive verification accepted " + message)
        }
        func jobs(_ count: Int) -> [FullArchiveVerifier.Job] {
            (0..<count).map { .init(number: $0, bytes: 100) }
        }

        // A barrier proves that four real verifier calls overlap; a broken
        // sequential implementation fails within a bounded time instead of hanging.
        let parallel = Probe()
        let barrier = Barrier(4)
        let result = try FullArchiveVerifier.run(jobs: jobs(12), workers: 999,
            cancellation: InstallCancellation(), verify: { job, update in
                parallel.begin(job.number); defer { parallel.end(job.number) }
                if job.number < 4 { try barrier.meet() }
                update(50, 100); update(25, 100); update(UInt64.max, 1)
                return job.number * 7
            }, progress: { parallel.record($0) })
        let parallelState = parallel.state
        try expect(result.count == 12, "all jobs return keyed results")
        try expect(parallelState.maximum == 4, "worker count clamps at four and jobs actually overlap")
        try expect(parallelState.active == 0 && parallelState.ended.count == 12, "all workers join before returning")
        try expect(Set(parallelState.started) == Set(0..<12) && parallelState.started.count == 12,
                   "each job is claimed once")
        for number in 0..<12 {
            try expect(try result[number]?.get() == number * 7, "out-of-order results retain their archive number")
        }
        try expect(parallelState.snapshots.first?.checkedBytes == 0, "initial progress starts at zero")
        try expect(parallelState.snapshots.last?.checkedBytes == 1_200,
                   "progress clamps oversized per-job updates to archive bytes")
        try expect(parallelState.snapshots.last?.completed == 12, "final progress includes every completed check")
        try expect(parallelState.snapshots.allSatisfy { $0.workers == 4 && $0.total == 12 && $0.totalBytes == 1_200 },
                   "parallel progress has a stable denominator and actual worker count")

        let serial = Probe()
        _ = try FullArchiveVerifier.run(jobs: jobs(5), workers: -99,
            cancellation: InstallCancellation(), verify: { job, update in
                serial.begin(job.number); defer { serial.end(job.number) }
                update(100, 100)
                return job.number
            }, progress: { serial.record($0) })
        try expect(serial.state.maximum == 1, "worker count clamps at one")
        try expect(serial.state.snapshots.allSatisfy { $0.workers == 1 }, "one-worker progress reports the clamp")
        let small = Probe()
        _ = try FullArchiveVerifier.run(jobs: jobs(1), workers: 4, cancellation: InstallCancellation(),
            verify: { job, _ in job.number }, progress: { small.record($0) })
        try expect(small.state.snapshots.allSatisfy { $0.workers == 1 }, "worker count never exceeds job count")

        // Both workers contend for progress delivery during a long enough job
        // to cross the production throttle, including one ordinary failure.
        let progressProbe = Probe()
        let progressBarrier = Barrier(2)
        let mixed = try FullArchiveVerifier.run(jobs: jobs(2), workers: 2,
            cancellation: InstallCancellation(), verify: { job, update in
                progressProbe.begin(job.number); defer { progressProbe.end(job.number) }
                try progressBarrier.meet()
                for step in 0...100 {
                    update(UInt64(step), 100)
                    if step % 2 == 0 { update(UInt64(max(0, step - 3)), 100) }
                    Thread.sleep(forTimeInterval: 0.006)
                }
                if job.number == 1 { throw ProbeError.rejected(1) }
                return job.number
            }, progress: { progressProbe.record($0, hold: 0.015) })
        let snapshots = progressProbe.state.snapshots
        try expect(snapshots.count >= 3, "multiple concurrent progress delivery opportunities are exercised")
        try expect(progressProbe.state.maximumCallbacks == 1, "progress callbacks are serialized")
        try expect(zip(snapshots, snapshots.dropFirst()).allSatisfy {
            $0.checkedBytes <= $1.checkedBytes && $0.completed <= $1.completed
        }, "aggregate byte and completion progress never regress")
        try expect(snapshots.allSatisfy { $0.checkedBytes >= 0 && $0.checkedBytes <= $0.totalBytes && $0.bytesPerSecond.isFinite },
                   "aggregate progress remains bounded with a failed job")
        try expect(snapshots.last?.completed == 2 && snapshots.last?.checkedBytes == 200,
                   "ordinary failure still completes its check and retains read progress")
        try expect(try mixed[0]?.get() == 0, "successful archive survives another check failing")
        if case .failure(let error)? = mixed[1], case ProbeError.rejected(1) = error {
            checks += 1
        } else { throw LauncherFailure("Parallel archive verification lost a keyed error") }

        // A device failure should stop further disk reads without disguising
        // the I/O error as a pause. One worker makes the claim order exact.
        let deviceProbe = Probe()
        let deviceCancellation = InstallCancellation()
        let deviceError = NSError(domain: NSPOSIXErrorDomain, code: 5,
                                  userInfo: [NSLocalizedDescriptionKey: "Synthetic device read failed"])
        let stopped: [Int: Result<Int, Error>] = try FullArchiveVerifier.run(jobs: jobs(5), workers: 1,
            cancellation: deviceCancellation, shouldStop: { error in
                let value = error as NSError
                return value.domain == NSPOSIXErrorDomain && value.code == 5
            }, verify: { job, update in
                deviceProbe.begin(job.number); defer { deviceProbe.end(job.number) }
                update(20, 100)
                throw deviceError
            }, progress: { deviceProbe.record($0) })
        try expect(deviceProbe.state.started == [0] && deviceProbe.state.ended == [0] && deviceProbe.state.active == 0,
                   "fail-fast I/O failure joins the active worker and leaves queued archives unread")
        try expect(Set(stopped.keys) == Set([0]), "fail-fast result retains only the check actually attempted")
        try expect(!deviceCancellation.isCancelled, "device failure retains its cause instead of becoming cancellation")
        try expect(deviceProbe.state.snapshots.last?.completed == 1 && deviceProbe.state.snapshots.last?.checkedBytes == 20,
                   "fail-fast final progress preserves partial reads and attempted check count")
        if case .failure(let error)? = stopped[0] {
            try expect((error as NSError) === deviceError, "fail-fast result preserves the original device error")
        } else { throw LauncherFailure("Parallel archive verification lost its stopping error") }

        // Cancellation happens only after both workers entered. Their defers
        // must run before run() throws; later jobs must remain unclaimed.
        let cancelled = InstallCancellation()
        let cancelProbe = Probe()
        let cancelBarrier = Barrier(2)
        try rejects("cancellation") {
            _ = try FullArchiveVerifier.run(jobs: jobs(10), workers: 2, cancellation: cancelled,
                verify: { job, update in
                    cancelProbe.begin(job.number); defer { cancelProbe.end(job.number) }
                    try cancelBarrier.meet()
                    if job.number == 0 { cancelled.cancel() }
                    Thread.sleep(forTimeInterval: 0.025)
                    update(10, 100)
                    try cancelled.check()
                    return job.number
                }, progress: { cancelProbe.record($0) })
        }
        let cancelledState = cancelProbe.state
        try expect(cancelled.isCancelled, "pause token is preserved")
        try expect(cancelledState.active == 0 && Set(cancelledState.ended) == Set([0, 1]),
                   "cancelled active jobs join and finish cleanup before throwing")
        try expect(cancelledState.started.count == 2, "pause prevents queued jobs from starting")
        let preCancelled = InstallCancellation(); preCancelled.cancel()
        let notStarted = Probe()
        try rejects("pre-cancelled job list") {
            _ = try FullArchiveVerifier.run(jobs: jobs(1), workers: 1, cancellation: preCancelled,
                verify: { job, _ in notStarted.begin(job.number); return 0 }, progress: { notStarted.record($0) })
        }
        try expect(notStarted.state.started.isEmpty && notStarted.state.snapshots.isEmpty,
                   "pre-cancellation touches neither archives nor progress")

        let emptyProbe = Probe()
        let empty: [Int: Result<Int, Error>] = try FullArchiveVerifier.run(jobs: [], workers: 4,
            cancellation: InstallCancellation(), verify: { _, _ in 0 }, progress: { emptyProbe.record($0) })
        try expect(empty.isEmpty && emptyProbe.state.snapshots.isEmpty, "empty input needs no workers or callbacks")
        try rejects("duplicate archive numbers") {
            _ = try FullArchiveVerifier.run(jobs: [.init(number: 3, bytes: 1), .init(number: 3, bytes: 2)],
                workers: 2, cancellation: InstallCancellation(), verify: { _, _ in 0 }, progress: { _ in })
        }
        for invalidBytes: Int64 in [-1, 0x40000001] {
            try rejects("out-of-range archive length") {
                _ = try FullArchiveVerifier.run(jobs: [.init(number: 0, bytes: invalidBytes)], workers: 1,
                    cancellation: InstallCancellation(), verify: { _, _ in 0 }, progress: { _ in })
            }
        }
        return checks
    }
}
