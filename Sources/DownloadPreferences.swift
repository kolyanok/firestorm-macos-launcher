import CoreFoundation
import Foundation

enum GameDownloadLimit: Int, CaseIterable {
    case unlimited = 0
    case oneMB = 1
    case fiveMB = 5
    case tenMB = 10
    case twentyFiveMB = 25

    var bytesPerSecond: Int64? { self == .unlimited ? nil : Int64(rawValue) * 1_000_000 }
    var title: String { self == .unlimited ? L("Unlimited") : LF("%@ MB/s", String(rawValue)) }
}

/// Limits apply to game data fetched by the launcher, not WoW's own streamer,
/// addon metadata or launcher updates. UI changes take effect during a transfer.
final class GameDownloadPreferences: @unchecked Sendable {
    static let shared = GameDownloadPreferences()
    static let preferenceKey = "GameDownloadSpeedLimitMBps"
    private let lock = NSLock()
    private let defaults: UserDefaults
    private let key: String
    private var storedLimit: GameDownloadLimit

    init(defaults: UserDefaults = .standard, key: String = GameDownloadPreferences.preferenceKey) {
        self.defaults = defaults
        self.key = key
        if let value = defaults.object(forKey: key) as? NSNumber,
           CFGetTypeID(value) != CFBooleanGetTypeID(),
           let limit = GameDownloadLimit.allCases.first(where: { Double($0.rawValue) == value.doubleValue }) {
            storedLimit = limit
        } else { storedLimit = .unlimited }
    }

    var limit: GameDownloadLimit {
        get { lock.lock(); defer { lock.unlock() }; return storedLimit }
        set {
            lock.lock()
            storedLimit = newValue
            defaults.set(newValue.rawValue, forKey: key)
            lock.unlock()
        }
    }
}

/// A small token bucket. Reservations are made only once sufficient tokens
/// exist, so cancellation does not consume future bandwidth. One short burst
/// bounds rounding/callback granularity without accumulating idle credit.
struct GameDownloadRateBudget {
    static let quantum = 64 * 1024
    private var rate: Int64?
    private var tokens: Double = 0
    private var updatedAt: TimeInterval?

    mutating func delay(for bytes: Int, at now: TimeInterval, rate newRate: Int64?) -> TimeInterval {
        guard bytes > 0 else { return 0 }
        guard let newRate, newRate > 0, now.isFinite else {
            rate = nil; tokens = 0; updatedAt = nil
            return 0
        }
        if rate != newRate || updatedAt == nil || now < updatedAt! {
            rate = newRate; tokens = 0; updatedAt = now
        }
        let elapsed = max(0, now - (updatedAt ?? now))
        tokens = min(Double(Self.quantum), tokens + elapsed * Double(newRate))
        updatedAt = now
        if tokens >= Double(bytes) {
            tokens -= Double(bytes)
            return 0
        }
        return (Double(bytes) - tokens) / Double(newRate)
    }
}

/// Shared by starter/full transfers. The serial URLSession delegate suspends
/// its task while waiting; only its currently delivered data is retained.
/// Waiting never happens on the main queue and polls cancellation/settings at
/// most every 50 ms. Injectable clocks/waits make pacing tests deterministic.
final class GameDownloadLimiter: @unchecked Sendable {
    static let shared = GameDownloadLimiter()
    private let preferences: GameDownloadPreferences
    private let lock = NSLock()
    private let condition = NSCondition()
    private let clock: () -> TimeInterval
    private let wait: ((TimeInterval) -> Void)?
    private var budget = GameDownloadRateBudget()

    init(preferences: GameDownloadPreferences = .shared,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         wait: ((TimeInterval) -> Void)? = nil) {
        self.preferences = preferences; self.clock = clock; self.wait = wait
    }

    var isLimited: Bool { preferences.limit != .unlimited }

    func consume(_ bytes: Int, cancellation: InstallCancellation, beforeWait: (() -> Void)? = nil) throws {
        var remaining = bytes
        while remaining > 0 {
            let amount = min(remaining, GameDownloadRateBudget.quantum)
            while true {
                try cancellation.check()
                lock.lock()
                let delay = budget.delay(for: amount, at: clock(), rate: preferences.limit.bytesPerSecond)
                lock.unlock()
                if delay <= 0 { break }
                beforeWait?()
                let interval = min(0.05, max(0.001, delay))
                if let wait { wait(interval) }
                else {
                    condition.lock()
                    _ = condition.wait(until: Date(timeIntervalSinceNow: interval))
                    condition.unlock()
                }
            }
            remaining -= amount
        }
    }
}

struct GameDownloadEstimate {
    let bytesPerSecond: Double
    let remainingSeconds: TimeInterval?
}

/// Display speed uses a short rolling window of delivered network bytes.
/// The first byte-bearing callback establishes a baseline, so setup time,
/// resumed bytes and an initial buffered callback cannot inflate the result.
/// ETA has separate smoothing and is never exposed during startup or stalls.
struct GameDownloadEstimator {
    private struct Observation {
        let time: TimeInterval
        var bytes: Int64
    }
    private static let window: TimeInterval = 2.5
    private static let warmup: TimeInterval = 0.5
    private static let stall: TimeInterval = 1
    private var lastObservation: Observation?
    private var firstByteAt: TimeInterval?
    private var lastByteAt: TimeInterval?
    private var observations: [Observation] = []
    private var etaRate: Double?
    private var etaSampleAt: TimeInterval?

    /// This is a lightweight estimate, not a checksum check. If an existing
    /// file later fails validation, the current transfer reports its real offset
    /// again and recalculates. Links and implausible sizes receive no credit.
    static func remainingBytes(expected: Int64, destination: URL) -> Int64 {
        func regularSize(_ url: URL) -> Int64? {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = (attributes[.size] as? NSNumber)?.int64Value,
                  size >= 0, size <= expected else { return nil }
            return size
        }
        if regularSize(destination) == expected { return 0 }
        return max(0, expected - (regularSize(destination.appendingPathExtension("part")) ?? 0))
    }

    mutating func sample(completedBytes: Int64, remainingBytes: Int64,
                         at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> GameDownloadEstimate {
        guard now.isFinite, completedBytes >= 0, remainingBytes > 0 else {
            self = .init()
            return .init(bytesPerSecond: 0, remainingSeconds: nil)
        }
        let current = Observation(time: now, bytes: completedBytes)
        guard let previous = lastObservation, now >= previous.time, completedBytes >= previous.bytes else {
            self = .init()
            lastObservation = current
            return .init(bytesPerSecond: 0, remainingSeconds: nil)
        }
        lastObservation = current
        if completedBytes > previous.bytes {
            lastByteAt = now
            if firstByteAt == nil {
                // Waiting for headers is not part of active throughput. Nor do
                // we divide the first buffered callback by a near-zero span.
                firstByteAt = now
                observations = [current]
                return .init(bytesPerSecond: 0, remainingSeconds: nil)
            }
        }
        guard let firstByteAt, let lastByteAt else {
            return .init(bytesPerSecond: 0, remainingSeconds: nil)
        }
        if observations.last?.time == now { observations[observations.count - 1] = current }
        else { observations.append(current) }
        let cutoff = now - Self.window
        while observations.count > 1, observations[1].time <= cutoff { observations.removeFirst() }
        // Normal callbacks are coalesced to ~5 Hz; keep a hard bound even for
        // an unusually chatty caller or an injected clock in a test.
        if observations.count > 128 { observations.removeFirst(observations.count - 128) }
        guard now - lastByteAt < Self.stall else {
            etaRate = nil; etaSampleAt = nil
            return .init(bytesPerSecond: 0, remainingSeconds: nil)
        }
        guard let oldest = observations.first else {
            return .init(bytesPerSecond: 0, remainingSeconds: nil)
        }
        var startTime = oldest.time
        var startBytes = Double(oldest.bytes)
        if oldest.time < cutoff, observations.count > 1 {
            let next = observations[1]
            let span = next.time - oldest.time
            if span > 0 {
                let weight = min(1, max(0, (cutoff - oldest.time) / span))
                startTime = cutoff
                startBytes += weight * Double(next.bytes - oldest.bytes)
            }
        }
        let elapsed = now - startTime
        guard elapsed + 0.000001 >= Self.warmup else {
            return .init(bytesPerSecond: 0, remainingSeconds: nil)
        }
        let recentRate = max(0, (Double(completedBytes) - startBytes) / elapsed)
        guard recentRate.isFinite, recentRate > 0 else {
            etaRate = nil; etaSampleAt = nil
            return .init(bytesPerSecond: 0, remainingSeconds: nil)
        }
        if let prior = etaRate, let last = etaSampleAt {
            let weight = 1 - exp(-max(0, now - last) / 2)
            etaRate = prior + weight * (recentRate - prior)
        } else { etaRate = recentRate }
        etaSampleAt = now
        guard now - firstByteAt >= 2, let estimateRate = etaRate, estimateRate > 0 else {
            return .init(bytesPerSecond: recentRate, remainingSeconds: nil)
        }
        let seconds = Double(remainingBytes) / estimateRate
        let remaining = seconds.isFinite && seconds > 0 && seconds <= 365 * 24 * 60 * 60 ? seconds : nil
        return .init(bytesPerSecond: recentRate, remainingSeconds: remaining)
    }
}
