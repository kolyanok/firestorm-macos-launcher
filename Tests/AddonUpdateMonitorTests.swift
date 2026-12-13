import Foundation

enum AddonUpdateMonitorTests {
    static func run() throws -> Int {
        var checks = 0
        func expect(_ value: @autoclosure () -> Bool, _ message: String) throws {
            guard value() else { throw LauncherFailure(message) }
            checks += 1
        }
        func installed(_ id: Int, _ version: String) -> FirestormInstalledAddons.Installed {
            .init(id: id, folders: [URL(fileURLWithPath: "/tmp/monitor-fixture/Module\(id)")],
                  version: version, receipt: nil)
        }
        func package(_ id: Int, _ version: String = "2.0") -> FirestormAddonPackage {
            let name = "Addon_\(id)_v1.zip"
            return .init(id: id, filename: name, version: version, versionIndex: 1,
                         url: FirestormAddonService.packageURL(filename: name)!)
        }
        let now = Date(timeIntervalSince1970: 1_000)
        let inventory = [1: installed(1, "1.0"), 2: installed(2, "custom"),
                         3: installed(3, "3.0"), 4: installed(4, "2.0")]
        var state = AddonUpdateCheckState()
        try expect(state.needsCheck(identity: "A", now: now, interval: 100), "A new client needs its first check")
        try expect(state.begin(inventory: inventory, identity: "A", force: false, now: now, interval: 100),
                   "Start the selected installation's metadata pass")
        let generation = state.generation
        try expect(state.snapshot.updateCount == 0 && !state.snapshot.isComplete,
                   "An unchecked installation is not reported as fully current")
        try expect(!state.needsCheck(identity: "A", now: now, interval: 100),
                   "The controller cannot start a duplicate in-flight pass")
        let first = state.next(maximumConcurrent: 3)
        let second = state.next(maximumConcurrent: 3)
        let third = state.next(maximumConcurrent: 3)
        try expect(first == 1 && second == 2 && third == 3, "Metadata work uses stable ID ordering")
        try expect(state.next(maximumConcurrent: 3) == nil && state.active.count == 3,
                   "At most three requests are active")
        try expect(state.complete(id: 2, generation: generation, result: .success(package(2)), now: now),
                   "A successful unknown-version response is accepted")
        try expect(state.snapshot.unknownCount == 1 && state.snapshot.updateCount == 0,
                   "Unknown local versions do not create update badges")
        try expect(state.next(maximumConcurrent: 3) == 4, "A completed slot allows the next queued request")
        try expect(state.complete(id: 1, generation: generation, result: .success(package(1)), now: now),
                   "An older numeric local version is checked")
        try expect(state.snapshot.updateCount == 1 && !state.snapshot.isComplete,
                   "Only a proven available update contributes during a partial pass")
        try expect(state.complete(id: 3, generation: generation, result: .success(package(3)), now: now),
                   "A newer local package still completes its check")
        try expect(state.snapshot.updateCount == 1, "A newer local version never counts as an update")
        try expect(state.complete(id: 4, generation: generation, result: .failure(LauncherFailure("offline")), now: now),
                   "A failed package query completes without becoming a current package")
        try expect(state.snapshot.isComplete && state.snapshot.completedCount == 4 &&
                   state.snapshot.unavailableCount == 1 && state.snapshot.packages[4] == nil,
                   "Finished checks retain per-item unavailability distinctly from current status")
        try expect(!state.needsCheck(identity: "A", now: now.addingTimeInterval(99), interval: 100),
                   "The same client respects the metadata cache interval")
        try expect(state.needsCheck(identity: "A", now: now.addingTimeInterval(100), interval: 100),
                   "The idle timer refreshes metadata after its interval")
        try expect(!state.begin(inventory: inventory, identity: "A", force: false,
                                now: now.addingTimeInterval(50), interval: 100),
                   "Unchanged inventory does not bypass the cache")
        var changedInventory = inventory
        changedInventory[1] = installed(1, "2.0")
        try expect(state.begin(inventory: changedInventory, identity: "A", force: false,
                               now: now.addingTimeInterval(50), interval: 100),
                   "A completed add-on mutation invalidates cached package comparisons")
        let changedGeneration = state.generation
        try expect(changedGeneration != generation, "Each metadata pass gets a distinct callback generation")
        _ = state.next(maximumConcurrent: 3)
        try expect(!state.complete(id: 1, generation: generation, result: .success(package(1)), now: now),
                   "Old query responses cannot overwrite refreshed inventory")
        try expect(state.complete(id: 1, generation: changedGeneration, result: .success(package(999)), now: now),
                   "Malformed injected response is recorded as a failure")
        try expect(state.snapshot.packages[1] == nil && state.snapshot.errors[1] != nil,
                   "A foreign package ID cannot contaminate the current client's badge")
        state.cancel(clear: false)
        try expect(!state.snapshot.isChecking && state.snapshot.checkedAt == nil,
                   "Cancelling a partial pass leaves it incomplete")
        try expect(state.needsCheck(identity: "A", now: now, interval: 100),
                   "A cancelled pass can be retried immediately")
        try expect(!state.complete(id: 2, generation: changedGeneration, result: .success(package(2)), now: now),
                   "Cancelled callbacks are ignored")
        try expect(state.begin(inventory: inventory, identity: "B", force: false, now: now, interval: 100),
                   "A different client with the same IDs receives a new pass")
        try expect(state.snapshot.identity == "B" && state.snapshot.packages.isEmpty && state.snapshot.errors.isEmpty,
                   "Switching clients clears the previous installation's metadata")
        let secondClientGeneration = state.generation
        _ = state.next(maximumConcurrent: 3)
        try expect(!state.complete(id: 1, generation: changedGeneration, result: .success(package(1)), now: now),
                   "The previous client's response is rejected even when project IDs match")
        try expect(state.begin(inventory: inventory, identity: "B", force: true, now: now, interval: 100),
                   "An explicit check supersedes an in-flight pass")
        try expect(state.generation != secondClientGeneration && state.active.isEmpty,
                   "A forced pass resets outstanding work before replacement queries")
        state.cancel(clear: true)
        try expect(state.snapshot.identity == nil && state.snapshot.totalCount == 0 &&
                   state.snapshot.packages.isEmpty && !state.snapshot.isComplete,
                   "Clearing the selected client cannot retain its update badge")
        try expect(state.begin(inventory: [:], identity: "Empty", force: false, now: now, interval: 100),
                   "An empty selected installation has a bounded completed pass")
        try expect(state.snapshot.isComplete && state.snapshot.totalCount == 0 && state.snapshot.updateCount == 0 &&
                   state.next(maximumConcurrent: 3) == nil, "An empty inventory generates no metadata requests")
        try expect(state.needsCheck(identity: "Empty", now: now.addingTimeInterval(1), interval: 0),
                   "A zero test interval can request the next explicit pass")
        return checks
    }
}
