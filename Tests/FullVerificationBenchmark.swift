// Optional local synthetic benchmark. Never reads the user's installed client.
// Run Tests/verification-benchmark.sh; temporary data stays below 350 MiB.
import Foundation
import CryptoKit
import Darwin

@main enum FullVerificationBenchmark {
    private static let archiveCount = 8
    private static let objectBytes = 32 * 1024 * 1024
    private static let maximumRSS: Int64 = 256 * 1024 * 1024

    private static func peakRSS() -> Int64 {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Int64(usage.ru_maxrss)
    }

    static func main() throws {
        let files = FileManager.default
        let temporary = URL(fileURLWithPath: "/tmp", isDirectory: true)
        let free = (try files.attributesOfFileSystem(forPath: temporary.path)[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        guard free > 700 * 1024 * 1024 else { throw LauncherFailure("Verification benchmark needs 700 MiB free.") }
        let root = temporary.appendingPathComponent("firestorm-verification-benchmark-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let directory = root.appendingPathComponent("data", isDirectory: true)
        let source = root.appendingPathComponent("source.blte")
        let cancellation = InstallCancellation()
        let numbers = Array(1...archiveCount)
        print("scope=synthetic_local_cached_reads archive_count=\(archiveCount) object_bytes=\(objectBytes) external_ssd_tested=false")
        fflush(stdout)
        for number in numbers {
            try autoreleasepool {
                var object = Data("BLTE".utf8)
                object.append(contentsOf: [0, 0, 0, 0, 78])
                object.append(contentsOf: (0..<8).map { UInt8(truncatingIfNeeded: UInt64(number) >> ($0 * 8)) })
                object.append(Data(repeating: UInt8(truncatingIfNeeded: number * 31), count: objectBytes - object.count))
                let key = Insecure.MD5.hash(data: object).map { String(format: "%02x", $0) }.joined()
                try object.write(to: source, options: .atomic)
                try CASCStorage.writeObjects(in: directory, number: number,
                                             objects: [.init(key: key, file: source)], cancellation: cancellation)
            }
        }
        try files.removeItem(at: source)
        let jobs = try numbers.map { number -> FullArchiveVerifier.Job in
            let file = directory.appendingPathComponent(String(format: "data.%03d", number))
            guard let size = try files.attributesOfItem(atPath: file.path)[.size] as? NSNumber else {
                throw LauncherFailure("Missing benchmark archive")
            }
            return .init(number: number, bytes: size.int64Value)
        }
        let total = jobs.reduce(Int64(0)) { $0 + $1.bytes }
        var tokens = [Int: CASCStorage.VerifiedArchive]()
        // Reverse the second pass to expose ordering/cache effects. These small
        // synthetic results must not be presented as an external-SSD guarantee.
        for (sample, workers) in [1, 2, 4, 4, 2, 1].enumerated() {
            let start = Date()
            let results = try FullArchiveVerifier.run(jobs: jobs, workers: workers, cancellation: cancellation,
                verify: { job, update in
                    try CASCStorage.verifiedArchive(in: directory, number: job.number,
                                                   cancellation: cancellation, progress: update)
                }, progress: { item in
                    guard item.checkedBytes <= total else { cancellation.cancel(); return }
                })
            tokens.removeAll(keepingCapacity: true)
            for number in numbers {
                guard let result = results[number] else { throw LauncherFailure("A benchmark worker lost its result.") }
                tokens[number] = try result.get()
            }
            let elapsed = Date().timeIntervalSince(start)
            guard peakRSS() <= maximumRSS else { throw LauncherFailure("Verification benchmark exceeded 256 MiB RSS.") }
            print(String(format: "sample=%d workers=%d elapsed_s=%.6f throughput_mib_s=%.2f peak_rss_bytes=%lld archives_valid=%d",
                         sample + 1, workers, elapsed, Double(total) / elapsed / 1_048_576, peakRSS(), tokens.count))
            fflush(stdout)
        }
        func indexSnapshot() throws -> [String: Data] {
            var values = [String: Data]()
            for file in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where file.pathExtension == "idx" {
                values[file.lastPathComponent] = try Data(contentsOf: file)
            }
            guard values.count == 16 else { throw LauncherFailure("Benchmark did not produce all 16 mapping tables.") }
            return values
        }
        let reuseStart = Date()
        try CASCStorage.finalizeArchives(in: directory, numbers: numbers, cancellation: cancellation, verifiedArchives: tokens)
        let reuseSeconds = Date().timeIntervalSince(reuseStart)
        let reusedIndices = try indexSnapshot()
        let fullStart = Date()
        try CASCStorage.finalizeArchives(in: directory, numbers: numbers, cancellation: cancellation)
        let fullSeconds = Date().timeIntervalSince(fullStart)
        guard try indexSnapshot() == reusedIndices else {
            throw LauncherFailure("Token reuse produced different mapping tables than full verification.")
        }
        guard peakRSS() <= maximumRSS else { throw LauncherFailure("Finalization exceeded 256 MiB RSS.") }
        print(String(format: "finalize_cached_tokens_s=%.6f finalize_full_rehash_s=%.6f identical_indices=true peak_rss_bytes=%lld",
                     reuseSeconds, fullSeconds, peakRSS()))
        print("cleanup_on_exit=true scope=synthetic_local_cached_reads external_ssd_tested=false")
    }
}
