import Darwin
import Foundation

/// Read-only accounting of files owned by the selected installation. Allocated
/// blocks reported for APFS clones are shared: this is not exclusive disk usage.
enum LauncherStorage {
    final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
        fileprivate func check() throws { if isCancelled { throw CancellationError() } }
    }

    struct Limits {
        let maximumEntries: Int
        let maximumDepth: Int
        let maximumSeconds: TimeInterval
        init(maximumEntries: Int = 250_000, maximumDepth: Int = 128, maximumSeconds: TimeInterval = 30) {
            self.maximumEntries = min(1_000_000, max(1, maximumEntries))
            self.maximumDepth = min(256, max(0, maximumDepth))
            self.maximumSeconds = maximumSeconds.isFinite ? min(300, max(0.01, maximumSeconds)) : 30
        }
    }

    struct Usage: Equatable, Sendable {
        let logicalBytes: Int64
        let allocatedBytes: Int64
        let fileCount: Int
        let isComplete: Bool
    }

    enum Issue: String, Hashable, Sendable {
        case clientUnavailable, imageUnavailable, unreadableEntries, skippedLinks, skippedMountedVolumes, limitReached, overflow
    }

    struct Progress: Sendable {
        enum Phase: Sendable { case client, image }
        let phase: Phase
        let entriesScanned: Int
    }

    struct Snapshot: Sendable {
        let client: Usage?
        /// A subtotal already included in client, not extra space to add to it.
        let addonBackups: Usage?
        /// Allocated regular-file blocks in the sparsebundle, including bands.
        let image: Usage?
        let gameVolumeAvailableBytes: Int64?
        let backingVolumeAvailableBytes: Int64?
        let entriesScanned: Int
        let issues: Set<Issue>
        let capturedAt: Date
    }

    private struct FileIdentity: Hashable { let device: dev_t; let inode: ino_t }
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK

    /// Blocking implementation for background work and deterministic fixtures.
    /// Capacity reads deliberately exclude the important-usage/purgeable estimate.
    static func inspect(root: URL?, record: APFSGameVolume.Record?, cancellation: Cancellation = Cancellation(),
                        limits: Limits = Limits(), progress: ((Progress) -> Void)? = nil,
                        availableBytes: (URL) -> Int64? = actualAvailableBytes) throws -> Snapshot {
        try cancellation.check()
        let budget = Budget(cancellation: cancellation, limits: limits, progress: progress)
        var client: Usage?
        var backups: Usage?
        var image: Usage?
        var gameFree: Int64?
        var backingFree: Int64?

        if let root {
            if safeDirectory(root), managedRootMatches(root, record: record) {
                gameFree = sanitized(availableBytes(root))
                let result = try scan(root, phase: .client, budget: budget, includeBackups: true)
                client = result.usage
                backups = result.backups
            } else { budget.issues.insert(.clientUnavailable) }
        }
        if let record {
            let imageURL = record.imageURL.standardizedFileURL
            if let backing = existingBackingDirectory(for: imageURL) {
                backingFree = sanitized(availableBytes(backing))
            }
            if imageURL.pathExtension.lowercased() == "sparsebundle", safeDirectory(imageURL) {
                image = try scan(imageURL, phase: .image, budget: budget, includeBackups: false).usage
            } else { budget.issues.insert(.imageUnavailable) }
        }
        try cancellation.check()
        return Snapshot(client: client, addonBackups: backups, image: image,
                        gameVolumeAvailableBytes: gameFree, backingVolumeAvailableBytes: backingFree,
                        entriesScanned: budget.entries, issues: budget.issues, capturedAt: Date())
    }

    /// Callbacks finish on the main queue. Each request owns its cancellation.
    static func inspectAsync(root: URL?, record: APFSGameVolume.Record?, cancellation: Cancellation,
                             limits: Limits = Limits(), progress: ((Progress) -> Void)? = nil,
                             completion: @escaping (Result<Snapshot, Error>) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let result = Result { try inspect(root: root, record: record, cancellation: cancellation,
                                               limits: limits, progress: progress) }
            DispatchQueue.main.async { completion(result) }
        }
    }

    static func actualAvailableBytes(at url: URL) -> Int64? {
        if let value = try? VolumeCapacity.filesystemFreeBytes(at: url), let value = sanitized(value) { return value }
        if let values = try? VolumeCapacity.resourceValues(at: url) { return sanitized(values.available) }
        return nil
    }

    private static func sanitized(_ value: Int64?) -> Int64? { value.flatMap { $0 >= 0 ? $0 : nil } }

    private static func safeDirectory(_ url: URL) -> Bool {
        let descriptor = openDirectory(url)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        return true
    }

    /// Open each ancestor relative to a pinned parent descriptor. A path swap
    /// cannot turn a previously checked ancestor into a followed symbolic link.
    private static func openDirectory(_ url: URL) -> Int32 {
        guard url.isFileURL, url.path != "/", url == url.standardizedFileURL,
              url.host == nil || url.host == "" || url.host == "localhost" else { return -1 }
        // Foundation normalizes these macOS system aliases even after resolving
        // symlinks. Expand only the fixed system aliases, never a user link.
        var path = url.path
        for alias in ["var", "tmp", "etc"] where path == "/" + alias || path.hasPrefix("/" + alias + "/") {
            path = "/private" + path
            break
        }
        var descriptor = Darwin.open("/", directoryFlags)
        guard descriptor >= 0 else { return -1 }
        for component in path.split(separator: "/").map(String.init) {
            let child = Darwin.openat(descriptor, component, directoryFlags)
            close(descriptor)
            guard child >= 0 else { return -1 }
            descriptor = child
        }
        return descriptor
    }

    private static func managedRootMatches(_ root: URL, record: APFSGameVolume.Record?) -> Bool {
        guard let record else { return mountedBoundaryAvailable(for: root) }
        guard let mount = record.mountPath, !mount.isEmpty,
              root.path == URL(fileURLWithPath: mount, isDirectory: true)
                .appendingPathComponent(record.relativeGameFolder, isDirectory: true).standardizedFileURL.path,
              let expected = record.volumeUUID, UUID(uuidString: expected) != nil,
              let actual = try? root.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
              actual.caseInsensitiveCompare(expected) == .orderedSame else { return false }
        return true
    }

    /// Never report the system disk's free space for an absent /Volumes drive.
    private static func mountedBoundaryAvailable(for url: URL) -> Bool {
        let parts = url.pathComponents
        guard parts.count >= 3, parts[1] == "Volumes" else { return true }
        let boundary = URL(fileURLWithPath: "/Volumes", isDirectory: true)
            .appendingPathComponent(parts[2], isDirectory: true)
        return (try? boundary.resourceValues(forKeys: [.isVolumeKey]).isVolume) == true
    }

    private static func existingBackingDirectory(for image: URL) -> URL? {
        guard image.isFileURL, image.pathExtension.lowercased() == "sparsebundle",
              image.path != "/", mountedBoundaryAvailable(for: image) else { return nil }
        var candidate = image.deletingLastPathComponent()
        let parts = image.pathComponents
        let boundary = parts.count >= 3 && parts[1] == "Volumes" ? "/Volumes/" + parts[2] : "/"
        while candidate.path != "/" {
            if safeDirectory(candidate) { return candidate }
            if candidate.path == boundary { return nil }
            candidate.deleteLastPathComponent()
        }
        return nil
    }

    private final class Budget {
        let cancellation: Cancellation
        let limits: Limits
        let began = ProcessInfo.processInfo.systemUptime
        let progress: ((Progress) -> Void)?
        var entries = 0
        var issues = Set<Issue>()
        var lastProgress = -Double.greatestFiniteMagnitude
        init(cancellation: Cancellation, limits: Limits, progress: ((Progress) -> Void)?) {
            self.cancellation = cancellation; self.limits = limits; self.progress = progress
        }
        func permit(phase: Progress.Phase) throws -> Bool {
            try cancellation.check()
            guard entries < limits.maximumEntries,
                  ProcessInfo.processInfo.systemUptime - began < limits.maximumSeconds else {
                issues.insert(.limitReached); return false
            }
            entries += 1
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastProgress >= 0.25 {
                lastProgress = now
                progress?(Progress(phase: phase, entriesScanned: entries))
                try cancellation.check()
            }
            return true
        }
    }

    private struct Accumulator {
        var logical: Int64 = 0
        var allocated: Int64 = 0
        var files = 0
        var complete = true
        var seen = Set<FileIdentity>()
        mutating func add(_ value: stat, budget: Budget) {
            let key = FileIdentity(device: value.st_dev, inode: value.st_ino)
            guard seen.insert(key).inserted else { return }
            guard value.st_size >= 0, value.st_blocks >= 0 else {
                complete = false; budget.issues.insert(.unreadableEntries); return
            }
            let blocks = Int64(value.st_blocks).multipliedReportingOverflow(by: 512)
            let total = logical.addingReportingOverflow(Int64(value.st_size))
            let allocation = allocated.addingReportingOverflow(blocks.partialValue)
            guard !blocks.overflow, !total.overflow, !allocation.overflow else {
                complete = false; budget.issues.insert(.overflow); return
            }
            logical = total.partialValue; allocated = allocation.partialValue; files += 1
        }
        var usage: Usage { Usage(logicalBytes: logical, allocatedBytes: allocated, fileCount: files, isComplete: complete) }
    }

    private static func scan(_ root: URL, phase: Progress.Phase, budget: Budget,
                             includeBackups: Bool) throws -> (usage: Usage?, backups: Usage?) {
        let descriptor = openDirectory(root)
        guard descriptor >= 0 else {
            budget.issues.insert(phase == .client ? .clientUnavailable : .imageUnavailable)
            return (nil, nil)
        }
        defer { close(descriptor) }
        var initial = stat()
        guard fstat(descriptor, &initial) == 0 else { budget.issues.insert(.unreadableEntries); return (nil, nil) }
        guard try budget.permit(phase: phase) else { return (nil, nil) }
        var total = Accumulator()
        var backups = Accumulator()
        var foundBackupDirectory = false
        let backupComponents = ["_midnight_", "interface", ".firestorm-addon-backups"]
        func isBackup(_ components: [String]) -> Bool {
            includeBackups && components.count >= backupComponents.count &&
            Array(components.prefix(backupComponents.count)).map { $0.precomposedStringWithCanonicalMapping.lowercased() } == backupComponents
        }
        func incomplete() { total.complete = false; backups.complete = false }
        func walk(_ directory: Int32, components: [String], depth: Int) throws {
            try budget.cancellation.check()
            let listing = Darwin.openat(directory, ".", directoryFlags)
            guard listing >= 0 else { budget.issues.insert(.unreadableEntries); incomplete(); return }
            guard let stream = fdopendir(listing) else {
                close(listing); budget.issues.insert(.unreadableEntries); incomplete(); return
            }
            defer { closedir(stream) }
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 { budget.issues.insert(.unreadableEntries); incomplete() }
                    return
                }
                try budget.cancellation.check()
                let length = Int(entry.pointee.d_namlen)
                let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(bytes: $0.prefix(length), encoding: .utf8) }
                guard let name else { budget.issues.insert(.unreadableEntries); incomplete(); continue }
                guard name != ".", name != ".." else { continue }
                guard try budget.permit(phase: phase) else { incomplete(); return }
                var value = stat()
                guard fstatat(directory, name, &value, AT_SYMLINK_NOFOLLOW) == 0 else {
                    budget.issues.insert(.unreadableEntries); incomplete(); continue
                }
                let childComponents = components + [name]
                switch value.st_mode & mode_t(S_IFMT) {
                case mode_t(S_IFLNK): budget.issues.insert(.skippedLinks); incomplete()
                case mode_t(S_IFREG):
                    guard value.st_dev == initial.st_dev else {
                        budget.issues.insert(.skippedMountedVolumes); incomplete(); continue
                    }
                    total.add(value, budget: budget)
                    if isBackup(childComponents) { backups.add(value, budget: budget) }
                case mode_t(S_IFDIR):
                    guard value.st_dev == initial.st_dev else {
                        budget.issues.insert(.skippedMountedVolumes); incomplete(); continue
                    }
                    guard depth < budget.limits.maximumDepth else {
                        budget.issues.insert(.limitReached); incomplete(); continue
                    }
                    let child = Darwin.openat(directory, name, directoryFlags)
                    guard child >= 0 else { budget.issues.insert(.unreadableEntries); incomplete(); continue }
                    defer { close(child) }
                    var observed = stat()
                    guard fstat(child, &observed) == 0, observed.st_dev == value.st_dev,
                          observed.st_ino == value.st_ino else {
                        budget.issues.insert(.unreadableEntries); incomplete(); continue
                    }
                    if isBackup(childComponents), childComponents.count == backupComponents.count { foundBackupDirectory = true }
                    try walk(child, components: childComponents, depth: depth + 1)
                    if budget.issues.contains(.limitReached),
                       budget.entries >= budget.limits.maximumEntries ||
                        ProcessInfo.processInfo.systemUptime - budget.began >= budget.limits.maximumSeconds { return }
                default:
                    // FIFOs, sockets and device nodes cannot block a scan and
                    // do not represent client file payload bytes.
                    budget.issues.insert(.unreadableEntries); incomplete()
                }
            }
        }
        try walk(descriptor, components: [], depth: 0)
        return (total.usage, includeBackups && (foundBackupDirectory || total.complete) ? backups.usage : nil)
    }
}
