import Darwin
import Foundation

enum LauncherStorageTests {
    private struct Failure: Error, CustomStringConvertible { let description: String }

    static func run() throws -> Int {
        let files = FileManager.default
        let work = files.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("firestorm-storage-tests-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: work) }
        var checks = 0
        func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
            checks += 1
            if try !condition() { throw Failure(description: message) }
        }
        func write(_ path: String, bytes: Int, root: URL) throws -> URL {
            let url = root.appendingPathComponent(path)
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 65, count: bytes).write(to: url)
            return url
        }
        func allocated(_ url: URL) throws -> Int64 {
            var value = stat()
            guard lstat(url.path, &value) == 0 else { throw Failure(description: "Could not stat storage fixture") }
            return Int64(value.st_blocks) * 512
        }
        func record(_ image: URL, root: URL? = nil, uuid: String? = nil) -> APFSGameVolume.Record {
            APFSGameVolume.Record(identifier: UUID().uuidString, imagePath: image.path,
                requestedDestinationPath: work.appendingPathComponent("Requested").path,
                relativeGameFolder: root?.lastPathComponent ?? "Game", volumeUUID: uuid,
                mountPath: root?.deletingLastPathComponent().path, creationComplete: true)
        }

        var capacityReads = [URL]()
        let empty = try LauncherStorage.inspect(root: nil, record: nil, availableBytes: { capacityReads.append($0); return 123 })
        try expect(empty.client == nil && empty.addonBackups == nil && empty.image == nil,
                   "No selection is unavailable, not a zero-byte installed client")
        try expect(empty.gameVolumeAvailableBytes == nil && empty.backingVolumeAvailableBytes == nil,
                   "No selected volume has no invented free space")
        try expect(empty.entriesScanned == 0 && capacityReads.isEmpty, "No selected roots do not scan home or the system disk")

        let game = work.appendingPathComponent("Game", isDirectory: true)
        let data = try write("Data/data.000", bytes: 4096, root: game)
        let addon = try write("_midnight_/Interface/AddOns/Alpha/Alpha.lua", bytes: 2048, root: game)
        let backup = try write("_midnight_/Interface/.firestorm-addon-backups/update-example/original/Alpha/Alpha.lua", bytes: 1024, root: game)
        try files.linkItem(at: data, to: game.appendingPathComponent("Data/alias.000"))
        let backupLink = game.appendingPathComponent("_midnight_/Interface/.firestorm-addon-backups/update-example/original/shared.000")
        try files.linkItem(at: data, to: backupLink)
        var progressCount = 0
        let basic = try LauncherStorage.inspect(root: game, record: nil, progress: { _ in progressCount += 1 }, availableBytes: { url in
            capacityReads.append(url); return 500_000_000
        })
        try expect(basic.client?.logicalBytes == 7168, "Hard-linked files count once across the client tree")
        try expect(basic.client?.fileCount == 3, "Hard links do not inflate the regular-file count")
        try expect(basic.client?.allocatedBytes == allocated(data) + allocated(addon) + allocated(backup),
                   "Allocated bytes are the filesystem's reported file blocks, not apparent file lengths")
        try expect(basic.addonBackups?.logicalBytes == 5120 && basic.addonBackups?.fileCount == 2,
                   "Backups have an independent hard-link-deduplicated subtotal")
        try expect(basic.client?.isComplete == true && basic.addonBackups?.isComplete == true && basic.issues.isEmpty,
                   "A readable regular client scan is complete")
        try expect(basic.gameVolumeAvailableBytes == 500_000_000 && basic.backingVolumeAvailableBytes == nil,
                   "Ordinary clients expose only their actual selected volume")
        try expect(capacityReads == [game] && progressCount > 0, "Capacity and progress refer to the selected tree")

        let image = work.appendingPathComponent("Game.sparsebundle", isDirectory: true)
        let band = try write("bands/0", bytes: 65_536, root: image)
        let info = try write("Info.plist", bytes: 13, root: image)
        let uuid = try game.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        guard let uuid else { throw Failure(description: "Storage fixture has no volume UUID") }
        capacityReads.removeAll()
        let managed = try LauncherStorage.inspect(root: game, record: record(image, root: game, uuid: uuid), availableBytes: { url in
            capacityReads.append(url); return url == game ? 1000 : 2000
        })
        try expect(managed.client?.logicalBytes == 7168 && managed.addonBackups?.logicalBytes == 5120,
                   "The managed image does not add its client's sizes into the client total again")
        try expect(managed.image?.logicalBytes == 65_549 && managed.image?.fileCount == 2,
                   "The sparsebundle's bands and metadata form their own measurement")
        try expect(managed.image?.allocatedBytes == allocated(band) + allocated(info),
                   "Sparsebundle disk usage uses allocated file blocks")
        try expect(managed.gameVolumeAvailableBytes == 1000 && managed.backingVolumeAvailableBytes == 2000,
                   "Virtual game volume capacity and actual backing-drive capacity remain distinct")
        try expect(capacityReads == [game, work], "Image capacity is sampled on its backing drive, not the mounted game volume")

        let wrongMount = try LauncherStorage.inspect(root: game,
            record: record(image, root: game, uuid: UUID().uuidString), availableBytes: { _ in 100 })
        try expect(wrongMount.client == nil && wrongMount.gameVolumeAvailableBytes == nil,
                   "A saved image UUID cannot scan a replacement volume at the same mount path")
        try expect(wrongMount.issues.contains(.clientUnavailable) && wrongMount.image != nil,
                   "A detached game's image can still have measurable backing files")

        let missingRoot = try LauncherStorage.inspect(root: work.appendingPathComponent("Missing"), record: nil, availableBytes: { _ in
            throwIfCalled(); return 1
        })
        try expect(missingRoot.client == nil && missingRoot.gameVolumeAvailableBytes == nil && missingRoot.issues.contains(.clientUnavailable),
                   "A missing game does not fall back to free space on another volume")
        let missingImage = try LauncherStorage.inspect(root: nil,
            record: record(work.appendingPathComponent("Missing.sparsebundle")), availableBytes: { _ in 9000 })
        try expect(missingImage.image == nil && missingImage.backingVolumeAvailableBytes == 9000,
                   "Missing image bytes stay unavailable even when the backing drive is present")
        try expect(missingImage.issues.contains(.imageUnavailable), "Missing image state is explicit")

        let absentDrive = URL(fileURLWithPath: "/Volumes/Firestorm-unmounted-" + UUID().uuidString + "/mid/Game.sparsebundle")
        var absentReads = 0
        let disconnected = try LauncherStorage.inspect(root: nil, record: record(absentDrive), availableBytes: { _ in absentReads += 1; return 1_000_000 })
        try expect(disconnected.image == nil && disconnected.backingVolumeAvailableBytes == nil && absentReads == 0,
                   "A disconnected SSD never inherits the system volume's available space")

        let zero = try LauncherStorage.inspect(root: game, record: nil, availableBytes: { _ in 0 })
        let unknown = try LauncherStorage.inspect(root: game, record: nil, availableBytes: { _ in nil })
        let negative = try LauncherStorage.inspect(root: game, record: nil, availableBytes: { _ in -1 })
        try expect(zero.gameVolumeAvailableBytes == 0, "A full volume remains a known zero")
        try expect(unknown.gameVolumeAvailableBytes == nil && negative.gameVolumeAvailableBytes == nil,
                   "Unavailable and invalid free-space samples do not become a known zero")

        let outside = work.appendingPathComponent("Other installation", isDirectory: true)
        _ = try write("private.data", bytes: 1_000_000, root: outside)
        try files.createSymbolicLink(at: game.appendingPathComponent("Other"), withDestinationURL: outside)
        try files.createSymbolicLink(at: game.appendingPathComponent("linked-file"), withDestinationURL: outside.appendingPathComponent("private.data"))
        let linked = try LauncherStorage.inspect(root: game, record: nil)
        try expect(linked.client?.logicalBytes == 7168, "Directory and file links cannot import bytes from another installation")
        try expect(linked.issues.contains(.skippedLinks) && linked.client?.isComplete == false,
                   "Excluded links mark a lower-bound result instead of silently claiming completeness")
        let rootLink = work.appendingPathComponent("Root alias", isDirectory: true)
        try files.createSymbolicLink(at: rootLink, withDestinationURL: game)
        let symlinkedRoot = try LauncherStorage.inspect(root: rootLink, record: nil)
        try expect(symlinkedRoot.client == nil && symlinkedRoot.issues.contains(.clientUnavailable), "A selected root link is not traversed")
        let parentLink = work.appendingPathComponent("Parent alias", isDirectory: true)
        try files.createSymbolicLink(at: parentLink, withDestinationURL: work)
        let symlinkedParent = try LauncherStorage.inspect(root: parentLink.appendingPathComponent("Game"), record: nil)
        try expect(symlinkedParent.client == nil, "Links in selected-root ancestors cannot redirect the scan")

        let limited = try LauncherStorage.inspect(root: game, record: nil,
            limits: .init(maximumEntries: 1, maximumDepth: 128, maximumSeconds: 30))
        try expect(limited.client?.isComplete == false && limited.issues.contains(.limitReached), "Entry budget produces an explicit partial result")
        try expect(limited.entriesScanned == 1 && limited.addonBackups == nil, "Unvisited backups are unknown, not an invented zero")
        let shallow = try LauncherStorage.inspect(root: game, record: nil,
            limits: .init(maximumEntries: 1000, maximumDepth: 0, maximumSeconds: 30))
        try expect(shallow.issues.contains(.limitReached) && shallow.client?.isComplete == false,
                   "Depth budget prevents unbounded directory recursion")
        try expect(LauncherStorage.Limits(maximumEntries: -1, maximumDepth: -1, maximumSeconds: .infinity).maximumEntries == 1,
                   "Invalid limits cannot disable bounded accounting")

        let timed = try LauncherStorage.inspect(root: game, record: record(image, root: game, uuid: uuid),
            limits: .init(maximumEntries: 1000, maximumDepth: 128, maximumSeconds: 0.01),
            progress: { _ in Thread.sleep(forTimeInterval: 0.02) })
        try expect(timed.issues.contains(.limitReached) && timed.client?.isComplete == false,
                   "Elapsed-time budget stops a slow scan between filesystem entries")
        try expect(timed.image == nil, "An image not started before the shared deadline stays unknown, not a zero-byte image")

        let sparseGame = work.appendingPathComponent("Sparse", isDirectory: true)
        try files.createDirectory(at: sparseGame, withIntermediateDirectories: false)
        let sparseFile = sparseGame.appendingPathComponent("sparse.data")
        guard files.createFile(atPath: sparseFile.path, contents: nil) else { throw Failure(description: "Could not create sparse fixture") }
        let sparseHandle = try FileHandle(forWritingTo: sparseFile)
        try sparseHandle.seek(toOffset: 16 * 1024 * 1024)
        try sparseHandle.write(contentsOf: Data([1, 2, 3, 4]))
        try sparseHandle.close()
        let sparse = try LauncherStorage.inspect(root: sparseGame, record: nil)
        try expect(sparse.client?.logicalBytes == 16 * 1024 * 1024 + 4,
                   "Sparse file logical length includes holes")
        try expect(sparse.client?.allocatedBytes == allocated(sparseFile) && sparse.client!.allocatedBytes < sparse.client!.logicalBytes,
                   "Sparse file holes do not become allocated disk bytes")
        _ = try write(".hidden/download.part", bytes: 7, root: sparseGame)
        let hidden = try LauncherStorage.inspect(root: sparseGame, record: nil)
        try expect(hidden.client?.logicalBytes == sparse.client!.logicalBytes + 7 && hidden.client?.fileCount == 2,
                   "Hidden resumable downloads remain part of the client measurement")

        if geteuid() != 0 {
            let denied = game.appendingPathComponent("Denied", isDirectory: true)
            _ = try write("keep", bytes: 20, root: denied)
            try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: denied.path)
            defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: denied.path) }
            let inaccessible = try LauncherStorage.inspect(root: game, record: nil)
            try expect(inaccessible.issues.contains(.unreadableEntries) && inaccessible.client?.isComplete == false,
                       "An inaccessible directory is a partial result, not silently empty")
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: denied.path)
            try files.removeItem(at: denied)
        }

        let cancelled = LauncherStorage.Cancellation()
        cancelled.cancel()
        do { _ = try LauncherStorage.inspect(root: game, record: nil, cancellation: cancelled); throw Failure(description: "Pre-cancelled scan started") }
        catch is CancellationError { checks += 1 }
        let during = LauncherStorage.Cancellation()
        do {
            _ = try LauncherStorage.inspect(root: game, record: nil, cancellation: during, progress: { _ in during.cancel() })
            throw Failure(description: "Progress cancellation was ignored")
        } catch is CancellationError { checks += 1 }

        let fifo = game.appendingPathComponent("fixture.fifo")
        guard mkfifo(fifo.path, 0o600) == 0 else { throw Failure(description: "Could not create FIFO fixture") }
        let special = try LauncherStorage.inspect(root: game, record: nil)
        try expect(special.client?.logicalBytes == 7168 && special.issues.contains(.unreadableEntries),
                   "Special nodes are excluded without opening or blocking on them")
        try files.removeItem(at: fifo)

        let emptyGame = work.appendingPathComponent("Empty", isDirectory: true)
        try files.createDirectory(at: emptyGame, withIntermediateDirectories: false)
        let noBackups = try LauncherStorage.inspect(root: emptyGame, record: nil)
        try expect(noBackups.client?.logicalBytes == 0 && noBackups.client?.isComplete == true,
                   "An existing empty tree can be a measured zero")
        try expect(noBackups.addonBackups?.logicalBytes == 0 && noBackups.addonBackups?.isComplete == true,
                   "An entirely scanned client without backups has a known zero backup subtotal")
        return checks
    }

    private static func throwIfCalled() { preconditionFailure("Unexpected capacity read for missing storage") }
}
