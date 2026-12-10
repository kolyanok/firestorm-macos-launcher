import Foundation
import CryptoKit

struct CPatchEntry: Equatable {
    /// 1: encoded BLTE data, 2: configuration, 3: CDN index, 4: extra file.
    let kind: UInt8
    let key: String
    let offset: UInt64
    let length: UInt64
    let name: String
}

/// Reads Firestorm's casc-patch v1 containers without loading their payloads.
/// Layout recovered from the official FirestormPatcher 2.0.37 reader/writer.
/// Only kind 1 entries belong in Data/data; the other kinds are separate files.
enum CPatchArchive {
    private static let maximumTOCSize: UInt64 = 64 * 1024 * 1024
    private static let maximumEntries: UInt64 = 1_000_000

    static func read(_ url: URL) throws -> [CPatchEntry] {
        guard url.isFileURL else { throw invalid() }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let number = attributes[.size] as? NSNumber,
              number.int64Value >= 64 else { throw invalid() }
        let fileSize = number.uint64Value
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let header = try readExactly(file, count: 64)
        guard header.prefix(8) == Data("CASCPTCH".utf8) else { throw invalid() }
        var fields = Cursor(bytes: header, offset: 8)
        guard try fields.integer(4) == 1, try fields.integer(4) == 64 else { throw invalid() }
        let tocOffset = try fields.integer(8)
        let tocLength = try fields.integer(8)
        let headerCount = try fields.integer(8)
        let expectedDigest = try fields.take(16)
        guard tocOffset >= 64, tocOffset <= fileSize,
              tocLength >= 12, tocLength <= maximumTOCSize,
              tocLength == fileSize - tocOffset,
              headerCount <= maximumEntries else { throw invalid() }
        try file.seek(toOffset: tocOffset)
        let toc = try readExactly(file, count: Int(tocLength))
        guard Data(Insecure.MD5.hash(data: toc)) == expectedDigest else {
            throw LauncherFailure(L("The full-client archive index failed its checksum."))
        }
        var cursor = Cursor(bytes: toc)
        let metadataCount = try cursor.integer(4)
        guard metadataCount <= 4096 else { throw invalid() }
        for _ in 0..<metadataCount {
            try autoreleasepool {
                _ = try cursor.string(maximum: 4096)
                _ = try cursor.string(maximum: 1_048_576)
            }
        }
        let count = try cursor.integer(8)
        guard count == headerCount, count <= maximumEntries,
              count <= UInt64(cursor.remaining / 37) else { throw invalid() }
        var entries: [CPatchEntry] = []
        entries.reserveCapacity(Int(count))
        for _ in 0..<count {
            let entry = try autoreleasepool { () throws -> CPatchEntry in
                let kind = UInt8(try cursor.integer(1))
                guard (1...4).contains(kind) else { throw invalid() }
                let keyBytes = try cursor.take(16)
                let hex = Array("0123456789abcdef".utf8)
                let key = String(decoding: keyBytes.flatMap { [hex[Int($0 >> 4)], hex[Int($0 & 15)]] }, as: UTF8.self)
                let offset = try cursor.integer(8)
                let length = try cursor.integer(8)
                let name = try cursor.string(maximum: 4096)
                guard offset >= 64, offset <= tocOffset, length <= tocOffset - offset,
                      kind != 1 || length >= 9 else { throw invalid() }
                return CPatchEntry(kind: kind, key: key, offset: offset, length: length, name: name)
            }
            entries.append(entry)
        }
        guard cursor.remaining == 0 else { throw invalid() }
        // Every item emitted by the official writer owns its payload range.
        // Reject aliased/overlapping ranges before a caller copies any bytes.
        var end: UInt64 = 64
        for entry in entries.filter({ $0.length > 0 }).sorted(by: { $0.offset < $1.offset }) {
            guard entry.offset >= end else { throw invalid() }
            end = entry.offset + entry.length // Bounds above make overflow impossible.
        }
        return entries
    }

    private struct Cursor {
        let bytes: Data
        var offset = 0
        var remaining: Int { bytes.count - offset }

        mutating func take(_ count: Int) throws -> Data {
            guard count >= 0, count <= remaining else { throw CPatchArchive.invalid() }
            let result = bytes.subdata(in: offset..<(offset + count))
            offset += count
            return result
        }

        mutating func integer(_ width: Int) throws -> UInt64 {
            guard (1...8).contains(width), width <= remaining else { throw CPatchArchive.invalid() }
            var value: UInt64 = 0
            for index in 0..<width { value |= UInt64(bytes[offset + index]) << (index * 8) }
            offset += width
            return value
        }

        mutating func string(maximum: Int) throws -> String {
            let count = try integer(4)
            guard count <= UInt64(maximum) else { throw CPatchArchive.invalid() }
            let data = try take(Int(count))
            guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
                throw CPatchArchive.invalid()
            }
            return text
        }
    }

    private static func readExactly(_ file: FileHandle, count: Int) throws -> Data {
        var result = Data()
        result.reserveCapacity(count)
        while result.count < count {
            try autoreleasepool {
                guard let next = try file.read(upToCount: count - result.count), !next.isEmpty else { throw invalid() }
                result.append(next)
            }
        }
        return result
    }

    private static func invalid() -> LauncherFailure {
        LauncherFailure(L("The full-client archive is invalid or incomplete."))
    }
}
