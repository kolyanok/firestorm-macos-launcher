import Foundation
import Darwin
import CryptoKit

/// Durable, bounded diagnostics for a long download. The last-state file and
/// heartbeat survive an OS termination that never reaches Swift's catch block.
final class FullDownloadTrace: @unchecked Sendable {
    struct FailureCode: Codable {
        let domain: String
        let code: Int
    }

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
        var underlyingErrors: [FailureCode]?
        var pid: Int32
        var architecture: String
        var osVersion: String
        var launcherVersion: String
        var launcherBuild: String?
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
    private var mirror: Mirror?
    private static let logLimit: off_t = 8 * 1024 * 1024

    /// The per-installation journal is outside the game image, so an image
    /// disconnect cannot erase the failure that explains the interrupted job.
    static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Firestorm Launcher/FullDownloads", isDirectory: true)
    }

    private static func directory(for root: URL, localDirectory: URL?) -> URL {
        let key = SHA256.hash(data: Data(root.standardizedFileURL.path.utf8)).prefix(12)
            .map { String(format: "%02x", $0) }.joined()
        return (localDirectory ?? defaultDirectory).appendingPathComponent(key, isDirectory: true)
    }

    static func logURL(for root: URL, localDirectory: URL? = nil) -> URL {
        directory(for: root, localDirectory: localDirectory).appendingPathComponent("full-download.log")
    }

    static func stateURL(for root: URL, localDirectory: URL? = nil) -> URL {
        directory(for: root, localDirectory: localDirectory).appendingPathComponent("full-download-state.json")
    }

    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        init?(_ url: URL, directory: Bool) {
            var value = stat()
            guard lstat(url.path, &value) == 0,
                  value.st_mode & mode_t(S_IFMT) == mode_t(directory ? S_IFDIR : S_IFREG) else { return nil }
            device = value.st_dev; inode = value.st_ino
        }
    }

    private struct Mirror {
        let root: URL
        let rootIdentity: Identity
        let folder: URL
        let folderIdentity: Identity
        let descriptor: Int32
        var logURL: URL { folder.appendingPathComponent("full-download.log") }
        var stateURL: URL { folder.appendingPathComponent("full-download-state.json") }
        var isAvailable: Bool {
            Identity(root, directory: true) == rootIdentity && Identity(folder, directory: true) == folderIdentity
        }
    }

    init(in game: GameInstallation, locale: String, backingVolume: URL? = nil,
         heartbeatInterval: TimeInterval = 5, localDirectory: URL? = nil) throws {
        root = game.root
        self.backingVolume = backingVolume
        logURL = Self.logURL(for: game.root, localDirectory: localDirectory)
        stateURL = Self.stateURL(for: game.root, localDirectory: localDirectory)
        let folder = logURL.deletingLastPathComponent()
        let base = localDirectory ?? Self.defaultDirectory
        try LauncherCore.ensureMutablePath(folder, root: base.deletingLastPathComponent())
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        var folderAttributes = stat()
        guard lstat(folder.path, &folderAttributes) == 0,
              folderAttributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR), folderAttributes.st_uid == getuid() else {
            throw LauncherFailure(L("Could not create the full download diagnostic log."))
        }
        let previousState = Self.readState(at: stateURL) ?? Self.readState(at: game.logs.appendingPathComponent("full-download-state.json"))
        previousRunWasInterrupted = previousState?.outcome == "running"
        let now = Date()
        state = State(session: UUID().uuidString, started: now, updated: now, phaseStarted: now,
            outcome: "running", phase: "starting", residentBytes: 0, peakResidentBytes: 0,
            physicalFootprintBytes: 0, freeBytes: 0, pid: ProcessInfo.processInfo.processIdentifier,
            architecture: Self.architecture, osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            launcherVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown",
            launcherBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
            gameBuild: game.version, locale: locale)
        descriptor = Self.openPrivateLog(logURL)
        guard descriptor >= 0 else { throw LauncherFailure(L("Could not create the full download diagnostic log.")) }
        // Only mirror an already-existing log directory whose original inode
        // remains on the mounted game volume. Never create a stale /Volumes tree.
        if let rootIdentity = Identity(game.root, directory: true),
           let folderIdentity = Identity(game.logs, directory: true),
           (try? LauncherCore.ensureMutablePath(game.logs, root: game.root)) != nil {
            let fd = Self.openPrivateLog(game.logs.appendingPathComponent("full-download.log"))
            if fd >= 0 {
                mirror = Mirror(root: game.root, rootIdentity: rootIdentity, folder: game.logs,
                                folderIdentity: folderIdentity, descriptor: fd)
            }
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
        if let mirror { Darwin.close(mirror.descriptor) }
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
                state.underlyingErrors = Self.errorChain(value).dropFirst().map { FailureCode(domain: Self.safeDomain($0.domain), code: $0.code) }
                // Raw descriptions stay only in the local diagnostic log.
                for (index, item) in Self.errorChain(value).enumerated() {
                    fields[index == 0 ? "error" : "underlying_error_\(index)"] = String(item.localizedDescription.prefix(2000))
                    if let path = item.userInfo[NSFilePathErrorKey] as? String {
                        fields[index == 0 ? "error_file" : "underlying_file_\(index)"] = String(path.prefix(2000))
                    }
                }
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
        // Diagnostic failures never replace the download's actual result.
        if let bytes = try? encoder.encode(state) {
            var object = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] ?? [:]
            object["event"] = String(event.prefix(80))
            object["elapsed_seconds"] = Date().timeIntervalSince(state.started)
            object["phase_seconds"] = Date().timeIntervalSince(state.phaseStarted)
            object["detail"] = fields.keys.sorted().prefix(32).reduce(into: [String: String]()) { detail, key in
                detail[String(key.prefix(80))] = String(fields[key]!.prefix(2000))
            }
            if var line = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
                line.append(0x0a)
                _ = Self.writeSink(logURL: logURL, stateURL: stateURL, descriptor: descriptor,
                                   stateBytes: bytes, line: line, durable: durable)
                if let copy = mirror, copy.isAvailable {
                    if !Self.writeSink(logURL: copy.logURL, stateURL: copy.stateURL, descriptor: copy.descriptor,
                                       stateBytes: bytes, line: line, durable: durable) {
                        Darwin.close(copy.descriptor); mirror = nil
                    }
                }
            }
        }
    }

    private static func openPrivateLog(_ url: URL) -> Int32 {
        let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return -1 }
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0,
              attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              attributes.st_uid == getuid(), attributes.st_nlink == 1 else {
            Darwin.close(descriptor); return -1
        }
        _ = fchmod(descriptor, 0o600)
        return descriptor
    }

    private static func writePrivate(_ bytes: Data, to url: URL) throws {
        let folder = url.deletingLastPathComponent()
        var existing = stat()
        if lstat(url.path, &existing) == 0 {
            guard existing.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  existing.st_uid == getuid(), existing.st_nlink == 1 else {
                throw LauncherFailure("Unsafe diagnostic state file.")
            }
        } else if errno != ENOENT { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let temp = folder.appendingPathComponent(".trace-" + UUID().uuidString)
        let fd = Darwin.open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { Darwin.close(fd); try? FileManager.default.removeItem(at: temp) }
        let success = bytes.withUnsafeBytes { buffer -> Bool in
            guard let start = buffer.baseAddress else { return true }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(fd, start.advanced(by: offset), buffer.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }; offset += count
            }
            return true
        }
        guard success, fsync(fd) == 0, rename(temp.path, url.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private static func writeSink(logURL: URL, stateURL: URL, descriptor: Int32,
                                  stateBytes: Data, line: Data, durable: Bool) -> Bool {
        guard line.count <= Int(logLimit), flock(descriptor, LOCK_EX) == 0 else { return false }
        defer { _ = flock(descriptor, LOCK_UN) }
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0,
              Identity(logURL, directory: false)?.device == attributes.st_dev,
              Identity(logURL, directory: false)?.inode == attributes.st_ino else { return false }
        try? writePrivate(stateBytes, to: stateURL)
        if attributes.st_size + off_t(line.count) > logLimit {
            // Retain a bounded tail of the prior file without loading it whole.
            if let input = try? FileHandle(forReadingFrom: logURL) {
                defer { try? input.close() }
                if (try? input.seek(toOffset: UInt64(max(0, attributes.st_size - logLimit)))) != nil,
                   let previous = try? input.read(upToCount: Int(logLimit)) {
                    try? writePrivate(previous, to: logURL.appendingPathExtension("previous"))
                }
            }
            guard ftruncate(descriptor, 0) == 0 else { return false }
        }
        let wrote = line.withUnsafeBytes { buffer -> Bool in
            guard let pointer = buffer.baseAddress else { return true }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(descriptor, pointer.advanced(by: offset), buffer.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }; offset += count
            }
            return true
        }
        if durable { _ = fsync(descriptor) }
        return wrote
    }

    private static func errorChain(_ error: NSError) -> [NSError] {
        var chain: [NSError] = []
        var seen = Set<ObjectIdentifier>()
        var current: NSError? = error
        while let value = current, chain.count < 5, seen.insert(ObjectIdentifier(value)).inserted {
            chain.append(value)
            current = value.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return chain
    }

    static func summary(in game: GameInstallation, localDirectory: URL? = nil) -> String? {
        // If a local state exists but is invalid, do not silently substitute an
        // older legacy state that could claim a different outcome.
        let local = stateURL(for: game.root, localDirectory: localDirectory)
        if FileManager.default.fileExists(atPath: local.path) {
            return readState(at: local).map(summary)
        }
        return readState(at: game.logs.appendingPathComponent("full-download-state.json")).map(summary)
    }

    static func summary(for root: URL, localDirectory: URL? = nil) -> String? {
        readState(at: stateURL(for: root, localDirectory: localDirectory)).map(summary)
    }

    private static func summary(_ state: State) -> String {
        var lines = [
            "Session: \(state.session)",
            "Status: \(state.outcome == "running" ? "No completion recorded (active or interrupted)" : state.outcome)",
            "Last phase: \(state.phase)",
            "Last update: \(ISO8601DateFormatter().string(from: state.updated))",
            "Memory: resident=\(state.residentBytes), peak=\(state.peakResidentBytes), footprint=\(state.physicalFootprintBytes) bytes",
            "Free disk space: \(state.freeBytes) bytes"
        ]
        if let build = state.launcherBuild {
            let safe = !build.isEmpty && build.utf8.count <= 12 && build.utf8.allSatisfy { (48...57).contains($0) }
            lines.append("Launcher build: " + (safe ? build : "Unknown"))
        }
        if let free = state.backingFreeBytes { lines.append("Backing drive free disk space: \(free) bytes") }
        if let file = state.file { lines.append("Archive: " + safeFile(file)) }
        if let part = state.part, let total = state.parts { lines.append("Part: \(part)/\(total)") }
        if let object = state.object, let total = state.objects { lines.append("Object: \(object)/\(total)") }
        if let bytes = state.processedBytes, let total = state.totalBytes { lines.append("Bytes: \(bytes)/\(total)") }
        if let domain = state.errorDomain, let code = state.errorCode { lines.append("Error: \(safeDomain(domain)) \(code)") }
        for item in (state.underlyingErrors ?? []).prefix(4) {
            lines.append("Underlying error: \(safeDomain(item.domain)) \(item.code)")
        }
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
