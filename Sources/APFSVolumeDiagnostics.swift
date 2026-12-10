import Foundation
import Darwin

/// Local command details are kept in a bounded private log. The separately
/// persisted summary contains fixed stage names and numeric status codes only.
final class APFSVolumeDiagnostics: @unchecked Sendable {
    struct SummaryState: Codable {
        let stage: String
        let outcome: String
        let code: Int?
        let domain: String?
        let updated: Date
    }

    static var defaultLogURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Firestorm Launcher", isDirectory: true)
            .appendingPathComponent("volume-operations.log")
    }
    let logURL: URL
    private var stateURL: URL { logURL.deletingLastPathComponent().appendingPathComponent("volume-operation-state.json") }
    private let lock = NSLock()
    private static let limit = 1_048_576

    init(logURL: URL = APFSVolumeDiagnostics.defaultLogURL) { self.logURL = logURL }

    func operation<T>(_ stage: String, perform: () throws -> T) rethrows -> T {
        let started = Date()
        append(event: "operation_start", stage: stage, outcome: "running")
        do {
            let value = try perform()
            append(event: "operation_end", stage: stage, outcome: "completed",
                   fields: ["elapsed_seconds": Date().timeIntervalSince(started)])
            return value
        } catch {
            let failure = Self.failure(error, fallbackStage: stage)
            append(event: "operation_error", stage: failure.stage, outcome: "failed", code: failure.code,
                   domain: failure.domain, fields: ["elapsed_seconds": Date().timeIntervalSince(started),
                                                   "error": Self.clipped(error.localizedDescription)])
            throw error
        }
    }

    func run(_ arguments: [String], using runner: APFSGameVolume.Runner) throws -> APFSGameVolume.CommandResult {
        let stage = Self.safeStage(arguments.first ?? "unknown")
        let started = Date()
        let details: [String: Any] = ["arguments": arguments.prefix(24).map(Self.clipped)]
        append(event: "command_start", stage: stage, outcome: "running", fields: details)
        do {
            let result = try runner(arguments)
            append(event: "command_end", stage: stage, outcome: result.status == 0 ? "completed" : "failed",
                   code: Int(result.status), domain: "hdiutil", fields: [
                    "elapsed_seconds": Date().timeIntervalSince(started),
                    "stdout": String(decoding: result.output.prefix(4096), as: UTF8.self),
                    "stderr": Self.clipped(result.error)
                   ])
            return result
        } catch {
            let failure = Self.failure(error, fallbackStage: stage)
            append(event: "command_error", stage: failure.stage, outcome: "failed", code: failure.code,
                   domain: failure.domain, fields: ["elapsed_seconds": Date().timeIntervalSince(started),
                                                   "error": Self.clipped(error.localizedDescription)])
            throw error
        }
    }

    func summary() -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let handle = try? FileHandle(forReadingFrom: stateURL) else { return nil }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: 8193), bytes.count <= 8192 else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let state = try? decoder.decode(SummaryState.self, from: bytes),
              ["running", "completed", "failed"].contains(state.outcome) else { return nil }
        var lines = [
            "Last volume operation: " + Self.safeStage(state.stage),
            "Operation status: " + state.outcome,
            "Operation update: " + ISO8601DateFormatter().string(from: state.updated)
        ]
        if let code = state.code { lines.append("Operation code: \(Self.safeDomain(state.domain ?? "Launcher")) \(code)") }
        return lines.joined(separator: "\n")
    }

    static func safeStage(_ stage: String) -> String {
        ["prepare", "remount", "create", "info", "attach", "mountvol", "detach", "remove_image"].contains(stage) ? stage : "unknown"
    }

    private static func failure(_ error: Error, fallbackStage: String) -> (stage: String, code: Int, domain: String) {
        if let failure = error as? APFSGameVolume.CommandFailure {
            return (safeStage(failure.stage), Int(failure.code), "hdiutil")
        }
        let error = error as NSError
        return (safeStage(fallbackStage), error.code, safeDomain(error.domain))
    }

    private static func safeDomain(_ value: String) -> String {
        switch value {
        case "hdiutil": return "hdiutil"
        case NSCocoaErrorDomain, "Cocoa": return "Cocoa"
        case NSPOSIXErrorDomain, "POSIX": return "POSIX"
        case NSURLErrorDomain, "URL": return "URL"
        default: return "Launcher"
        }
    }

    private static func clipped(_ value: String) -> String {
        String(decoding: value.utf8.prefix(4096), as: UTF8.self)
    }

    private func append(event: String, stage: String, outcome: String, code: Int? = nil,
                        domain: String? = nil, fields: [String: Any] = [:]) {
        lock.lock(); defer { lock.unlock() }
        // Diagnostic I/O is deliberately best effort and never changes the
        // success/failure of an image operation or its recoverable image files.
        do {
            let folder = logURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { return }
            let descriptor = Darwin.open(logURL.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { return }
            defer { Darwin.close(descriptor) }
            var attributes = stat()
            guard fstat(descriptor, &attributes) == 0,
                  attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  attributes.st_uid == getuid(), attributes.st_nlink == 1,
                  flock(descriptor, LOCK_EX) == 0 else { return }
            defer { _ = flock(descriptor, LOCK_UN) }
            let now = Date()
            let state = SummaryState(stage: Self.safeStage(stage), outcome: outcome, code: code,
                                     domain: domain.map(Self.safeDomain), updated: now)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            let bytes = try encoder.encode(state)
            try bytes.write(to: stateURL, options: .atomic)
            var entry = (try JSONSerialization.jsonObject(with: bytes)) as? [String: Any] ?? [:]
            entry["event"] = event
            entry["pid"] = ProcessInfo.processInfo.processIdentifier
            entry["detail"] = fields
            var line = try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys])
            line.append(0x0a)
            guard line.count <= Self.limit else { return }
            if attributes.st_size + off_t(line.count) > Self.limit {
                // Retain at most one bounded previous log, even if an older
                // application version left an unexpectedly large active file.
                let input = try FileHandle(forReadingFrom: logURL)
                defer { try? input.close() }
                try input.seek(toOffset: UInt64(max(0, attributes.st_size - off_t(Self.limit))))
                let previous = try input.read(upToCount: Self.limit) ?? Data()
                try previous.write(to: logURL.appendingPathExtension("previous"), options: .atomic)
                guard ftruncate(descriptor, 0) == 0 else { return }
            }
            line.withUnsafeBytes { buffer in
                guard let start = buffer.baseAddress else { return }
                var offset = 0
                while offset < buffer.count {
                    let written = Darwin.write(descriptor, start.advanced(by: offset), buffer.count - offset)
                    if written < 0 && errno == EINTR { continue }
                    guard written > 0 else { break }
                    offset += written
                }
            }
            _ = fsync(descriptor)
        } catch { return }
    }
}
