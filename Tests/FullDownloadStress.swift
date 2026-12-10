// Opt-in smoke test, excluded from test.sh. Needs >3.5 GB free in /tmp.
// From the repository root:
// xcrun swiftc -O -parse-as-library -swift-version 5 -target "$(uname -m)-apple-macos14.0" \
//   -module-cache-path /tmp/firestorm-full-stress-cache \
//   Sources/Localization.swift Sources/InterfaceTranslations.swift Sources/CoreTranslations.swift \
//   Sources/LauncherCore.swift Sources/CASCStorage.swift Sources/CleanInstaller.swift Sources/HTTPDownload.swift \
//   Sources/CPatchArchive.swift Sources/VolumeCapacity.swift Sources/FullDownloadTrace.swift Sources/FullArchiveVerifier.swift Sources/FullClientDownloader.swift \
//   Tests/FullDownloadStress.swift -o /tmp/FirestormFullDownloadStress
// /tmp/FirestormFullDownloadStress
import Foundation
import CryptoKit
import Darwin

@main enum FullDownloadStress {
    static let assetCount = 6_252
    static let contentBytes: UInt64 = 1_046_199_199
    static let maximumMemory: Int64 = 256 * 1024 * 1024

    static func peakRSS() -> Int64 {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Int64(usage.ru_maxrss)
    }

    static func main() throws {
        let files = FileManager.default
        let temporaryRoot = URL(fileURLWithPath: "/tmp", isDirectory: true)
        let available = ((try files.attributesOfFileSystem(forPath: temporaryRoot.path)[.systemFreeSize]) as? NSNumber)?.int64Value ?? 0
        guard available > 3_500_000_000 else {
            throw LauncherFailure("Stress test needs >3.5 GB free; available=\(available).")
        }
        let root = temporaryRoot.appendingPathComponent("firestorm-full-stress-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let cancellation = InstallCancellation()
        let memoryMonitor = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "firestorm-stress-memory"))
        memoryMonitor.schedule(deadline: .now(), repeating: .milliseconds(100))
        memoryMonitor.setEventHandler {
            autoreleasepool {
                if peakRSS() > maximumMemory { cancellation.cancel() }
            }
        }
        memoryMonitor.resume()
        defer { memoryMonitor.cancel() }
        let began = Date()
        func check() throws {
            guard peakRSS() <= maximumMemory else {
                throw LauncherFailure("Stress test exceeded its 256 MiB memory budget: \(peakRSS()).")
            }
            try cancellation.check()
        }
        func report(_ phase: String) throws {
            try check()
            print("phase=\(phase) elapsed_s=\(Date().timeIntervalSince(began)) peak_rss_bytes=\(peakRSS())")
            fflush(stdout)
        }
        // Keep one outer pool for the complete chain, like a long GCD work
        // item. Product code must bound its own Foundation allocations.
        try autoreleasepool {
            let input = root.appendingPathComponent("synthetic.common.100.cpatch")
            let output = root.appendingPathComponent("data", isDirectory: true)
            func littleEndian(_ value: UInt64, width: Int) -> Data {
                Data((0..<width).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
            }
            guard files.createFile(atPath: input.path, contents: nil) else { throw LauncherFailure("Cannot create input fixture.") }
            let writer = try FileHandle(forWritingTo: input)
            defer { try? writer.close() }
            try writer.write(contentsOf: Data(repeating: 0, count: 64))
            var toc = littleEndian(0, width: 4)
            toc.append(littleEndian(UInt64(assetCount), width: 8))
            var offset: UInt64 = 64
            let quotient = contentBytes / UInt64(assetCount)
            let remainder = contentBytes % UInt64(assetCount)
            for index in 0..<assetCount {
                try autoreleasepool {
                    try check()
                    let length = quotient + (UInt64(index) < remainder ? 1 : 0)
                    var encoded = Data("BLTE".utf8)
                    encoded.append(contentsOf: [0, 0, 0, 0, 78]) // Headerless, uncompressed frame.
                    encoded.append(littleEndian(UInt64(index), width: 8))
                    encoded.append(Data(repeating: UInt8(truncatingIfNeeded: index), count: Int(length) - encoded.count))
                    let key = Data(Insecure.MD5.hash(data: encoded))
                    try writer.write(contentsOf: encoded)
                    toc.append(1)
                    toc.append(key)
                    toc.append(littleEndian(offset, width: 8))
                    toc.append(littleEndian(length, width: 8))
                    toc.append(littleEndian(0, width: 4))
                    offset += length
                }
            }
            guard offset == 64 + contentBytes else { throw LauncherFailure("Fixture payload size mismatch.") }
            let tocDigest = Data(Insecure.MD5.hash(data: toc))
            try writer.write(contentsOf: toc)
            var header = Data("CASCPTCH".utf8)
            header.append(littleEndian(1, width: 4))
            header.append(littleEndian(64, width: 4))
            header.append(littleEndian(offset, width: 8))
            header.append(littleEndian(UInt64(toc.count), width: 8))
            header.append(littleEndian(UInt64(assetCount), width: 8))
            header.append(tocDigest)
            header.append(Data(repeating: 0, count: 8))
            try writer.seek(toOffset: 0)
            try writer.write(contentsOf: header)
            try writer.synchronize()
            try writer.close()
            try report("generated_6252_assets")

            let reader = try FileHandle(forReadingFrom: input)
            var md5 = Insecure.MD5()
            while try autoreleasepool(invoking: { () throws -> Bool in
                try check()
                guard let block = try reader.read(upToCount: 4 * 1024 * 1024), !block.isEmpty else { return false }
                md5.update(data: block)
                return true
            }) {}
            try reader.close()
            let fileSize = Int64(offset + UInt64(toc.count))
            let expectedMD5 = md5.finalize().map { String(format: "%02x", $0) }.joined()
            let part = FullDownloadPlan.Part(file: input.lastPathComponent, size: fileSize,
                                             md5: expectedMD5, files: assetCount, content: Int64(contentBytes))
            guard try FullClientDownloader.validPart(input, part: part, cancellation: cancellation) else {
                throw LauncherFailure("Whole-file checksum validation failed.")
            }
            print("input_bytes=\(fileSize) md5=\(expectedMD5) toc_md5=\(tocDigest.map { String(format: "%02x", $0) }.joined())")
            try report("whole_file_md5_matches")
            let entries = try CPatchArchive.read(input)
            guard entries.count == assetCount,
                  entries.reduce(UInt64(0), { $0 + $1.length }) == contentBytes else {
                throw LauncherFailure("Parser returned incorrect fixture content.")
            }
            let spans = entries.map { CASCSpan(key: $0.key, offset: $0.offset, length: $0.length) }
            try report("parsed_6252_assets")

            let paused = InstallCancellation()
            var pausedAtBytes: UInt64 = 0
            do {
                try CASCStorage.writeArchive(in: output, number: 100, source: input, objects: spans,
                                             cancellation: paused) { _, _, bytes in
                    if bytes > 32 * 1024 * 1024 { pausedAtBytes = bytes; paused.cancel() }
                }
                throw LauncherFailure("Cancelled write unexpectedly completed.")
            } catch {
                guard paused.isCancelled else { throw error }
            }
            guard !files.fileExists(atPath: output.appendingPathComponent("data.100").path),
                  !files.fileExists(atPath: output.appendingPathComponent(".firestorm-archive-100.entries").path),
                  !(try files.contentsOfDirectory(atPath: output.path)).contains(where: { $0.hasPrefix(".full-") }) else {
                throw LauncherFailure("Cancelled write left a published or temporary archive.")
            }
            print("cancelled_write_bytes=\(pausedAtBytes) partial_cleanup=true")
            try report("cancelled_write_kept_input")

            try CASCStorage.writeArchive(in: output, number: 100, source: input, objects: spans,
                                         cancellation: cancellation) { object, total, bytes in
                print("archive_objects=\(object)/\(total) bytes=\(bytes) peak_rss_bytes=\(peakRSS())")
            }
            let expectedArchiveBytes = contentBytes + UInt64(assetCount) * 30
            let outputSize = ((try files.attributesOfItem(atPath: output.appendingPathComponent("data.100").path)[.size]) as? NSNumber)?.uint64Value
            guard outputSize == expectedArchiveBytes else { throw LauncherFailure("Archive byte length mismatch.") }
            try report("archive_written")
            guard CASCStorage.archiveIsComplete(in: output, number: 100, cancellation: cancellation),
                  CASCStorage.archiveIsComplete(in: output, number: 100, cancellation: cancellation) else {
                throw LauncherFailure("Persisted receipt did not validate on repeat checks.")
            }
            let cancelCheck = InstallCancellation()
            let verified = CASCStorage.archiveIsComplete(in: output, number: 100, cancellation: cancelCheck) { bytes, _ in
                if bytes > 0 { cancelCheck.cancel() }
            }
            guard !verified, cancelCheck.isCancelled,
                  files.fileExists(atPath: output.appendingPathComponent("data.100").path),
                  files.fileExists(atPath: output.appendingPathComponent(".firestorm-archive-100.entries").path),
                  CASCStorage.archiveIsComplete(in: output, number: 100, cancellation: cancellation) else {
                throw LauncherFailure("Cancelled verification did not preserve a resumable committed archive.")
            }
            try report("receipt_resume_and_cancel_verified")
            try CASCStorage.finalizeArchives(in: output, numbers: [100], cancellation: cancellation)
            guard try files.contentsOfDirectory(atPath: output.path).filter({ $0.hasSuffix(".idx") }).count == 16 else {
                throw LauncherFailure("Finalization did not publish all 16 mapping tables.")
            }
            let receipt = try Data(contentsOf: output.appendingPathComponent(".firestorm-archive-100.entries"))
            let sha256 = receipt[40..<72].map { String(format: "%02x", $0) }.joined()
            print("output_bytes=\(expectedArchiveBytes) archive_sha256=\(sha256) persisted_receipt=true final_mapping_tables=16")
            try report("complete")
        }
        print("cleanup_on_exit=\(root.path)")
    }
}
