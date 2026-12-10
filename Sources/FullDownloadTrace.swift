import Foundation
import Darwin

/// Durable, bounded diagnostics for a long download. The last-state file and
/// heartbeat survive an OS termination that never reaches Swift's catch block.
final class FullDownloadTrace: @unchecked Sendable {
    struct State: Codable {
        var session: String
        var started: Date
        var updated: Date
        var phaseStarted: Date
        var outcome: String
        var phase: String
        var file: String?
        var part: Int?
        var parts: Int?
        var processedBytes: Int64?
        var totalBytes: Int64?
        var object: Int?
        var objects: Int?
        var residentBytes: UInt64
        var peakResidentBytes: UInt64
        var physicalFootprintBytes: UInt64
        var freeBytes: Int64
        var backingFreeBytes: Int64?
        var errorDomain: String?
        var errorCode: Int?
        var pid: Int32
        var architecture: String
        var osVersion: String
        var launcherVersion: String
        var gameBuild: String
        var locale: String
    }

    let previousRunWasInterrupted: Bool
    private let root: URL
    private let backingVolume: URL?
    private let logURL: URL
    private let stateURL: URL
    private let lock = NSLock()
    private var state: State
    private var timer: DispatchSourceTimer?
    private var finished = false
    private var descriptor: Int32
    private static let logLimit: off_t = 8 * 1024 * 1024

    init(in game: GameInstallation, locale: String, backingVolume: URL? = nil, heartbeatInterval: TimeInterval = 5) throws {
        root = game.root
        self.backingVolume = backingVolume
        logURL = game.logs.appendingPathComponent("full-download.log")
        stateURL = game.logs.appendingPathComponent("full-download-state.json")
        try LauncherCore.ensureMutablePath(game.logs, root: game.root)
        try FileManager.default.createDirectory(at: game.logs, withIntermediateDirectories: true)
        for file in [logURL, stateURL] { try LauncherCore.ensureMutablePath(file, root: game.root) }
        let previousState = Self.readState(at: stateURL)
        previousRunWasInterrupted = previousState?.outcome == "running"
        let now = Date()
        state = State(session: UUID().uuidString, started: now, updated: now, phaseStarted: now,
            outcome: "running", phase: "starting", residentBytes: 0, peakResidentBytes: 0,
            physicalFootprintBytes: 0, freeBytes: 0, pid: ProcessInfo.processInfo.processIdentifier,
            architecture: Self.architecture, osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            launcherVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown",
            gameBuild: game.version, locale: locale)
        descriptor = Darwin.open(logURL.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw LauncherFailure(L("Could not create the full download diagnostic log.")) }
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0, attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              attributes.st_uid == getuid(), attributes.st_nlink == 1 else {
            Darwin.close(descriptor)
            descriptor = -1
            throw LauncherFailure(L("Could not create the full download diagnostic log."))
        }
        var initialFields = ["previous_run_interrupted": String(previousRunWasInterrupted)]
        if previousRunWasInterrupted, let previousState {
            initialFields["previous_session"] = previousState.session
            initialFields["previous_phase"] = previousState.phase
            initialFields["previous_file"] = previousState.file
            initialFields["previous_peak_resident_bytes"] = String(previousState.peakResidentBytes)
            initialFields["previous_update"] = ISO8601DateFormatter().string(from: previousState.updated)
        }
        record("session_start", fields: initialFields)
        if heartbeatInterval > 0 {
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "firestorm.full-download.heartbeat", qos: .utility))
            timer.schedule(deadline: .now() + heartbeatInterval, repeating: heartbeatInterval)
            timer.setEventHandler { [weak self] in autoreleasepool { self?.record("heartbeat", durable: false) } }
            self.timer = timer
            timer.resume()
        }
    }

    deinit {
        timer?.cancel()
        if descriptor >= 0 { Darwin.close(descriptor) }
    }

    func phase(_ name: String, file: String? = nil, part: Int? = nil, parts: Int? = nil,
               fields: [String: String] = [:]) {
        autoreleasepool {
            lock.lock(); defer { lock.unlock() }
            guard !finished else { return }
            state.phase = name
            state.phaseStarted = Date()
            state.file = file.map(Self.safeFile)
            state.part = part; state.parts = parts
            state.object = nil; state.objects = nil
            state.processedBytes = nil; state.totalBytes = nil
            writeLocked(event: "phase_start", fields: fields, durable: true)
        }
    }

    func progress(_ bytes: Int64, total: Int64, object: Int? = nil, objects: Int? = nil) {
        lock.lock(); defer { lock.unlock() }
        state.processedBytes = bytes; state.totalBytes = total
        state.object = object; state.objects = objects
    }

    func record(_ event: String, fields: [String: String] = [:], durable: Bool = true) {
        autoreleasepool {
            lock.lock(); defer { lock.unlock() }
            guard !finished else { return }
            writeLocked(event: event, fields: fields, durable: durable)
        }
    }

    func finish(_ outcome: String, error: Error? = nil) {
        timer?.cancel()
        autoreleasepool {
            lock.lock(); defer { lock.unlock() }
            guard !finished else { return }
            state.outcome = outcome
            var fields: [String: String] = [:]
            if let error {
                let value = error as NSError
                state.errorDomain = Self.safeDomain(value.domain)
                state.errorCode = value.code
                // Raw descriptions stay only in the local diagnostic log.
                fields["error"] = String(value.localizedDescription.prefix(2000))
            }
            writeLocked(event: "session_" + outcome, fields: fields, durable: true)
            finished = true
        }
    }

    private func writeLocked(event: String, fields: [String: String], durable: Bool) {
        state.updated = Date()
        let memory = Self.memoryUsage()
        state.residentBytes = memory.resident
        state.physicalFootprintBytes = memory.footprint
        state.peakResidentBytes = max(state.peakResidentBytes, memory.resident)
        state.freeBytes = VolumeCapacity.availableBytes(at: root) ?? -1
        state.backingFreeBytes = backingVolume.map { VolumeCapacity.availableBytes(at: $0) ?? -1 }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        // A failed log append must not discard downloaded game data. Keeping a
        // separate atomic state snapshot still provides the last known phase.
        if let bytes = try? encoder.encode(state) {
            try? bytes.write(to: stateURL, options: .atomic)
            var object = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] ?? [:]
            object["event"] = String(event.prefix(80))
            object["elapsed_seconds"] = Date().timeIntervalSince(state.started)
            object["phase_seconds"] = Date().timeIntervalSince(state.phaseStarted)
            object["detail"] = fields.keys.sorted().prefix(32).reduce(into: [String: String]()) { detail, key in
                detail[String(key.prefix(80))] = String(fields[key]!.prefix(2000))
            }
            if var line = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
                line.append(0x0a)
                var attributes = stat()
                if fstat(descriptor, &attributes) == 0, attributes.st_size + off_t(line.count) > Self.logLimit {
                    let previous = logURL.appendingPathExtension("previous")
                    do {
                        try LauncherCore.ensureMutablePath(previous, root: root)
                        if FileManager.default.fileExists(atPath: previous.path) {
                            try FileManager.default.removeItem(at: previous)
                        }
                        try FileManager.default.copyItem(at: logURL, to: previous)
                    } catch { /* Keep the current log bounded even if rotation fails. */ }
                    _ = ftruncate(descriptor, 0)
                }
                line.withUnsafeBytes { buffer in
                    guard let pointer = buffer.baseAddress else { return }
                    var offset = 0
                    while offset < buffer.count {
                        let count = Darwin.write(descriptor, pointer.advanced(by: offset), buffer.count - offset)
                        if count < 0 && errno == EINTR { continue }
                        guard count > 0 else { break }
                        offset += count
                    }
                }
                if durable { _ = fsync(descriptor) }
            }
        }
    }

    static func summary(in game: GameInstallation) -> String? {
        guard let state = readState(at: game.logs.appendingPathComponent("full-download-state.json")) else { return nil }
        var lines = [
            "Session: \(state.session)",
            "Status: \(state.outcome == "running" ? "No completion recorded (active or interrupted)" : state.outcome)",
            "Last phase: \(state.phase)",
            "Last update: \(ISO8601DateFormatter().string(from: state.updated))",
            "Memory: resident=\(state.residentBytes), peak=\(state.peakResidentBytes), footprint=\(state.physicalFootprintBytes) bytes",
            "Free disk space: \(state.freeBytes) bytes"
        ]
        if let free = state.backingFreeBytes { lines.append("Backing drive free disk space: \(free) bytes") }
        if let file = state.file { lines.append("Archive: " + safeFile(file)) }
        if let part = state.part, let total = state.parts { lines.append("Part: \(part)/\(total)") }
        if let object = state.object, let total = state.objects { lines.append("Object: \(object)/\(total)") }
        if let bytes = state.processedBytes, let total = state.totalBytes { lines.append("Bytes: \(bytes)/\(total)") }
        if let domain = state.errorDomain, let code = state.errorCode { lines.append("Error: \(safeDomain(domain)) \(code)") }
        return lines.joined(separator: "\n")
    }

    private static func readState(at url: URL) -> State? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 65537), data.count <= 65536 else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        guard let state = try? decoder.decode(State.self, from: data),
              UUID(uuidString: state.session) != nil,
              ["running", "completed", "paused", "failed"].contains(state.outcome),
              !state.phase.isEmpty, state.phase.utf8.count <= 64,
              state.phase.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }) else { return nil }
        return state
    }

    private static func safeFile(_ value: String) -> String {
        let name = (value as NSString).lastPathComponent
        guard !name.isEmpty, name.utf8.count <= 180,
              name.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }) else { return "Unknown" }
        return name
    }

    private static func safeDomain(_ domain: String) -> String {
        switch domain {
        case NSCocoaErrorDomain, "Cocoa": return "Cocoa"
        case NSPOSIXErrorDomain, "POSIX": return "POSIX"
        case NSURLErrorDomain, "URL": return "URL"
        default: return "Launcher"
        }
    }

    static func memoryUsage() -> (resident: UInt64, footprint: UInt64) {
        var basic = mach_task_basic_info()
        var basicCount = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let basicResult = withUnsafeMutablePointer(to: &basic) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &basicCount)
            }
        }
        var vm = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let vmResult = withUnsafeMutablePointer(to: &vm) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &vmCount)
            }
        }
        return (basicResult == KERN_SUCCESS ? basic.resident_size : 0, vmResult == KERN_SUCCESS ? vm.phys_footprint : 0)
    }

    private static var architecture: String {
        #if arch(arm64)
        "arm64"
        #elseif arch(x86_64)
        "x86_64"
        #else
        "unknown"
        #endif
    }
}
