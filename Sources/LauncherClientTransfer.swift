import Foundation
import CryptoKit
import Darwin

/// Copies a complete client into a private destination before publishing it.
/// Source removal is a separate, explicitly confirmed UI operation.
final class LauncherClientTransfer {
    struct Result {
        let installation: GameInstallation
        let record: APFSGameVolume.Record?
        let source: GameInstallation
        let sourceRecord: APFSGameVolume.Record?
        var canTrashSource: Bool { sourceRecord == nil }
        fileprivate let original: Snapshot
        fileprivate let finalDestination: Snapshot
    }

    enum Failure: LocalizedError {
        case cancelled, unsafePath, sourceChanged, destinationExists, unsafeStage, insufficientSpace, unknownSpace, imageTooSmall, volumeUnavailable
        var errorDescription: String? {
            switch self {
            case .cancelled: return L("Client transfer paused. Choose the same destination to resume; the original client was kept.")
            case .unsafePath: return L("Choose a new local folder outside the original client, without symbolic links.")
            case .sourceChanged: return L("The original client changed during transfer. It was kept; close WoW and try the transfer again.")
            case .destinationExists: return L("The transfer destination already exists. Existing files were kept; choose another folder.")
            case .unsafeStage: return L("The saved transfer does not match this client or destination. Existing files were kept.")
            case .insufficientSpace: return L("There is not enough free space on the destination drive for the complete client and its backups.")
            case .unknownSpace: return L("The destination drive's free space could not be determined. Reconnect it and try again.")
            case .imageTooSmall: return L("The complete client exceeds the APFS game image capacity. Choose a larger APFS destination or remove unneeded backups first.")
            case .volumeUnavailable: return L("A transfer drive is disconnected or its game volume is unavailable. Reconnect it and resume with the same destination; the original client was kept.")
            }
        }
    }

    fileprivate struct Identity: Codable, Equatable {
        let device: UInt64
        let inode: UInt64
        let volumeUUID: String?
        static func == (a: Self, b: Self) -> Bool {
            guard a.inode == b.inode else { return false }
            if let left = a.volumeUUID, let right = b.volumeUUID { return left == right }
            return a.device == b.device
        }
    }
    fileprivate struct Entry: Equatable {
        let path: String
        let kind: UInt32
        let identity: Identity
        let size: Int64
        let mode: UInt32
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
        let link: String?
    }
    fileprivate struct Snapshot: Equatable {
        let identity: Identity
        let rootMode: UInt32
        let entries: [Entry]
        var bytes: Int64 { entries.filter { $0.kind == UInt32(S_IFREG) }.reduce(0) { $0 + $1.size } }
        var digest: String {
            var hash = SHA256()
            hash.update(data: Data("root-mode:\(rootMode)\n".utf8))
            for item in entries {
                let value = "\(item.path)\u{0}\(item.kind)\u{0}\(item.identity.inode)\u{0}\(item.size)\u{0}\(item.mode)\u{0}\(item.modifiedSeconds)\u{0}\(item.modifiedNanoseconds)\u{0}\(item.link ?? "")\n"
                hash.update(data: Data(value.utf8))
            }
            return Self.hex(hash.finalize())
        }
        private static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }
    }
    private struct Checkpoint: Codable {
        let version: Int
        let sourceIdentity: Identity
        let requestedDestination: String
        let targetIdentifier: String?
        var phase: String
        var sourceDigest: String?
        var contentDigest: String?
        var payloadIdentity: Identity?
    }
    private struct VerifiedFile {
        let entry: Entry
        let digest: String
    }
    private let core: LauncherCore
    private let volume: APFSGameVolume
    private let inspect: (URL) throws -> GameInstallation
    private let availableBytes: (URL) -> Int64?
    private let gameIsRunning: () -> Bool
    private let migrateAddonBackups: (GameInstallation, GameInstallation) throws -> Void
    private let fm = FileManager.default
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
    private static let checkpointName = "checkpoint.json"
    private static let headroom: Int64 = 256 * 1024 * 1024

    init(core: LauncherCore = LauncherCore(), volume: APFSGameVolume = APFSGameVolume(),
         inspect: @escaping (URL) throws -> GameInstallation = GameInstallation.inspect,
         availableBytes: @escaping (URL) -> Int64? = { VolumeCapacity.availableBytes(at: $0) },
         gameIsRunning: @escaping () -> Bool = LauncherCore.gameIsRunning,
         migrateAddonBackups: @escaping (GameInstallation, GameInstallation) throws -> Void = {
             try FirestormAddonBackups.rebindCopiedBackups(from: $0, to: $1)
         }) {
        self.core = core; self.volume = volume; self.inspect = inspect
        self.availableBytes = availableBytes; self.gameIsRunning = gameIsRunning
        self.migrateAddonBackups = migrateAddonBackups
    }

    func transfer(_ game: GameInstallation, to requested: URL,
                  sourceRecord: APFSGameVolume.Record? = nil, targetRecord: APFSGameVolume.Record? = nil,
                  cancellation: InstallCancellation, progress: (InstallProgress) -> Void,
                  recordCreated: ((APFSGameVolume.Record) -> Void)? = nil) throws -> Result {
        try stopped(cancellation)
        let source = game.root.standardizedFileURL
        let requested = try validateDestination(requested, source: source, sourceRecord: sourceRecord)
        try requireNoSymlinks(source)
        let sourceLock = try core.acquireLock(source)
        defer { LauncherCore.releaseLock(sourceLock) }
        let sourceGame = try inspect(source)
        guard sourceGame.root.path == source.path else { throw Failure.sourceChanged }
        if let record = sourceRecord {
            guard volume.isMounted(record), let mount = record.mountPath,
                  URL(fileURLWithPath: mount).appendingPathComponent(record.relativeGameFolder).standardizedFileURL.path == source.path else {
                throw Failure.sourceChanged
            }
        }
        try FirestormAddonInstaller.recoverPendingUpdates(in: sourceGame)
        progress(.init(message: L("Reading the complete client for transfer…"), completedBytes: 0, totalBytes: 0, bytesPerSecond: 0))
        let original = try snapshot(source, cancellation: cancellation)
        let needsImage = try targetRecord != nil || volume.requiresManagedImage(at: requested)
        if needsImage, original.bytes > Int64(APFSGameVolume.logicalSizeGiB) * 1024 * 1024 * 1024 - Self.headroom {
            throw Failure.imageTooSmall
        }
        let prepared: APFSGameVolume.Prepared
        if let record = targetRecord {
            guard record.requestedDestination.standardizedFileURL.path == requested.path else { throw Failure.unsafeStage }
            prepared = try volume.remount(record, cancellation: cancellation, progress: { message in
                progress(.init(message: message, completedBytes: 0, totalBytes: 0, bytesPerSecond: 0))
            })
            if let record = prepared.record { recordCreated?(record) }
        } else {
            prepared = try volume.prepareInstallation(at: requested, cancellation: cancellation, progress: { message in
                progress(.init(message: message, completedBytes: 0, totalBytes: 0, bytesPerSecond: 0))
            }, recordCreated: recordCreated)
        }
        let destination = try validateDestination(prepared.destination, source: source, sourceRecord: sourceRecord)
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        try requireNoSymlinks(parent)
        let parentIdentity = try identity(parent)
        let destinationLock = try core.acquireLock(destination)
        defer { LauncherCore.releaseLock(destinationLock) }
        let key = hex(SHA256.hash(data: Data("\(original.identity.volumeUUID ?? String(original.identity.device))|\(original.identity.inode)|\(requested.path)".utf8))).prefix(20)
        let stage = parent.appendingPathComponent(".firestorm-transfer-\(key)", isDirectory: true)
        let payload = stage.appendingPathComponent("client", isDirectory: true)
        let checkpointURL = stage.appendingPathComponent(Self.checkpointName)
        var checkpoint: Checkpoint
        if pathExists(stage) {
            try requirePrivateDirectory(stage)
            checkpoint = try readCheckpoint(checkpointURL)
            guard checkpoint.version == 1, checkpoint.sourceIdentity == original.identity,
                  checkpoint.requestedDestination == requested.path,
                  checkpoint.targetIdentifier == prepared.record?.identifier else { throw Failure.unsafeStage }
        } else {
            guard !pathExists(destination) else { throw Failure.destinationExists }
            try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            checkpoint = Checkpoint(version: 1, sourceIdentity: original.identity,
                                    requestedDestination: requested.path, targetIdentifier: prepared.record?.identifier,
                                    phase: "copying", sourceDigest: nil, contentDigest: nil, payloadIdentity: nil)
            try writeCheckpoint(checkpoint, at: checkpointURL)
        }
        if pathExists(destination) {
            guard ["publishing", "published"].contains(checkpoint.phase), !pathExists(payload),
                  checkpoint.payloadIdentity == (try identity(destination)), checkpoint.sourceDigest == original.digest,
                  let expected = checkpoint.contentDigest else { throw Failure.destinationExists }
            try stopped(cancellation)
            progress(.init(message: L("Verifying the completed client transfer…"), completedBytes: 0, totalBytes: original.bytes, bytesPerSecond: 0))
            let finalSnapshot = try snapshot(destination, cancellation: cancellation)
            let actual = try digest(finalSnapshot, at: destination, cancellation: cancellation, cached: [:])
            guard actual == expected, try snapshot(destination, cancellation: cancellation) == finalSnapshot else { throw Failure.unsafeStage }
            let installed = try inspect(destination)
            return Result(installation: installed, record: prepared.record, source: sourceGame, sourceRecord: sourceRecord,
                          original: original, finalDestination: finalSnapshot)
        }
        guard checkpoint.phase == "copying" || checkpoint.phase == "publishing" else { throw Failure.unsafeStage }
        if !pathExists(payload) { try fm.createDirectory(at: payload, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        try requireOwnedDirectory(payload)
        try makeStageWritable(payload)
        try removeStaleEntries(in: payload, source: original, cancellation: cancellation)
        let current = try snapshot(payload, cancellation: cancellation)
        let existingBytes = current.bytes
        guard let free = availableBytes(parent) else { throw Failure.unknownSpace }
        let remaining = max(0, original.bytes - existingBytes)
        guard remaining <= Int64.max - Self.headroom, free >= remaining + Self.headroom else { throw Failure.insufficientSpace }
        let knownBacking = prepared.record ?? sourceRecord.flatMap { record in
            guard let mount = record.mountPath, destination.path.hasPrefix(mount + "/") else { return nil }
            return record
        }
        if let record = knownBacking {
            guard let backing = volume.availableBackingBytes(for: record) else { throw Failure.unknownSpace }
            guard backing >= remaining + Self.headroom else { throw Failure.insufficientSpace }
        }
        let sourceFD = try openDirectory(source)
        defer { close(sourceFD) }
        let payloadFD = try openDirectory(payload)
        defer { close(payloadFD) }
        let entries = Dictionary(uniqueKeysWithValues: original.entries.map { ($0.path, $0) })
        var completed: Int64 = 0
        let total = original.bytes <= Int64.max / 2 ? original.bytes * 2 : Int64.max
        let started = Date()
        var lastProgress = Date.distantPast
        func report(_ message: String, force: Bool = false) {
            let now = Date()
            guard force || now.timeIntervalSince(lastProgress) >= 0.15 else { return }
            lastProgress = now
            progress(.init(message: message, completedBytes: completed, totalBytes: total,
                           bytesPerSecond: Double(completed) / max(0.01, now.timeIntervalSince(started))))
        }
        report(L("Copying the client. The original remains available…"), force: true)
        var sourceHashes: [String: String] = [:]
        for item in original.entries {
            try stopped(cancellation)
            guard try identity(parent) == parentIdentity else { throw Failure.unsafeStage }
            switch item.kind {
            case UInt32(S_IFDIR): try createDirectory(item.path, root: payloadFD)
            case UInt32(S_IFLNK):
                try copyLink(item, source: sourceFD, destination: payloadFD, entries: entries)
            default:
                sourceHashes[item.path] = try copyFile(item, source: sourceFD, destination: payloadFD, entries: entries,
                                                       cancellation: cancellation) { bytes in
                    completed += bytes; report(LF("Copying %@…", item.path))
                }
            }
        }
        guard try snapshot(source, cancellation: cancellation) == original else { throw Failure.sourceChanged }
        report(L("Checking copied client files…"), force: true)
        var verified: [String: VerifiedFile] = [:]
        let copied = try snapshot(payload, cancellation: cancellation)
        guard copied.entries.count == original.entries.count,
              zip(copied.entries, original.entries).allSatisfy({ copy, source in
                  copy.path == source.path && copy.kind == source.kind && copy.link == source.link &&
                  (copy.kind != UInt32(S_IFREG) || copy.mode == source.mode)
              }) else { throw Failure.unsafeStage }
        for item in copied.entries where item.kind == UInt32(S_IFREG) {
            let value = try fileDigest(payload.appendingPathComponent(item.path), entry: item, cancellation: cancellation) { bytes in
                completed += bytes; report(LF("Verifying %@…", item.path))
            }
            guard value == sourceHashes[item.path] else { throw Failure.unsafeStage }
            verified[item.path] = VerifiedFile(entry: item, digest: value)
        }
        try stopped(cancellation)
        guard try snapshot(source, cancellation: cancellation) == original else { throw Failure.sourceChanged }
        let stagedGame = try inspect(payload)
        try migrateRootMetadata(in: payload, source: source, destination: destination)
        try migrateAddonBackups(sourceGame, stagedGame)
        try applyDirectoryMetadata(original, source: sourceFD, destination: payloadFD)
        let finalSnapshot = try snapshot(payload, cancellation: cancellation)
        let finalDigest = try digest(finalSnapshot, at: payload, cancellation: cancellation, cached: verified)
        guard try snapshot(source, cancellation: cancellation) == original else { throw Failure.sourceChanged }
        guard try snapshot(payload, cancellation: cancellation) == finalSnapshot else { throw Failure.unsafeStage }
        checkpoint.phase = "publishing"
        checkpoint.sourceDigest = original.digest
        checkpoint.contentDigest = finalDigest
        checkpoint.payloadIdentity = finalSnapshot.identity
        try writeCheckpoint(checkpoint, at: checkpointURL)
        try stopped(cancellation)
        guard try identity(parent) == parentIdentity, !pathExists(destination) else { throw Failure.destinationExists }
        guard renamex_np(payload.path, destination.path, UInt32(RENAME_EXCL)) == 0 else { throw posix() }
        try syncDirectory(parent)
        checkpoint.phase = "published"
        try writeCheckpoint(checkpoint, at: checkpointURL)
        let installed = try inspect(destination)
        completed = total; report(L("The client transfer is complete. The original client was kept."), force: true)
        return Result(installation: installed, record: prepared.record, source: sourceGame, sourceRecord: sourceRecord,
                      original: original, finalDestination: finalSnapshot)
    }

    /// Both installation locks must remain held until the original enters Trash.
    func validateForSourceRemoval(_ result: Result) throws {
        try validateOriginal(result)
        if let record = result.record, !volume.isMounted(record) { throw Failure.unsafeStage }
        guard try snapshot(result.installation.root, cancellation: InstallCancellation()) == result.finalDestination else {
            throw Failure.unsafeStage
        }
    }

    /// Call under the original installation lock immediately before optional Trash.
    func validateOriginal(_ result: Result) throws {
        guard try snapshot(result.source.root, cancellation: InstallCancellation()) == result.original else {
            throw Failure.sourceChanged
        }
    }

    private func snapshot(_ root: URL, cancellation: InstallCancellation) throws -> Snapshot {
        let rootFD = try openDirectory(root)
        defer { close(rootFD) }
        let rootInfo = try attributes(rootFD)
        let rootID = try identity(root, descriptor: rootFD)
        var entries: [Entry] = []
        var keys = Set<String>()
        var total: Int64 = 0
        func visit(_ descriptor: Int32, prefix: String) throws {
            for name in try names(descriptor) {
                try check(cancellation)
                let path = prefix.isEmpty ? name : prefix + "/" + name
                let key = path.decomposedStringWithCanonicalMapping.lowercased()
                guard entries.count < 1_000_000, keys.insert(key).inserted else { throw Failure.unsafePath }
                var status = stat()
                guard fstatat(descriptor, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else { throw posix() }
                let kind = status.st_mode & mode_t(S_IFMT)
                guard [mode_t(S_IFDIR), mode_t(S_IFREG), mode_t(S_IFLNK)].contains(kind), status.st_size >= 0, status.st_dev == rootInfo.st_dev else { throw Failure.unsafePath }
                let id = Identity(device: UInt64(bitPattern: Int64(status.st_dev)), inode: UInt64(status.st_ino), volumeUUID: rootID.volumeUUID)
                let link: String?
                if kind == mode_t(S_IFLNK) {
                    link = try linkTarget(name, parent: descriptor)
                    try validateLink(link!, relativePath: path, root: root)
                } else { link = nil }
                let size = kind == mode_t(S_IFREG) ? Int64(status.st_size) : 0
                guard size <= Int64.max - total else { throw Failure.unsafePath }
                total += size
                entries.append(Entry(path: path, kind: UInt32(kind), identity: id, size: size,
                                     mode: UInt32(status.st_mode & 0o777), modifiedSeconds: Int64(status.st_mtimespec.tv_sec),
                                     modifiedNanoseconds: Int64(status.st_mtimespec.tv_nsec), link: link))
                if kind == mode_t(S_IFDIR) {
                    let child = openat(descriptor, name, Self.directoryFlags, 0)
                    guard child >= 0 else { throw posix() }
                    defer { close(child) }
                    guard (try attributes(child)).st_ino == status.st_ino else { throw Failure.sourceChanged }
                    try visit(child, prefix: path)
                }
            }
        }
        try visit(rootFD, prefix: "")
        return Snapshot(identity: rootID, rootMode: UInt32(rootInfo.st_mode & 0o777), entries: entries.sorted { $0.path < $1.path })
    }

    private func copyFile(_ item: Entry, source: Int32, destination: Int32, entries: [String: Entry],
                          cancellation: InstallCancellation, report: (Int64) -> Void) throws -> String {
        let inputParent = try openParent(item.path, root: source, expected: entries)
        defer { close(inputParent) }
        let outputParent = try openParent(item.path, root: destination)
        defer { close(outputParent) }
        let name = URL(fileURLWithPath: item.path).lastPathComponent
        let input = openat(inputParent, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0)
        guard input >= 0 else { throw posix() }
        defer { close(input) }
        guard matches(try attributes(input), item) else { throw Failure.sourceChanged }
        var output = openat(outputParent, name, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        if output < 0, errno == EACCES {
            let existing = openat(outputParent, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0)
            guard existing >= 0 else { throw posix() }
            let info = try attributes(existing)
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_uid == getuid(), info.st_nlink == 1 else {
                close(existing); throw Failure.unsafeStage
            }
            do { try clearPrivateStageACL(existing) } catch { close(existing); throw error }
            guard fchmod(existing, 0o600) == 0 else { close(existing); throw posix() }
            close(existing)
            output = openat(outputParent, name, O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0)
        }
        guard output >= 0 else { throw posix() }
        defer { close(output) }
        var old = try attributes(output)
        guard old.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), old.st_uid == getuid(), old.st_nlink == 1 else { throw Failure.unsafeStage }
        if old.st_size > item.size { guard ftruncate(output, 0) == 0 else { throw posix() }; old.st_size = 0 }
        var offset: Int64 = 0
        var hash = SHA256()
        var sourceBuffer = [UInt8](repeating: 0, count: 4 * 1024 * 1024)
        var oldBuffer = [UInt8](repeating: 0, count: 4 * 1024 * 1024)
        var prefixMatches = true
        while true {
            try check(cancellation)
            let count = Darwin.read(input, &sourceBuffer, sourceBuffer.count)
            guard count >= 0 else { throw posix() }
            if count == 0 { break }
            hash.update(data: Data(sourceBuffer.prefix(count)))
            if prefixMatches, offset < old.st_size {
                let comparisonCount = min(count, Int(old.st_size - offset))
                let got = Darwin.pread(output, &oldBuffer, comparisonCount, off_t(offset))
                guard got >= 0 else { throw posix() }
                if got != comparisonCount || !sourceBuffer.prefix(comparisonCount).elementsEqual(oldBuffer.prefix(comparisonCount)) {
                    prefixMatches = false
                    guard ftruncate(output, off_t(offset)) == 0 else { throw posix() }
                } else if comparisonCount < count {
                    try writeAll(output, bytes: sourceBuffer, offset: comparisonCount, count: count - comparisonCount, position: offset + Int64(comparisonCount))
                }
            } else {
                prefixMatches = false
            }
            if !prefixMatches { try writeAll(output, bytes: sourceBuffer, offset: 0, count: count, position: offset) }
            offset += Int64(count)
            report(Int64(count))
        }
        guard offset == item.size, matches(try attributes(input), item) else { throw Failure.sourceChanged }
        guard ftruncate(output, off_t(item.size)) == 0 else { throw posix() }
        guard fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_ACL)) == 0 else { throw posix() }
        var times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)),
                     timespec(tv_sec: Int(item.modifiedSeconds), tv_nsec: Int(item.modifiedNanoseconds))]
        guard fchmod(output, mode_t(item.mode)) == 0, futimens(output, &times) == 0, fsync(output) == 0 else { throw posix() }
        return hex(hash.finalize())
    }

    private func copyLink(_ item: Entry, source: Int32, destination: Int32, entries: [String: Entry]) throws {
        let from = try openParent(item.path, root: source, expected: entries)
        defer { close(from) }
        let to = try openParent(item.path, root: destination)
        defer { close(to) }
        let name = URL(fileURLWithPath: item.path).lastPathComponent
        guard try linkTarget(name, parent: from) == item.link else { throw Failure.sourceChanged }
        var status = stat()
        if fstatat(to, name, &status, AT_SYMLINK_NOFOLLOW) == 0 {
            guard status.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK) else { throw Failure.unsafeStage }
            if try linkTarget(name, parent: to) == item.link { return }
            guard unlinkat(to, name, 0) == 0 else { throw posix() }
        } else if errno != ENOENT { throw posix() }
        guard symlinkat(item.link!, to, name) == 0 else { throw posix() }
    }

    private func removeStaleEntries(in payload: URL, source: Snapshot, cancellation: InstallCancellation) throws {
        let previous = try snapshot(payload, cancellation: cancellation)
        let wanted = Dictionary(uniqueKeysWithValues: source.entries.map { ($0.path, $0.kind) })
        let descriptor = try openDirectory(payload)
        defer { close(descriptor) }
        for item in previous.entries.sorted(by: { $0.path.count > $1.path.count }) {
            if wanted[item.path] == item.kind { continue }
            let parent = try openParent(item.path, root: descriptor)
            defer { close(parent) }
            let name = URL(fileURLWithPath: item.path).lastPathComponent
            guard unlinkat(parent, name, item.kind == UInt32(S_IFDIR) ? AT_REMOVEDIR : 0) == 0 else { throw posix() }
        }
    }

    private func makeStageWritable(_ root: URL) throws {
        let descriptor = try openDirectory(root)
        defer { close(descriptor) }
        func visit(_ directory: Int32) throws {
            let value = try attributes(directory)
            guard value.st_uid == getuid() else { throw Failure.unsafeStage }
            try clearPrivateStageACL(directory)
            guard fchmod(directory, (value.st_mode & 0o777) | 0o700) == 0 else { throw Failure.unsafeStage }
            for name in try names(directory) {
                var item = stat()
                guard fstatat(directory, name, &item, AT_SYMLINK_NOFOLLOW) == 0 else { throw posix() }
                guard item.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { continue }
                let child = openat(directory, name, Self.directoryFlags, 0)
                guard child >= 0 else { throw Failure.unsafeStage }
                defer { close(child) }
                try visit(child)
            }
        }
        try visit(descriptor)
    }

    private func clearPrivateStageACL(_ descriptor: Int32) throws {
        guard let acl = acl_init(0) else { throw posix() }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        guard acl_set_fd_np(descriptor, acl, ACL_TYPE_EXTENDED) == 0 else { throw posix() }
    }

    private func createDirectory(_ path: String, root: Int32) throws {
        let parent = try openParent(path, root: root)
        defer { close(parent) }
        let name = URL(fileURLWithPath: path).lastPathComponent
        if mkdirat(parent, name, 0o700) != 0 {
            guard errno == EEXIST else { throw posix() }
            let descriptor = openat(parent, name, Self.directoryFlags, 0)
            guard descriptor >= 0 else { throw Failure.unsafeStage }
            close(descriptor)
        }
    }

    private func applyDirectoryMetadata(_ original: Snapshot, source: Int32, destination: Int32) throws {
        for entry in original.entries.reversed() where entry.kind == UInt32(S_IFDIR) {
            let fromParent = try openParent(entry.path, root: source)
            defer { close(fromParent) }
            let toParent = try openParent(entry.path, root: destination)
            defer { close(toParent) }
            let name = URL(fileURLWithPath: entry.path).lastPathComponent
            let from = openat(fromParent, name, Self.directoryFlags, 0)
            let to = openat(toParent, name, Self.directoryFlags, 0)
            guard from >= 0, to >= 0 else { if from >= 0 { close(from) }; if to >= 0 { close(to) }; throw Failure.unsafeStage }
            defer { close(from); close(to) }
            guard fcopyfile(from, to, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_ACL)) == 0,
                  fchmod(to, mode_t(entry.mode)) == 0 else { throw posix() }
        }
        guard fcopyfile(source, destination, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_ACL)) == 0,
              fchmod(destination, mode_t(original.rootMode)) == 0 else { throw posix() }
    }

    private func migrateRootMetadata(in copied: URL, source: URL, destination: URL) throws {
        let partial = copied.appendingPathComponent(".firestorm-full-download/checkpoint.json")
        if pathExists(partial) { try rewriteRoot(partial, source: source.path, destination: destination.path, field: "root") }
        let backups = copied.appendingPathComponent(".firestorm-launcher-backups", isDirectory: true)
        if pathExists(backups) {
            for name in try fm.contentsOfDirectory(atPath: backups.path) {
                let metadata = backups.appendingPathComponent(name).appendingPathComponent("metadata.json")
                if pathExists(metadata) { try rewriteRoot(metadata, source: source.path, destination: destination.path, field: "root") }
            }
        }
    }

    private func rewriteRoot(_ url: URL, source: String, destination: String, field: String) throws {
        try requireNoSymlinks(url)
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0)
        guard descriptor >= 0 else { throw Failure.unsafeStage }
        let data: Data
        do {
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            let info = try attributes(descriptor)
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_size <= 128 * 1024 else { throw Failure.unsafeStage }
            data = try handle.read(upToCount: 128 * 1024 + 1) ?? Data()
        }
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any], object[field] as? String == source else {
            throw Failure.unsafeStage
        }
        object[field] = destination
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url, options: .atomic)
    }

    private func digest(_ snapshot: Snapshot, at root: URL, cancellation: InstallCancellation,
                        cached: [String: VerifiedFile]) throws -> String {
        var hash = SHA256()
        for entry in snapshot.entries {
            try check(cancellation)
            let value: String
            if entry.kind == UInt32(S_IFREG) {
                if let known = cached[entry.path], known.entry == entry { value = known.digest }
                else { value = try fileDigest(root.appendingPathComponent(entry.path), entry: entry, cancellation: cancellation) { _ in } }
            } else { value = entry.link ?? "" }
            hash.update(data: Data("\(entry.path)\u{0}\(entry.kind)\u{0}\(entry.mode)\u{0}\(entry.size)\u{0}\(value)\n".utf8))
        }
        return hex(hash.finalize())
    }

    private func fileDigest(_ file: URL, entry: Entry, cancellation: InstallCancellation,
                            progress: (Int64) -> Void) throws -> String {
        try requireNoSymlinks(file)
        let descriptor = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0)
        guard descriptor >= 0 else { throw posix() }
        defer { close(descriptor) }
        guard matches(try attributes(descriptor), entry) else { throw Failure.unsafeStage }
        var hash = SHA256()
        var buffer = [UInt8](repeating: 0, count: 4 * 1024 * 1024)
        while true {
            try check(cancellation)
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            guard count >= 0 else { throw posix() }
            if count == 0 { break }
            hash.update(data: Data(buffer.prefix(count)))
            progress(Int64(count))
        }
        guard matches(try attributes(descriptor), entry) else { throw Failure.unsafeStage }
        return hex(hash.finalize())
    }

    private func validateDestination(_ requested: URL, source: URL, sourceRecord: APFSGameVolume.Record?) throws -> URL {
        guard requested.isFileURL else { throw Failure.unsafePath }
        let destination = requested.standardizedFileURL
        let home = fm.homeDirectoryForCurrentUser.standardizedFileURL
        let forbidden = ["/", "/Applications", "/Users", "/Volumes", "/Library", "/System", "/usr", "/bin", "/sbin", "/private", "/private/etc", "/private/var", "/opt", home.path]
        guard !forbidden.contains(destination.path), ![".", "..", ""].contains(destination.lastPathComponent),
              destination.path != source.path, !destination.path.hasPrefix(source.path + "/"), !source.path.hasPrefix(destination.path + "/"),
              !destination.path.hasPrefix(Bundle.main.bundleURL.path + "/"),
              !["/System/", "/usr/", "/bin/", "/sbin/", "/private/etc/"].contains(where: { destination.path.hasPrefix($0) }) else { throw Failure.unsafePath }
        if let image = sourceRecord?.imageURL, destination.path == image.path || destination.path.hasPrefix(image.path + "/") { throw Failure.unsafePath }
        try requireNoSymlinks(destination)
        return destination
    }

    private func requireNoSymlinks(_ path: URL) throws {
        try requireMountedVolume(path)
        var cursor = URL(fileURLWithPath: "/", isDirectory: true)
        for part in path.standardizedFileURL.pathComponents.dropFirst() {
            cursor.appendPathComponent(part)
            var status = stat()
            if lstat(cursor.path, &status) == 0 {
                if status.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK) {
                    // Public macOS aliases used by temporary test fixtures.
                    guard ["/tmp", "/var"].contains(cursor.path) else { throw Failure.unsafePath }
                }
            } else if errno != ENOENT { throw posix() }
        }
    }
    private func requireMountedVolume(_ path: URL) throws {
        let components = path.standardizedFileURL.pathComponents
        guard components.count >= 3, components[1] == "Volumes" else { return }
        let mount = URL(fileURLWithPath: "/Volumes", isDirectory: true).appendingPathComponent(components[2], isDirectory: true)
        guard (try? mount.resourceValues(forKeys: [.isVolumeKey]).isVolume) == true else { throw Failure.volumeUnavailable }
    }
    private func requirePrivateDirectory(_ url: URL) throws {
        try requireNoSymlinks(url)
        let descriptor = try openDirectory(url)
        defer { close(descriptor) }
        let value = try attributes(descriptor)
        guard value.st_uid == getuid(), value.st_mode & 0o077 == 0 else { throw Failure.unsafeStage }
    }
    private func requireOwnedDirectory(_ url: URL) throws {
        try requireNoSymlinks(url)
        let descriptor = try openDirectory(url)
        defer { close(descriptor) }
        guard try attributes(descriptor).st_uid == getuid() else { throw Failure.unsafeStage }
    }
    private func validateLink(_ value: String, relativePath: String, root: URL) throws {
        guard !value.isEmpty, !value.hasPrefix("/"), !value.utf8.contains(0) else { throw Failure.unsafePath }
        let target = root.appendingPathComponent(relativePath).deletingLastPathComponent().appendingPathComponent(value).standardizedFileURL
        guard target.path.hasPrefix(root.path + "/") else { throw Failure.unsafePath }
    }
    private func openDirectory(_ url: URL) throws -> Int32 {
        try requireNoSymlinks(url)
        let result = open(url.path, Self.directoryFlags, 0)
        guard result >= 0 else { throw posix() }
        return result
    }
    private func openParent(_ relative: String, root: Int32, expected: [String: Entry]? = nil) throws -> Int32 {
        let parts = relative.split(separator: "/").map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ $0 != "." && $0 != ".." && !$0.isEmpty }) else { throw Failure.unsafePath }
        var descriptor = dup(root)
        guard descriptor >= 0 else { throw posix() }
        var traversed = ""
        do {
            for part in parts.dropLast() {
                let child = openat(descriptor, part, Self.directoryFlags, 0)
                guard child >= 0 else { throw posix() }
                close(descriptor); descriptor = child
                traversed = traversed.isEmpty ? part : traversed + "/" + part
                if let expected = expected?[traversed] {
                    let current = try attributes(descriptor)
                    guard current.st_ino == expected.identity.inode, UInt64(bitPattern: Int64(current.st_dev)) == expected.identity.device else { throw Failure.sourceChanged }
                }
            }
            return descriptor
        } catch { close(descriptor); throw error }
    }
    private func attributes(_ descriptor: Int32) throws -> stat {
        var value = stat()
        guard fstat(descriptor, &value) == 0 else { throw posix() }
        return value
    }
    private func identity(_ url: URL, descriptor: Int32? = nil) throws -> Identity {
        let file = try descriptor ?? openDirectory(url)
        defer { if descriptor == nil { close(file) } }
        let value = try attributes(file)
        return Identity(device: UInt64(bitPattern: Int64(value.st_dev)), inode: UInt64(value.st_ino), volumeUUID: try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
    }
    private func matches(_ value: stat, _ entry: Entry) -> Bool {
        UInt64(bitPattern: Int64(value.st_dev)) == entry.identity.device && UInt64(value.st_ino) == entry.identity.inode &&
        UInt32(value.st_mode & mode_t(S_IFMT)) == entry.kind && Int64(value.st_size) == entry.size &&
        UInt32(value.st_mode & 0o777) == entry.mode && Int64(value.st_mtimespec.tv_sec) == entry.modifiedSeconds &&
        Int64(value.st_mtimespec.tv_nsec) == entry.modifiedNanoseconds
    }
    private func names(_ descriptor: Int32) throws -> [String] {
        let duplicate = openat(descriptor, ".", Self.directoryFlags, 0)
        guard duplicate >= 0, let directory = fdopendir(duplicate) else { if duplicate >= 0 { close(duplicate) }; throw posix() }
        defer { closedir(directory) }
        var result: [String] = []
        errno = 0
        while let entry = readdir(directory) {
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self) }
            guard name != ".", name != "..", !name.isEmpty else { continue }
            result.append(name)
        }
        if errno != 0 { throw posix() }
        return result.sorted()
    }
    private func linkTarget(_ name: String, parent: Int32) throws -> String {
        var bytes = [UInt8](repeating: 0, count: 4097)
        let count = readlinkat(parent, name, &bytes, bytes.count)
        guard count > 0, count < bytes.count, let value = String(bytes: bytes.prefix(count), encoding: .utf8) else { throw Failure.unsafePath }
        return value
    }
    private func writeAll(_ descriptor: Int32, bytes: [UInt8], offset: Int, count: Int, position: Int64) throws {
        var done = 0
        while done < count {
            let written = bytes.withUnsafeBytes { Darwin.pwrite(descriptor, $0.baseAddress!.advanced(by: offset + done), count - done, off_t(position + Int64(done))) }
            guard written > 0 else { throw posix() }
            done += written
        }
    }
    private func readCheckpoint(_ url: URL) throws -> Checkpoint {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0)
        guard descriptor >= 0 else { throw Failure.unsafeStage }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let value = try attributes(descriptor)
        guard value.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), value.st_uid == getuid(), value.st_nlink == 1,
              value.st_size > 0, value.st_size <= 65536 else { throw Failure.unsafeStage }
        let data = try handle.read(upToCount: 65537) ?? Data()
        guard data.count <= 65536 else { throw Failure.unsafeStage }
        return try JSONDecoder().decode(Checkpoint.self, from: data)
    }
    private func writeCheckpoint(_ checkpoint: Checkpoint, at url: URL) throws {
        try requireNoSymlinks(url)
        try JSONEncoder().encode(checkpoint).write(to: url, options: .atomic)
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW, 0)
        guard descriptor >= 0 else { throw posix() }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else { throw posix() }
        try syncDirectory(url.deletingLastPathComponent())
    }
    private func syncDirectory(_ url: URL) throws {
        let descriptor = try openDirectory(url)
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else { throw posix() }
    }
    private func stopped(_ cancellation: InstallCancellation) throws {
        try check(cancellation)
        guard !gameIsRunning() else { throw LauncherFailure(L("Close all running copies of World of Warcraft first.")) }
    }
    private func check(_ cancellation: InstallCancellation) throws { if cancellation.isCancelled { throw Failure.cancelled } }
    private func pathExists(_ url: URL) -> Bool { var value = stat(); return lstat(url.path, &value) == 0 }
    private func hex(_ value: SHA256.Digest) -> String { value.map { String(format: "%02x", $0) }.joined() }
    private func posix() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
}
