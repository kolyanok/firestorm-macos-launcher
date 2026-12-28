import Foundation
import CoreFoundation
import Darwin

/// Shareable diagnostics contain only fixed-field summaries and structured log
/// excerpts. Free-form messages and command output never enter the ZIP.
enum LauncherDiagnosticExport {
    static let maximumLogBytes = 1_048_576
    static let maximumArchiveBytes = 8 * 1_048_576

    struct Report {
        let files: [String]
        let includedLogCount: Int
        let skippedLogCount: Int
    }

    static func write(summary: String, gameRoot: URL?, to destination: URL,
                      overwrite: Bool = false, fullDownloadRoot: URL? = nil,
                      volumeLogURL: URL = APFSVolumeDiagnostics.defaultLogURL,
                      localTraceDirectory: URL? = nil) throws -> Report {
        var entries: [(String, Data)] = [
            ("README.txt", Data(readme.utf8)),
            ("diagnostics.txt", Data(sanitizeSummary(summary).utf8)),
        ]
        var included = 0
        var skipped = 0
        func append(_ name: String, candidates: [URL], lines: Bool) {
            guard let candidate = candidates.first(where: existsWithoutFollowing) else { return }
            guard let bytes = try? readRegular(candidate, tail: lines) else { skipped += 1; return }
            let sanitized = lines ? sanitizedEvents(bytes) : sanitizedState(bytes)
            guard let sanitized, !sanitized.isEmpty else { skipped += 1; return }
            entries.append((name, sanitized)); included += 1
        }
        if let root = fullDownloadRoot ?? gameRoot, root.isFileURL {
            let legacy = root.appendingPathComponent("_midnight_/Logs", isDirectory: true)
            append("full-download-events.jsonl", candidates: [
                FullDownloadTrace.logURL(for: root, localDirectory: localTraceDirectory),
                legacy.appendingPathComponent("full-download.log"),
            ], lines: true)
            append("full-download-state.json", candidates: [
                FullDownloadTrace.stateURL(for: root, localDirectory: localTraceDirectory),
                legacy.appendingPathComponent("full-download-state.json"),
            ], lines: false)
        }
        append("volume-events.jsonl", candidates: [volumeLogURL], lines: true)
        append("volume-state.json", candidates: [volumeLogURL.deletingLastPathComponent()
            .appendingPathComponent("volume-operation-state.json")], lines: false)
        let archive = try zip(entries)
        try publish(archive, to: destination, overwrite: overwrite)
        return Report(files: entries.map(\.0), includedLogCount: included, skippedLogCount: skipped)
    }

    static func sanitizeSummary(_ summary: String) -> String {
        var output = ["Firestorm Launcher diagnostics"]
        for line in summary.prefix(65_536).split(whereSeparator: \.isNewline).prefix(500) {
            let text = String(line)
            if text == "Firestorm Launcher diagnostics" { continue }
            if summaryPatterns.contains(where: { matches(text, $0) }) { output.append(text); continue }
            if text.hasPrefix("Last phase: "), phases.contains(String(text.dropFirst(12))) { output.append(text); continue }
            if text.hasPrefix("Last update: "), let date = ISO8601DateFormatter().date(from: String(text.dropFirst(13))) {
                output.append("Last update: " + ISO8601DateFormatter().string(from: date)); continue
            }
            if text.hasPrefix("Operation update: "), let date = ISO8601DateFormatter().date(from: String(text.dropFirst(18))) {
                output.append("Operation update: " + ISO8601DateFormatter().string(from: date)); continue
            }
            if let operation = operations.first(where: { text.hasPrefix("- " + $0 + " ") }) {
                let suffix = String(text.dropFirst(operation.count + 3))
                if suffix.hasPrefix("failed") {
                    let pattern = #"\b(?:Cocoa|POSIX|URL|Launcher|hdiutil) -?[0-9]{1,12}\b"#
                    let regex = try! NSRegularExpression(pattern: pattern)
                    let codes = regex.matches(in: suffix, range: NSRange(suffix.startIndex..., in: suffix)).prefix(4)
                        .compactMap { Range($0.range, in: suffix).map { String(suffix[$0]) } }
                    output.append("- " + operation + " failed" + (codes.isEmpty ? "" : " (" + codes.joined(separator: " → ") + ")"))
                } else if operation == "Game exited with code", matches(suffix, #"^-?[0-9]{1,12}$"#) {
                    output.append("- " + operation + " " + suffix)
                }
            }
        }
        output.append("\nFree-form or unrecognized summary lines were omitted. See README.txt.")
        return output.joined(separator: "\n") + "\n"
    }

    private static let summaryPatterns = [
        #"^(?:Launcher version|macOS version|Game build|Supported game build): (?:[0-9]{1,8}(?:\.[0-9]{1,8}){1,3}|Unknown|No client selected)$"#,
        #"^Launcher build: (?:[0-9]{1,12}|Unknown)$"#,
        #"^Launcher architecture: (?:arm64|x86_64|Unknown)$"#,
        #"^Silvermoon realm: (?:Not checked|Checking|Online|Online \(restricted\)|Offline|Unavailable)$"#,
        #"^Login region preference: (?:EU|RU|WINDOWS|RU_PROXY)$"#,
        #"^Streaming preference: (?:primary|russian)$"#,
        #"^Full download preference: (?:primary|automatic|russian)$"#,
        #"^Login endpoint: (?:Checking|Reachable|Unavailable|Timed out)$"#,
        #"^(?:Recent launcher errors \(this session\):|None recorded)$"#,
        #"^(?:Managed APFS game volume|Image file|Backing drive): (?:Preparing|Available|Unavailable)$"#,
        #"^Last volume operation: (?:prepare|remount|create|info|attach|mountvol|detach|remove_image|unknown)$"#,
        #"^Operation status: (?:running|completed|failed)$"#,
        #"^Operation code: (?:hdiutil|Cocoa|POSIX|URL|Launcher) -?[0-9]{1,12}$"#,
        #"^Session: [A-Fa-f0-9]{8}(?:-[A-Fa-f0-9]{4}){3}-[A-Fa-f0-9]{12}$"#,
        #"^Status: (?:running|completed|paused|failed|No completion recorded \(active or interrupted\))$"#,
        #"^(?:Part|Object|Bytes): [0-9]{1,20}/[0-9]{1,20}$"#,
        #"^(?:Free disk space|Backing drive free disk space): -?[0-9]{1,20} bytes$"#,
        #"^Memory: resident=[0-9]{1,20}, peak=[0-9]{1,20}, footprint=[0-9]{1,20} bytes$"#,
        #"^(?:Error|Underlying error): (?:Cocoa|POSIX|URL|Launcher) -?[0-9]{1,12}$"#,
    ]
    private static let operations = [
        "Install game", "Download full game data", "Prepare APFS game volume", "Select client", "Verify client",
        "Repair client", "Create separate client", "Restore client backup", "Prepare game launch", "Start game process",
        "Game exited with code", "Reset game cache", "Remove client", "Install add-on", "Update add-on", "Remove add-on",
        "Restore add-on backup", "Move game client", "Export diagnostics",
    ]
    private static let phases: Set<String> = [
        "starting", "inspect_client", "lock_installation", "load_plan", "check_volume", "read_checkpoint",
        "prepare_snapshot", "clone_data", "snapshot_indices", "resume_verify_parallel", "resume_verify_failed",
        "verify_cached_part", "download_part", "verify_part", "parse_patch", "write_casc", "verify_written_archive",
        "remove_container", "finalize_indices", "publish_data", "cleanup",
    ]
    private static let events: Set<String> = [
        "heartbeat", "session_start", "session_completed", "session_paused", "session_failed", "phase_start",
        "plan_loaded", "image_backing_capacity", "resume_archive_rejected", "resume_verification_complete",
        "resume_archive_valid", "resume_archive_incomplete", "cached_part_rejected", "download_attempt_failed", "download_route_fallback",
        "patch_parsed", "casc_progress", "casc_archive_committed", "part_complete", "finalize_progress",
        "indices_complete", "data_published", "operation_start", "operation_end", "operation_error",
        "command_start", "command_end", "command_error",
    ]
    private static let numericFields: Set<String> = [
        "part", "parts", "processedBytes", "totalBytes", "object", "objects", "residentBytes", "peakResidentBytes",
        "physicalFootprintBytes", "freeBytes", "backingFreeBytes", "errorCode", "code", "pid", "elapsed_seconds", "phase_seconds",
    ]
    private static let numericDetails: Set<String> = [
        "attempt", "parts", "bytes", "objects", "content_bytes", "verified", "reused", "elapsed_seconds",
        "volume_free_bytes", "backing_free_bytes", "required_bytes", "threads", "parallelism",
    ]

    private static func sanitizedObject(_ object: [String: Any]) -> [String: Any] {
        var result: [String: Any] = [:]
        for (key, value) in object where numericFields.contains(key) {
            if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite {
                result[key] = number
            }
        }
        for key in ["started", "updated", "phaseStarted"] {
            if let text = object[key] as? String, let date = ISO8601DateFormatter().date(from: text) {
                result[key] = ISO8601DateFormatter().string(from: date)
            }
        }
        if let session = object["session"] as? String, let uuid = UUID(uuidString: session) { result["session"] = uuid.uuidString }
        if let phase = object["phase"] as? String, phases.contains(phase) { result["phase"] = phase }
        if let event = object["event"] as? String, events.contains(event) { result["event"] = event }
        for key in ["outcome", "status"] {
            if let value = object[key] as? String, ["running", "completed", "paused", "failed"].contains(value) { result[key] = value }
        }
        if let stage = object["stage"] as? String { result["stage"] = APFSVolumeDiagnostics.safeStage(stage) }
        for key in ["domain", "errorDomain"] {
            if let value = object[key] as? String { result[key] = safeDomain(value) }
        }
        if let errors = object["underlyingErrors"] as? [[String: Any]] {
            result["underlyingErrors"] = errors.prefix(4).compactMap { error -> [String: Any]? in
                guard let code = error["code"] as? NSNumber, CFGetTypeID(code) != CFBooleanGetTypeID(),
                      code.doubleValue.isFinite else { return nil }
                return ["domain": safeDomain(error["domain"] as? String ?? ""), "code": code]
            }
        }
        if let architecture = object["architecture"] as? String, ["arm64", "x86_64", "unknown"].contains(architecture) {
            result["architecture"] = architecture
        }
        for key in ["launcherVersion", "gameBuild"] {
            if let version = object[key] as? String, matches(version, #"^[0-9]{1,8}(?:\.[0-9]{1,8}){1,3}$"#) { result[key] = version }
        }
        if let build = object["launcherBuild"] as? String, matches(build, #"^[0-9]{1,12}$"#) { result["launcherBuild"] = build }
        if let locale = object["locale"] as? String, ["ruRU", "enUS", "enGB", "deDE", "frFR", "esES"].contains(locale) { result["locale"] = locale }
        if let file = object["file"] as? String,
           matches(file, #"^midnight-[0-9]{1,8}[a-z]?(?:-[0-9]{1,8}[a-z]?)?\.(?:common|(?:text|speech)-(?:ruRU|enUS|enGB|deDE|frFR|esES))\.[0-9]{3}\.cpatch$"#) {
            result["file"] = file
        }
        if let detail = object["detail"] as? [String: Any] {
            var clean: [String: Any] = [:]
            for key in ["route", "from", "to"] {
                if let label = detail[key] as? String, ["primary", "ru_mirror"].contains(label) {
                    clean[key] = label
                }
            }
            for (key, value) in detail where numericDetails.contains(key) {
                if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite { clean[key] = number }
                else if let text = value as? String, matches(text, #"^-?[0-9]{1,20}(?:\.[0-9]{1,9})?$"#), let number = Double(text), number.isFinite {
                    clean[key] = number
                }
            }
            if !clean.isEmpty { result["detail"] = clean }
        }
        return result
    }

    private static func sanitizedEvents(_ bytes: Data) -> Data? {
        var output = Data()
        for line in bytes.split(separator: 0x0a) {
            guard line.count <= 65_536, let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            let clean = sanitizedObject(object)
            guard !clean.isEmpty, let encoded = try? JSONSerialization.data(withJSONObject: clean, options: [.sortedKeys]) else { continue }
            guard output.count + encoded.count + 1 <= maximumLogBytes else { break }
            output.append(encoded); output.append(0x0a)
        }
        return output.isEmpty ? nil : output
    }

    private static func sanitizedState(_ bytes: Data) -> Data? {
        guard let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return nil }
        let clean = sanitizedObject(object)
        return clean.isEmpty ? nil : try? JSONSerialization.data(withJSONObject: clean, options: [.prettyPrinted, .sortedKeys])
    }

    private static func safeDomain(_ value: String) -> String {
        switch value {
        case "hdiutil": return "hdiutil"
        case "Cocoa", NSCocoaErrorDomain: return "Cocoa"
        case "POSIX", NSPOSIXErrorDomain: return "POSIX"
        case "URL", NSURLErrorDomain: return "URL"
        default: return "Launcher"
        }
    }
    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func existsWithoutFollowing(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        var value = stat()
        return lstat(url.path, &value) == 0
    }
    private static func readRegular(_ url: URL, tail: Bool) throws -> Data {
        guard url.isFileURL else { throw failure() }
        // Foundation can shorten /private/var to the system /var alias even
        // after resolving links. Expand only these two root-owned OS aliases;
        // every application/source path component is still opened no-follow.
        var path = url.path
        for alias in ["/var", "/tmp"] where path.hasPrefix(alias + "/") {
            guard let resolved = realpath(alias, nil) else { throw failure() }
            let canonical = String(cString: resolved)
            free(resolved)
            guard canonical == "/private" + alias else { throw failure() }
            path = canonical + path.dropFirst(alias.count)
        }
        let components = path.split(separator: "/").map(String.init)
        guard path.hasPrefix("/"), !components.contains(where: { $0 == "." || $0 == ".." || $0.utf8.contains(0) }) else { throw failure() }
        guard let last = components.last else { throw failure() }
        var parent = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC, 0)
        guard parent >= 0 else { throw failure() }
        defer { close(parent) }
        for component in components.dropLast() {
            let next = Darwin.openat(parent, component, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW, 0)
            guard next >= 0 else { throw failure() }
            close(parent); parent = next
        }
        let file = Darwin.openat(parent, last, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0)
        guard file >= 0 else { throw failure() }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { try? handle.close() }
        var value = stat()
        guard fstat(file, &value) == 0, value.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              value.st_uid == getuid(), value.st_nlink == 1, value.st_size >= 0,
              tail || value.st_size <= maximumLogBytes else { throw failure() }
        let offset = tail ? max(0, value.st_size - off_t(maximumLogBytes)) : 0
        try handle.seek(toOffset: UInt64(offset))
        var data = try handle.read(upToCount: maximumLogBytes) ?? Data()
        if offset > 0 {
            guard let newline = data.firstIndex(of: 0x0a) else { return Data() }
            data.removeSubrange(data.startIndex...newline)
        }
        return data
    }

    private struct FileIdentity: Equatable {
        let device: dev_t; let inode: ino_t; let size: off_t
        let modifiedSeconds: time_t; let modifiedNanos: Int
        let kind: mode_t; let owner: uid_t; let links: nlink_t
        init(_ value: stat) {
            device = value.st_dev; inode = value.st_ino; size = value.st_size
            modifiedSeconds = value.st_mtimespec.tv_sec; modifiedNanos = value.st_mtimespec.tv_nsec
            kind = value.st_mode & mode_t(S_IFMT); owner = value.st_uid; links = value.st_nlink
        }
        var isOwnedRegular: Bool { kind == mode_t(S_IFREG) && owner == getuid() && links == 1 }
    }
    private static func publish(_ bytes: Data, to destination: URL, overwrite: Bool) throws {
        guard destination.isFileURL, destination.lastPathComponent.lowercased().hasSuffix(".zip") else {
            throw LauncherFailure(L("Choose a local ZIP file for diagnostics."))
        }
        let folder = destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let descriptor = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW, 0)
        guard descriptor >= 0 else { throw failure() }
        defer { close(descriptor) }
        var parentAttributes = stat()
        guard fstat(descriptor, &parentAttributes) == 0 else { throw failure() }
        let name = destination.lastPathComponent
        func identity(_ name: String) throws -> FileIdentity? {
            var value = stat()
            if fstatat(descriptor, name, &value, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { return nil }
                throw failure()
            }
            return FileIdentity(value)
        }
        let original = try identity(name)
        guard original == nil || (overwrite && original?.isOwnedRegular == true) else { throw changedDestination() }
        // Keep the replaced inode alive until publication finishes, so a
        // concurrent unlink/recreate cannot reuse its identity during a swap.
        var previousDescriptor: Int32 = -1
        defer { if previousDescriptor >= 0 { close(previousDescriptor) } }
        if let original {
            previousDescriptor = Darwin.openat(descriptor, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0)
            var previous = stat()
            guard previousDescriptor >= 0, fstat(previousDescriptor, &previous) == 0,
                  FileIdentity(previous) == original else { throw changedDestination() }
        }
        let temporary = ".firestorm-diagnostics-" + UUID().uuidString + ".zip"
        let file = Darwin.openat(descriptor, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw failure() }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        var createdAttributes = stat()
        guard fstat(file, &createdAttributes) == 0 else { try? handle.close(); throw failure() }
        let created = FileIdentity(createdAttributes)
        var displacedIsExpected = false
        defer {
            if let value = try? identity(temporary),
               (value.device == created.device && value.inode == created.inode || displacedIsExpected && value == original) {
                _ = unlinkat(descriptor, temporary, 0)
            }
            try? handle.close()
        }
        try handle.write(contentsOf: bytes)
        try handle.synchronize()
        var observedParent = stat()
        guard fchmod(file, 0o600) == 0, lstat(folder.path, &observedParent) == 0,
              observedParent.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              observedParent.st_dev == parentAttributes.st_dev, observedParent.st_ino == parentAttributes.st_ino,
              try identity(name) == original else { throw changedDestination() }
        guard let written = try identity(temporary) else { throw failure() }
        if let original {
            guard renameatx_np(descriptor, temporary, descriptor, name, UInt32(RENAME_SWAP)) == 0 else { throw failure() }
            if try identity(temporary) != original {
                if try identity(name) == written { _ = renameatx_np(descriptor, temporary, descriptor, name, UInt32(RENAME_SWAP)) }
                throw changedDestination()
            }
            displacedIsExpected = true
        } else {
            guard renameatx_np(descriptor, temporary, descriptor, name, UInt32(RENAME_EXCL)) == 0 else { throw changedDestination() }
        }
        _ = fsync(descriptor)
    }

    private static func zip(_ entries: [(String, Data)]) throws -> Data {
        var output = Data(); var directory = Data()
        for (name, bytes) in entries {
            let filename = Data(name.utf8)
            guard filename.count <= 255, output.count + bytes.count < maximumArchiveBytes else { throw oversized() }
            let offset = UInt32(output.count); let size = UInt32(bytes.count); let checksum = crc32(bytes)
            output.put(UInt32(0x04034b50)); output.put(UInt16(20)); output.put(UInt16(0)); output.put(UInt16(0))
            output.put(UInt16(0)); output.put(UInt16(33)); output.put(checksum); output.put(size); output.put(size)
            output.put(UInt16(filename.count)); output.put(UInt16(0)); output.append(filename); output.append(bytes)
            directory.put(UInt32(0x02014b50)); directory.put(UInt16(0x0314)); directory.put(UInt16(20))
            directory.put(UInt16(0)); directory.put(UInt16(0)); directory.put(UInt16(0)); directory.put(UInt16(33))
            directory.put(checksum); directory.put(size); directory.put(size); directory.put(UInt16(filename.count))
            directory.put(UInt16(0)); directory.put(UInt16(0)); directory.put(UInt16(0)); directory.put(UInt16(0))
            directory.put((UInt32(S_IFREG) | 0o600) << 16); directory.put(offset); directory.append(filename)
        }
        let directoryOffset = UInt32(output.count)
        output.append(directory); output.put(UInt32(0x06054b50)); output.put(UInt16(0)); output.put(UInt16(0))
        output.put(UInt16(entries.count)); output.put(UInt16(entries.count)); output.put(UInt32(directory.count))
        output.put(directoryOffset); output.put(UInt16(0))
        guard output.count <= maximumArchiveBytes else { throw oversized() }
        return output
    }
    private static let crcTable: [UInt32] = (0..<256).map { element in
        var remainder = UInt32(element)
        for _ in 0..<8 { remainder = (remainder >> 1) ^ (remainder & 1 == 0 ? 0 : 0xedb8_8320) }
        return remainder
    }
    private static func crc32(_ bytes: Data) -> UInt32 {
        var value = UInt32.max
        for byte in bytes { value = (value >> 8) ^ crcTable[Int((value ^ UInt32(byte)) & 0xff)] }
        return ~value
    }
    private static func failure() -> LauncherFailure { LauncherFailure(L("Could not write the diagnostic archive.")) }
    private static func changedDestination() -> LauncherFailure { LauncherFailure(L("The diagnostic export destination changed. Choose another file.")) }
    private static func oversized() -> LauncherFailure { LauncherFailure(L("The diagnostic archive is too large.")) }
    private static let readme = """
    Firestorm Launcher diagnostic export

    This archive contains a fixed-field technical summary and bounded structured
    event excerpts. Log inputs are limited to the final 1 MiB per source.
    Unknown fields, raw error descriptions, command arguments, stdout/stderr,
    filesystem paths, account credentials, WTF/settings and chat logs are omitted.
    Missing, malformed or unsafe sources are skipped. The selected installation's
    full-download journal and the launcher's APFS journal are the only log sources.

    Review the archive before attaching it to a GitHub issue. Nothing is uploaded
    automatically. Keep the original local logs if more detail is requested.
    """
}

private extension Data {
    mutating func put<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }
}
