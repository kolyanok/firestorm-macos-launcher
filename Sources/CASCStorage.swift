import Foundation
import CryptoKit
import Darwin

struct CASCObject {
    let key: String
    let file: URL
}

/// An encoded BLTE object inside a verified full-download container.
struct CASCSpan {
    let key: String
    let offset: UInt64
    let length: UInt64
}

/// Builds local CASC storage from downloaded, encoded BLTE objects.
/// The starter store and resumable full-download archives share the native
/// span headers and mapping table implementation.
///
/// Format references: CascLib CascStructs.h, CascIndexFiles.cpp and
/// CascReadFile.cpp. The lookup3 implementation follows Bob Jenkins' public
/// domain lookup3.c (May 2006). See the notice at the end of this file.
enum CASCStorage {
    private static let segmentSize: UInt64 = 0x40000000
    // Native 12.0.7 mapping-table header value, observed in all reference
    // indices. It is not the per-archive (data.###) rollover size above.
    private static let maximumStorageOffset: UInt64 = 0x000000ffc0000000
    private static let spanHeaderSize: UInt64 = 30
    private static let indexFormatMarker = ".firestorm-index-format"
    private static let indexFormatVersion = Data("native-kmt-v2\n".utf8)

    private struct Source {
        let key: [UInt8]
        let file: URL
        let length: UInt64
    }

    fileprivate struct Entry {
        let key: [UInt8]
        let offset: UInt64
        let length: UInt32

        var bucket: Int {
            let folded = key.prefix(9).reduce(UInt8(0), ^)
            return Int((folded ^ (folded >> 4)) & 0x0f)
        }

        var encoded: [UInt8] {
            var result = Array(key.prefix(9))
            result += (0..<5).reversed().map { UInt8(truncatingIfNeeded: offset >> ($0 * 8)) }
            result += CASCStorage.littleEndian(length)
            return result
        }
    }

    private struct FullSource {
        let key: [UInt8]
        let file: URL
        let offset: UInt64
        let length: UInt64
    }

    private static let receiptMagic = Data("FSCASC01".utf8)

    /// An in-memory proof of a complete checksum pass. Never persisted: a new
    /// download session must read and hash every resumed archive again.
    struct VerifiedArchive {
        fileprivate let directory: URL
        fileprivate let number: Int
        fileprivate let archive: FileFingerprint
        fileprivate let receipt: FileFingerprint

        fileprivate init(directory: URL, number: Int, archive: FileFingerprint,
                         receipt: FileFingerprint) {
            self.directory = directory; self.number = number
            self.archive = archive; self.receipt = receipt
        }
    }

    fileprivate struct FileFingerprint: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ file: URL) throws {
            var value = stat()
            guard lstat(file.path, &value) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            guard value.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
                throw LauncherFailure(L("A full-download archive receipt is not a regular file."))
            }
            device = value.st_dev; inode = value.st_ino; size = value.st_size
            modifiedSeconds = value.st_mtimespec.tv_sec
            modifiedNanoseconds = value.st_mtimespec.tv_nsec
            changedSeconds = value.st_ctimespec.tv_sec
            changedNanoseconds = value.st_ctimespec.tv_nsec
        }
    }

    /// Each verified patch part becomes one independent local archive. Its
    /// receipt is published last and is the resumable transaction boundary.
    /// This API is for an isolated staging directory, never a live Data store.
    static func writeArchive(in directory: URL, number: Int, source: URL,
                             objects: [CASCSpan], cancellation: InstallCancellation,
                             progress: ((Int, Int, UInt64) -> Void)? = nil) throws {
        let sources = try objects.map {
            FullSource(key: try decodeKey($0.key), file: source, offset: $0.offset, length: $0.length)
        }
        try writeFullArchive(in: directory, number: number, sources: sources, cancellation: cancellation, progress: progress)
    }

    static func writeObjects(in directory: URL, number: Int, objects: [CASCObject],
                             cancellation: InstallCancellation) throws {
        let sources = try objects.map { object -> FullSource in
            try autoreleasepool {
                let attributes = try FileManager.default.attributesOfItem(atPath: object.file.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular,
                      let length = attributes[.size] as? NSNumber else {
                    throw LauncherFailure(L("A downloaded CASC object is not a regular file."))
                }
                return FullSource(key: try decodeKey(object.key), file: object.file, offset: 0, length: length.uint64Value)
            }
        }
        try writeFullArchive(in: directory, number: number, sources: sources, cancellation: cancellation, progress: nil)
    }

    static func archiveIsComplete(in directory: URL, number: Int,
                                  cancellation: InstallCancellation? = nil,
                                  progress: ((UInt64, UInt64) -> Void)? = nil) -> Bool {
        // Foundation's file reads return autoreleased buffers on macOS. The
        // caller can run hundreds of these checks in a single background job.
        autoreleasepool {
            (try? verifiedArchive(in: directory, number: number, cancellation: cancellation, progress: progress)) != nil
        }
    }

    static func verifiedArchive(in directory: URL, number: Int,
                                cancellation: InstallCancellation? = nil,
                                progress: ((UInt64, UInt64) -> Void)? = nil) throws -> VerifiedArchive {
        try readVerifiedReceipt(in: directory, number: number, cancellation: cancellation, progress: progress).0
    }

    private static func readVerifiedReceipt(in directory: URL, number: Int,
                                            cancellation: InstallCancellation? = nil,
                                            progress: ((UInt64, UInt64) -> Void)? = nil) throws -> (VerifiedArchive, [Entry]) {
        try autoreleasepool {
            try cancellation?.check()
            guard (0..<1024).contains(number) else { throw LauncherFailure(L("Invalid full-download CASC archive.")) }
            let directory = directory.standardizedFileURL
            let archiveURL = directory.appendingPathComponent(String(format: "data.%03d", number))
            let receiptURL = directory.appendingPathComponent(String(format: ".firestorm-archive-%03d.entries", number))
            let archiveBefore = try FileFingerprint(archiveURL)
            let receiptBefore = try FileFingerprint(receiptURL)
            let entries = try readReceipt(in: directory, number: number, cancellation: cancellation, progress: progress)
            try cancellation?.check()
            guard try FileFingerprint(archiveURL) == archiveBefore,
                  try FileFingerprint(receiptURL) == receiptBefore else {
                throw LauncherFailure(L("A completed full-download CASC archive changed during verification."))
            }
            return (VerifiedArchive(directory: directory, number: number,
                                    archive: archiveBefore, receipt: receiptBefore), entries)
        }
    }

    private static func tokenIsCurrent(_ token: VerifiedArchive, in directory: URL, number: Int) -> Bool {
        guard token.directory == directory.standardizedFileURL, token.number == number else { return false }
        let archiveURL = directory.appendingPathComponent(String(format: "data.%03d", number))
        let receiptURL = directory.appendingPathComponent(String(format: ".firestorm-archive-%03d.entries", number))
        return (try? FileFingerprint(archiveURL)) == token.archive &&
               (try? FileFingerprint(receiptURL)) == token.receipt
    }

    static func nextArchiveNumber(in directory: URL) throws -> Int {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let numbers = names.compactMap { name -> Int? in
            guard name.hasPrefix("data."), (8...9).contains(name.count),
                  name.dropFirst(5).allSatisfy({ $0.isNumber }), let value = Int(name.dropFirst(5)) else { return nil }
            return value
        }
        let next = (numbers.max() ?? -1) + 1
        guard next < 1024 else { throw LauncherFailure(L("The local CASC store has no space for another archive.")) }
        return next
    }

    /// Snapshot all native mappings before replacing their files. The copy of
    /// Data used for a full download includes macOS-only streamed assets that
    /// are absent from Firestorm's Windows full-client manifest.
    static func snapshotExisting(in directory: URL, cancellation: InstallCancellation) throws {
        let files = FileManager.default
        let snapshot = directory.appendingPathComponent(".firestorm-existing.entries")
        if files.fileExists(atPath: snapshot.path) {
            _ = try readExistingSnapshot(in: directory)
            return
        }
        let names = try files.contentsOfDirectory(atPath: directory.path)
        var latest = [Int: (UInt32, String)]()
        for name in names where name.count == 14 && name.hasSuffix(".idx") {
            let stem = String(name.dropLast(4))
            guard let bucket = Int(stem.prefix(2), radix: 16), bucket < 16,
                  let generation = UInt32(stem.dropFirst(2), radix: 16) else { continue }
            if latest[bucket] == nil || generation > latest[bucket]!.0 { latest[bucket] = (generation, name) }
        }
        guard latest.isEmpty || latest.count == 16 else {
            throw LauncherFailure(L("The existing CASC store is missing a native mapping table."))
        }
        var mappings = [Data: Entry]()
        var archiveSizes = [UInt64: UInt64]()
        func archiveSize(_ number: UInt64) throws -> UInt64 {
            if let size = archiveSizes[number] { return size }
            let archive = directory.appendingPathComponent(String(format: "data.%03d", number))
            let attributes = try files.attributesOfItem(atPath: archive.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? NSNumber else {
                throw LauncherFailure(L("A native CASC archive is not a regular file."))
            }
            archiveSizes[number] = size.uint64Value
            return size.uint64Value
        }
        for bucket in latest.keys.sorted() {
            try cancellation.check()
            let source = directory.appendingPathComponent(latest[bucket]!.1)
            guard try files.attributesOfItem(atPath: source.path)[.type] as? FileAttributeType == .typeRegular else {
                throw LauncherFailure(L("A native CASC index is not a regular file."))
            }
            let bytes = try Data(contentsOf: source)
            func u32(_ offset: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(bytes[offset + $1]) << ($1 * 8) } }
            guard bytes.count >= 40, u32(0) == 16,
                  Array(bytes[8..<16]) == [7, 0, UInt8(bucket), 0, 4, 5, 9, 30],
                  lookup3(Array(bytes[8..<24])).high == u32(4) else {
                throw LauncherFailure(L("The native CASC index format is not supported for full download."))
            }
            let bodyLength = Int(u32(32))
            guard bodyLength % 18 == 0, bodyLength <= bytes.count - 40 else {
                throw LauncherFailure(L("A native CASC index has invalid entry bounds."))
            }
            var high: UInt32 = 0, low: UInt32 = 0
            func insert(_ cursor: Int) throws {
                let key = Array(bytes[cursor..<cursor + 9])
                let offset = bytes[cursor + 9..<cursor + 14].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                let length = u32(cursor + 14)
                if length == 0 { mappings.removeValue(forKey: Data(key)); return }
                // Native mapping files also record header-only/free spans.
                // They have no BLTE payload and their key bytes are not EKeys.
                if UInt64(length) <= spanHeaderSize { return }
                let archiveNumber = offset / segmentSize, localOffset = offset % segmentSize
                guard archiveNumber < 1024, UInt64(length) >= spanHeaderSize else {
                    throw LauncherFailure(L("A native CASC index contains invalid archive bounds."))
                }
                let size = try archiveSize(archiveNumber)
                guard localOffset <= size, UInt64(length) <= size - localOffset else {
                    throw LauncherFailure(L("A native CASC index points outside its archive."))
                }
                let entry = Entry(key: key, offset: offset, length: length)
                guard entry.bucket == bucket else { throw LauncherFailure(L("A native CASC index contains an incorrect bucket.")) }
                mappings[Data(key)] = entry
            }
            for cursor in stride(from: 40, to: 40 + bodyLength, by: 18) {
                if cursor % (18 * 4096) < 18 { try cancellation.check() }
                let hash = lookup3(Array(bytes[cursor..<cursor + 18]), primary: high, secondary: low)
                high = hash.high; low = hash.low
                try insert(cursor)
            }
            guard high == u32(36) else { throw LauncherFailure(L("A native CASC index failed its checksum.")) }
            // Modern clients can append individually guarded updates in 512B
            // pages following the page-aligned sorted base.
            let updateStart = (40 + bodyLength + 0xfff) & ~0xfff
            if updateStart < bytes.count {
                for page in stride(from: updateStart, to: bytes.count, by: 0x200) {
                    try cancellation.check()
                    let pageEnd = min(page + 0x200, bytes.count)
                    var cursor = page
                    while cursor + 24 <= pageEnd {
                        let storedHash = u32(cursor)
                        if storedHash == 0 { break }
                        guard (lookup3(Array(bytes[cursor + 4..<cursor + 23])).high | 0x80000000) == storedHash else {
                            throw LauncherFailure(L("A native CASC index update failed its checksum."))
                        }
                        try insert(cursor + 4)
                        cursor += 24
                    }
                }
            }
        }
        var records = Data()
        records.reserveCapacity(mappings.count * 21)
        for entry in mappings.values {
            records.append(contentsOf: entry.key)
            records.append(contentsOf: (0..<8).map { UInt8(truncatingIfNeeded: entry.offset >> ($0 * 8)) })
            records.append(contentsOf: littleEndian(entry.length))
        }
        var bytes = Data("FSEXIST1".utf8)
        let count = UInt64(mappings.count)
        bytes.append(contentsOf: (0..<8).map { UInt8(truncatingIfNeeded: count >> ($0 * 8)) })
        bytes.append(contentsOf: SHA256.hash(data: records))
        bytes.append(records)
        try bytes.write(to: snapshot, options: .atomic)
    }

    private static func readExistingSnapshot(in directory: URL) throws -> [Data: Entry] {
        let bytes = try Data(contentsOf: directory.appendingPathComponent(".firestorm-existing.entries"))
        guard bytes.count >= 48, bytes.prefix(8) == Data("FSEXIST1".utf8) else {
            throw LauncherFailure(L("Invalid native CASC mapping snapshot."))
        }
        func u64(_ offset: Int) -> UInt64 { (0..<8).reduce(0) { $0 | UInt64(bytes[offset + $1]) << ($1 * 8) } }
        let count = u64(8)
        guard count <= 10_000_000, bytes.count == 48 + Int(count) * 21,
              Data(SHA256.hash(data: bytes.dropFirst(48))) == bytes[16..<48] else {
            throw LauncherFailure(L("The native CASC mapping snapshot failed its checksum."))
        }
        var mappings = [Data: Entry]()
        mappings.reserveCapacity(Int(count))
        for cursor in stride(from: 48, to: bytes.count, by: 21) {
            let key = Array(bytes[cursor..<cursor + 9])
            let offset = u64(cursor + 9)
            let length = (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[cursor + 17 + $1]) << ($1 * 8) }
            mappings[Data(key)] = Entry(key: key, offset: offset, length: length)
        }
        return mappings
    }

    private static func writeFullArchive(in directory: URL, number: Int, sources: [FullSource],
                                         cancellation: InstallCancellation,
                                         progress: ((Int, Int, UInt64) -> Void)?) throws {
        let files = FileManager.default
        guard directory.isFileURL, (0..<1024).contains(number), sources.count <= 2_000_000 else {
            throw LauncherFailure(L("Invalid full-download CASC archive."))
        }
        try cancellation.check()
        try LauncherCore.ensureMutablePath(directory, root: directory.deletingLastPathComponent())
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard directory.resolvingSymlinksInPath().standardizedFileURL == directory.standardizedFileURL else {
            throw LauncherFailure(L("Choose an installation folder without symbolic links."))
        }
        let archiveURL = directory.appendingPathComponent(String(format: "data.%03d", number))
        let receiptURL = directory.appendingPathComponent(String(format: ".firestorm-archive-%03d.entries", number))
        try LauncherCore.ensureMutablePath(archiveURL, root: directory)
        try LauncherCore.ensureMutablePath(receiptURL, root: directory)
        do {
            _ = try verifiedArchive(in: directory, number: number, cancellation: cancellation)
            return
        } catch is LauncherFailure {
            // An invalid or unfinished transaction may be rebuilt below.
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            // A missing archive or receipt is an unfinished transaction.
        } catch {
            // Device/permission failures are not evidence of bad content.
            // Preserve the existing transaction instead of deleting it.
            throw error
        }
        // A cancelled checksum check is not evidence of a damaged archive.
        // Preserve the committed archive and receipt until resume can verify.
        try cancellation.check()
        // An unfinished prior attempt belongs only to this isolated stage.
        for file in [archiveURL, receiptURL] where files.fileExists(atPath: file.path) {
            try files.removeItem(at: file)
        }
        var total: UInt64 = 0
        var keys = Set<Data>()
        for source in sources {
            try autoreleasepool {
                try cancellation.check()
                guard source.file.isFileURL, source.length >= 9,
                      source.length <= UInt64(UInt32.max) - spanHeaderSize,
                      total <= segmentSize - spanHeaderSize,
                      source.length <= segmentSize - spanHeaderSize - total,
                      keys.insert(Data(source.key)).inserted else {
                    throw LauncherFailure(L("The downloaded part does not fit a CASC archive or contains duplicate keys."))
                }
                let attributes = try files.attributesOfItem(atPath: source.file.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular,
                      let size = attributes[.size] as? NSNumber,
                      source.offset <= size.uint64Value,
                      source.length <= size.uint64Value - source.offset else {
                    throw LauncherFailure(L("A downloaded CASC object is incomplete."))
                }
                total += source.length + spanHeaderSize
            }
        }
        let temp = directory.appendingPathComponent(".full-archive-\(UUID().uuidString)")
        let tempReceipt = directory.appendingPathComponent(".full-receipt-\(UUID().uuidString)")
        defer { try? files.removeItem(at: temp); try? files.removeItem(at: tempReceipt) }
        guard files.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw LauncherFailure(L("Could not create the full-download CASC archive."))
        }
        let output = try FileHandle(forWritingTo: temp)
        defer { try? output.close() }
        var archiveHasher = SHA256()
        var records = Data()
        records.reserveCapacity(sources.count * 28)
        var localOffset: UInt64 = 0
        var lastProgress = Date.distantPast
        progress?(0, sources.count, 0)
        for (index, source) in sources.enumerated() {
            try autoreleasepool {
                try cancellation.check()
                let globalOffset = UInt64(number) * segmentSize + localOffset
                let storedLength = UInt32(source.length + spanHeaderSize)
                let span = Data(spanHeader(key: source.key, storedLength: storedLength, offset: globalOffset))
                try output.write(contentsOf: span)
                archiveHasher.update(data: span)
                let input = try FileHandle(forReadingFrom: source.file)
                do {
                    try input.seek(toOffset: source.offset)
                    guard let prefix = try input.read(upToCount: 8), prefix.count == 8,
                          prefix.prefix(4) == Data("BLTE".utf8) else {
                        throw LauncherFailure(L("A full-download CASC object does not contain a BLTE header."))
                    }
                    let headerLength = prefix[4..<8].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                    guard headerLength == 0 || (headerLength >= 12 && headerLength <= source.length) else {
                        throw LauncherFailure(L("A full-download CASC object has an invalid BLTE header."))
                    }
                    let hashLength = headerLength == 0 ? source.length : headerLength
                    var hasher = Insecure.MD5()
                    hasher.update(data: prefix)
                    try output.write(contentsOf: prefix)
                    archiveHasher.update(data: prefix)
                    var copied: UInt64 = 8
                    while copied < source.length {
                        try autoreleasepool {
                            try cancellation.check()
                            let requested = Int(min(source.length - copied, 4 * 1024 * 1024))
                            guard let block = try input.read(upToCount: requested), block.count == requested else {
                                throw LauncherFailure(L("A downloaded CASC object changed while storage was being created."))
                            }
                            if copied < hashLength { hasher.update(data: block.prefix(Int(min(UInt64(block.count), hashLength - copied)))) }
                            try output.write(contentsOf: block)
                            archiveHasher.update(data: block)
                            copied += UInt64(block.count)
                            if Date().timeIntervalSince(lastProgress) >= 1 {
                                progress?(index, sources.count, localOffset + spanHeaderSize + copied)
                                lastProgress = Date()
                            }
                        }
                    }
                    guard Data(hasher.finalize()) == Data(source.key) else {
                        throw LauncherFailure(L("The encoded key of a full-download CASC object does not match its BLTE header."))
                    }
                    try input.close()
                } catch {
                    try? input.close()
                    throw error
                }
                records.append(contentsOf: source.key)
                records.append(contentsOf: (0..<8).map { UInt8(truncatingIfNeeded: globalOffset >> ($0 * 8)) })
                records.append(contentsOf: littleEndian(storedLength))
                localOffset += UInt64(storedLength)
                if index == sources.count - 1 || Date().timeIntervalSince(lastProgress) >= 1 {
                    progress?(index + 1, sources.count, localOffset)
                    lastProgress = Date()
                }
            }
        }
        try cancellation.check()
        try output.synchronize()
        try output.close()
        var receipt = receiptMagic
        for value in [UInt64(sources.count), localOffset] {
            receipt.append(contentsOf: (0..<8).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
        }
        receipt.append(contentsOf: Insecure.MD5.hash(data: records))
        receipt.append(contentsOf: archiveHasher.finalize())
        receipt.append(records)
        try receipt.write(to: tempReceipt, options: .atomic)
        try files.moveItem(at: temp, to: archiveURL)
        // Until this move succeeds, archiveIsComplete stays false.
        try files.moveItem(at: tempReceipt, to: receiptURL)
    }

    private static func readReceipt(in directory: URL, number: Int,
                                    cancellation: InstallCancellation? = nil,
                                    progress: ((UInt64, UInt64) -> Void)? = nil,
                                    verifyArchiveChecksum: Bool = true) throws -> [Entry] {
        guard (0..<1024).contains(number) else { throw LauncherFailure(L("Invalid full-download CASC archive.")) }
        let files = FileManager.default
        let receiptURL = directory.appendingPathComponent(String(format: ".firestorm-archive-%03d.entries", number))
        let archiveURL = directory.appendingPathComponent(String(format: "data.%03d", number))
        for file in [receiptURL, archiveURL] {
            guard try files.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType == .typeRegular else {
                throw LauncherFailure(L("A full-download archive receipt is not a regular file."))
            }
        }
        let bytes = try Data(contentsOf: receiptURL)
        guard bytes.count >= 72, bytes.prefix(8) == receiptMagic else {
            throw LauncherFailure(L("Invalid full-download archive receipt."))
        }
        func u64(_ offset: Int) -> UInt64 { (0..<8).reduce(0) { $0 | UInt64(bytes[offset + $1]) << ($1 * 8) } }
        let count = u64(8), size = u64(16)
        guard count <= 2_000_000, bytes.count == 72 + Int(count) * 28,
              size <= segmentSize,
              let actualSize = try files.attributesOfItem(atPath: archiveURL.path)[.size] as? NSNumber,
              actualSize.uint64Value == size,
              Data(Insecure.MD5.hash(data: bytes.dropFirst(72))) == bytes[24..<40] else {
            throw LauncherFailure(L("Incomplete full-download CASC archive receipt."))
        }
        if verifyArchiveChecksum {
            let handle = try FileHandle(forReadingFrom: archiveURL)
            defer { try? handle.close() }
            var hasher = SHA256()
            var checked: UInt64 = 0
            var lastProgress = Date.distantPast
            progress?(0, size)
            while true {
                let read = try autoreleasepool { () throws -> Int in
                    try cancellation?.check()
                    guard let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty else { return 0 }
                    hasher.update(data: chunk)
                    return chunk.count
                }
                if read == 0 { break }
                checked += UInt64(read)
                if checked == size || Date().timeIntervalSince(lastProgress) >= 1 {
                    progress?(checked, size)
                    lastProgress = Date()
                }
            }
            guard checked == size, Data(hasher.finalize()) == bytes[40..<72] else {
                throw LauncherFailure(L("A completed full-download CASC archive failed its checksum."))
            }
        }
        var entries = [Entry]()
        entries.reserveCapacity(Int(count))
        var previousEnd: UInt64 = 0
        let archiveBase = UInt64(number) * segmentSize
        for cursor in stride(from: 72, to: bytes.count, by: 28) {
            if (cursor - 72) % (28 * 4096) == 0 { try cancellation?.check() }
            let offset = u64(cursor + 16)
            let length = (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[cursor + 24 + $1]) << ($1 * 8) }
            guard offset >= archiveBase, offset - archiveBase == previousEnd,
                  UInt64(length) > spanHeaderSize, UInt64(length) <= size - previousEnd else {
                throw LauncherFailure(L("A full-download archive receipt contains invalid object bounds."))
            }
            entries.append(Entry(key: Array(bytes[cursor..<cursor + 16]), offset: offset, length: length))
            previousEnd += UInt64(length)
        }
        guard previousEnd == size else { throw LauncherFailure(L("A full-download archive receipt is truncated.")) }
        return entries
    }

    /// All archive transactions must have completed before mapping tables are
    /// published. An exact repeated EKey uses the later part (the patch).
    static func finalizeArchives(in directory: URL, numbers: [Int], cancellation: InstallCancellation,
                                 verifiedArchives: [Int: VerifiedArchive] = [:],
                                 progress: ((Int, Int) -> Void)? = nil) throws {
        guard Set(numbers).count == numbers.count, !numbers.isEmpty else {
            throw LauncherFailure(L("Invalid full-download CASC archive list."))
        }
        try snapshotExisting(in: directory, cancellation: cancellation)
        var entriesByPrefix = try readExistingSnapshot(in: directory)
        for (archiveIndex, number) in numbers.enumerated() {
            try autoreleasepool {
                try cancellation.check()
                progress?(archiveIndex, numbers.count + 16)
                let entries: [Entry]
                if let token = verifiedArchives[number], tokenIsCurrent(token, in: directory, number: number) {
                    let cached = try readReceipt(in: directory, number: number, cancellation: cancellation,
                                                 verifyArchiveChecksum: false)
                    // Receipt parsing is cheap, but both identities must still
                    // match afterwards before reusing the payload checksum.
                    if tokenIsCurrent(token, in: directory, number: number) {
                        entries = cached
                    } else {
                        entries = try readVerifiedReceipt(in: directory, number: number, cancellation: cancellation).1
                    }
                } else {
                    entries = try readVerifiedReceipt(in: directory, number: number, cancellation: cancellation).1
                }
                for (index, entry) in entries.enumerated() {
                    if index % 4096 == 0 { try cancellation.check() }
                    let prefix = Data(entry.key.prefix(9))
                    if let previous = entriesByPrefix[prefix], previous.key.count == 16, previous.key != entry.key {
                        throw LauncherFailure(L("The full download contains colliding CASC object keys."))
                    }
                    entriesByPrefix[prefix] = entry
                }
            }
        }
        var buckets = [[Entry]](repeating: [], count: 16)
        for entry in entriesByPrefix.values { buckets[entry.bucket].append(entry) }
        entriesByPrefix.removeAll(keepingCapacity: false)
        for bucket in 0..<16 {
            try autoreleasepool {
                try cancellation.check()
                progress?(numbers.count + bucket, numbers.count + 16)
                buckets[bucket].sort { $0.key.prefix(9).lexicographicallyPrecedes($1.key.prefix(9)) }
                let name = String(format: "%02x00000001.idx", bucket)
                try Data(indexFile(bucket: UInt8(bucket), entries: buckets[bucket])).write(to: directory.appendingPathComponent(name), options: .atomic)
            }
        }
        progress?(numbers.count + 16, numbers.count + 16)
        try indexFormatVersion.write(to: directory.appendingPathComponent(indexFormatMarker), options: .atomic)
        // Old higher-version mappings must not shadow the newly merged tables.
        let expectedNames = Set((0..<16).map { String(format: "%02x00000001.idx", $0) })
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where file.pathExtension == "idx" && !expectedNames.contains(file.lastPathComponent) {
            try FileManager.default.removeItem(at: file)
        }
        // Runtime state encodes the old table versions and must be recreated.
        for name in ["shmem", "RepairMarker.psv"] {
            let file = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        }
    }

    static func create(in directory: URL, objects: [CASCObject]) throws {
        let files = FileManager.default
        guard directory.isFileURL, !objects.isEmpty else {
            throw LauncherFailure(L("CASC storage requires a local folder and at least one downloaded object."))
        }
        let destination = directory.standardizedFileURL
        let parent = destination.deletingLastPathComponent()
        var wasEmptyDirectory = false
        if let attrs = try? files.attributesOfItem(atPath: destination.path) {
            guard attrs[.type] as? FileAttributeType == .typeDirectory,
                  try files.contentsOfDirectory(atPath: destination.path).isEmpty else {
                throw LauncherFailure(L("CASC storage can only be created in a new or empty data folder."))
            }
            wasEmptyDirectory = true
        }

        var keys = Set<String>()
        var prefixes = Set<Data>()
        var sources: [Source] = []
        var totalLength: UInt64 = 0
        for object in objects {
            let key = try decodeKey(object.key)
            let normalizedKey = object.key.lowercased()
            guard keys.insert(normalizedKey).inserted, prefixes.insert(Data(key.prefix(9))).inserted else {
                throw LauncherFailure(L("Duplicate or colliding CASC object keys were supplied."))
            }
            guard object.file.isFileURL else { throw LauncherFailure(L("A downloaded CASC object is not a local file.")) }
            let attrs = try files.attributesOfItem(atPath: object.file.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                  let size = attrs[.size] as? NSNumber else {
                throw LauncherFailure(L("A downloaded CASC object is not a regular file."))
            }
            let length = size.uint64Value
            guard length >= 9, length <= UInt64(UInt32.max) - spanHeaderSize,
                  totalLength + length + spanHeaderSize < segmentSize else {
                throw LauncherFailure(L("The starter objects exceed the supported single CASC archive size."))
            }
            try validateBLTE(object.file, key: key, length: length)
            sources.append(Source(key: key, file: object.file, length: length))
            totalLength += length + spanHeaderSize
        }

        let stage = parent.appendingPathComponent(".casc-storage-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: stage) }
        let archiveURL = stage.appendingPathComponent("data.000")
        guard files.createFile(atPath: archiveURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw LauncherFailure(L("Could not create the starter CASC archive."))
        }
        let archive = try FileHandle(forWritingTo: archiveURL)
        defer { try? archive.close() }
        var entries: [Entry] = []
        var offset: UInt64 = 0
        for source in sources {
            let storedLength = UInt32(source.length + spanHeaderSize)
            let header = spanHeader(key: source.key, storedLength: storedLength, offset: offset)
            try archive.write(contentsOf: Data(header))
            let input = try FileHandle(forReadingFrom: source.file)
            do {
                var remaining = source.length
                while remaining > 0 {
                    try autoreleasepool {
                        let requested = Int(min(remaining, 4 * 1024 * 1024))
                        guard let block = try input.read(upToCount: requested), !block.isEmpty else {
                            throw LauncherFailure(L("A downloaded CASC object changed while storage was being created."))
                        }
                        try archive.write(contentsOf: block)
                        remaining -= UInt64(block.count)
                    }
                }
                if let trailing = try input.read(upToCount: 1), !trailing.isEmpty {
                    throw LauncherFailure(L("A downloaded CASC object changed while storage was being created."))
                }
                try input.close()
            } catch {
                try? input.close()
                throw error
            }
            entries.append(Entry(key: source.key, offset: offset, length: storedLength))
            offset += UInt64(storedLength)
        }
        try archive.synchronize()

        for bucket in 0..<16 {
            let bucketEntries = entries.filter { $0.bucket == bucket }.sorted {
                $0.key.prefix(9).lexicographicallyPrecedes($1.key.prefix(9))
            }
            let index = indexFile(bucket: UInt8(bucket), entries: bucketEntries)
            let name = String(format: "%02x00000001.idx", bucket)
            try Data(index).write(to: stage.appendingPathComponent(name), options: .atomic)
        }
        try indexFormatVersion.write(to: stage.appendingPathComponent(indexFormatMarker), options: .atomic)

        if wasEmptyDirectory {
            // rmdir only succeeds while it remains empty; never recursively
            // remove a destination another process may have populated.
            guard Darwin.rmdir(destination.path) == 0 else {
                throw LauncherFailure(L("The destination data folder changed during CASC installation."))
            }
        }
        do {
            try files.moveItem(at: stage, to: destination)
        } catch {
            if wasEmptyDirectory, !files.fileExists(atPath: destination.path) {
                try? files.createDirectory(at: destination, withIntermediateDirectories: false)
            }
            throw error
        }
    }

    /// Only recognizes the exact short index layout emitted by launcher 1.1–
    /// 1.1.2. Healthy native indices, later versions, and linked paths are left
    /// alone. Inspection does not modify or initialize any game files.
    static func needsIndexUpgrade(in directory: URL) -> Bool {
        (try? legacyIndices(in: directory)) != nil
    }

    /// Rewrites only our old mapping tables; data.000 and every game archive
    /// remain byte-for-byte unchanged. A recoverable backup includes the old
    /// tables and native runtime state before any publication begins.
    static func rebuildIndices(in directory: URL) throws {
        let files = FileManager.default
        guard !LauncherCore.gameIsRunning() else { throw LauncherFailure(L("Close World of Warcraft before repairing game data indices.")) }
        let directory = directory.standardizedFileURL
        let legacy = try legacyIndices(in: directory)
        let parent = directory.deletingLastPathComponent()
        let stage = parent.appendingPathComponent(".firestorm-index-stage-\(UUID().uuidString)", isDirectory: true)
        let backup = parent.appendingPathComponent(".firestorm-index-backup-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: stage) }
        for bucket in 0..<16 {
            let name = String(format: "%02x00000001.idx", bucket)
            let entries = legacy.entries.filter { $0.bucket == bucket }.sorted {
                $0.key.prefix(9).lexicographicallyPrecedes($1.key.prefix(9))
            }
            try Data(indexFile(bucket: UInt8(bucket), entries: entries)).write(to: stage.appendingPathComponent(name), options: .atomic)
        }
        try indexFormatVersion.write(to: stage.appendingPathComponent(indexFormatMarker), options: .atomic)

        var originals = legacy.files
        let names = try files.contentsOfDirectory(atPath: directory.path)
        for name in names where name == "RepairMarker.psv" || name == "shmem" || name == indexFormatMarker || name.hasPrefix("index.lock.") {
            let file = directory.appendingPathComponent(name)
            guard try files.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType == .typeRegular else {
                throw LauncherFailure(LF("The index runtime state contains an unsupported file: %@.", name))
            }
            originals[name] = try Data(contentsOf: file)
        }
        guard !LauncherCore.gameIsRunning() else { throw LauncherFailure(L("Close World of Warcraft before repairing game data indices.")) }
        // Re-read only for publication concurrency: a running client or another
        // installer must not have replaced a table after the initial snapshot.
        for (name, bytes) in originals {
            guard try Data(contentsOf: directory.appendingPathComponent(name)) == bytes else {
                throw LauncherFailure(L("Game data indices changed while repair was being prepared. Close the game and try again."))
            }
        }
        try files.createDirectory(at: backup, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for name in originals.keys {
            try files.copyItem(at: directory.appendingPathComponent(name), to: backup.appendingPathComponent(name))
        }
        let description = Data("Firestorm launcher legacy index backup. Archives were not changed.\n".utf8)
        try description.write(to: backup.appendingPathComponent("README.txt"), options: .atomic)
        var removedRuntime = [String]()
        var replaced = [String]()
        do {
            guard !LauncherCore.gameIsRunning() else { throw LauncherFailure(L("Close World of Warcraft before repairing game data indices.")) }
            for bucket in 0..<16 {
                let name = String(format: "%02x00000001.idx", bucket)
                try atomicRename(stage.appendingPathComponent(name), directory.appendingPathComponent(name))
                replaced.append(name)
            }
            try atomicRename(stage.appendingPathComponent(indexFormatMarker), directory.appendingPathComponent(indexFormatMarker))
            replaced.append(indexFormatMarker)
            // The client must recreate mapping state from the repaired tables.
            // Remove stale runtime state only after every new table is present.
            for name in originals.keys.sorted() where !name.hasSuffix(".idx") && name != indexFormatMarker {
                try files.removeItem(at: directory.appendingPathComponent(name))
                removedRuntime.append(name)
            }
        } catch {
            var rollbackFailed = false
            for name in replaced {
                do {
                    if originals[name] != nil {
                        let restored = stage.appendingPathComponent("rollback-\(name)")
                        try files.copyItem(at: backup.appendingPathComponent(name), to: restored)
                        try atomicRename(restored, directory.appendingPathComponent(name))
                    } else { try files.removeItem(at: directory.appendingPathComponent(name)) }
                } catch { rollbackFailed = true }
            }
            for name in removedRuntime {
                do { try files.copyItem(at: backup.appendingPathComponent(name), to: directory.appendingPathComponent(name)) }
                catch { rollbackFailed = true }
            }
            if rollbackFailed { throw LauncherFailure(LF("Index repair could not finish its rollback. Original indices are saved in %@.", backup.path)) }
            throw error
        }
    }

    private static func atomicRename(_ source: URL, _ destination: URL) throws {
        guard Darwin.rename(source.path, destination.path) == 0 else {
            throw LauncherFailure(LF("Could not replace game data index %@: %@.", destination.lastPathComponent, String(cString: strerror(errno))))
        }
    }

    private struct LegacyIndices {
        let entries: [Entry]
        let files: [String: Data]
    }

    private static func legacyIndices(in directory: URL) throws -> LegacyIndices {
        let files = FileManager.default
        let directory = directory.standardizedFileURL
        guard directory.isFileURL, directory.resolvingSymlinksInPath().standardizedFileURL.path == directory.path,
              try files.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType == .typeDirectory else {
            throw LauncherFailure(L("Index repair requires an ordinary local data directory."))
        }
        let expectedNames = Set((0..<16).map { String(format: "%02x00000001.idx", $0) })
        let actualNames = Set(try files.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".idx") })
        guard actualNames == expectedNames else { throw LauncherFailure(L("These are not legacy launcher-generated indices.")) }
        let archive = directory.appendingPathComponent("data.000")
        let archiveAttributes = try files.attributesOfItem(atPath: archive.path)
        guard archiveAttributes[.type] as? FileAttributeType == .typeRegular,
              let archiveSize = archiveAttributes[.size] as? NSNumber,
              archiveSize.uint64Value > 0, archiveSize.uint64Value < segmentSize else {
            throw LauncherFailure(L("The legacy starter archive is missing or unsupported."))
        }
        var entries = [Entry]()
        var snapshot = [String: Data]()
        func u32(_ data: Data, _ offset: Int) -> UInt32 {
            (0..<4).reduce(UInt32(0)) { $0 | UInt32(data[offset + $1]) << ($1 * 8) }
        }
        func u64(_ data: Data, _ offset: Int) -> UInt64 {
            (0..<8).reduce(UInt64(0)) { $0 | UInt64(data[offset + $1]) << ($1 * 8) }
        }
        for bucket in 0..<16 {
            let name = String(format: "%02x00000001.idx", bucket)
            let url = directory.appendingPathComponent(name)
            let attributes = try files.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let fileSize = attributes[.size] as? NSNumber, fileSize.intValue >= 40, fileSize.intValue < 0x10000 else {
                throw LauncherFailure(L("These are not legacy launcher-generated indices."))
            }
            let data = try Data(contentsOf: url)
            guard data.count == fileSize.intValue, u32(data, 0) == 16,
                  Array(data[8..<16]) == [7, 0, UInt8(bucket), 0, 4, 5, 9, 30],
                  u64(data, 16) == segmentSize,
                  u32(data, 4) == lookup3(Array(data[8..<24])).high else {
                throw LauncherFailure(L("These are not legacy launcher-generated indices."))
            }
            let length = Int(u32(data, 32))
            guard length % 18 == 0, length <= data.count - 40 else { throw LauncherFailure(L("A legacy index table is incomplete.")) }
            var high: UInt32 = 0
            var low: UInt32 = 0
            for cursor in stride(from: 40, to: 40 + length, by: 18) {
                let bytes = Array(data[cursor..<(cursor + 18)])
                let hash = lookup3(bytes, primary: high, secondary: low)
                high = hash.high; low = hash.low
                let prefix = Array(bytes.prefix(9))
                let offset = bytes[9..<14].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                let spanLength = (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[14 + $1]) << ($1 * 8) }
                let entry = Entry(key: prefix + [UInt8](repeating: 0, count: 7), offset: offset, length: spanLength)
                guard entry.bucket == bucket, spanLength > UInt32(spanHeaderSize), offset < archiveSize.uint64Value,
                      UInt64(spanLength) <= archiveSize.uint64Value - offset else {
                    throw LauncherFailure(L("A legacy index entry is invalid."))
                }
                entries.append(entry)
            }
            guard u32(data, 36) == high else { throw LauncherFailure(L("A legacy index checksum is invalid.")) }
            snapshot[name] = data
        }
        return LegacyIndices(entries: entries, files: snapshot)
    }

    private static func decodeKey(_ text: String) throws -> [UInt8] {
        let bytes = Array(text.utf8)
        guard bytes.count == 32 else { throw LauncherFailure(L("An encoded CASC object key must contain 32 hexadecimal characters.")) }
        func nibble(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 48...57: return byte - 48
            case 65...70: return byte - 65 + 10
            case 97...102: return byte - 97 + 10
            default: return nil
            }
        }
        var result: [UInt8] = []
        for cursor in stride(from: 0, to: bytes.count, by: 2) {
            guard let high = nibble(bytes[cursor]), let low = nibble(bytes[cursor + 1]) else {
                throw LauncherFailure(L("A CASC object key contains a non-hexadecimal character."))
            }
            result.append((high << 4) | low)
        }
        return result
    }

    private static func validateBLTE(_ file: URL, key: [UInt8], length: UInt64) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let prefix = try handle.read(upToCount: 8), prefix.count == 8,
              prefix.prefix(4) == Data("BLTE".utf8) else {
            throw LauncherFailure(L("A starter CASC object does not contain a BLTE header."))
        }
        let p = Array(prefix)
        let headerLength = (UInt32(p[4]) << 24) | (UInt32(p[5]) << 16) | (UInt32(p[6]) << 8) | UInt32(p[7])
        guard headerLength == 0 || (headerLength >= 12 && UInt64(headerLength) <= length) else {
            throw LauncherFailure(L("A starter CASC object has an invalid BLTE header length."))
        }
        // Chunked EKeys cover only the complete BLTE header; a single-frame
        // object with a zero header length hashes the entire encoded object.
        var hasher = Insecure.MD5()
        hasher.update(data: prefix)
        var remaining = (headerLength == 0 ? length : UInt64(headerLength)) - 8
        while remaining > 0 {
            try autoreleasepool {
                guard let block = try handle.read(upToCount: Int(min(remaining, 4 * 1024 * 1024))), !block.isEmpty else {
                    throw LauncherFailure(L("A starter CASC object is incomplete."))
                }
                hasher.update(data: block)
                remaining -= UInt64(block.count)
            }
        }
        guard Array(hasher.finalize()) == key else {
            throw LauncherFailure(L("The encoded key of a starter CASC object does not match its BLTE header."))
        }
    }

    static func spanHeader(key: [UInt8], storedLength: UInt32, offset: UInt64) -> [UInt8] {
        var header = Array(key.reversed())
        header += littleEndian(storedLength)
        header += [0, 0]
        header += littleEndian(lookup3(header, primary: 0x3D6BE971).high)
        let table: [UInt32] = [
            0x049396B8, 0x72A82A9B, 0xEE626CCA, 0x9917754F,
            0x15DE40B1, 0xF5A8A9B6, 0x421EAC7E, 0xA9D55C9A,
            0x317FD40C, 0x04FAF80D, 0x3D6BE971, 0x52933CFD,
            0x27F64B7D, 0xC6F5C11B, 0xD5757E3A, 0x6C388745
        ]
        let blteOffset = UInt32(truncatingIfNeeded: offset + spanHeaderSize)
        let encodedOffset = littleEndian(table[Int(blteOffset & 15)] ^ blteOffset)
        var folded = [UInt8](repeating: 0, count: 4)
        for index in 0..<header.count { folded[index & 3] ^= header[index] }
        // The header folds relative to its start, but the offset word is
        // aligned to the archive. A span can begin at any byte boundary.
        let start = header.count
        let alignment = Int(offset & 3)
        for index in 0..<4 {
            let lane = (start + index) & 3
            header.append(folded[lane] ^ encodedOffset[(lane + alignment) & 3])
        }
        return header
    }

    private static func indexFile(bucket: UInt8, entries: [Entry]) -> [UInt8] {
        var payload: [UInt8] = [7, 0, bucket, 0, 4, 5, 9, 30]
        payload += (0..<8).map { UInt8(truncatingIfNeeded: maximumStorageOffset >> ($0 * 8)) }
        var output = littleEndian(UInt32(payload.count))
        output += littleEndian(lookup3(payload).high)
        output += payload
        output += [UInt8](repeating: 0, count: 8)

        var body: [UInt8] = []
        var high: UInt32 = 0
        var low: UInt32 = 0
        for entry in entries {
            let bytes = entry.encoded
            let hash = lookup3(bytes, primary: high, secondary: low)
            high = hash.high
            low = hash.low
            body += bytes
        }
        output += littleEndian(UInt32(body.count))
        output += littleEndian(high)
        output += body
        // Native mapping tables consist of a guarded sorted base followed by
        // a page-aligned KMT update region, including for an empty bucket.
        // All 32 working reference indices have >=0x8000 zero update bytes
        // after this alignment and a 64KiB-aligned EOF. A total file length of
        // only 0x8000 left 0x7000 update bytes and caused "Truncated KMT update
        // section" before the first mapping table could bind.
        let updateStart = (output.count + 0x0fff) & ~0x0fff
        let fileLength = (updateStart + 0x8000 + 0xffff) & ~0xffff
        output += [UInt8](repeating: 0, count: fileLength - output.count)
        return output
    }

    private static func littleEndian(_ value: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
    }

    private static func rotate(_ value: UInt32, _ bits: Int) -> UInt32 {
        (value << bits) | (value >> (32 - bits))
    }

    private static func lookup3(_ bytes: [UInt8], primary: UInt32 = 0, secondary: UInt32 = 0) -> (high: UInt32, low: UInt32) {
        let initial = UInt32(0xDEADBEEF) &+ UInt32(truncatingIfNeeded: bytes.count) &+ primary
        var a = initial
        var b = initial
        var c = initial &+ secondary
        var cursor = 0
        func word(_ offset: Int) -> UInt32 {
            UInt32(bytes[offset]) | (UInt32(bytes[offset + 1]) << 8) |
            (UInt32(bytes[offset + 2]) << 16) | (UInt32(bytes[offset + 3]) << 24)
        }
        while bytes.count - cursor > 12 {
            a = a &+ word(cursor)
            b = b &+ word(cursor + 4)
            c = c &+ word(cursor + 8)
            a = a &- c; a ^= rotate(c, 4); c = c &+ b
            b = b &- a; b ^= rotate(a, 6); a = a &+ c
            c = c &- b; c ^= rotate(b, 8); b = b &+ a
            a = a &- c; a ^= rotate(c, 16); c = c &+ b
            b = b &- a; b ^= rotate(a, 19); a = a &+ c
            c = c &- b; c ^= rotate(b, 4); b = b &+ a
            cursor += 12
        }
        let remaining = bytes.count - cursor
        guard remaining > 0 else { return (c, b) }
        for index in 0..<remaining {
            let value = UInt32(bytes[cursor + index]) << ((index & 3) * 8)
            if index < 4 { a = a &+ value }
            else if index < 8 { b = b &+ value }
            else { c = c &+ value }
        }
        c ^= b; c = c &- rotate(b, 14)
        a ^= c; a = a &- rotate(c, 11)
        b ^= a; b = b &- rotate(a, 25)
        c ^= b; c = c &- rotate(b, 16)
        a ^= c; a = a &- rotate(c, 4)
        b ^= a; b = b &- rotate(a, 14)
        c ^= b; c = c &- rotate(b, 24)
        return (c, b)
    }
}

/*
Format excerpts and header-checksum constants adapted from CascLib.
The MIT License (MIT)
Copyright (c) 2014 Ladislav Zezula

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
*/
