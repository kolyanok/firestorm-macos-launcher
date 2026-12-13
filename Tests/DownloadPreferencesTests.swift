import Foundation

enum DownloadPreferencesTests {
    static func run() throws -> Int {
        var checks = 0
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            guard condition() else { throw LauncherFailure(message) }
            checks += 1
        }
        let suite = "firestorm-download-settings-tests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "Limit"
        let preferences = GameDownloadPreferences(defaults: defaults, key: key)
        try expect(preferences.limit == .unlimited, "The default game-download limit is unlimited")
        try expect(GameDownloadLimit.allCases.map(\.rawValue) == [0, 1, 5, 10, 25], "Only supported rate choices are offered")
        try expect(GameDownloadLimit.unlimited.bytesPerSecond == nil && GameDownloadLimit.fiveMB.bytesPerSecond == 5_000_000,
                   "Limits use decimal MB per second, matching their labels")
        let checking = InstallProgress(message: "Checking", completedBytes: 50, totalBytes: 100, bytesPerSecond: 20_000_000)
        try expect(!checking.isNetworkTransfer && checking.estimatedRemainingSeconds == nil,
                   "Filesystem verification throughput is not marked as network speed")
        let download = InstallProgress(message: "Downloading", completedBytes: 50, totalBytes: 100, bytesPerSecond: 0,
                                       isNetworkTransfer: true)
        try expect(download.isNetworkTransfer && download.bytesPerSecond == 0,
                   "A stalled network transfer remains distinguishable from a filesystem phase")
        preferences.limit = .tenMB
        try expect(GameDownloadPreferences(defaults: defaults, key: key).limit == .tenMB, "A selected rate survives restarting preferences")
        for invalid: Any in [true, false, -1, 2, 1.5, "5", Double.infinity] {
            defaults.set(invalid, forKey: key)
            try expect(GameDownloadPreferences(defaults: defaults, key: key).limit == .unlimited,
                       "Malformed or unsupported saved rates fall back to unlimited")
        }

        var budget = GameDownloadRateBudget()
        let amount = GameDownloadRateBudget.quantum
        let initial = budget.delay(for: amount, at: 10, rate: 1_000_000)
        try expect(abs(initial - Double(amount) / 1_000_000) < 0.000001, "A limited transfer earns its first bytes instead of an immediate large burst")
        try expect(budget.delay(for: amount, at: 10 + initial + 0.00001, rate: 1_000_000) == 0,
                   "The budget permits bytes after the required active time")
        try expect(budget.delay(for: amount, at: 11, rate: 1_000_000) == 0, "Idle credit is capped at one quantum")
        try expect(budget.delay(for: amount, at: 11, rate: 1_000_000) > 0, "An idle transfer cannot accumulate an unbounded burst")
        try expect(budget.delay(for: amount, at: 12, rate: nil) == 0, "Unlimited mode immediately permits bytes")
        try expect(budget.delay(for: amount, at: 12, rate: 5_000_000) > 0, "A live rate change resets old bandwidth credit")
        try expect(budget.delay(for: amount, at: 1, rate: 5_000_000) > 0, "A backwards clock safely resets the budget")

        preferences.limit = .oneMB
        let simulated = SimulatedClock()
        var waits = 0
        let limiter = GameDownloadLimiter(preferences: preferences, clock: { simulated.now }) { delay in
            simulated.now += delay
            waits += 1
        }
        try limiter.consume(1_000_000, cancellation: InstallCancellation())
        try expect(simulated.now >= 1 && simulated.now < 1.02, "Deterministic pacing enforces the selected aggregate rate")
        try expect(waits >= 20, "Pacing waits in short cancellation-responsive intervals")
        let cancelled = InstallCancellation()
        var cancellationWaits = 0
        let cancelling = GameDownloadLimiter(preferences: preferences, clock: { simulated.now }) { delay in
            simulated.now += delay
            cancellationWaits += 1
            cancelled.cancel()
        }
        do {
            try cancelling.consume(amount, cancellation: cancelled)
            throw LauncherFailure("Paced cancellation unexpectedly completed")
        } catch {
            try expect(cancelled.isCancelled && cancellationWaits == 1, "Cancellation interrupts pacing at the next short wait")
        }
        let live = GameDownloadLimiter(preferences: preferences, clock: { simulated.now }) { delay in
            simulated.now += delay
            preferences.limit = .unlimited
        }
        let liveStart = simulated.now
        try live.consume(10_000_000, cancellation: InstallCancellation())
        try expect(simulated.now - liveStart <= 0.05 + 0.000001, "Removing a live rate limit releases a waiting transfer promptly")

        var estimate = GameDownloadEstimator()
        try expect(estimate.sample(completedBytes: 50_000_000, remainingBytes: 100_000_000, at: 100).remainingSeconds == nil,
                   "A resumed offset is a baseline rather than downloaded bytes")
        let first = estimate.sample(completedBytes: 51_000_000, remainingBytes: 99_000_000, at: 101)
        try expect(first.bytesPerSecond == 0 && first.remainingSeconds == nil,
                   "The first network callback cannot create a subsecond speed spike")
        let second = estimate.sample(completedBytes: 52_000_000, remainingBytes: 98_000_000, at: 102)
        try expect(abs(second.bytesPerSecond - 1_000_000) < 1 && second.remainingSeconds == nil,
                   "Display speed measures only recent delivered bytes and ETA waits for enough active time")
        let third = estimate.sample(completedBytes: 53_000_000, remainingBytes: 97_000_000, at: 103)
        try expect(abs((third.remainingSeconds ?? 0) - 97) < 0.001,
                   "ETA divides remaining network bytes by the active smoothed rate")
        let changed = estimate.sample(completedBytes: 55_000_000, remainingBytes: 95_000_000, at: 104)
        try expect(changed.bytesPerSecond > 1_000_000 && changed.bytesPerSecond < 2_000_000,
                   "The rolling display reacts to a speed change within its short window")
        try expect(estimate.sample(completedBytes: 55_000_000, remainingBytes: 0, at: 105).remainingSeconds == nil,
                   "Finished transfers never display a remaining time")
        try expect(estimate.sample(completedBytes: 0, remainingBytes: 100_000_000, at: 106).remainingSeconds == nil,
                   "A restarted object clears the old estimator")
        try expect(estimate.sample(completedBytes: -1, remainingBytes: 100, at: 107).remainingSeconds == nil,
                   "Invalid progress never produces an ETA")
        try expect(estimate.sample(completedBytes: 10, remainingBytes: 100, at: .infinity).remainingSeconds == nil,
                   "Non-finite clock samples reset the estimate")
        var reset = GameDownloadEstimator()
        _ = reset.sample(completedBytes: 0, remainingBytes: 100, at: 20)
        try expect(reset.sample(completedBytes: 10, remainingBytes: 90, at: 19).remainingSeconds == nil,
                   "Backwards time resets ETA rather than creating negative durations")

        var delayed = GameDownloadEstimator()
        _ = delayed.sample(completedBytes: 200_000_000, remainingBytes: 100_000_000, at: 0)
        for time in [1.0, 10.0, 60.0] {
            let waiting = delayed.sample(completedBytes: 200_000_000, remainingBytes: 100_000_000, at: time)
            try expect(waiting.bytesPerSecond == 0 && waiting.remainingSeconds == nil,
                       "Waiting for initial network data never reports speed or ETA")
        }
        _ = delayed.sample(completedBytes: 201_000_000, remainingBytes: 99_000_000, at: 60.001)
        _ = delayed.sample(completedBytes: 201_250_000, remainingBytes: 98_750_000, at: 60.251)
        let active = delayed.sample(completedBytes: 201_500_000, remainingBytes: 98_500_000, at: 60.501)
        try expect(abs(active.bytesPerSecond - 1_000_000) < 1,
                   "A long connection setup delay is excluded from current speed")

        var burst = GameDownloadEstimator()
        _ = burst.sample(completedBytes: 0, remainingBytes: 2_000_000_000, at: 0)
        let buffered = burst.sample(completedBytes: 1_000_000_000, remainingBytes: 1_000_000_000, at: 0.00001)
        try expect(buffered.bytesPerSecond == 0, "A large buffered first callback is not divided by its tiny arrival interval")
        let afterBurst = burst.sample(completedBytes: 1_000_500_000, remainingBytes: 999_500_000, at: 0.50001)
        try expect(abs(afterBurst.bytesPerSecond - 1_000_000) < 1,
                   "The initial buffered callback does not poison subsequent display speed")

        var rolling = GameDownloadEstimator()
        _ = rolling.sample(completedBytes: 0, remainingBytes: 1_000_000_000, at: 0)
        var received: Int64 = 0
        for tick in 1...40 {
            received += 2_500_000
            _ = rolling.sample(completedBytes: received, remainingBytes: 1_000_000_000 - received, at: Double(tick) * 0.25)
        }
        let oldRate = rolling.sample(completedBytes: received, remainingBytes: 1_000_000_000 - received, at: 10)
        try expect(abs(oldRate.bytesPerSecond - 10_000_000) < 1, "A steady transfer reports its measured network rate")
        var slowed = oldRate
        for tick in 1...10 {
            received += 250_000
            slowed = rolling.sample(completedBytes: received, remainingBytes: 1_000_000_000 - received, at: 10 + Double(tick) * 0.25)
        }
        try expect(abs(slowed.bytesPerSecond - 1_000_000) < 1,
                   "A slowdown replaces the old fast rate within 2.5 seconds instead of using a lifetime average")
        let stalled = rolling.sample(completedBytes: received, remainingBytes: 1_000_000_000 - received, at: 13.51)
        try expect(stalled.bytesPerSecond == 0 && stalled.remainingSeconds == nil,
                   "A heartbeat with no bytes for one second clears stale speed and ETA")
        let counterRestart = rolling.sample(completedBytes: 0, remainingBytes: 1_000_000_000, at: 14)
        try expect(counterRestart.bytesPerSecond == 0 && counterRestart.remainingSeconds == nil,
                   "A server range reset discards all rates from the old byte counter")
        _ = rolling.sample(completedBytes: 100_000, remainingBytes: 999_900_000, at: 14.1)
        let resetRate = rolling.sample(completedBytes: 600_000, remainingBytes: 999_400_000, at: 14.6)
        try expect(abs(resetRate.bytesPerSecond - 1_000_000) < 1,
                   "The restarted counter measures fresh bytes independently")

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("firestorm-eta-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("data")
        try expect(GameDownloadEstimator.remainingBytes(expected: 100, destination: file) == 100, "A missing object needs all bytes")
        try Data(repeating: 0, count: 40).write(to: file.appendingPathExtension("part"))
        try expect(GameDownloadEstimator.remainingBytes(expected: 100, destination: file) == 60, "Saved partial bytes reduce future network time")
        try Data(repeating: 0, count: 101).write(to: file.appendingPathExtension("part"))
        try expect(GameDownloadEstimator.remainingBytes(expected: 100, destination: file) == 100, "Oversized partial files receive no ETA credit")
        try Data(repeating: 0, count: 100).write(to: file)
        try expect(GameDownloadEstimator.remainingBytes(expected: 100, destination: file) == 0, "Complete cached objects need no further network bytes")
        let linked = folder.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: file)
        try expect(GameDownloadEstimator.remainingBytes(expected: 100, destination: linked) == 100, "Symlinked cache objects receive no ETA credit")
        return checks
    }

    private final class SimulatedClock {
        var now: TimeInterval = 0
    }
}
