import Foundation
import Darwin

/// Uses synthetic installations and bounded temporary files. These checks do
/// not install a game, contact Firestorm, or read the user's real game logs.
enum FullDownloadTraceTests {
    static func run() throws -> Int {
        var checks = 0
        func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
            checks += 1
            if try !condition() { throw LauncherFailure("Full download trace test failed: " + message) }
        }
        let files = FileManager.default
        let temporary = files.temporaryDirectory.appendingPathComponent("firestorm-trace-tests-" + UUID().uuidString)
        try files.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: temporary) }
        let localDirectory = temporary.appendingPathComponent("local-diagnostics", isDirectory: true)
        func game(_ name: String) throws -> GameInstallation {
            let root = temporary.appendingPathComponent(name)
            let product = root.appendingPathComponent("_midnight_")
            try files.createDirectory(at: product, withIntermediateDirectories: true)
            return GameInstallation(root: root, product: product,
                app: product.appendingPathComponent("World of Warcraft.app"), version: GameInstallation.supportedVersion)
        }
        func stateURL(_ game: GameInstallation) -> URL { FullDownloadTrace.stateURL(for: game.root, localDirectory: localDirectory) }
        func readState(_ game: GameInstallation) throws -> FullDownloadTrace.State {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(FullDownloadTrace.State.self, from: Data(contentsOf: stateURL(game)))
        }
        func writeState(_ state: FullDownloadTrace.State, in game: GameInstallation) throws {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(state).write(to: stateURL(game), options: .atomic)
        }
        func events(_ game: GameInstallation) throws -> [[String: Any]] {
            let data = try Data(contentsOf: FullDownloadTrace.logURL(for: game.root, localDirectory: localDirectory))
            return try data.split(separator: 0x0a).map { line in
                guard let object = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else {
                    throw LauncherFailure("Diagnostic log entry is not a JSON object")
                }
                return object
            }
        }

        let active = try game("active")
        let trace = try FullDownloadTrace(in: active, locale: "ruRU", backingVolume: temporary, heartbeatInterval: 0, localDirectory: localDirectory)
        try expect(!trace.previousRunWasInterrupted, "first run does not report an interruption")
        let initial = try readState(active)
        try expect(UUID(uuidString: initial.session) != nil, "session identity is durable")
        try expect(initial.outcome == "running" && initial.phase == "starting", "initial state is durable before any transfer")
        try expect(initial.gameBuild == GameInstallation.supportedVersion && initial.locale == "ruRU", "build and language identify the traced operation")
        try expect(initial.pid == ProcessInfo.processInfo.processIdentifier, "state records the process to correlate OS termination reports")
        try expect(["arm64", "x86_64"].contains(initial.architecture), "process architecture recorded")
        try expect(initial.residentBytes > 0 && initial.peakResidentBytes >= initial.residentBytes, "resident memory and peak are sampled")
        try expect(initial.physicalFootprintBytes > 0, "physical footprint is sampled")
        try expect(initial.freeBytes == -1 || initial.freeBytes >= 0, "free space is sampled or explicitly unavailable")
        try expect(initial.backingFreeBytes != nil && initial.backingFreeBytes! >= -1, "the sparse image backing volume has its own durable capacity sample")
        trace.phase("archive_conversion", file: "/private/secret-account/game/part.003.cpatch", part: 3, parts: 140,
                    fields: ["attempt": "2", "private_path": "/private/secret-account/game"])
        trace.progress(1234, total: 9000, object: 7, objects: 80)
        trace.record("checkpoint")
        let conversion = try readState(active)
        try expect(conversion.session == initial.session && conversion.phase == "archive_conversion", "phase transition remains in the same session")
        try expect(conversion.file == "part.003.cpatch" && conversion.part == 3 && conversion.parts == 140, "archive progress persists only the basename")
        try expect(conversion.processedBytes == 1234 && conversion.totalBytes == 9000 && conversion.object == 7 && conversion.objects == 80, "byte and object progress survive loss of the process")
        let activeSummary = FullDownloadTrace.summary(in: active, localDirectory: localDirectory) ?? ""
        try expect(activeSummary.contains("No completion recorded (active or interrupted)"), "an unfinished snapshot does not claim a specific termination cause")
        try expect(activeSummary.contains("Part: 3/140") && activeSummary.contains("Object: 7/80") && activeSummary.contains("Bytes: 1234/9000"), "shareable summary includes useful progress")
        try expect(activeSummary.contains("Backing drive free disk space:") && !activeSummary.contains(temporary.path), "the image backing-capacity summary excludes its private location")
        try expect(!activeSummary.contains("secret-account") && !activeSummary.contains("/private/"), "summary excludes raw archive paths and local event details")
        trace.phase("publication")
        let publication = try readState(active)
        try expect(publication.file == nil && publication.processedBytes == nil && publication.object == nil, "phase changes do not mislabel old archive progress as current")
        trace.finish("completed")
        let completedSummary = FullDownloadTrace.summary(in: active, localDirectory: localDirectory) ?? ""
        try expect(completedSummary.contains("Status: completed"), "completed outcome persists")
        trace.finish("failed", error: NSError(domain: NSPOSIXErrorDomain, code: 5))
        trace.record("late_record")
        try expect(try readState(active).outcome == "completed", "late callbacks cannot overwrite a completed outcome")
        try expect(try events(active).last?["event"] as? String == "session_completed", "completion is the last durable event")

        let lifecycle = try game("lifecycle")
        var interruptedSession = ""
        do {
            let abandoned = try FullDownloadTrace(in: lifecycle, locale: "enUS", heartbeatInterval: 0, localDirectory: localDirectory)
            abandoned.phase("archive_download", file: "part.001.cpatch", part: 1, parts: 140)
            interruptedSession = try readState(lifecycle).session
            // Deinitialization intentionally leaves an unfinished run, as a
            // process kill would: no inferred error or OOM code is invented.
        }
        do {
            let resumed = try FullDownloadTrace(in: lifecycle, locale: "enUS", heartbeatInterval: 0, localDirectory: localDirectory)
            try expect(resumed.previousRunWasInterrupted, "unfinished previous run is detected when resuming")
            try expect(try readState(lifecycle).session != interruptedSession, "a resumed launch creates a new diagnostic session")
            resumed.finish("paused")
        }
        for outcome in ["completed", "paused", "failed"] {
            do {
                let next = try FullDownloadTrace(in: lifecycle, locale: "enUS", heartbeatInterval: 0, localDirectory: localDirectory)
                try expect(!next.previousRunWasInterrupted, "an explicit outcome is not reported as an interrupted process")
                next.finish(outcome)
            }
            try expect(try readState(lifecycle).outcome == outcome, "explicit " + outcome + " outcome is persisted")
            try expect(FullDownloadTrace.summary(in: lifecycle, localDirectory: localDirectory)?.contains("Status: " + outcome) == true, "summary distinguishes " + outcome)
        }

        let privacy = try game("privacy")
        let privateTrace = try FullDownloadTrace(in: privacy, locale: "enUS", heartbeatInterval: 0, localDirectory: localDirectory)
        privateTrace.phase("archive_verification", file: "/Users/private-user/Documents/part.099.cpatch", part: 99, parts: 140)
        let privateError = NSError(domain: "/Users/private-user/secret-domain", code: 4321,
            userInfo: [NSLocalizedDescriptionKey: "account@example.com private-token /Users/private-user/secret-client"])
        privateTrace.finish("failed", error: privateError)
        let privateSummary = FullDownloadTrace.summary(in: privacy, localDirectory: localDirectory) ?? ""
        try expect(privateSummary.contains("Archive: part.099.cpatch") && privateSummary.contains("Error: Launcher 4321"), "summary retains a sanitized filename and numeric error")
        for secret in ["/Users/", "private-user", "account@example.com", "private-token", "secret-domain"] {
            try expect(!privateSummary.contains(secret), "summary omits private text: " + secret)
        }
        var mutated = try readState(privacy)
        mutated.file = "/Users/another-user/account@example.com"
        mutated.errorDomain = "secret-domain"
        try writeState(mutated, in: privacy)
        let sanitized = FullDownloadTrace.summary(in: privacy, localDirectory: localDirectory) ?? ""
        try expect(sanitized.contains("Archive: Unknown") && sanitized.contains("Error: Launcher 4321"), "summary sanitizes persisted state rather than trusting its strings")
        for secret in ["another-user", "account@example.com", "secret-domain"] {
            try expect(!sanitized.contains(secret), "edited state cannot leak private summary text: " + secret)
        }
        mutated.phase = "phase\nInjected: /Users/private-user"
        try writeState(mutated, in: privacy)
        try expect(FullDownloadTrace.summary(in: privacy, localDirectory: localDirectory) == nil, "untrusted phase text cannot inject summary lines")
        mutated.phase = "archive_verification"
        mutated.session = "not-a-session\nprivate-token"
        try writeState(mutated, in: privacy)
        try expect(FullDownloadTrace.summary(in: privacy, localDirectory: localDirectory) == nil, "malformed session identifiers are rejected")
        let oversized = try FileHandle(forWritingTo: stateURL(privacy))
        try oversized.truncate(atOffset: 65_537)
        try oversized.close()
        try expect(FullDownloadTrace.summary(in: privacy, localDirectory: localDirectory) == nil, "oversized persisted state is rejected within a fixed read bound")

        let heartbeatGame = try game("heartbeat")
        let heartbeat = try FullDownloadTrace(in: heartbeatGame, locale: "enUS", heartbeatInterval: 0.05, localDirectory: localDirectory)
        heartbeat.phase("archive_conversion", file: "part.010.cpatch", part: 10, parts: 140)
        heartbeat.progress(600, total: 1000, object: 9, objects: 20)
        let deadline = Date().addingTimeInterval(3)
        var heartbeatPersisted = false
        repeat {
            if let state = try? readState(heartbeatGame), state.processedBytes == 600,
               let log = try? events(heartbeatGame), log.contains(where: { $0["event"] as? String == "heartbeat" }) {
                heartbeatPersisted = true
                break
            }
            usleep(10_000)
        } while Date() < deadline
        heartbeat.finish("paused")
        try expect(heartbeatPersisted, "background heartbeat persists progress even without a normal transfer checkpoint")
        try expect(try readState(heartbeatGame).outcome == "paused", "heartbeat cannot overwrite a terminal outcome")

        let rotationGame = try game("rotation")
        let log = FullDownloadTrace.logURL(for: rotationGame.root, localDirectory: localDirectory)
        try files.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old-session-marker\n".utf8).write(to: log)
        let sparseSeedSize: UInt64 = 8 * 1024 * 1024 + 73
        let seed = try FileHandle(forWritingTo: log)
        try seed.truncate(atOffset: sparseSeedSize)
        try seed.close()
        let rotating = try FullDownloadTrace(in: rotationGame, locale: "enUS", heartbeatInterval: 0, localDirectory: localDirectory)
        rotating.phase("archive_download", file: "part.001.cpatch")
        rotating.finish("paused")
        let size = (try files.attributesOfItem(atPath: log.path)[.size] as? NSNumber)?.uint64Value ?? UInt64.max
        let previous = log.appendingPathExtension("previous")
        let previousSize = (try files.attributesOfItem(atPath: previous.path)[.size] as? NSNumber)?.uint64Value ?? 0
        try expect(size > 0 && size <= 8 * 1024 * 1024, "active log is bounded after rotating an oversized seeded file")
        try expect(previousSize == 8 * 1024 * 1024, "rotation retains a bounded tail of the prior diagnostic session")
        let archived = try FileHandle(forReadingFrom: previous)
        let marker = try archived.read(upToCount: 19)
        try archived.close()
        try expect(marker == Data(repeating: 0, count: 19), "rotation retains the bounded tail without loading the oversized log into memory")
        try expect(try events(rotationGame).last?["event"] as? String == "session_paused", "new log remains parseable after rotation")
        try expect(try readState(rotationGame).outcome == "paused", "atomic state snapshot remains available after log rotation")

        let disconnected = try game("disconnected")
        try files.createDirectory(at: disconnected.logs, withIntermediateDirectories: true)
        let disconnectTrace = try FullDownloadTrace(in: disconnected, locale: "ruRU", heartbeatInterval: 0,
                                                   localDirectory: localDirectory)
        disconnectTrace.phase("resume_verify_parallel", part: 10, parts: 86)
        let mirrorLog = disconnected.logs.appendingPathComponent("full-download.log")
        try expect(files.fileExists(atPath: mirrorLog.path), "an existing game log folder receives a compatibility mirror")
        let detachedRoot = temporary.appendingPathComponent("detached-game")
        try files.moveItem(at: disconnected.root, to: detachedRoot)
        let diskError = NSError(domain: NSPOSIXErrorDomain, code: Int(EIO),
                               userInfo: [NSLocalizedDescriptionKey: "private-token device read failed"])
        let cocoaError = NSError(domain: NSCocoaErrorDomain, code: 256,
                                userInfo: [NSUnderlyingErrorKey: diskError,
                                           NSFilePathErrorKey: "/Users/private-user/secret-client/data.011"])
        disconnectTrace.finish("failed", error: cocoaError)
        try expect(!files.fileExists(atPath: disconnected.root.path), "failure logging never recreates a disappeared game mount path")
        let detachedState = try readState(disconnected)
        try expect(detachedState.outcome == "failed" && detachedState.errorCode == 256,
                   "failure outcome survives disappearance of the entire game volume")
        try expect(detachedState.underlyingErrors?.first?.domain == "POSIX" && detachedState.underlyingErrors?.first?.code == Int(EIO),
                   "the persistent state retains bounded underlying numeric error codes")
        let detachedSummary = FullDownloadTrace.summary(for: disconnected.root, localDirectory: localDirectory) ?? ""
        try expect(detachedSummary.contains("Error: Cocoa 256") && detachedSummary.contains("Underlying error: POSIX 5"),
                   "a summary remains readable without constructing or inspecting the unavailable client")
        try expect(!detachedSummary.contains("private-user") && !detachedSummary.contains("private-token"),
                   "unmounted-volume summary excludes raw paths and underlying error descriptions")
        let detachedEvents = try events(disconnected)
        let detail = detachedEvents.last?["detail"] as? [String: String]
        try expect(detail?["error_file"] == "/Users/private-user/secret-client/data.011" && detail?["underlying_error_1"]?.contains("private-token") == true,
                   "private local events preserve the failed file and underlying description for investigation")
        let savedMirror = detachedRoot.appendingPathComponent("_midnight_/Logs/full-download.log")
        let mirrorEvents = try Data(contentsOf: savedMirror).split(separator: 0x0a)
        try expect(mirrorEvents.count == 2, "a disconnected compatibility mirror is not updated through a stale path")
        let resumedWithoutVolume = try FullDownloadTrace(in: disconnected, locale: "ruRU", heartbeatInterval: 0,
                                                        localDirectory: localDirectory)
        resumedWithoutVolume.phase("inspect_client")
        resumedWithoutVolume.finish("failed", error: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)))
        try expect(!files.fileExists(atPath: disconnected.root.path), "initializing early diagnostics does not require the game volume")
        try expect(try readState(disconnected).phase == "inspect_client", "preflight client failures can persist their exact phase")
        let permissions = try files.attributesOfItem(atPath: stateURL(disconnected).path)[.posixPermissions] as? NSNumber
        try expect(permissions?.intValue == 0o600, "persistent state files are private")
        try expect(FullDownloadTrace.logURL(for: active.root, localDirectory: localDirectory) != FullDownloadTrace.logURL(for: disconnected.root, localDirectory: localDirectory),
                   "separate installations have isolated local journals")
        let noLogs = try game("no-game-log-folder")
        let noLogsTrace = try FullDownloadTrace(in: noLogs, locale: "enUS", heartbeatInterval: 0,
                                              localDirectory: localDirectory)
        noLogsTrace.finish("paused")
        try expect(!files.fileExists(atPath: noLogs.logs.path), "diagnostics never create compatibility log directories")
        return checks
    }
}
