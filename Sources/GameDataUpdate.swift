import Foundation
import Darwin

/// A data-only update. The running game, application bundle, settings and
/// add-ons stay outside the transaction. Both revisions can read the merged
/// storage, so a quit between the directory swap and .fsbuild is recoverable.
struct GameDataUpdate {
    private let core: LauncherCore
    init(core: LauncherCore = LauncherCore()) { self.core = core }

    static let stageName = ".firestorm-update-68974e"
    static let markerName = ".firestorm-full-data.json"
    static let supplemental = CleanInstaller.objects.filter {
        $0.kind == "config" || $0.key == CleanInstaller.installKey || $0.key == CleanInstaller.streamingKey
    }

    static func hasPartialFullDownload(in root: URL) -> Bool {
        FullClientDownloader.previousDownload(in: root) == .pending
    }

    private func requireStopped() throws {
        guard !LauncherCore.gameIsRunning() else {
            throw LauncherFailure(L("Close all running copies of World of Warcraft first."))
        }
    }

    func install(in game: GameInstallation, cancellation: InstallCancellation, backingVolume: URL? = nil,
                 progress: @escaping (InstallProgress) -> Void) throws {
        let root = game.root.standardizedFileURL
        _ = try GameInstallation.inspect(root)
        let lock = try core.acquireLock(root)
        defer { LauncherCore.releaseLock(lock) }
        try cancellation.check()
        try requireStopped()

        let fsbuild = root.appendingPathComponent(".fsbuild")
        try LauncherCore.ensureMutablePath(fsbuild, root: root)
        let original = try GameInstallation.boundedRead(fsbuild)
        guard let text = String(data: original, encoding: .utf8), let metadata = GameBuildMetadata(text) else {
            throw LauncherFailure(L("The selected client does not use the supported Firestorm data configuration."))
        }
        guard metadata.revision == .previous else { return }
        guard !Self.hasPartialFullDownload(in: root) else {
            throw LauncherFailure(L("Finish the paused full download before installing the update."))
        }
        let activity = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "Updating Firestorm game data")
        defer { ProcessInfo.processInfo.endActivity(activity) }

        let files = FileManager.default
        let source = core.routing.streamingSource
        let next = metadata.updating(to: .current, source: source)
        let installed = root.appendingPathComponent("Data", isDirectory: true)
        try LauncherCore.ensureMutablePath(installed, root: root)
        if try installed.resourceValues(forKeys: [.volumeSupportsFileCloningKey]).volumeSupportsFileCloning == false {
            throw LauncherFailure(L("The game update requires an APFS volume with file cloning support."))
        }
        let transfer = try FullDownloadPlan.revisionPatch(in: core.resources)
        let stage = root.appendingPathComponent(Self.stageName, isDirectory: true)
        try LauncherCore.ensureMutablePath(stage, root: root)
        let downloads = try prepareCache(stage, part: transfer.part)
        let staged = stage.appendingPathComponent("Data", isDirectory: true)
        let activation = ".firestorm-68974e-ready"
        let receipt = installed.appendingPathComponent(activation)
        let pending = stage.appendingPathComponent("activation")
        try LauncherCore.ensureMutablePath(receipt, root: root)
        // The receipt moves WITH Data. A matching transaction ID means the
        // previous swap completed, even if .fsbuild was never committed.
        let transaction = try? GameInstallation.boundedRead(pending)
        let swapped = transaction?.count == 36 && transaction == (try? GameInstallation.boundedRead(receipt))
        if !swapped {
            for volume in [root, backingVolume].compactMap({ $0 }) {
                guard let bytes = VolumeCapacity.availableBytes(at: volume) else {
                    throw LauncherFailure(L("Could not determine free space on the selected installation volume."))
                }
                guard bytes >= 2_000_000_000 else {
                    throw LauncherFailure(L("The game data update needs 2 GB of free space."))
                }
            }
            let total = Self.supplemental.reduce(transfer.part.size) { $0 + $1.size }
            let container = downloads.appendingPathComponent(transfer.part.file)
            try fetch(transfer, to: container, total: total, source: source, cancellation: cancellation, progress: progress)
            try CleanInstaller.download(Self.supplemental, to: downloads, stage: stage, source: source,
                                        cancellation: cancellation) { item in
                progress(.init(message: item.message, completedBytes: transfer.part.size + item.completedBytes,
                               totalBytes: total, bytesPerSecond: item.bytesPerSecond,
                               estimatedRemainingSeconds: item.estimatedRemainingSeconds, isNetworkTransfer: item.isNetworkTransfer))
            }
            try cancellation.check()
            try requireStopped()
            progress(.init(message: L("Installing Firestorm game data 68974e…"), completedBytes: total,
                           totalBytes: total, bytesPerSecond: 0))
            try FullClientDownloader.requireRegularTree(installed)
            try FullClientDownloader.requireRegularTree(stage)
            if files.fileExists(atPath: staged.path) { try files.removeItem(at: staged) }
            guard clonefile(installed.path, staged.path, 0) == 0 else {
                throw LauncherFailure(L("The game update requires an APFS volume with file cloning support."))
            }
            try merge(transfer.part, from: container, into: staged, cancellation: cancellation)
            let id = Data(UUID().uuidString.utf8)
            try id.write(to: pending, options: .atomic)
            try id.write(to: staged.appendingPathComponent(activation), options: .atomic)
        }
        try cancellation.check()
        try requireStopped()
        guard try GameInstallation.boundedRead(fsbuild) == original, !Self.hasPartialFullDownload(in: root) else {
            throw LauncherFailure(L("The installation changed during the update. Check the game and try again."))
        }
        // Under the installation lock, retire only a recognized empty or
        // already-published D checkpoint. Preserve any leftover prior tree.
        let oldStage = root.appendingPathComponent(".firestorm-full-download")
        switch FullClientDownloader.previousDownload(in: root) {
        case .empty:
            try files.removeItem(at: oldStage.appendingPathComponent("checkpoint.json"))
        case .completed:
            try files.moveItem(at: oldStage, to: root.appendingPathComponent(".firestorm-completed-" + UUID().uuidString))
        case .pending:
            throw LauncherFailure(L("Finish the paused full download before installing the update."))
        case .none: break
        }
        if !swapped { try FullClientDownloader.publish(stagedData: staged, installedData: installed) }
        // No cancellation point between publication and the metadata commit.
        // On write failure keep the receipt and prior Data for a safe retry.
        try next.write(to: fsbuild, atomically: true, encoding: .utf8)
        try? files.removeItem(at: receipt)
        try? files.removeItem(at: stage)
    }

    private func prepareCache(_ stage: URL, part: FullDownloadPlan.Part) throws -> URL {
        let files = FileManager.default
        let owner = stage.appendingPathComponent("owner")
        let downloads = stage.appendingPathComponent("downloads", isDirectory: true)
        let tag = Data(CleanInstaller.build.utf8)
        if !files.fileExists(atPath: stage.path) {
            try files.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try tag.write(to: owner, options: .withoutOverwriting)
        }
        try FullClientDownloader.requireRegularTree(stage)
        let names = try files.contentsOfDirectory(atPath: stage.path)
        guard (try? GameInstallation.boundedRead(owner)) == tag,
              Set(names).isSubset(of: ["owner", "Data", "downloads", "activation"]) else {
            throw LauncherFailure(L("The game update folder contains unexpected files."))
        }
        try files.createDirectory(at: downloads, withIntermediateDirectories: true)
        let allowed = Self.supplemental.map(\.key) + [part.file]
        for url in try files.contentsOfDirectory(at: downloads, includingPropertiesForKeys: [.isRegularFileKey]) {
            let name = url.lastPathComponent
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                  name == "download.log" || allowed.contains(where: { name == $0 || name == $0 + ".part" }) else {
                throw LauncherFailure(L("The game update folder contains unexpected files."))
            }
        }
        return downloads
    }

    private func fetch(_ transfer: FullDownloadPlan.Transfer, to file: URL, total: Int64,
                       source: FirestormRouting.StreamingSource, cancellation: InstallCancellation,
                       progress: @escaping (InstallProgress) -> Void) throws {
        let part = transfer.part
        if FileManager.default.fileExists(atPath: file.path) {
            if try FullClientDownloader.validPart(file, part: part, cancellation: cancellation) { return }
            try FileManager.default.removeItem(at: file)
        }
        var transport = FullClientDownloader.Transport(preferRussianMirror: source == .russian)
        var estimator = GameDownloadEstimator()
        try transport.fetch(transfer, to: file, cancellation: cancellation, trace: nil, index: 0, count: 1,
                            retry: { estimator = GameDownloadEstimator() }) { received, _ in
            let estimate = estimator.sample(completedBytes: received, remainingBytes: max(0, total - received))
            progress(.init(message: L("Downloading Firestorm game data 68974e…"), completedBytes: received,
                           totalBytes: total, bytesPerSecond: estimate.bytesPerSecond,
                           estimatedRemainingSeconds: estimate.remainingSeconds, isNetworkTransfer: true))
        }
    }

    private func merge(_ part: FullDownloadPlan.Part, from container: URL, into data: URL,
                       cancellation: InstallCancellation) throws {
        let entries = try CPatchArchive.read(container).filter { $0.kind == 1 }
        let embedded = CleanInstaller.objects.filter { object in !Self.supplemental.contains { $0.key == object.key } }
        guard entries.count == part.files, entries.reduce(UInt64(0), { $0 + $1.length }) == UInt64(part.content),
              embedded.allSatisfy({ object in entries.contains { $0.key == object.key && $0.length == object.size } }) else {
            throw LauncherFailure(L("A full game archive does not match its manifest."))
        }
        let files = FileManager.default
        let storage = data.appendingPathComponent("data", isDirectory: true)
        let snapshot = storage.appendingPathComponent(".firestorm-existing.entries")
        if files.fileExists(atPath: snapshot.path) { try files.removeItem(at: snapshot) }
        try CASCStorage.snapshotExisting(in: storage, cancellation: cancellation)
        let first = try CASCStorage.nextArchiveNumber(in: storage)
        guard first < 1023 else { throw LauncherFailure(L("The local CASC store has no space for another archive.")) }
        let spans = entries.map { CASCSpan(key: $0.key, offset: $0.offset, length: $0.length) }
        try CASCStorage.writeArchive(in: storage, number: first, source: container, objects: spans, cancellation: cancellation)
        let downloads = container.deletingLastPathComponent()
        let extra = Self.supplemental.filter { $0.kind == "data" }.map {
            CASCObject(key: $0.key, file: downloads.appendingPathComponent($0.key))
        }
        try CASCStorage.writeObjects(in: storage, number: first + 1, objects: extra, cancellation: cancellation)
        try CASCStorage.finalizeArchives(in: storage, numbers: [first, first + 1], cancellation: cancellation)
        for object in Self.supplemental where object.kind == "config" {
            let key = object.key
            let target = data.appendingPathComponent("config/\(key.prefix(2))/\(key.dropFirst(2).prefix(2))/\(key)")
            try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contentsOf: downloads.appendingPathComponent(key)).write(to: target, options: .atomic)
        }
        let marker = data.appendingPathComponent(Self.markerName)
        if files.fileExists(atPath: marker.path),
           var completion = try? JSONDecoder().decode([String: String].self, from: GameInstallation.boundedRead(marker)),
           completion["build"] == CleanInstaller.previousBuild, completion["locale"] != nil {
            completion["build"] = CleanInstaller.build
            try JSONEncoder().encode(completion).write(to: marker, options: .atomic)
        }
    }
}
