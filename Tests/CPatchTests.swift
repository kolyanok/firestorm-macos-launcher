import Foundation
import CryptoKit

enum CPatchTests {
    static func run() throws -> Int {
        var assertions = 0
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            guard condition() else { throw LauncherFailure(message) }
            assertions += 1
        }
        func integer(_ value: UInt64, _ count: Int) -> Data {
            Data((0..<count).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
        }
        func string(_ text: String) -> Data {
            integer(UInt64(text.utf8.count), 4) + Data(text.utf8)
        }
        struct Record {
            var kind: UInt8 = 1
            var offset: UInt64 = 64
            var length: UInt64 = 9
            var name = ""
        }
        func make(_ records: [Record], metadata: Bool = true, headerCount: UInt64? = nil) -> Data {
            var toc = integer(metadata ? 1 : 0, 4)
            if metadata { toc += string("to.build-config") + string(String(repeating: "a", count: 32)) }
            toc += integer(UInt64(records.count), 8)
            for record in records {
                toc.append(record.kind)
                toc += Data(repeating: 0xab, count: 16)
                toc += integer(record.offset, 8) + integer(record.length, 8) + string(record.name)
            }
            let payload = Data("BLTE\0\0\0\0N".utf8)
            var header = Data("CASCPTCH".utf8) + integer(1, 4) + integer(64, 4)
            header += integer(UInt64(64 + payload.count), 8) + integer(UInt64(toc.count), 8)
            header += integer(headerCount ?? UInt64(records.count), 8)
            header += Data(Insecure.MD5.hash(data: toc)) + Data(repeating: 0, count: 8)
            return header + payload + toc
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("firestorm-cpatch-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("part.cpatch")
        func rejects(_ data: Data) throws {
            try data.write(to: file)
            try expect((try? CPatchArchive.read(file)) == nil, "Invalid CPATCH must be rejected")
        }

        try make([Record()]).write(to: file)
        let entries = try CPatchArchive.read(file)
        try expect(entries.count == 1, "CPATCH reads the record count after metadata")
        try expect(entries.first?.key == String(repeating: "ab", count: 16), "CPATCH preserves the encoded key")
        try expect(entries.first?.offset == 64 && entries.first?.length == 9, "CPATCH returns bounded payload ranges")
        for kind: UInt8 in [2, 3, 4] {
            try make([Record(kind: kind, name: "config/example")], metadata: false).write(to: file)
            let values = try CPatchArchive.read(file)
            try expect(values.first?.kind == kind && values.first?.name == "config/example", "CPATCH distinguishes non-BLTE records")
        }
        var broken = make([Record()]); broken[broken.count - 1] ^= 1
        try rejects(broken)
        try rejects(make([Record()], headerCount: 2))
        try rejects(make([Record(kind: 5)]))
        try rejects(make([Record(offset: 63)]))
        try rejects(make([Record(length: UInt64.max)]))
        try rejects(make([Record(length: 8)]))
        try rejects(make([Record(), Record()]))
        try rejects(make([Record(name: String(repeating: "x", count: 4097))]))
        try rejects(make([Record(name: "unsafe\0name")]))
        var truncated = make([Record()]); truncated.removeLast()
        try rejects(truncated)
        var wrongVersion = make([Record()]); wrongVersion[8] = 2
        try rejects(wrongVersion)
        var hugeTOC = make([Record()]); hugeTOC.replaceSubrange(24..<32, with: integer(UInt64.max, 8))
        try rejects(hugeTOC)
        return assertions
    }
}
