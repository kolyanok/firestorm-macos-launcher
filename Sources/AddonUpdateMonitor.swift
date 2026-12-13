import Foundation

/// Shared state for a small background badge and the Installed list. Only
/// successful package comparisons contribute to the update count; incomplete
/// checks are never presented as a fully up-to-date installation.
struct AddonUpdateCheckState {
    struct Snapshot {
        let identity: String?
        let inventory: [Int: FirestormInstalledAddons.Installed]
        let packages: [Int: FirestormAddonPackage]
        let errors: [Int: String]
        let isChecking: Bool
        let checkedAt: Date?

        var totalCount: Int { inventory.count }
        var completedCount: Int { packages.count + errors.count }
        var isComplete: Bool { !isChecking && checkedAt != nil && completedCount == totalCount }
        var unavailableCount: Int { errors.count }
        var unknownCount: Int {
            inventory.keys.filter { id in
                guard let installed = inventory[id], let package = packages[id] else { return false }
                return FirestormAddonUpdates.status(installed: installed, package: package) == .unknown
            }.count
        }
        var updateCount: Int {
            inventory.keys.filter { id in
                guard let installed = inventory[id], let package = packages[id] else { return false }
                return FirestormAddonUpdates.status(installed: installed, package: package) == .updateAvailable
            }.count
        }
    }

    private(set) var generation = UUID()
    private(set) var identity: String?
    private(set) var inventory: [Int: FirestormInstalledAddons.Installed] = [:]
    private(set) var packages: [Int: FirestormAddonPackage] = [:]
    private(set) var errors: [Int: String] = [:]
    private(set) var pending: [Int] = []
    private(set) var active = Set<Int>()
    private(set) var isChecking = false
    private(set) var checkedAt: Date?

    var snapshot: Snapshot {
        Snapshot(identity: identity, inventory: inventory, packages: packages, errors: errors,
                 isChecking: isChecking, checkedAt: checkedAt)
    }

    func needsCheck(identity: String, now: Date, interval: TimeInterval) -> Bool {
        guard self.identity == identity else { return true }
        guard !isChecking else { return false }
        guard let checkedAt else { return true }
        return now.timeIntervalSince(checkedAt) >= max(0, interval)
    }

    @discardableResult
    mutating func begin(inventory: [Int: FirestormInstalledAddons.Installed], identity: String,
                        force: Bool, now: Date, interval: TimeInterval) -> Bool {
        guard force || self.identity != identity || self.inventory != inventory ||
                needsCheck(identity: identity, now: now, interval: interval) else { return false }
        generation = UUID()
        self.identity = identity
        self.inventory = inventory
        packages.removeAll()
        errors.removeAll()
        active.removeAll()
        pending = inventory.keys.sorted()
        isChecking = !pending.isEmpty
        checkedAt = pending.isEmpty ? now : nil
        return true
    }

    mutating func next(maximumConcurrent: Int) -> Int? {
        guard isChecking, active.count < max(1, maximumConcurrent), !pending.isEmpty else { return nil }
        let id = pending.removeFirst()
        active.insert(id)
        return id
    }

    @discardableResult
    mutating func complete(id: Int, generation: UUID, result: Result<FirestormAddonPackage, Error>,
                           now: Date) -> Bool {
        guard self.generation == generation, active.remove(id) != nil, inventory[id] != nil else { return false }
        switch result {
        case .success(let package) where package.id == id: packages[id] = package
        case .success: errors[id] = L("Firestorm returned invalid addon information.")
        case .failure(let error): errors[id] = String(error.localizedDescription.prefix(600))
        }
        isChecking = !pending.isEmpty || !active.isEmpty
        if !isChecking { checkedAt = now }
        return true
    }

    mutating func cancel(clear: Bool) {
        generation = UUID()
        active.removeAll()
        pending.removeAll()
        if isChecking { checkedAt = nil }
        isChecking = false
        if clear {
            identity = nil
            inventory.removeAll()
            packages.removeAll()
            errors.removeAll()
            checkedAt = nil
        }
    }
}

@MainActor
final class AddonUpdateMonitor {
    typealias Snapshot = AddonUpdateCheckState.Snapshot
    typealias Fetch = (Int, @escaping (Result<FirestormAddonPackage, Error>) -> Void) -> URLSessionDataTask?
    static let refreshInterval: TimeInterval = 6 * 60 * 60

    var changed: ((Snapshot) -> Void)?
    private let fetch: Fetch
    private let now: () -> Date
    private let interval: TimeInterval
    private var state = AddonUpdateCheckState()
    private var requests: [Int: URLSessionDataTask] = [:]

    init(fetch: Fetch? = nil, now: @escaping () -> Date = Date.init,
         interval: TimeInterval = 6 * 60 * 60) {
        let service = FirestormAddonService()
        self.fetch = fetch ?? { id, completion in service.package(id: id, completion: completion) }
        self.now = now
        self.interval = max(0, interval)
    }

    deinit { requests.values.forEach { $0.cancel() } }

    var snapshot: Snapshot { state.snapshot }

    func needsCheck(identity: String) -> Bool {
        state.needsCheck(identity: identity, now: now(), interval: interval)
    }

    /// Root controller supplies the currently selected installation inventory
    /// and gates requests while a game/volume operation is active. No timer or
    /// archive downloader is needed here; the controller's idle timer asks
    /// needsCheck before scanning the small TOC files again.
    func check(inventory: [Int: FirestormInstalledAddons.Installed], identity: String,
               force: Bool = false, allowed: Bool = true) {
        guard allowed else {
            stopRequests()
            state.cancel(clear: false)
            changed?(state.snapshot)
            return
        }
        guard state.begin(inventory: inventory, identity: identity, force: force,
                          now: now(), interval: interval) else { return }
        stopRequests()
        changed?(state.snapshot)
        schedule(generation: state.generation)
    }

    func cancel() {
        stopRequests()
        state.cancel(clear: true)
        changed?(state.snapshot)
    }

    private func stopRequests() {
        requests.values.forEach { $0.cancel() }
        requests.removeAll()
    }

    private func schedule(generation: UUID) {
        guard state.generation == generation else { return }
        while let id = state.next(maximumConcurrent: 3) {
            let task = fetch(id) { [weak self] result in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.state.complete(id: id, generation: generation,
                                                      result: result, now: self.now()) else { return }
                    self.requests[id] = nil
                    self.changed?(self.state.snapshot)
                    self.schedule(generation: generation)
                }
            }
            if let task { requests[id] = task }
        }
    }
}
