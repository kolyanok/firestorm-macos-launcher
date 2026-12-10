import Foundation
import Darwin

/// A launcher-owned APFS filesystem inside an ordinary sparsebundle file. The
/// backing disk is never repartitioned, formatted, erased, or detached here.
/// A stale, unmounted image connection may be detached and reattached once.
struct APFSGameVolume {
    struct Record: Codable, Equatable {
        let version: Int
        let identifier: String
        let imagePath: String
        let requestedDestinationPath: String
        let relativeGameFolder: String
        var volumeUUID: String?
        var mountPath: String?
        var creationComplete: Bool

        init(version: Int = 1, identifier: String, imagePath: String, requestedDestinationPath: String,
             relativeGameFolder: String, volumeUUID: String? = nil, mountPath: String? = nil,
             creationComplete: Bool = false) {
            self.version = version; self.identifier = identifier; self.imagePath = imagePath
            self.requestedDestinationPath = requestedDestinationPath; self.relativeGameFolder = relativeGameFolder
            self.volumeUUID = volumeUUID; self.mountPath = mountPath; self.creationComplete = creationComplete
        }
        var imageURL: URL { URL(fileURLWithPath: imagePath, isDirectory: true) }
        var backingDirectory: URL { imageURL.deletingLastPathComponent() }
        var requestedDestination: URL { URL(fileURLWithPath: requestedDestinationPath, isDirectory: true) }
    }

    struct Prepared { let destination: URL; let record: Record? }
    struct RemovalTarget: Equatable {
        let imageURL: URL
        let files: [URL]
        fileprivate let record: Record
        fileprivate let imageIdentity: RemovalIdentity
        fileprivate let ownershipIdentity: RemovalIdentity
    }
    fileprivate struct RemovalIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        let kind: mode_t
    }
    struct VolumeInfo {
        let fileSystem: String
        let supportsCloning: Bool
        let uuid: String?
        let name: String?
        let isReadOnly: Bool
        init(fileSystem: String, supportsCloning: Bool, uuid: String?, name: String? = nil, isReadOnly: Bool = false) {
            self.fileSystem = fileSystem; self.supportsCloning = supportsCloning; self.uuid = uuid; self.name = name
            self.isReadOnly = isReadOnly
        }
    }
    struct CommandResult {
        let status: Int32
        let output: Data
        let error: String
        init(status: Int32, output: Data, error: String = "") { self.status = status; self.output = output; self.error = error }
    }
    struct CommandFailure: LocalizedError {
        let stage: String
        let code: Int32
        let detail: String
        let userMessage: String?

        init(stage: String, code: Int32, detail: String, userMessage: String? = nil) {
            self.stage = stage; self.code = code
            self.detail = String(detail.prefix(4096)); self.userMessage = userMessage
        }
        var errorDescription: String? {
            if let userMessage {
                return userMessage + "\n" + LF("macOS returned code %@: %@", String(code), String(detail.prefix(900)))
            }
            return LF("The APFS image %@ operation failed with code %@. The image has been kept for recovery. %@",
                      stage, String(code), String(detail.prefix(900)))
        }
    }
    typealias Runner = ([String]) throws -> CommandResult
    private struct AttachedImage {
        let mount: URL?
        let entities: [[String: Any]]
        let writeable: Bool?
        let hasShadow: Bool
    }
    private struct RecoveryDevices: Equatable {
        let whole: String
        let leaf: String
        let bindings: [String]
    }
    private struct ImageIdentity: Equatable {
        let filesystem: UInt64
        let file: UInt64
    }
    private struct Marker: Codable { let version: Int; let identifier: String; let imagePath: String }
    private let runner: Runner
    private let inspectVolume: (URL) throws -> VolumeInfo
    private let availableBytes: (URL) -> Int64?
    private let gameIsRunning: () -> Bool
    private let files = FileManager.default
    static let logicalSizeGiB = 160
    static let minimumBackingFreeBytes: Int64 = 3_000_000_000
    static let markerName = ".firestorm-volume.json"

    init(runner: @escaping Runner = APFSGameVolume.runHdiutil,
         inspectVolume: @escaping (URL) throws -> VolumeInfo = APFSGameVolume.volumeInfo,
         availableBytes: @escaping (URL) -> Int64? = { VolumeCapacity.availableBytes(at: $0) },
         gameIsRunning: @escaping () -> Bool = LauncherCore.gameIsRunning) {
        self.runner = runner; self.inspectVolume = inspectVolume; self.availableBytes = availableBytes
        self.gameIsRunning = gameIsRunning
    }

    static func ownershipURL(for image: URL) -> URL { image.appendingPathExtension("firestorm.json") }

    /// Select only the image reserved and completed by this launcher. Game
    /// files inside the image are deliberately not inspected for removal.
    func removalTarget(for record: Record) throws -> RemovalTarget {
        try validate(record)
        try requireBackingAvailable(record.imageURL)
        guard record.creationComplete, let uuid = record.volumeUUID, UUID(uuidString: uuid) != nil else {
            throw removalChanged()
        }
        try requireCurrentOwnership(record)
        let ownership = Self.ownershipURL(for: record.imageURL)
        let lock = record.imageURL.appendingPathExtension("firestorm.lock")
        try requireNoSymlinks(lock)
        if files.fileExists(atPath: lock.path) { _ = try removalIdentity(lock, directory: false) }
        return RemovalTarget(imageURL: record.imageURL, files: [record.imageURL, lock, ownership], record: record,
                             imageIdentity: try removalIdentity(record.imageURL, directory: true),
                             ownershipIdentity: try removalIdentity(ownership, directory: false))
    }

    /// The complete image is moved to the backing volume's Trash after a
    /// normal detach. An injectable mover keeps tests out of the user's Trash.
    func trash(_ record: Record, confirmed target: RemovalTarget,
               moveToTrash: ((URL) throws -> URL?)? = nil) throws {
        guard record == target.record else { throw removalChanged() }
        guard !gameIsRunning() else {
            throw LauncherFailure(L("Close all running copies of World of Warcraft first."))
        }
        let connectionLock = try recoveryLock(for: record)
        defer { _ = flock(connectionLock, LOCK_UN); Darwin.close(connectionLock) }
        let lock = record.imageURL.appendingPathExtension("firestorm.lock")
        var heldLock = stat()
        guard fstat(connectionLock, &heldLock) == 0 else { throw removalChanged() }
        let lockIdentity = RemovalIdentity(device: heldLock.st_dev, inode: heldLock.st_ino,
                                           kind: heldLock.st_mode & mode_t(S_IFMT))
        func requireHeldLock() throws {
            guard try removalIdentity(lock, directory: false) == lockIdentity else { throw removalChanged() }
        }
        try requireHeldLock()
        guard try removalTarget(for: record) == target else { throw removalChanged() }

        let info = try runner(["info", "-plist"])
        guard info.status == 0 else { throw commandFailure("info", result: info) }
        let attachment = try attachedImage(for: record.imageURL, output: info.output)
        if attachment == nil, try cachedMountedVolume(for: record) != nil { throw removalChanged() }
        var installationLocks: [Int32] = []
        defer { installationLocks.reversed().forEach(LauncherCore.releaseLock) }
        let roots = Set([record.mountPath, attachment?.mount?.path].compactMap { $0 }.map {
            URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent(record.relativeGameFolder, isDirectory: true)
        })
        for root in roots.sorted(by: { $0.path < $1.path }) {
            installationLocks.append(try LauncherCore().acquireLock(root))
        }
        if let attachment {
            let expected = try removalDevices(attachment, record: record)
            let fresh = try runner(["info", "-plist"])
            guard fresh.status == 0 else { throw commandFailure("info", result: fresh) }
            guard let current = try attachedImage(for: record.imageURL, output: fresh.output),
                  try removalDevices(current, record: record) == expected,
                  current.mount == attachment.mount, !gameIsRunning(),
                  try removalTarget(for: record) == target else { throw removalChanged() }
            try requireHeldLock()
            let detached = try runner(["detach", expected.whole])
            guard detached.status == 0 else { throw commandFailure("detach", result: detached) }
        }
        let after = try runner(["info", "-plist"])
        guard after.status == 0 else { throw commandFailure("info", result: after) }
        guard try attachedImage(for: record.imageURL, output: after.output) == nil,
              try cachedMountedVolume(for: record) == nil,
              !gameIsRunning(), try removalTarget(for: record) == target else { throw removalChanged() }
        try requireHeldLock()

        let mover: (URL) throws -> URL? = moveToTrash ?? { url in
            var location: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &location)
            return location.map { $0 as URL }
        }
        let ownership = Self.ownershipURL(for: record.imageURL)
        let ordered: [(URL, RemovalIdentity)] = [(record.imageURL, target.imageIdentity),
                                                (lock, lockIdentity), (ownership, target.ownershipIdentity)]
        var moved: [(source: URL, trash: URL?, identity: RemovalIdentity)] = []
        do {
            for (source, identity) in ordered {
                // Keep the completed ownership record in place until the image
                // and held lock are gone. A concurrent new install cannot
                // reserve this name while deletion is partially committed.
                try requireRemovalOwnership(record, identity: target.ownershipIdentity)
                if source != ownership { try requireHeldLock() }
                guard try removalIdentity(source, directory: identity.kind == mode_t(S_IFDIR)) == identity else {
                    throw removalChanged()
                }
                let location = try mover(source)
                moved.append((source, location, identity))
            }
        } catch {
            var rollbackFailed = false
            for item in moved.reversed() {
                do {
                    guard let location = item.trash,
                          try removalIdentity(location, directory: item.identity.kind == mode_t(S_IFDIR)) == item.identity,
                          renamex_np(location.path, item.source.path, UInt32(RENAME_EXCL)) == 0 else {
                        rollbackFailed = true; continue
                    }
                } catch { rollbackFailed = true }
            }
            if rollbackFailed {
                throw LauncherFailure(L("Some game image files could not be restored. Check the Trash and the image folder before retrying removal."))
            }
            throw error
        }
    }

    private func requireRemovalOwnership(_ record: Record, identity: RemovalIdentity) throws {
        let ownership = Self.ownershipURL(for: record.imageURL)
        guard try removalIdentity(ownership, directory: false) == identity else { throw removalChanged() }
        let saved = try readRecord(ownership)
        guard saved.creationComplete, saved.identifier == record.identifier, saved.imagePath == record.imagePath,
              saved.requestedDestinationPath == record.requestedDestinationPath,
              saved.relativeGameFolder == record.relativeGameFolder, saved.volumeUUID == record.volumeUUID else {
            throw removalChanged()
        }
    }

    private func removalIdentity(_ url: URL, directory: Bool) throws -> RemovalIdentity {
        try requireNoSymlinks(url)
        var value = stat()
        guard lstat(url.path, &value) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let kind = value.st_mode & mode_t(S_IFMT)
        guard kind == mode_t(directory ? S_IFDIR : S_IFREG), value.st_uid == getuid(),
              directory || value.st_nlink == 1 else { throw removalChanged() }
        return RemovalIdentity(device: value.st_dev, inode: value.st_ino, kind: kind)
    }

    private func removalDevices(_ image: AttachedImage, record: Record) throws -> RecoveryDevices {
        guard !image.hasShadow else { throw removalChanged() }
        let whole = image.entities.filter { ($0["content-hint"] as? String) == "GUID_partition_scheme" }
            .compactMap { $0["dev-entry"] as? String }
        let leaf = image.entities.filter {
            ($0["content-hint"] as? String)?.uppercased() == "41504653-0000-11AA-AA11-00306543ECAC"
        }.compactMap { $0["dev-entry"] as? String }
        guard whole.count == 1, leaf.count == 1, safeDevice(whole[0], leaf: false), safeDevice(leaf[0], leaf: true) else {
            throw removalChanged()
        }
        if let mount = image.mount {
            _ = try validateMount(mount, record: record, allowInitialization: false, allowReadOnly: true)
        }
        let bindings = image.entities.compactMap { entity -> String? in
            guard let device = entity["dev-entry"] as? String else { return nil }
            return device + "|" + (entity["content-hint"] as? String ?? "")
        }.sorted()
        return RecoveryDevices(whole: whole[0], leaf: leaf[0], bindings: bindings)
    }

    private func removalChanged() -> LauncherFailure {
        LauncherFailure(L("The game image or its ownership changed. Review the image and try removal again."))
    }

    func requiresManagedImage(at requested: URL) throws -> Bool {
        let destination = try validatedDestination(requested)
        try requireBackingAvailable(destination)
        let existing = try existingAncestor(destination.deletingLastPathComponent())
        return try !inspectVolume(existing).supportsCloning
    }

    func availableBackingBytes(for record: Record) -> Int64? {
        guard (try? validate(record)) != nil, (try? requireBackingAvailable(record.imageURL)) != nil,
              files.fileExists(atPath: record.backingDirectory.path) else { return nil }
        return availableBytes(record.backingDirectory)
    }

    func prepareInstallation(at requested: URL, cancellation: InstallCancellation,
                             progress: (String) -> Void, recordCreated: ((Record) -> Void)? = nil) throws -> Prepared {
        try cancellation.check()
        let destination = try validatedDestination(requested)
        try requireBackingAvailable(destination)
        let parent = destination.deletingLastPathComponent()
        let existing = try existingAncestor(parent)
        if try inspectVolume(existing).supportsCloning { return Prepared(destination: destination, record: nil) }
        guard !files.fileExists(atPath: destination.path) else {
            throw LauncherFailure(L("Choose a new game folder to create its APFS game volume. Existing folders will not be replaced."))
        }
        try requireNoSymlinks(parent)
        try files.createDirectory(at: parent, withIntermediateDirectories: true)
        let image = parent.appendingPathComponent(destination.lastPathComponent + ".sparsebundle", isDirectory: true)
        let ownership = Self.ownershipURL(for: image)
        try requireNoSymlinks(image); try requireNoSymlinks(ownership)
        var record: Record
        if files.fileExists(atPath: ownership.path) {
            record = try readRecord(ownership)
            try validate(record)
            guard samePath(record.imageURL, image), samePath(record.requestedDestination, destination) else {
                throw LauncherFailure(L("This APFS game volume belongs to a different installation. Choose another folder."))
            }
        } else {
            guard !files.fileExists(atPath: image.path) else {
                throw LauncherFailure(L("A disk image already exists at this location. Choose another game folder; existing images will not be overwritten."))
            }
            record = Record(identifier: UUID().uuidString, imagePath: image.path,
                            requestedDestinationPath: destination.path, relativeGameFolder: destination.lastPathComponent)
            try writeRecord(record, createOnly: true)
        }
        recordCreated?(record) // Recovery survives a crash during hdiutil create.
        if !files.fileExists(atPath: image.path) {
            guard !record.creationComplete, record.volumeUUID == nil else {
                throw LauncherFailure(L("The managed APFS game image is missing. Reconnect its drive or restore the image; it will not be recreated automatically."))
            }
            guard let free = availableBytes(parent), free >= Self.minimumBackingFreeBytes else {
                throw LauncherFailure(L("At least 3 GB of free space is needed on the drive to create the APFS starter installation."))
            }
            try cancellation.check()
            progress(L("Creating an APFS game volume on the selected drive…"))
            let result = try runner(["create", "-size", "160g", "-fs", "APFS", "-type", "SPARSEBUNDLE",
                                     "-volname", volumeName(record), image.path])
            guard result.status == 0 else { throw commandFailure("create", result: result) }
            try requireImage(image)
            record.creationComplete = true
            try writeRecord(record)
            recordCreated?(record)
        } else { try requireImage(image) }
        // Never terminate hdiutil while it is creating a filesystem. Cancellation
        // is honored at the next safe boundary, with image and ownership saved.
        try cancellation.check()
        let prepared = try mount(record, cancellation: cancellation, progress: progress)
        if let record = prepared.record { recordCreated?(record) }
        return prepared
    }

    func remount(_ record: Record, cancellation: InstallCancellation, progress: (String) -> Void) throws -> Prepared {
        try cancellation.check()
        try validate(record)
        try requireBackingAvailable(record.imageURL)
        try requireNoSymlinks(record.imageURL)
        let ownership = Self.ownershipURL(for: record.imageURL)
        let saved = try readRecord(ownership)
        try validate(saved)
        guard saved.identifier == record.identifier, samePath(saved.imageURL, record.imageURL),
              saved.requestedDestinationPath == record.requestedDestinationPath,
              saved.relativeGameFolder == record.relativeGameFolder,
              record.volumeUUID == nil || saved.volumeUUID == record.volumeUUID else {
            throw LauncherFailure(L("The APFS game image ownership does not match this installation."))
        }
        if !saved.creationComplete, saved.volumeUUID == nil, !files.fileExists(atPath: saved.imagePath) {
            // The ownership reservation can precede creation when the user
            // pauses or the launcher exits at that safe checkpoint.
            return try prepareInstallation(at: saved.requestedDestination, cancellation: cancellation, progress: progress)
        }
        try requireImage(saved.imageURL)
        return try mount(saved, cancellation: cancellation, progress: progress)
    }

    /// A cheap check for Play/Verify. It cannot mistake a reused /Volumes name
    /// for this image: marker identity and the APFS volume UUID must still match.
    func isMounted(_ record: Record) -> Bool {
        guard (try? validate(record)) != nil, let mountPath = record.mountPath,
              (try? requireBackingAvailable(record.imageURL)) != nil,
              (try? requireImage(record.imageURL)) != nil else { return false }
        let mount = URL(fileURLWithPath: mountPath, isDirectory: true)
        return (try? validateMount(mount, record: record, allowInitialization: false)) != nil
    }

    private func mount(_ original: Record, cancellation: InstallCancellation, progress: (String) -> Void) throws -> Prepared {
        var record = original
        try cancellation.check()
        // Serialize all cooperating launcher mount/attach operations with a
        // reconnect, not only its final detach step. The public entry points
        // can resume pending creation without acquiring this lock recursively.
        let connectionLock = try recoveryLock(for: record)
        defer { _ = flock(connectionLock, LOCK_UN); Darwin.close(connectionLock) }
        progress(L("Mounting the APFS game volume…"))
        let info = try runner(["info", "-plist"])
        guard info.status == 0 else { throw commandFailure("info", result: info) }
        let mount: URL
        if let attached = try attachedImage(for: record.imageURL, output: info.output) {
            // An attached disk image need not currently have a mounted APFS
            // volume. Preserve that state instead of treating it as absent.
            mount = try mountedVolume(in: attached, record: record, cancellation: cancellation, progress: progress)
        } else {
            try cancellation.check()
            let attached = try runner(["attach", "-plist", "-nobrowse", "-noautofsck", "-owners", "on", record.imagePath])
            guard attached.status == 0 else { throw commandFailure("attach", result: attached) }
            if let actualMount = try mountPoint(in: plist(attached.output)) {
                mount = actualMount
            } else {
                let current = try runner(["info", "-plist"])
                guard current.status == 0 else { throw commandFailure("info", result: current) }
                guard let state = try attachedImage(for: record.imageURL, output: current.output) else {
                    throw LauncherFailure(L("The APFS image mounted without a usable game volume. The image has been kept for recovery."))
                }
                mount = try mountedVolume(in: state, record: record, cancellation: cancellation, progress: progress)
            }
        }
        try cancellation.check()
        let volume = try validateMount(mount, record: record, allowInitialization: record.volumeUUID == nil)
        record.creationComplete = true
        record.volumeUUID = volume.uuid ?? record.volumeUUID
        record.mountPath = mount.path
        try writeRecord(record)
        let destination = mount.appendingPathComponent(record.relativeGameFolder, isDirectory: true)
        try requireNoSymlinks(destination)
        return Prepared(destination: destination, record: record)
    }

    private func validateMount(_ mount: URL, record: Record, allowInitialization: Bool,
                               allowReadOnly: Bool = false) throws -> VolumeInfo {
        guard mount.isFileURL, files.fileExists(atPath: mount.path) else {
            throw LauncherFailure(L("The APFS game volume is not mounted. Reconnect the drive and try again."))
        }
        try requireNoSymlinks(mount)
        let volume = try inspectVolume(mount)
        guard allowReadOnly || !volume.isReadOnly else {
            throw LauncherFailure(L("The APFS game volume is mounted read-only. Reconnect it with read/write access before installing or launching the game."))
        }
        guard volume.fileSystem.lowercased() == "apfs", volume.supportsCloning,
              record.volumeUUID == nil || volume.uuid == record.volumeUUID else {
            throw LauncherFailure(L("The mounted image is not the expected APFS game volume."))
        }
        let markerURL = mount.appendingPathComponent(Self.markerName)
        try requireNoSymlinks(markerURL)
        if files.fileExists(atPath: markerURL.path) {
            let marker = try JSONDecoder().decode(Marker.self, from: boundedRead(markerURL))
            guard marker.version == 1, marker.identifier == record.identifier, marker.imagePath == record.imagePath else {
                throw LauncherFailure(L("The mounted APFS volume belongs to a different installation."))
            }
        } else {
            guard allowInitialization, record.creationComplete || volume.name == volumeName(record) else {
                throw LauncherFailure(L("The APFS game volume ownership marker is missing. The image has been kept for recovery."))
            }
            let marker = Marker(version: 1, identifier: record.identifier, imagePath: record.imagePath)
            try exclusiveWrite(JSONEncoder().encode(marker), to: markerURL)
        }
        return volume
    }

    private func attachedImage(for image: URL, output: Data) throws -> AttachedImage? {
        let information = try plist(output)
        guard let images = information["images"] as? [[String: Any]] else {
            throw LauncherFailure(L("macOS returned an invalid disk image status."))
        }
        var matches = [[String: Any]]()
        for attached in images {
            guard let path = attached["image-path"] as? String, path.hasPrefix("/"), !path.utf8.contains(0),
                  samePath(URL(fileURLWithPath: path), image) else { continue }
            matches.append(attached)
        }
        guard matches.count <= 1 else {
            throw LauncherFailure(L("macOS reported multiple attachments for the managed APFS image."))
        }
        guard let attached = matches.first else { return nil }
        return AttachedImage(mount: try mountPoint(in: attached),
                             entities: attached["system-entities"] as? [[String: Any]] ?? [],
                             writeable: attached["writeable"] as? Bool,
                             hasShadow: hasShadow(in: attached))
    }

    private func hasShadow(in image: [String: Any]) -> Bool {
        if let raw = image["shadow-path"] {
            guard let path = raw as? String else { return true }
            if !path.isEmpty { return true }
        }
        if let raw = image["shadow-paths"] {
            guard let paths = raw as? [String] else { return true }
            if !paths.isEmpty { return true }
        }
        return false
    }

    private func mountedVolume(in attached: AttachedImage, record: Record, cancellation: InstallCancellation,
                               progress: (String) -> Void) throws -> URL {
        if let mounted = attached.mount { return mounted }
        // This is the APFS *volume* content hint, not Apple_APFS (the physical
        // store/container). Only a leaf from the exact owned image is eligible.
        let volumeHint = "41504653-0000-11AA-AA11-00306543ECAC"
        let candidates = attached.entities.filter {
            ($0["content-hint"] as? String)?.uppercased() == volumeHint
        }.compactMap { $0["dev-entry"] as? String }
        guard candidates.count == 1, let device = candidates.first, safeDevice(device, leaf: true) else {
            throw LauncherFailure(L("The attached image does not contain one identifiable APFS game volume. The image and game data have been kept."))
        }
        try cancellation.check()
        progress(L("Mounting the existing APFS game volume…"))
        let result = try runner(["mountvol", device, "-plist", "-timeout", "30"])
        // A mount request can report failure after mounting the volume, or
        // succeed without leaving it mounted. Re-read the actual image state.
        let current = try runner(["info", "-plist"])
        guard current.status == 0 else { throw commandFailure("info", result: current) }
        let refreshed = try attachedImage(for: record.imageURL, output: current.output)
        try cancellation.check()
        if let mount = refreshed?.mount { return mount }
        if let cached = try cachedMountedVolume(for: record) { return cached }
        let failure = commandFailure("mountvol", result: result, userMessage:
            L("The APFS game image is attached, but its filesystem could not be mounted. The image and game data have been kept."))
        guard let refreshed else { throw failure }
        return try reconnect(record: record, original: attached, current: refreshed, sourceLeaf: device,
                             failure: failure, cancellation: cancellation, progress: progress)
    }

    /// One finite reconnect cycle, only after a mount failure. This method does
    /// not call mountedVolume again, so persistent filesystem errors cannot
    /// become a detach/attach loop.
    private func reconnect(record: Record, original: AttachedImage, current: AttachedImage,
                           sourceLeaf: String, failure: CommandFailure, cancellation: InstallCancellation,
                           progress: (String) -> Void) throws -> URL {
        guard record.creationComplete, let uuid = record.volumeUUID, UUID(uuidString: uuid) != nil,
              original.writeable == true, current.writeable == true,
              !original.hasShadow, !current.hasShadow,
              let expected = recoveryDevices(in: original), expected.leaf == sourceLeaf,
              recoveryDevices(in: current) == expected, !gameIsRunning() else { throw failure }
        try requireCurrentOwnership(record)
        let identity = try imageIdentity(record.imageURL)

        try cancellation.check()
        let latest = try runner(["info", "-plist"])
        guard latest.status == 0 else { throw commandFailure("info", result: latest) }
        guard let state = try attachedImage(for: record.imageURL, output: latest.output) else { throw failure }
        if let mount = state.mount { return mount }
        // hdiutil can omit a mount point from stale status. A previously known
        // path with this UUID still proves that the volume is mounted.
        if let cached = try cachedMountedVolume(for: record) { return cached }
        guard state.writeable == true, !state.hasShadow, recoveryDevices(in: state) == expected else { throw failure }
        try requireCurrentOwnership(record)
        guard try imageIdentity(record.imageURL) == identity else { throw failure }
        try cancellation.check()
        guard !gameIsRunning() else { throw failure }
        progress(L("Reconnecting the APFS game image…"))
        let detached = try runner(["detach", expected.whole]) // Never force a detach.
        guard detached.status == 0 else { throw commandFailure("detach", result: detached) }
        try cancellation.check()

        let afterDetach = try runner(["info", "-plist"])
        guard afterDetach.status == 0 else { throw commandFailure("info", result: afterDetach) }
        if let concurrent = try attachedImage(for: record.imageURL, output: afterDetach.output) {
            if let mount = concurrent.mount { return mount }
            if let cached = try cachedMountedVolume(for: record) { return cached }
            // Another process has attached the image again. Do not interfere
            // with it or start a second reset of that connection.
            throw failure
        }
        try requireCurrentOwnership(record)
        guard try imageIdentity(record.imageURL) == identity else { throw failure }
        try cancellation.check()
        guard !gameIsRunning() else { throw failure }
        progress(L("Reattaching the existing APFS game image…"))
        let attached = try runner(["attach", "-plist", "-nobrowse", "-noautofsck", "-owners", "on", record.imagePath])
        try cancellation.check()
        if attached.status == 0, let mount = try mountPoint(in: plist(attached.output)) { return mount }
        let afterAttach = try runner(["info", "-plist"])
        guard afterAttach.status == 0 else { throw commandFailure("info", result: afterAttach) }
        if let mounted = try attachedImage(for: record.imageURL, output: afterAttach.output)?.mount { return mounted }
        if let cached = try cachedMountedVolume(for: record) { return cached }
        throw commandFailure("attach", result: attached, userMessage:
            L("The APFS game image is attached, but its filesystem could not be mounted. The image and game data have been kept."))
    }

    private func recoveryDevices(in image: AttachedImage) -> RecoveryDevices? {
        guard image.mount == nil, !image.entities.contains(where: { $0["mount-point"] != nil }) else { return nil }
        let whole = image.entities.filter { ($0["content-hint"] as? String) == "GUID_partition_scheme" }
            .compactMap { $0["dev-entry"] as? String }
        let leaf = image.entities.filter {
            ($0["content-hint"] as? String)?.uppercased() == "41504653-0000-11AA-AA11-00306543ECAC"
        }.compactMap { $0["dev-entry"] as? String }
        guard whole.count == 1, leaf.count == 1, safeDevice(whole[0], leaf: false), safeDevice(leaf[0], leaf: true) else { return nil }
        let bindings = image.entities.compactMap { entity -> String? in
            guard let device = entity["dev-entry"] as? String else { return nil }
            return device + "|" + (entity["content-hint"] as? String ?? "")
        }.sorted()
        return RecoveryDevices(whole: whole[0], leaf: leaf[0], bindings: bindings)
    }

    private func safeDevice(_ device: String, leaf: Bool) -> Bool {
        let prefix = "/dev/disk"
        guard device.hasPrefix(prefix), device.utf8.count <= 64 else { return false }
        let components = device.dropFirst(prefix.count).utf8.split(separator: UInt8(ascii: "s"), omittingEmptySubsequences: false)
        return components.count == (leaf ? 2 : 1) && components.allSatisfy {
            !$0.isEmpty && $0.allSatisfy { (48...57).contains($0) }
        }
    }

    private func cachedMountedVolume(for record: Record) throws -> URL? {
        guard let uuid = record.volumeUUID, let path = record.mountPath else { return nil }
        let mount = URL(fileURLWithPath: path, isDirectory: true)
        guard files.fileExists(atPath: mount.path), (try? requireNoSymlinks(mount)) != nil,
              let volume = try? inspectVolume(mount), volume.fileSystem.lowercased() == "apfs",
              volume.uuid == uuid else { return nil }
        // In particular this rejects a diagnostic read-only mount rather than
        // flipping an explicitly read-only image connection back to writable.
        _ = try validateMount(mount, record: record, allowInitialization: false)
        return mount
    }

    private func requireCurrentOwnership(_ record: Record) throws {
        try requireImage(record.imageURL)
        let saved = try readRecord(Self.ownershipURL(for: record.imageURL))
        try validate(saved)
        guard saved.creationComplete, saved.identifier == record.identifier,
              saved.imagePath == record.imagePath, saved.requestedDestinationPath == record.requestedDestinationPath,
              saved.relativeGameFolder == record.relativeGameFolder, saved.volumeUUID == record.volumeUUID else {
            throw LauncherFailure(L("The APFS game image ownership does not match this installation."))
        }
    }

    private func imageIdentity(_ image: URL) throws -> ImageIdentity {
        try requireImage(image)
        let attributes = try files.attributesOfItem(atPath: image.path)
        guard let filesystem = attributes[.systemNumber] as? NSNumber,
              let file = attributes[.systemFileNumber] as? NSNumber else {
            throw LauncherFailure(L("The APFS game image could not be safely locked for reconnecting. The image and game data have been kept."))
        }
        return ImageIdentity(filesystem: filesystem.uint64Value, file: file.uint64Value)
    }

    private func recoveryLock(for record: Record) throws -> Int32 {
        let path = record.imageURL.appendingPathExtension("firestorm.lock")
        try requireNoSymlinks(path)
        let descriptor = Darwin.open(path.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw LauncherFailure(L("The APFS game image could not be safely locked for reconnecting. The image and game data have been kept."))
        }
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0,
              attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              attributes.st_uid == getuid(), attributes.st_nlink == 1 else {
            Darwin.close(descriptor)
            throw LauncherFailure(L("The APFS game image could not be safely locked for reconnecting. The image and game data have been kept."))
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(descriptor)
            throw LauncherFailure(L("Another launcher is already reconnecting this APFS game image."))
        }
        return descriptor
    }

    private func mountPoint(in information: [String: Any]) throws -> URL? {
        guard let entities = information["system-entities"] as? [[String: Any]] else { return nil }
        let paths = entities.compactMap { $0["mount-point"] as? String }
        // An APFS sparsebundle created here has one data volume. Multiple mount
        // points indicate an unexpected image layout, so never guess a target.
        guard paths.count <= 1 else { throw LauncherFailure(L("The managed APFS image contains multiple mounted volumes.")) }
        guard paths.allSatisfy({ $0.hasPrefix("/") && $0 != "/" && !$0.utf8.contains(0) }) else {
            throw LauncherFailure(L("macOS returned an invalid APFS game volume mount point."))
        }
        return paths.first.map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
    }

    private func plist(_ data: Data) throws -> [String: Any] {
        guard data.count <= 4 * 1024 * 1024,
              let value = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw LauncherFailure(L("macOS returned an invalid disk image status."))
        }
        return value
    }

    private func validate(_ record: Record) throws {
        guard record.version == 1, UUID(uuidString: record.identifier) != nil,
              record.imagePath.hasPrefix("/"), !record.imagePath.utf8.contains(0),
              record.requestedDestinationPath.hasPrefix("/"), !record.requestedDestinationPath.utf8.contains(0),
              record.imageURL.pathExtension == "sparsebundle", !record.relativeGameFolder.isEmpty,
              record.mountPath.map({ $0.hasPrefix("/") && $0 != "/" && !$0.utf8.contains(0) }) ?? true,
              !record.relativeGameFolder.contains("/"), ![".", ".."].contains(record.relativeGameFolder),
              record.relativeGameFolder == record.requestedDestination.lastPathComponent,
              samePath(record.imageURL.deletingLastPathComponent(), record.requestedDestination.deletingLastPathComponent()),
              record.imageURL.lastPathComponent == record.relativeGameFolder + ".sparsebundle" else {
            throw LauncherFailure(L("The saved APFS game volume configuration is invalid."))
        }
    }

    private func validatedDestination(_ requested: URL) throws -> URL {
        guard requested.isFileURL, requested.path != "/", !requested.lastPathComponent.isEmpty else {
            throw LauncherFailure(L("Choose a local game installation folder."))
        }
        try requireNoSymlinks(requested.standardizedFileURL)
        let parent = requested.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        return parent.appendingPathComponent(requested.lastPathComponent, isDirectory: true)
    }

    private func existingAncestor(_ path: URL) throws -> URL {
        var cursor = path
        while !files.fileExists(atPath: cursor.path) {
            let parent = cursor.deletingLastPathComponent()
            guard parent.path != cursor.path else { throw LauncherFailure(L("The selected installation drive is unavailable.")) }
            cursor = parent
        }
        try requireNoSymlinks(cursor)
        return cursor
    }

    private func requireBackingAvailable(_ path: URL) throws {
        let components = path.standardizedFileURL.pathComponents
        if components.count >= 3, components[1] == "Volumes" {
            let drive = URL(fileURLWithPath: "/Volumes", isDirectory: true).appendingPathComponent(components[2], isDirectory: true)
            guard files.fileExists(atPath: drive.path), (try? drive.resourceValues(forKeys: [.isVolumeKey]).isVolume) == true else {
                throw LauncherFailure(L("Reconnect the external drive containing the APFS game image and try again."))
            }
        }
    }

    private func requireNoSymlinks(_ path: URL) throws {
        var cursor = URL(fileURLWithPath: "/", isDirectory: true)
        for component in path.standardizedFileURL.pathComponents.dropFirst() {
            cursor.appendPathComponent(component)
            if let attributes = try? files.attributesOfItem(atPath: cursor.path), attributes[.type] as? FileAttributeType == .typeSymbolicLink {
                // macOS exposes its temporary folders through these system aliases.
                guard ["/tmp", "/var"].contains(cursor.path) else {
                    throw LauncherFailure(L("Choose a game image location without symbolic links."))
                }
            }
        }
    }

    private func requireImage(_ image: URL) throws {
        try requireNoSymlinks(image)
        guard (try? files.attributesOfItem(atPath: image.path)[.type] as? FileAttributeType) == .typeDirectory else {
            throw LauncherFailure(L("The managed APFS game image is missing or incomplete. Its files have been kept for recovery."))
        }
    }

    private func readRecord(_ url: URL) throws -> Record {
        try requireNoSymlinks(url)
        guard files.fileExists(atPath: url.path) else {
            throw LauncherFailure(L("The APFS game image or its ownership record is missing. Reconnect its drive and try again."))
        }
        do { return try JSONDecoder().decode(Record.self, from: boundedRead(url)) }
        catch let error as LauncherFailure { throw error }
        catch { throw LauncherFailure(L("The APFS game volume ownership record is invalid. Existing image files have been kept.")) }
    }

    private func writeRecord(_ record: Record, createOnly: Bool = false) throws {
        let ownership = Self.ownershipURL(for: record.imageURL)
        try requireNoSymlinks(ownership)
        let bytes = try JSONEncoder().encode(record)
        if createOnly { try exclusiveWrite(bytes, to: ownership) }
        else { try bytes.write(to: ownership, options: .atomic) }
    }

    private func boundedRead(_ url: URL) throws -> Data {
        guard try files.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeRegular else {
            throw LauncherFailure(L("The APFS game volume metadata is not a regular file."))
        }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let bytes = try input.read(upToCount: 65_537) ?? Data()
        guard bytes.count <= 65_536 else { throw LauncherFailure(L("The APFS game volume metadata is too large.")) }
        return bytes
    }

    private func exclusiveWrite(_ bytes: Data, to url: URL) throws {
        let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw LauncherFailure(L("The APFS game image location is already in use.")) }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? output.close() }
        try output.write(contentsOf: bytes)
        try output.synchronize()
    }

    private func samePath(_ first: URL, _ second: URL) -> Bool { first.standardizedFileURL.path == second.standardizedFileURL.path }
    private func volumeName(_ record: Record) -> String { "Firestorm Games " + record.identifier.prefix(8) }
    private func commandFailure(_ operation: String, result: CommandResult, userMessage: String? = nil) -> CommandFailure {
        let detail = result.error.isEmpty ? String(decoding: result.output.prefix(4096), as: UTF8.self) : String(result.error.prefix(4096))
        return CommandFailure(stage: operation, code: result.status, detail: detail, userMessage: userMessage)
    }

    static func volumeInfo(at url: URL) throws -> VolumeInfo {
        var filesystem = statfs()
        guard statfs(url.path, &filesystem) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let name = withUnsafeBytes(of: filesystem.f_fstypename) { bytes in
            String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        let values = try url.resourceValues(forKeys: [.volumeSupportsFileCloningKey, .volumeUUIDStringKey, .volumeNameKey, .volumeIsReadOnlyKey])
        return VolumeInfo(fileSystem: name, supportsCloning: values.volumeSupportsFileCloning == true,
                          uuid: values.volumeUUIDString, name: values.volumeName, isReadOnly: values.volumeIsReadOnly == true)
    }

    static func runHdiutil(_ arguments: [String]) throws -> CommandResult {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("firestorm-hdiutil-" + UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: folder) }
        let stdout = folder.appendingPathComponent("stdout"), stderr = folder.appendingPathComponent("stderr")
        guard files.createFile(atPath: stdout.path, contents: nil), files.createFile(atPath: stderr.path, contents: nil) else {
            throw LauncherFailure(L("Could not create the disk image operation log."))
        }
        let output = try FileHandle(forWritingTo: stdout), errors = try FileHandle(forWritingTo: stderr)
        defer { try? output.close(); try? errors.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = output; process.standardError = errors
        try process.run()
        process.waitUntilExit()
        try output.synchronize(); try errors.synchronize()
        let resultFile = try FileHandle(forReadingFrom: stdout), errorFile = try FileHandle(forReadingFrom: stderr)
        defer { try? resultFile.close(); try? errorFile.close() }
        let bytes = try resultFile.read(upToCount: 4 * 1024 * 1024 + 1) ?? Data()
        guard bytes.count <= 4 * 1024 * 1024 else { throw LauncherFailure(L("The disk image status is too large.")) }
        let error = String(decoding: try errorFile.read(upToCount: 4096) ?? Data(), as: UTF8.self)
        return CommandResult(status: process.terminationStatus, output: bytes, error: error)
    }
}
