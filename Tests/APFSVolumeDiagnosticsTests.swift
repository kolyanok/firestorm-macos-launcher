import Foundation

/// Injected command results and temporary logs only: these tests never run
/// hdiutil or access a real image or the user's persistent diagnostic folder.
enum APFSVolumeDiagnosticsTests {
    static func run() throws -> Int {
        var checks = 0
        func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
            checks += 1
            if try !condition() { throw LauncherFailure("APFS volume diagnostics test failed: " + message) }
        }
        let files = FileManager.default
        let temporary = files.temporaryDirectory.appendingPathComponent("firestorm-volume-log-tests-" + UUID().uuidString)
        try files.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: temporary) }
        let log = temporary.appendingPathComponent("normal/volume-operations.log")
        let recorder = APFSVolumeDiagnostics(logURL: log)
        try expect(!files.fileExists(atPath: log.path), "constructing a recorder does not create diagnostic files")
        func events(_ url: URL) throws -> [[String: Any]] {
            try Data(contentsOf: url).split(separator: 0x0a).map { line in
                guard let object = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else {
                    throw LauncherFailure("Volume diagnostic event is not a JSON object")
                }
                return object
            }
        }
        let secret = "/Users/private-user/account@example.com/game.sparsebundle"
        let args = ["mountvol", "/dev/disk99s1", "-plist", "-timeout", "30", secret]
        var executed: [String] = []
        let result = try recorder.run(args, using: { arguments in
            executed = arguments
            try expect(recorder.summary()?.contains("Operation status: running") == true,
                       "command start is persisted before the command runs")
            return APFSGameVolume.CommandResult(status: 17, output: Data("private stdout ".utf8) + Data(secret.utf8),
                                               error: "private stderr private-token")
        })
        try expect(result.status == 17 && executed == args, "logging preserves command arguments and returned status")
        let logEvents = try events(log)
        try expect(logEvents.map { $0["event"] as? String } == ["command_start", "command_end"], "command start and end are both durable")
        try expect(logEvents.last?["code"] as? Int == 17 && logEvents.last?["stage"] as? String == "mountvol", "local event retains numeric status and stage")
        try expect(logEvents.allSatisfy { ($0["updated"] as? String) != nil && ($0["pid"] as? Int) != nil }, "local events contain timestamps and process identifiers")
        let localText = try String(contentsOf: log, encoding: .utf8)
        try expect(localText.contains("private-token") && localText.contains("private-user"), "local log retains command details needed to investigate the mount failure")
        let summary = recorder.summary() ?? ""
        try expect(summary.contains("mountvol") && summary.contains("failed") && summary.contains("hdiutil 17"), "shareable summary includes sanitized stage, outcome and code")
        for privateText in ["/Users/", "private-user", "account@example.com", "private-token", "/dev/"] {
            try expect(!summary.contains(privateText), "summary excludes local command details: " + privateText)
        }
        try expect(APFSVolumeDiagnostics(logURL: log).summary() == summary, "last operation summary survives recorder recreation")

        let clippedLog = temporary.appendingPathComponent("clipped/volume-operations.log")
        let clipped = APFSVolumeDiagnostics(logURL: clippedLog)
        _ = try clipped.run(["info"], using: { _ in
            .init(status: 0, output: Data(repeating: 65, count: 10_000), error: String(repeating: "B", count: 10_000))
        })
        let clippedDetail = try events(clippedLog).last?["detail"] as? [String: Any]
        try expect((clippedDetail?["stdout"] as? String)?.utf8.count == 4096 &&
                   (clippedDetail?["stderr"] as? String)?.utf8.count == 4096,
                   "large command output is clipped before persistence")

        let failed = APFSVolumeDiagnostics(logURL: temporary.appendingPathComponent("failed/volume-operations.log"))
        do {
            _ = try failed.operation("remount") { () -> Int in
                throw APFSGameVolume.CommandFailure(stage: "mountvol", code: 49153, detail: secret + " private-token")
            }
            throw LauncherFailure("Expected command failure")
        } catch let failure as APFSGameVolume.CommandFailure {
            try expect(failure.stage == "mountvol" && failure.code == 49153, "logging rethrows the original typed mount failure")
        }
        try expect(failed.summary()?.contains("mountvol") == true && failed.summary()?.contains("hdiutil 49153") == true,
                   "operation failure preserves the inner command stage and status")
        try expect(failed.summary()?.contains("private-user") == false, "operation failure summary excludes raw error detail")
        var diagnostics = LauncherDiagnostics()
        diagnostics.record(.mountVolume, error: APFSGameVolume.CommandFailure(stage: "mountvol", code: 49153, detail: secret))
        let diagnosticReport = diagnostics.report(launcherVersion: "1.1.21", gameVersion: nil, realmStatus: .notLoaded, loginStatus: .checking)
        try expect(diagnosticReport.contains("Prepare APFS game volume failed (hdiutil mountvol 49153)"), "Copy diagnostics records a volume-specific stage and numeric error")
        try expect(!diagnosticReport.contains("private-user"), "Copy diagnostics does not include typed failure details")
        diagnostics.record(.mountVolume, error: APFSGameVolume.CommandFailure(stage: secret, code: 5, detail: "private-token"))
        let safeReport = diagnostics.report(launcherVersion: "1.1.21", gameVersion: nil, realmStatus: .notLoaded, loginStatus: .checking)
        try expect(safeReport.contains("hdiutil unknown 5") && !safeReport.contains("private-token") && !safeReport.contains("private-user"), "even an untrusted stage cannot leak paths into Copy diagnostics")

        let detachURL = temporary.appendingPathComponent("detach/volume-operations.log")
        let detachLog = APFSVolumeDiagnostics(logURL: detachURL)
        do {
            _ = try detachLog.operation("remount") { () -> Int in
                let result = try detachLog.run(["detach", "/dev/disk99"], using: { _ in
                    .init(status: 16, output: Data("image-only reset refused".utf8), error: "Resource busy " + secret)
                })
                throw APFSGameVolume.CommandFailure(stage: "detach", code: result.status, detail: result.error)
            }
            throw LauncherFailure("Expected detach failure")
        } catch let failure as APFSGameVolume.CommandFailure {
            try expect(failure.stage == "detach" && failure.code == 16 && failure.detail.contains("Resource busy"),
                       "normal image detach failure preserves its typed status and local explanation")
        }
        let detachEvents = try events(detachURL)
        try expect(detachEvents.map { $0["event"] as? String } == ["operation_start", "command_start", "command_end", "operation_error"],
                   "image detach is logged before execution and after its failed result")
        try expect(detachEvents.last?["stage"] as? String == "detach" && detachEvents.last?["code"] as? Int == 16,
                   "final persistent state identifies the failed detach step")
        let detachSummary = detachLog.summary() ?? ""
        try expect(detachSummary.contains("Last volume operation: detach") && detachSummary.contains("hdiutil 16") &&
                   !detachSummary.contains("/dev/") && !detachSummary.contains("private-user"),
                   "detach summary shares the whitelisted stage and numeric status without device or image paths")
        diagnostics.record(.mountVolume, error: APFSGameVolume.CommandFailure(stage: "detach", code: 16, detail: secret))
        let detachReport = diagnostics.report(launcherVersion: "1.1.21", gameVersion: nil, realmStatus: .notLoaded, loginStatus: .checking)
        try expect(detachReport.contains("hdiutil detach 16") && !detachReport.contains("private-user"),
                   "Copy diagnostics retains the sanitized detach failure stage")

        let blocked = temporary.appendingPathComponent("not-a-directory")
        try Data("keep this file".utf8).write(to: blocked)
        let unavailable = APFSVolumeDiagnostics(logURL: blocked.appendingPathComponent("volume-operations.log"))
        let success: Int = unavailable.operation("prepare") { 42 }
        try expect(success == 42, "diagnostic write failure cannot fail a successful image operation")
        let command = try unavailable.run(["info"], using: { _ in .init(status: 7, output: Data()) })
        try expect(command.status == 7 && unavailable.summary() == nil, "unavailable diagnostic folder preserves command status without inventing a summary")
        try expect(try String(contentsOf: blocked) == "keep this file", "logger does not replace an obstructing filesystem item")

        let rotatingURL = temporary.appendingPathComponent("rotation/volume-operations.log")
        try files.createDirectory(at: rotatingURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: rotatingURL)
        let largeSeed = try FileHandle(forWritingTo: rotatingURL)
        try largeSeed.truncate(atOffset: 3 * 1_048_576)
        try largeSeed.close()
        let rotating = APFSVolumeDiagnostics(logURL: rotatingURL)
        let completed: Int = rotating.operation("prepare") { 9 }
        try expect(completed == 9, "rotation does not alter operation result")
        let activeSize = (try files.attributesOfItem(atPath: rotatingURL.path)[.size] as? NSNumber)?.intValue ?? Int.max
        let previousSize = (try files.attributesOfItem(atPath: rotatingURL.appendingPathExtension("previous").path)[.size] as? NSNumber)?.intValue ?? Int.max
        try expect(activeSize > 0 && activeSize <= 1_048_576 && previousSize <= 1_048_576,
                   "active and retained logs remain bounded even after a sparse oversized seed")
        try expect(try events(rotatingURL).last?["event"] as? String == "operation_end", "active log remains parseable after rotation")
        try expect(rotating.summary()?.contains("Operation status: completed") == true, "summary remains available after log rotation")
        return checks
    }
}
