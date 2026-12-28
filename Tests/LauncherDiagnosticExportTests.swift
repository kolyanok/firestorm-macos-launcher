import Foundation
import Darwin

enum LauncherDiagnosticExportTests {
    static func run() throws -> Int {
        var count = 0
        func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
            count += 1
            guard try condition() else { throw LauncherFailure("Diagnostic export test failed: " + message) }
        }
        func rejects(_ message: String, _ operation: () throws -> Void) throws {
            do { try operation() } catch { count += 1; return }
            throw LauncherFailure("Diagnostic export should reject: " + message)
        }
        let fm = FileManager.default
        let work = fm.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("firestorm-diagnostic-export-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: work) }
        let root = work.appendingPathComponent("game", isDirectory: true)
        let traceDirectory = work.appendingPathComponent("trace", isDirectory: true)
        let volume = work.appendingPathComponent("volume/volume-operations.log")
        let fullLog = FullDownloadTrace.logURL(for: root, localDirectory: traceDirectory)
        let fullState = FullDownloadTrace.stateURL(for: root, localDirectory: traceDirectory)
        func write(_ data: Data, at url: URL) throws {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        func json(_ object: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        }
        let secrets = ["private-user", "account@example.com", "private-password", "secret-token", "/Users/", "192.168.42.17"]
        let original: [String: Any] = [
            "event": "heartbeat", "phase": "write_casc", "outcome": "running",
            "session": "550E8400-E29B-41D4-A716-446655440000", "updated": "2026-12-13T02:00:00Z",
            "part": 3, "parts": 140, "processedBytes": 1234, "totalBytes": 9000,
            "residentBytes": 128_000_000, "freeBytes": 97_000_000_000,
            "architecture": "arm64", "launcherVersion": "1.1.20", "launcherBuild": "28", "gameBuild": "12.0.7.68974", "locale": "ruRU",
            "file": "midnight-68974.common.003.cpatch", "errorDomain": "/Users/private-user/secret-token", "errorCode": 256,
            "underlyingErrors": [["domain": "POSIX", "code": 5, "error": "private-password"]],
            "password": "private-password", "email": "account@example.com", "token": "secret-token",
            "detail": ["attempt": "2", "objects": 44, "error": "account@example.com private-password /Users/private-user/Documents", "arguments": ["secret-token"],
                       "stdout": "192.168.42.17", "stderr": "private-user", "bytes": "secret-token", "nested": ["password": "private-password"]],
        ]
        var events = Data([0xff, 0xfe, 0x0a])
        events.append(Data("account@example.com private-password /Users/private-user\n".utf8))
        events.append(try json(original)); events.append(0x0a)
        events.append(try json(["event": "download_route_fallback",
                                "detail": ["from": "ru_mirror", "to": "primary", "route": "secret-token"]]))
        events.append(0x0a)
        try write(events, at: fullLog)
        try write(try json(original), at: fullState)
        try write(try json(["event": "command_end", "stage": "attach", "outcome": "failed", "domain": "hdiutil", "code": 1,
                            "detail": ["arguments": ["/Users/private-user/image"], "stdout": "secret-token", "stderr": "private-password"]]) + Data([0x0a]), at: volume)
        try write(try json(["stage": "remount", "outcome": "completed", "updated": "2026-12-13T02:00:01Z", "code": 0,
                            "domain": "hdiutil", "password": "private-password"]), at: volume.deletingLastPathComponent().appendingPathComponent("volume-operation-state.json"))
        let summary = """
        Firestorm Launcher diagnostics
        Launcher version: 1.1.20
        Launcher build: 28
        macOS version: 26.6.2
        Launcher architecture: arm64
        Game build: 12.0.7.68974
        Silvermoon realm: Online
        Login endpoint: Reachable
        Login region preference: WINDOWS
        Login region preference: RU_PROXY
        Login region preference: RU_PROXY private-password
        Full download preference: automatic
        Streaming preference: russian
        Streaming preference: secret-token
        Login region preference: secret-token
        Full download preference: private-password
        Recent launcher errors (this session):
        - Download full game data failed (Cocoa 256 → POSIX 5). account@example.com private-password secret-token /Users/private-user
        - Restore add-on backup failed (Cocoa 4). private-password /Users/private-user
        - Move game client failed (POSIX 5). secret-token account@example.com
        - Export diagnostics failed. private-password 192.168.42.17
        Session: 550E8400-E29B-41D4-A716-446655440000
        Last phase: write_casc
        Last update: 2026-12-13T02:00:00Z
        Operation update: 2026-12-13T02:00:01Z
        Launcher version: account@example.com
        password: private-password
        Server: 192.168.42.17
        Path: /Users/private-user
        """
        let destination = work.appendingPathComponent("diagnostics.zip")
        let report = try LauncherDiagnosticExport.write(summary: summary, gameRoot: root, to: destination,
            volumeLogURL: volume, localTraceDirectory: traceDirectory)
        try expect(report.includedLogCount == 4 && report.skippedLogCount == 0, "include four recognized sanitized sources: \(report.includedLogCount) included, \(report.skippedLogCount) skipped")
        try expect(Set(report.files) == ["README.txt", "diagnostics.txt", "full-download-events.jsonl", "full-download-state.json", "volume-events.jsonl", "volume-state.json"], "fixed archive names only")
        try expect(try fm.attributesOfItem(atPath: destination.path)[.posixPermissions] as? Int == 0o600, "export is private")
        _ = try unzip(["-t", destination.path])
        count += 1
        let extracted = String(decoding: try unzip(["-p", destination.path]), as: UTF8.self)
        for secret in secrets { try expect(!extracted.contains(secret), "omit secret " + secret) }
        for field in ["arguments", "stdout", "stderr", "password", "email", "token"] {
            try expect(!extracted.contains("\"" + field + "\":"), "free-form fields are not serialized")
        }
        let full = String(decoding: try unzip(["-p", destination.path, "full-download-events.jsonl"]), as: UTF8.self)
        try expect(full.contains("write_casc") && full.contains("1234") && full.contains("midnight-68974.common.003.cpatch"), "keep useful phase/byte/archive fields")
        try expect(full.contains("Launcher") && full.contains("POSIX") && full.contains("256"), "map unknown error domains and preserve numeric errors")
        try expect(full.contains("\"attempt\":2") && full.contains("\"objects\":44"), "retain bounded numeric detail only")
        try expect(!full.contains("\"bytes\""), "malformed numeric detail is omitted")
        let text = String(decoding: try unzip(["-p", destination.path, "diagnostics.txt"]), as: UTF8.self)
        try expect(full.contains("download_route_fallback") && full.contains("ru_mirror") && full.contains("primary"),
                   "retain mirror fallback events with allowlisted routes")
        try expect(text.contains("Streaming preference: russian") && !text.contains("Streaming preference: secret-token"),
                   "keep only the selected streaming source")
        try expect(text.contains("Login region preference: RU_PROXY") && !text.contains("RU_PROXY private-password"),
                   "The RU proxy diagnostic accepts the exact preference label only")
        try expect(text.contains("Login region preference: WINDOWS") && text.contains("Full download preference: automatic"),
                   "keep region preferences without arbitrary strings")
        try expect(text.contains("Cocoa 256 → POSIX 5") && text.contains("Last phase: write_casc"), "summary preserves technical error and phase")
        try expect(text.contains("Operation update: 2026-12-13T02:00:01Z"), "summary preserves normalized dates")
        try expect(text.contains("Launcher version: 1.1.20") && !text.contains("Launcher version: account"), "version lines are schema validated")
        try expect(text.contains("- Restore add-on backup failed (Cocoa 4)"), "restore category preserves safe error code")
        try expect(text.contains("- Move game client failed (POSIX 5)"), "transfer category preserves safe error code")
        try expect(text.contains("- Export diagnostics failed\n"), "export category drops private free-form error")

        let previous = try Data(contentsOf: destination)
        try rejects("refuse unconfirmed replacement") {
            _ = try LauncherDiagnosticExport.write(summary: "test", gameRoot: nil, to: destination, volumeLogURL: work.appendingPathComponent("missing.log"))
        }
        try expect(try Data(contentsOf: destination) == previous, "existing export remains unchanged")
        let replaced = try LauncherDiagnosticExport.write(summary: "Launcher version: 1.1.21", gameRoot: nil, to: destination,
            overwrite: true, volumeLogURL: work.appendingPathComponent("missing.log"))
        try expect(replaced.files == ["README.txt", "diagnostics.txt"], "missing logs still allow a useful report")
        try expect(String(decoding: try unzip(["-p", destination.path, "diagnostics.txt"]), as: UTF8.self).contains("1.1.21"), "explicit replacement publishes complete ZIP")
        try expect(try fm.attributesOfItem(atPath: destination.path)[.posixPermissions] as? Int == 0o600, "replacement remains private")

        let outside = work.appendingPathComponent("outside")
        try Data("untouched".utf8).write(to: outside)
        let linkedOutput = work.appendingPathComponent("linked.zip")
        try fm.createSymbolicLink(at: linkedOutput, withDestinationURL: outside)
        try rejects("destination symlink") { _ = try LauncherDiagnosticExport.write(summary: summary, gameRoot: nil, to: linkedOutput, overwrite: true) }
        try expect(try String(contentsOf: outside, encoding: .utf8) == "untouched", "destination link target is untouched")
        let hardOutput = work.appendingPathComponent("hard.zip")
        try fm.linkItem(at: outside, to: hardOutput)
        try rejects("hard-linked destination") { _ = try LauncherDiagnosticExport.write(summary: summary, gameRoot: nil, to: hardOutput, overwrite: true) }
        try rejects("nonfile destination") { _ = try LauncherDiagnosticExport.write(summary: summary, gameRoot: nil, to: URL(string: "https://example.com/file.zip")!) }
        try rejects("wrong extension") { _ = try LauncherDiagnosticExport.write(summary: summary, gameRoot: nil, to: work.appendingPathComponent("diagnostics.txt")) }

        let linkedSource = work.appendingPathComponent("linked-source.log")
        try fm.createSymbolicLink(at: linkedSource, withDestinationURL: fullLog)
        let linkedReport = try LauncherDiagnosticExport.write(summary: summary, gameRoot: nil, to: work.appendingPathComponent("source-link.zip"), volumeLogURL: linkedSource)
        try expect(linkedReport.includedLogCount == 0 && linkedReport.skippedLogCount == 1, "symlinked source is skipped")
        let linkedFolder = work.appendingPathComponent("linked-folder")
        try fm.createSymbolicLink(at: linkedFolder, withDestinationURL: fullLog.deletingLastPathComponent())
        let parentLink = try LauncherDiagnosticExport.write(summary: summary, gameRoot: nil, to: work.appendingPathComponent("parent-link.zip"),
            volumeLogURL: linkedFolder.appendingPathComponent(fullLog.lastPathComponent))
        try expect(parentLink.includedLogCount == 0 && parentLink.skippedLogCount == 1, "symlinked source parent is skipped")
        let fifo = work.appendingPathComponent("input.fifo")
        guard mkfifo(fifo.path, 0o600) == 0 else { throw LauncherFailure("Could not create FIFO fixture") }
        let fifoReport = try LauncherDiagnosticExport.write(summary: summary, gameRoot: nil, to: work.appendingPathComponent("fifo.zip"), volumeLogURL: fifo)
        try expect(fifoReport.includedLogCount == 0 && fifoReport.skippedLogCount == 1, "FIFO is rejected without blocking")

        let large = work.appendingPathComponent("large/events.log")
        let largeBytes = Data(repeating: 65, count: LauncherDiagnosticExport.maximumLogBytes + 2048) + Data([0x0a]) + (try json(original)) + Data([0x0a])
        try write(largeBytes, at: large)
        try write(Data(repeating: 65, count: LauncherDiagnosticExport.maximumLogBytes + 1), at: large.deletingLastPathComponent().appendingPathComponent("volume-operation-state.json"))
        let tailOutput = work.appendingPathComponent("tail.zip")
        let tail = try LauncherDiagnosticExport.write(summary: summary, gameRoot: nil, to: tailOutput, volumeLogURL: large)
        try expect(tail.includedLogCount == 1 && tail.skippedLogCount == 1, "large log reads bounded tail; oversized state is skipped")
        try expect(String(decoding: try unzip(["-p", tailOutput.path, "volume-events.jsonl"]), as: UTF8.self).contains("write_casc"), "keep last complete event from large tail")
        try expect(try tailOutput.resourceValues(forKeys: [.fileSizeKey]).fileSize! < LauncherDiagnosticExport.maximumArchiveBytes, "archive respects hard size limit")

        let malformed = work.appendingPathComponent("malformed/events.log")
        try write(Data([0xff, 0xfe, 0x0a]), at: malformed)
        let malformedReport = try LauncherDiagnosticExport.write(summary: summary, gameRoot: nil, to: work.appendingPathComponent("malformed.zip"), volumeLogURL: malformed)
        try expect(malformedReport.includedLogCount == 0 && malformedReport.skippedLogCount == 1, "invalid UTF8 source produces no raw fallback")
        try write(try json(["password": "private-password", "detail": ["token": "secret-token"]]), at: malformed)
        let unknown = try LauncherDiagnosticExport.write(summary: summary, gameRoot: nil, to: work.appendingPathComponent("unknown.zip"), volumeLogURL: malformed)
        try expect(unknown.includedLogCount == 0 && unknown.skippedLogCount == 1, "unknown structured fields produce no raw fallback")
        let boolean = work.appendingPathComponent("boolean/events.log")
        try write(try json(["event": "heartbeat", "part": true, "totalBytes": "private-password", "file": "/Users/private-user/file", "phase": "private-password"]), at: boolean)
        let booleanOutput = work.appendingPathComponent("boolean.zip")
        _ = try LauncherDiagnosticExport.write(summary: summary, gameRoot: nil, to: booleanOutput, volumeLogURL: boolean)
        let booleanText = String(decoding: try unzip(["-p", booleanOutput.path, "volume-events.jsonl"]), as: UTF8.self)
        try expect(booleanText.contains("heartbeat") && !booleanText.contains("part") && !booleanText.contains("totalBytes") && !booleanText.contains("file") && !booleanText.contains("phase"), "reject malformed typed values")
        try expect(!(try fm.contentsOfDirectory(atPath: work.path)).contains(where: { $0.hasPrefix(".firestorm-diagnostics-") }), "no unfinished temporary archive remains")
        return count
    }

    private static func unzip(_ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = arguments
        let output = Pipe(); let error = Pipe()
        process.standardOutput = output; process.standardError = error
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw LauncherFailure("Diagnostic ZIP could not be read by unzip") }
        return bytes
    }
}
