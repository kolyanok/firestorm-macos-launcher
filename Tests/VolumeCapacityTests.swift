import Foundation

/// Capacity providers are injected so these tests cover external-volume and
/// unavailable-API behavior without depending on the host's disk layout.
enum VolumeCapacityTests {
    static func run() throws -> Int {
        var checks = 0
        func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
            checks += 1
            if try !condition() { throw LauncherFailure("Volume capacity test failed: " + message) }
        }
        let giB: Int64 = 1024 * 1024 * 1024
        struct ResolutionCase {
            let name: String
            let important: Int64?
            let available: Int64?
            let filesystem: Int64?
            let expected: Int64?
        }
        let cases: [ResolutionCase] = [
            .init(name: "zero important capacity falls back to ordinary available capacity",
                  important: 0, available: 166 * giB, filesystem: nil, expected: 166 * giB),
            .init(name: "zero resource capacities fall back to filesystem free space",
                  important: 0, available: 0, filesystem: 166 * giB, expected: 166 * giB),
            .init(name: "missing resource APIs fall back to filesystem free space",
                  important: nil, available: nil, filesystem: 166 * giB, expected: 166 * giB),
            .init(name: "important-usage capacity can include reclaimable capacity",
                  important: 200 * giB, available: 166 * giB, filesystem: 166 * giB, expected: 200 * giB),
            .init(name: "higher ordinary available capacity remains usable",
                  important: 140 * giB, available: 166 * giB, filesystem: 150 * giB, expected: 166 * giB),
            .init(name: "higher filesystem capacity remains usable",
                  important: 140 * giB, available: 150 * giB, filesystem: 166 * giB, expected: 166 * giB),
            .init(name: "all missing measurements remain unknown",
                  important: nil, available: nil, filesystem: nil, expected: nil),
            .init(name: "all negative measurements remain unknown",
                  important: -1, available: -100, filesystem: Int64.min, expected: nil),
            .init(name: "negative important measurement does not mask valid available bytes",
                  important: -1, available: 166 * giB, filesystem: nil, expected: 166 * giB),
            .init(name: "negative resource measurements do not mask valid filesystem bytes",
                  important: -1, available: -1, filesystem: 166 * giB, expected: 166 * giB),
            .init(name: "negative filesystem measurement does not mask a valid resource value",
                  important: nil, available: 166 * giB, filesystem: -1, expected: 166 * giB),
            .init(name: "known zero means full rather than unknown",
                  important: 0, available: nil, filesystem: nil, expected: 0),
            .init(name: "filesystem zero remains known when the resource APIs are unavailable",
                  important: nil, available: nil, filesystem: 0, expected: 0),
            .init(name: "negative measurements cannot turn a known zero into unknown",
                  important: -1, available: 0, filesystem: -1, expected: 0),
            .init(name: "all zero measurements stay zero",
                  important: 0, available: 0, filesystem: 0, expected: 0),
            .init(name: "small valid capacity is preserved without a default allowance",
                  important: 100, available: nil, filesystem: nil, expected: 100),
            .init(name: "large valid byte count does not overflow during resolution",
                  important: Int64.max, available: 1, filesystem: 0, expected: Int64.max),
        ]
        for item in cases {
            try expect(VolumeCapacity.resolve(important: item.important, available: item.available,
                                             filesystem: item.filesystem) == item.expected, item.name)
        }

        let required: Int64 = 3_000_000_000
        let insufficient = VolumeCapacity.resolve(important: 1_000_000_000, available: 2_000_000_000,
                                                  filesystem: 2_500_000_000)
        try expect(insufficient != nil && insufficient! < required,
                   "fallbacks cannot bypass a genuine lack of starter-installation space")
        let full = VolumeCapacity.resolve(important: 0, available: 0, filesystem: 0)
        try expect(full != nil && full! < required, "a genuinely full volume does not receive an unlimited-space default")
        let unknown = VolumeCapacity.resolve(important: -1, available: nil, filesystem: -1)
        try expect(unknown == nil, "an unknown measurement is distinct from a sufficient measurement")

        let destination = URL(fileURLWithPath: "/Volumes/External SSD/Firestorm Midnight", isDirectory: true)
        var queried: [URL] = []
        let external = VolumeCapacity.availableBytes(at: destination, readResourceValues: { url in
            queried.append(url)
            return (important: 0, available: url == destination ? 166 * giB : 0)
        }, readFilesystemFreeBytes: { url in
            queried.append(url)
            return url == destination ? 165 * giB : 0
        })
        try expect(external == 166 * giB, "capacity comes from the selected external destination")
        try expect(queried.count == 2 && queried.allSatisfy { $0 == destination },
                   "both providers inspect the destination volume rather than home or the system volume")

        struct UnavailableCapacity: Error {}
        queried.removeAll()
        let resourceFailure = VolumeCapacity.availableBytes(at: destination, readResourceValues: { url in
            queried.append(url)
            throw UnavailableCapacity()
        }, readFilesystemFreeBytes: { url in
            queried.append(url)
            return 166 * giB
        })
        try expect(resourceFailure == 166 * giB, "a resource API failure still permits the filesystem fallback")
        try expect(queried == [destination, destination], "a failing resource API does not skip the selected-volume fallback")

        queried.removeAll()
        let filesystemFailure = VolumeCapacity.availableBytes(at: destination, readResourceValues: { url in
            queried.append(url)
            return (important: 0, available: 166 * giB)
        }, readFilesystemFreeBytes: { url in
            queried.append(url)
            throw UnavailableCapacity()
        })
        try expect(filesystemFailure == 166 * giB, "a filesystem query failure preserves usable resource capacity")
        try expect(queried == [destination, destination], "the filesystem provider receives the selected destination even when resource capacity is usable")

        let bothFail = VolumeCapacity.availableBytes(at: destination,
            readResourceValues: { _ in throw UnavailableCapacity() },
            readFilesystemFreeBytes: { _ in throw UnavailableCapacity() })
        try expect(bothFail == nil, "failure of both providers stays unknown")
        let invalidProviders = VolumeCapacity.availableBytes(at: destination,
            readResourceValues: { _ in (important: -1, available: -2) },
            readFilesystemFreeBytes: { _ in -3 })
        try expect(invalidProviders == nil, "negative results from both providers stay unknown")
        let insufficientProviders = VolumeCapacity.availableBytes(at: destination,
            readResourceValues: { _ in (important: 0, available: 1_000_000_000) },
            readFilesystemFreeBytes: { _ in 2_500_000_000 })
        try expect(insufficientProviders != nil && insufficientProviders! < required,
                   "injected provider fallbacks retain genuine insufficient-space results")
        return checks
    }
}
