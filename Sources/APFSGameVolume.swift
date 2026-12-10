import Foundation
import Darwin

/// A launcher-owned APFS filesystem inside an ordinary sparsebundle file. The
/// backing disk is never repartitioned, formatted, erased, or detached here.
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
    struct VolumeInfo {
        let fileSystem: String
        let supportsCloning: Bool
        let uuid: String?
        let name: String?
        init(fileSystem: String, supportsCloning: Bool, uuid: String?, name: String? = nil) {
            self.fileSystem = fileSystem; self.supportsCloning = supportsCloning; self.uuid = uuid; self.name = name
        }
    }
    struct CommandResult {
        let status: Int32
        let output: Data
        let error: String
        init(status: Int32, output: Data, error: String = "") { self.status = status; self.output = output; self.error = error }
    }
    typealias Runner = ([String]) throws -> CommandResult
    private struct Marker: Codable { let version: Int; let identifier: String; let imagePath: String }
    private let runner: Runner
    private let inspectVolume: (URL) throws -> VolumeInfo
    private let availableBytes: (URL) -> Int64?
    private let files = FileManager.default
    static let logicalSizeGiB = 160
    static let minimumBackingFreeBytes: Int64 = 3_000_000_000
    static let markerName = ".firestorm-volume.json"

    init(runner: @escaping Runner = APFSGameVolume.runHdiutil,
         inspectVolume: @escaping (URL) throws -> VolumeInfo = APFSGameVolume.volumeInfo,
         availableBytes: @escaping (URL) -> Int64? = { VolumeCapacity.availableBytes(at: $0) }) {
        self.runner = runner; self.inspectVolume = inspectVolume; self.availableBytes = availableBytes
    }

    static func ownershipURL(for image: URL) -> URL { image.appendingPathExtension("firestorm.json") }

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
        progress(L("Mounting the APFS game volume…"))
        let info = try runner(["info", "-plist"])
        guard info.status == 0 else { throw commandFailure("info", result: info) }
        let mount: URL
        if let attached = try attachedMount(for: record.imageURL, output: info.output) {
            mount = attached
        } else {
            try cancellation.check()
            let attached = try runner(["attach", "-plist", "-nobrowse", "-owners", "on", record.imagePath])
            guard attached.status == 0 else { throw commandFailure("attach", result: attached) }
            guard let actualMount = try mountPoint(in: plist(attached.output)) else {
                throw LauncherFailure(L("The APFS image mounted without a usable game volume. The image has been kept for recovery."))
            }
            mount = actualMount
        }
        try cancellation.check()
        let volume = try validateMount(mount, record: record, allowInitialization: true)
        record.creationComplete = true
        record.volumeUUID = volume.uuid ?? record.volumeUUID
        record.mountPath = mount.path
        try writeRecord(record)
        let destination = mount.appendingPathComponent(record.relativeGameFolder, isDirectory: true)
        try requireNoSymlinks(destination)
        return Prepared(destination: destination, record: record)
    }

    private func validateMount(_ mount: URL, record: Record, allowInitialization: Bool) throws -> VolumeInfo {
        guard mount.isFileURL, files.fileExists(atPath: mount.path) else {
            throw LauncherFailure(L("The APFS game volume is not mounted. Reconnect the drive and try again."))
        }
        try requireNoSymlinks(mount)
        let volume = try inspectVolume(mount)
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

    private func attachedMount(for image: URL, output: Data) throws -> URL? {
        let information = try plist(output)
        guard let images = information["images"] as? [[String: Any]] else { return nil }
        for attached in images {
            guard let path = attached["image-path"] as? String, path.hasPrefix("/"), !path.utf8.contains(0),
                  samePath(URL(fileURLWithPath: path), image) else { continue }
            return try mountPoint(in: attached)
        }
        return nil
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
    private func commandFailure(_ operation: String, result: CommandResult) -> LauncherFailure {
        let detail = result.error.isEmpty ? String(decoding: result.output.prefix(900), as: UTF8.self) : String(result.error.prefix(900))
        return LauncherFailure(LF("The APFS image %@ operation failed with code %@. The image has been kept for recovery. %@", operation, String(result.status), detail))
    }

    static func volumeInfo(at url: URL) throws -> VolumeInfo {
        var filesystem = statfs()
        guard statfs(url.path, &filesystem) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let name = withUnsafeBytes(of: filesystem.f_fstypename) { bytes in
            String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        let values = try url.resourceValues(forKeys: [.volumeSupportsFileCloningKey, .volumeUUIDStringKey, .volumeNameKey])
        return VolumeInfo(fileSystem: name, supportsCloning: values.volumeSupportsFileCloning == true,
                          uuid: values.volumeUUIDString, name: values.volumeName)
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
