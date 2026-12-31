import Foundation
import CryptoKit

enum CASCFullTests {
    static func run() throws -> Int {
        var assertions = 0
        func expect(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
            guard try value() else { throw LauncherFailure(message) }
            assertions += 1
        }
        // Native macOS 68974 data.000 headers at all four alignments.
        // Recover only the inputs from the first 20 bytes of each fixture.
        let headers: [(UInt64, String)] = [
            (387_549_668, "000000000000000e7a06884cf66f3b27ba210000000058fc44729060badc"),
            (296_848_065, "0000000000000067b26eb90d772b74c1c6fc610500009a81cba04bb5c590"),
            (387_186_498, "000000000000009534d7060f71ae7a68bb10000000007330a182d7abdff8"),
            (296_841_987, "2dbe2de9b601c54e87d806d0320eab9abe170000000017f01d060b04eec2")
        ]
        for (offset, hex) in headers {
            let expected = stride(from: 0, to: hex.count, by: 2).compactMap {
                UInt8(hex.dropFirst($0).prefix(2), radix: 16)
            }
            try expect(expected.count == 30, "Native span fixture is complete")
            let key = Array(expected.prefix(16).reversed())
            let size = expected[16..<20].reversed().reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            try expect(CASCStorage.spanHeader(key: key, storedLength: size, offset: offset) == expected,
                       "Match the native span at archive offset \(offset)")
        }
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("firestorm-full-casc-\(UUID().uuidString)")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        func fixture(_ text: String, _ name: String) throws -> (String, URL, Data) {
            var data = Data("BLTE".utf8)
            data.append(contentsOf: [0, 0, 0, 0, 78])
            data.append(Data(text.utf8))
            let key = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let url = root.appendingPathComponent(name)
            try data.write(to: url)
            return (key, url, data)
        }
        let a = try fixture("native-mac-only", "a.blte")
        let b = try fixture("shared-world", "b.blte")
        let directory = root.appendingPathComponent("data")
        try CASCStorage.create(in: directory, objects: [.init(key: a.0, file: a.1)])
        try expect(try CASCStorage.nextArchiveNumber(in: directory) == 1, "Full download appends after existing native archives")
        let token = InstallCancellation()
        try CASCStorage.snapshotExisting(in: directory, cancellation: token)
        var container = Data(repeating: 0xaa, count: 64)
        container.append(b.2)
        let source = root.appendingPathComponent("part.cpatch")
        try container.write(to: source)
        let span = CASCSpan(key: b.0, offset: 64, length: UInt64(b.2.count))
        try CASCStorage.writeArchive(in: directory, number: 1, source: source, objects: [span], cancellation: token)
        try expect(CASCStorage.archiveIsComplete(in: directory, number: 1), "Archive receipt validates a completed part")
        let archive = directory.appendingPathComponent("data.001")
        let archiveBytes = try Data(contentsOf: archive)
        try expect(archiveBytes.dropFirst(30) == b.2, "Container slice becomes a local CASC span without its container prefix")
        try expect(archiveBytes.prefix(16) == Data(Insecure.MD5.hash(data: b.2).reversed()), "Local span header contains reversed encoded key")
        var corrupt = archiveBytes
        corrupt[corrupt.count - 1] ^= 0xff
        try corrupt.write(to: archive)
        try expect(!CASCStorage.archiveIsComplete(in: directory, number: 1), "Resume rejects same-size archive corruption")
        try CASCStorage.writeArchive(in: directory, number: 1, source: source, objects: [span], cancellation: token)
        try expect(CASCStorage.archiveIsComplete(in: directory, number: 1), "A corrupt staged part can be rebuilt independently")
        try CASCStorage.writeObjects(in: directory, number: 2, objects: [.init(key: b.0, file: b.1)], cancellation: token)
        let verifiedOne = try CASCStorage.verifiedArchive(in: directory, number: 1, cancellation: token)
        let verifiedTwo = try CASCStorage.verifiedArchive(in: directory, number: 2, cancellation: token)
        try CASCStorage.finalizeArchives(in: directory, numbers: [1, 2], cancellation: token,
                                         verifiedArchives: [1: verifiedOne, 2: verifiedTwo])
        try expect(true, "Unchanged session verification tokens can finalize the archive mappings")

        let originalDate = try files.attributesOfItem(atPath: archive.path)[.modificationDate] as! Date
        try corrupt.write(to: archive)
        try files.setAttributes([.modificationDate: originalDate], ofItemAtPath: archive.path)
        try expect((try? CASCStorage.finalizeArchives(in: directory, numbers: [1, 2], cancellation: token,
            verifiedArchives: [1: verifiedOne, 2: verifiedTwo])) == nil,
            "Same-size corruption with restored mtime invalidates a session token through ctime or inode")
        try archiveBytes.write(to: archive)
        let validAfterRestore = try CASCStorage.verifiedArchive(in: directory, number: 1, cancellation: token)
        let receipt = directory.appendingPathComponent(".firestorm-archive-001.entries")
        let receiptBytes = try Data(contentsOf: receipt)
        var changedReceipt = receiptBytes
        changedReceipt[40] ^= 1
        try changedReceipt.write(to: receipt)
        try expect((try? CASCStorage.finalizeArchives(in: directory, numbers: [1], cancellation: token,
            verifiedArchives: [1: validAfterRestore])) == nil,
            "Receipt changes invalidate the cached checksum and fail full archive verification")
        try receiptBytes.write(to: receipt)
        let beforeReplacement = try CASCStorage.verifiedArchive(in: directory, number: 1, cancellation: token)
        let replaced = root.appendingPathComponent("replacement-archive")
        try archiveBytes.write(to: replaced)
        try files.removeItem(at: archive)
        try files.createSymbolicLink(at: archive, withDestinationURL: replaced)
        try expect((try? CASCStorage.finalizeArchives(in: directory, numbers: [1], cancellation: token,
            verifiedArchives: [1: beforeReplacement])) == nil,
            "A symlink replacement cannot reuse a verified archive token")
        try files.removeItem(at: archive)
        try archiveBytes.write(to: archive)
        let cancelledVerification = InstallCancellation()
        cancelledVerification.cancel()
        try expect((try? CASCStorage.verifiedArchive(in: directory, number: 1,
            cancellation: cancelledVerification)) == nil, "Token verification observes cancellation")
        try expect((try? CASCStorage.finalizeArchives(in: directory, numbers: [1], cancellation: cancelledVerification,
            verifiedArchives: [1: beforeReplacement])) == nil, "Cached finalization observes cancellation")
        var mutatedDuringRead = false
        try expect((try? CASCStorage.verifiedArchive(in: directory, number: 1, cancellation: token) { checked, _ in
            if checked == 0, !mutatedDuringRead {
                mutatedDuringRead = true
                // Identical bytes still change file identity metadata. A
                // verification token must not cover a concurrent rewrite.
                try! archiveBytes.write(to: archive)
            }
        }) == nil, "Concurrent archive replacement cannot produce a verification token")
        try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: archive.path)
        let deniedRewrite = try? CASCStorage.writeArchive(in: directory, number: 1, source: source,
                                                         objects: [span], cancellation: token)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path)
        try expect(deniedRewrite == nil, "An unreadable archive aborts rebuilding instead of treating it as corrupt")
        try expect(try Data(contentsOf: archive) == archiveBytes && Data(contentsOf: receipt) == receiptBytes,
                   "A read permission failure preserves both committed archive and receipt")
        try CASCStorage.finalizeArchives(in: directory, numbers: [1, 2], cancellation: token)
        func offsetFor(_ key: String, in folder: URL? = nil) throws -> UInt64? {
            let prefix = stride(from: 0, to: 18, by: 2).map { position -> UInt8 in
                let start = key.index(key.startIndex, offsetBy: position)
                return UInt8(key[start..<key.index(start, offsetBy: 2)], radix: 16)!
            }
            let folded = prefix.reduce(UInt8(0), ^)
            let bucket = Int((folded ^ (folded >> 4)) & 15)
            let index = try Data(contentsOf: (folder ?? directory).appendingPathComponent(String(format: "%02x00000001.idx", bucket)))
            let length = (0..<4).reduce(0) { $0 | Int(index[32 + $1]) << ($1 * 8) }
            for cursor in stride(from: 40, to: 40 + length, by: 18) where index[cursor..<cursor + 9] == Data(prefix) {
                return index[cursor + 9..<cursor + 14].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            }
            return nil
        }
        try expect(try offsetFor(a.0) == 0, "Merged mappings preserve native macOS-only assets")
        try expect(try offsetFor(b.0) == 2 * 0x40000000, "Later exact keys override prior full-download parts")
        try CASCStorage.finalizeArchives(in: directory, numbers: [1, 2], cancellation: token)
        try expect(try offsetFor(a.0) == 0, "Finalization can resume without losing the original native snapshot")
        let cancelled = InstallCancellation()
        cancelled.cancel()
        try expect((try? CASCStorage.writeObjects(in: directory, number: 3, objects: [.init(key: a.0, file: a.1)], cancellation: cancelled)) == nil,
                   "Cancellation stops archive writes")
        try expect(!files.fileExists(atPath: directory.appendingPathComponent("data.003").path), "Cancelled writes do not publish an archive")
        let invalid = CASCSpan(key: a.0, offset: UInt64.max, length: 9)
        try expect((try? CASCStorage.writeArchive(in: directory, number: 3, source: source, objects: [invalid], cancellation: token)) == nil,
                   "Container slices outside source bounds are rejected")

        // Fixed native KMT update records, independently calculated from the
        // public lookup3 definition: checksum4 + entry18 + zero padding2.
        // Both map native-mac-only to a newer archive; the second must win.
        let kmt = root.appendingPathComponent("kmt-data")
        try CASCStorage.create(in: kmt, objects: [.init(key: a.0, file: a.1)])
        for number in [1, 2] {
            try CASCStorage.writeObjects(in: kmt, number: number, objects: [.init(key: a.0, file: a.1)], cancellation: token)
        }
        try CASCStorage.writeObjects(in: kmt, number: 3, objects: [.init(key: b.0, file: b.1)], cancellation: token)
        let keyBytes = Array(Insecure.MD5.hash(data: a.2).prefix(9))
        let folded = keyBytes.reduce(UInt8(0), ^)
        let bucket = Int((folded ^ (folded >> 4)) & 15)
        let kmtIndex = kmt.appendingPathComponent(String(format: "%02x00000001.idx", bucket))
        var kmtBytes = try Data(contentsOf: kmtIndex)
        func hex(_ text: String) -> Data {
            Data(stride(from: 0, to: text.count, by: 2).map { index in
                let start = text.index(text.startIndex, offsetBy: index)
                return UInt8(text[start..<text.index(start, offsetBy: 2)], radix: 16)!
            })
        }
        let firstUpdate = hex("4543cfe082e14a606cf3215d8a0040000000360000000000")
        let secondUpdate = hex("487c45d682e14a606cf3215d8a0080000000360000000000")
        kmtBytes.replaceSubrange(0x1000..<0x1018, with: firstUpdate)
        kmtBytes.replaceSubrange(0x1018..<0x1030, with: secondUpdate)
        try kmtBytes.write(to: kmtIndex)
        try CASCStorage.snapshotExisting(in: kmt, cancellation: token)
        try expect(files.fileExists(atPath: kmt.appendingPathComponent(".firestorm-existing.entries").path),
                   "Nonzero native KMT updates can be snapshotted")
        try files.removeItem(at: kmt.appendingPathComponent(".firestorm-existing.entries"))
        var corruptKMT = kmtBytes
        corruptKMT[0x1018] ^= 1
        try corruptKMT.write(to: kmtIndex)
        try expect((try? CASCStorage.snapshotExisting(in: kmt, cancellation: token)) == nil,
                   "Partially corrupted nonzero KMT updates are rejected")
        try expect(!files.fileExists(atPath: kmt.appendingPathComponent(".firestorm-existing.entries").path),
                   "A failed KMT import does not publish a partial native snapshot")
        try kmtBytes.write(to: kmtIndex)
        try CASCStorage.finalizeArchives(in: kmt, numbers: [3], cancellation: token)
        try expect(try offsetFor(a.0, in: kmt) == 2 * 0x40000000,
                   "KMT updates use their 24-byte stride and override earlier native mappings")
        return assertions
    }
}
