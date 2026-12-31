import Foundation
import CryptoKit
import Darwin

/// Preserve the A + A → D transfer order for existing checkpoints. Only
/// clients already on E append the D → E archive. The native configuration
/// and the installed game application remain outside this transaction.
struct FullDownloadPlan {
    struct Identity: Decodable {
        let build: String
        let cdn: String
        enum CodingKeys: String, CodingKey { case build = "build-config", cdn = "cdn-config" }
    }
    struct Part: Decodable {
        let file: String
        let size: Int64
        let md5: String
        let files: Int
        let content: Int64
    }
    struct Archive: Decodable {
        let kind: String
        let locale: String?
        let parts: [Part]
    }
    struct Manifest: Decodable {
        let tool: String
        let to: Identity
        let from: String?
        let archives: [Archive]
    }
    struct Transfer {
        let part: Part
        let url: URL
        let russianMirror: URL
    }
    let transfers: [Transfer]
    let locale: String
    var totalBytes: Int64 { transfers.reduce(0) { $0 + $1.part.size } }
    // Span headers consume less space than the container TOC. A single extra
    // part covers the download currently being converted to local CASC storage.
    var requiredFreeBytes: Int64 { totalBytes + (transfers.map { $0.part.size }.max() ?? 0) + 1_000_000_000 }

    init(full: Data, delta: Data, locale: String) throws {
        try self.init(full: full, delta: delta, locale: locale, latest: nil)
    }

    private init(full: Data, delta: Data, locale: String, latest: Transfer?) throws {
        guard ["ruRU", "enUS", "enGB", "deDE", "frFR", "esES"].contains(locale) else {
            throw LauncherFailure(L("Unsupported game language."))
        }
        self.locale = locale
        let decoder = JSONDecoder()
        let base = try decoder.decode(Manifest.self, from: full)
        let patch = try decoder.decode(Manifest.self, from: delta)
        guard base.tool == "casc-patch 1.0", patch.tool == base.tool,
              base.from == nil, base.to.build == "69a0188874d19c016527bb127d596040",
              base.to.cdn == "8c87c088860934d2072933824ac56314",
              patch.from == base.to.build, patch.to.build == GameDataRevision.previous.build,
              patch.to.cdn == GameDataRevision.previous.cdn else {
            throw LauncherFailure(L("The full download manifests do not match the supported game build."))
        }
        let contentLocale = locale == "enGB" ? "enUS" : locale
        var selected: [Transfer] = []
        for (manifest, folder) in [(base, "full"), (patch, "casc-a-to-d")] {
            guard manifest.archives.contains(where: { $0.kind == "common" }),
                  manifest.archives.contains(where: { $0.kind == "text" && $0.locale == contentLocale }),
                  manifest.archives.contains(where: { $0.kind == "speech" && $0.locale == contentLocale }) else {
                throw LauncherFailure(L("The full download manifest is missing the selected language."))
            }
            for archive in manifest.archives where archive.kind == "common" ||
                (["text", "speech"].contains(archive.kind) && archive.locale == contentLocale) {
                for part in archive.parts {
                    selected.append(try Self.transfer(part, folder: folder))
                }
            }
        }
        if let latest { selected.append(latest) }
        guard !selected.isEmpty, selected.count < 512,
              Set(selected.map { $0.part.file }).count == selected.count else {
            throw LauncherFailure(L("The full download manifest contains duplicate or excessive archives."))
        }
        transfers = selected
    }

    private static func transfer(_ part: Part, folder: String) throws -> Transfer {
        guard part.file.range(of: #"^[A-Za-z0-9.-]+\.cpatch$"#, options: .regularExpression) != nil,
              !part.file.contains(".."), part.size > 64, part.size <= 1_100_000_000,
              part.md5.range(of: #"^[0-9a-f]{32}$"#, options: .regularExpression) != nil,
              part.files >= 0, part.files <= 2_000_000,
              part.content >= 0, part.content < part.size else {
            throw LauncherFailure(L("The full download manifest contains an invalid archive."))
        }
        let path = "/68974/\(folder)/\(part.file)"
        return Transfer(part: part,
            url: URL(string: "https://midnight-1207.launcher-cdn.firestorm-servers.com" + path)!,
            russianMirror: URL(string: "http://midnight-1207.launcher-cdn-proxy.firestorm-servers.com" + path)!)
    }

    private static func read(_ name: String, in resources: URL, sha256: String) throws -> Data {
        let folder = resources.appendingPathComponent("FullDownload", isDirectory: true)
        let bytes = try Data(contentsOf: folder.appendingPathComponent(name))
        guard SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == sha256 else {
            throw LauncherFailure(L("The bundled full download manifest failed its checksum."))
        }
        return bytes
    }

    static func revisionPatch(in resources: URL) throws -> Transfer {
        let manifest = try read("midnight-68974d-68974e.json", in: resources,
                                sha256: "c3c39e027d72693a9adb192536558eb0b250f184f91922b2d280127e454c4cda")
        return try parseRevisionPatch(manifest)
    }

    /// The D → E manifest lists empty language containers. Only its common
    /// archive has game data. Refuse a changed layout instead of silently
    /// dropping any future localized payload.
    static func parseRevisionPatch(_ data: Data) throws -> Transfer {
        let patch = try JSONDecoder().decode(Manifest.self, from: data)
        let common = patch.archives.filter { $0.kind == "common" }
        guard patch.tool == "casc-patch 1.0", patch.from == GameDataRevision.previous.build,
              patch.to.build == GameDataRevision.current.build, patch.to.cdn == GameDataRevision.current.cdn,
              common.count == 1, common[0].locale == nil, common[0].parts.count == 1,
              let part = common[0].parts.first, part.file == "midnight-68974d-68974e.common.001.cpatch",
              part.files > 0, part.content > 0,
              patch.archives.allSatisfy({ archive in
                  archive.kind == "common" ||
                  (["text", "speech"].contains(archive.kind) && archive.locale != nil &&
                   archive.parts.allSatisfy { $0.files == 0 && $0.content == 0 })
              }) else {
            throw LauncherFailure(L("The full download manifests do not match the supported game build."))
        }
        return try transfer(part, folder: "casc-d-to-e")
    }

    static func bundled(in resources: URL, locale: String, revision: GameDataRevision = .current) throws -> FullDownloadPlan {
        try .init(full: read("midnight-68974-full.json", in: resources,
                             sha256: "09a072145efe5f9530f4d63fba5c453335ebb18cbd370069f8c6e1ec6981ecfb"),
                  delta: read("midnight-68974a-68974d.json", in: resources,
                              sha256: "fbc1ebc75466478cff0b3005d096f3c4c1b35ea14bf50548ae06280d0210bd15"),
                  locale: locale, latest: revision == .current ? revisionPatch(in: resources) : nil)
    }
}

final class FullClientDownloader {
    private struct Checkpoint: Codable, Equatable {
        let root: String
        let build: String
        let locale: String
        let firstArchive: Int
        var snapshotReady: Bool
    }
    private struct Completion: Codable {
        let build: String
        let locale: String
    }
    // Prior releases wrote a checkpoint even when the free-space preflight
    // failed. Do not strand a starter install on D because of an empty attempt.
    enum PreviousDownload { case none, empty, completed, pending }

    static func previousDownload(in root: URL) -> PreviousDownload {
        let files = FileManager.default
        let stage = root.appendingPathComponent(".firestorm-full-download", isDirectory: true)
        let state = stage.appendingPathComponent("checkpoint.json")
        guard files.fileExists(atPath: state.path) else { return .none }
        guard (try? LauncherCore.ensureMutablePath(state, root: root)) != nil,
              let attrs = try? files.attributesOfItem(atPath: state.path), attrs[.type] as? FileAttributeType == .typeRegular,
              let data = try? GameInstallation.boundedRead(state),
              let saved = try? JSONDecoder().decode(Checkpoint.self, from: data),
              saved.root == root.path, saved.build == CleanInstaller.previousBuild else { return .pending }
        if !saved.snapshotReady, (try? files.contentsOfDirectory(atPath: stage.path)) == ["checkpoint.json"] {
            return .empty
        }
        let marker = root.appendingPathComponent("Data/.firestorm-full-data.json")
        if (try? LauncherCore.ensureMutablePath(marker, root: root)) != nil,
           let attrs = try? files.attributesOfItem(atPath: marker.path), attrs[.type] as? FileAttributeType == .typeRegular,
           let bytes = try? GameInstallation.boundedRead(marker),
           let done = try? JSONDecoder().decode(Completion.self, from: bytes),
           done.build == saved.build, done.locale == saved.locale { return .completed }
        return .pending
    }

    private let resources: URL
    private let diagnosticsDirectory: URL?
    init(resources: URL = Bundle.main.resourceURL ?? Bundle.main.bundleURL, diagnosticsDirectory: URL? = nil) {
        self.resources = resources; self.diagnosticsDirectory = diagnosticsDirectory
    }

    func download(in game: GameInstallation, locale: String, cancellation: InstallCancellation,
                  backingVolume: URL? = nil, progress: @escaping (InstallProgress) -> Void) throws {
        let activity = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled,
            reason: "Downloading Firestorm game data")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let trace = try FullDownloadTrace(in: game, locale: locale, backingVolume: backingVolume,
                                         localDirectory: diagnosticsDirectory)
        if trace.previousRunWasInterrupted {
            progress(.init(message: L("The previous full download ended unexpectedly. Resuming saved data; diagnostic logging is active."),
                           completedBytes: 0, totalBytes: 0, bytesPerSecond: 0))
        }
        do {
            trace.phase("inspect_client")
            _ = try GameInstallation.inspect(game.root)
            trace.phase("lock_installation")
            let lock = try LauncherCore().acquireLock(game.root)
            defer { LauncherCore.releaseLock(lock) }
            try requireStopped()
            try performDownload(in: game, locale: locale, cancellation: cancellation, backingVolume: backingVolume, trace: trace, progress: progress)
            trace.finish("completed")
        } catch {
            trace.finish(cancellation.isCancelled ? "paused" : "failed", error: error)
            throw error
        }
    }

    private func performDownload(in game: GameInstallation, locale: String, cancellation: InstallCancellation,
                                 backingVolume: URL?, trace: FullDownloadTrace, progress: @escaping (InstallProgress) -> Void) throws {
        var transport = Transport(preferRussianMirror: FirestormRouting.preferRussianMirror)
        trace.phase("load_plan")
        let files = FileManager.default
        let root = game.root.standardizedFileURL
        let info = root.appendingPathComponent(".fsbuild")
        try LauncherCore.ensureMutablePath(info, root: root)
        guard let metadata = String(data: try GameInstallation.boundedRead(info), encoding: .utf8),
              let revision = GameDataRevision.detect(in: metadata) else {
            throw LauncherFailure(L("The selected client does not use the supported Firestorm data configuration."))
        }
        // Only resume a real legacy download on D. Never begin a new D
        // snapshot (including between Data publication and .fsbuild commit).
        if revision == .previous, Self.previousDownload(in: root) != .pending {
            throw LauncherFailure(L("Install the game update before starting a new full download."))
        }
        let plan = try FullDownloadPlan.bundled(in: resources, locale: locale, revision: revision)
        trace.record("plan_loaded", fields: ["parts": String(plan.transfers.count), "bytes": String(plan.totalBytes),
                                             "build_config": revision.build, "cdn_config": revision.cdn])
        let installedData = root.appendingPathComponent("Data", isDirectory: true)
        let markerName = ".firestorm-full-data.json"
        if let data = try? Data(contentsOf: installedData.appendingPathComponent(markerName)),
           let completed = try? JSONDecoder().decode(Completion.self, from: data),
           completed.build == revision.build, completed.locale == locale {
            progress(.init(message: L("Full game data is already installed for this language."),
                           completedBytes: plan.totalBytes, totalBytes: plan.totalBytes, bytesPerSecond: 0))
            return
        }
        trace.phase("check_volume")
        if let values = try? root.resourceValues(forKeys: [.volumeSupportsFileCloningKey]),
           values.volumeSupportsFileCloning == false {
            throw LauncherFailure(L("Full data download requires an APFS game volume. On exFAT, mount an APFS disk image and install the game inside it."))
        }
        let stage = root.appendingPathComponent(".firestorm-full-download", isDirectory: true)
        try LauncherCore.ensureMutablePath(stage, root: root)
        try files.createDirectory(at: stage, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        let checkpointURL = stage.appendingPathComponent("checkpoint.json")
        try LauncherCore.ensureMutablePath(checkpointURL, root: stage)
        let stagedData = stage.appendingPathComponent("Data", isDirectory: true)
        let stagedStorage = stagedData.appendingPathComponent("data", isDirectory: true)
        trace.phase("read_checkpoint")
        var checkpoint: Checkpoint
        if files.fileExists(atPath: checkpointURL.path) {
            checkpoint = try JSONDecoder().decode(Checkpoint.self, from: Data(contentsOf: checkpointURL))
            guard checkpoint.root == root.path, checkpoint.build == revision.build, checkpoint.locale == locale,
                  checkpoint.firstArchive >= 0, checkpoint.firstArchive <= 1024 - plan.transfers.count else {
                throw LauncherFailure(L("Resume the full data download using its original game language."))
            }
        } else {
            guard try files.contentsOfDirectory(atPath: stage.path).isEmpty else {
                throw LauncherFailure(L("The full download folder is not a recognized partial download."))
            }
            checkpoint = .init(root: root.path, build: revision.build, locale: locale,
                               firstArchive: try CASCStorage.nextArchiveNumber(in: installedData.appendingPathComponent("data")),
                               snapshotReady: false)
        }
        if !checkpoint.snapshotReady {
            trace.phase("prepare_snapshot")
            try cancellation.check()
            guard let virtualAvailable = VolumeCapacity.availableBytes(at: root) else {
                throw LauncherFailure(L("Could not determine free space on the selected installation volume."))
            }
            var available = virtualAvailable
            if let backingVolume {
                guard let backingAvailable = VolumeCapacity.availableBytes(at: backingVolume) else {
                    throw LauncherFailure(L("Could not determine free space on the selected installation volume."))
                }
                available = min(virtualAvailable, backingAvailable)
                trace.record("image_backing_capacity", fields: ["volume_free_bytes": String(virtualAvailable),
                             "backing_free_bytes": String(backingAvailable)])
            }
            guard available >= plan.requiredFreeBytes else {
                throw LauncherFailure(LF("Full game data needs approximately %@ of additional free space.",
                                        ByteCountFormatter.string(fromByteCount: plan.requiredFreeBytes, countStyle: .file)))
            }
            try JSONEncoder().encode(checkpoint).write(to: checkpointURL, options: .atomic)
            progress(.init(message: L("Preparing an independent copy of existing game data…"), completedBytes: 0,
                           totalBytes: plan.totalBytes, bytesPerSecond: 0))
            // Clones retain already streamed macOS assets without duplicating
            // their physical blocks. The original stays untouched until commit.
            try Self.requireRegularTree(installedData)
            try Self.requireRegularTree(stage)
            if files.fileExists(atPath: stagedData.path) { try files.removeItem(at: stagedData) }
            trace.phase("clone_data")
            let copy = try LauncherCore.run("/bin/cp", ["-cR", installedData.path, stagedData.path], allowFailure: true)
            guard copy.status == 0 else {
                throw LauncherFailure(L("Full data download requires an APFS game volume with support for independent copies."))
            }
            try cancellation.check()
            let oldSnapshot = stagedStorage.appendingPathComponent(".firestorm-existing.entries")
            if files.fileExists(atPath: oldSnapshot.path) { try files.removeItem(at: oldSnapshot) }
            trace.phase("snapshot_indices")
            try CASCStorage.snapshotExisting(in: stagedStorage, cancellation: cancellation)
            checkpoint.snapshotReady = true
            try JSONEncoder().encode(checkpoint).write(to: checkpointURL, options: .atomic)
        }
        guard checkpoint.firstArchive <= 1024 - plan.transfers.count else {
            throw LauncherFailure(L("The game data contains too many local archives for a full download."))
        }
        try Self.requireRegularTree(stage)
        let cache = stage.appendingPathComponent("downloads", isDirectory: true)
        try files.createDirectory(at: cache, withIntermediateDirectories: true)
        let jobs = try plan.transfers.indices.compactMap { index -> FullArchiveVerifier.Job? in
            let number = checkpoint.firstArchive + index
            let archive = stagedStorage.appendingPathComponent(String(format: "data.%03d", number))
            let receipt = stagedStorage.appendingPathComponent(String(format: ".firestorm-archive-%03d.entries", number))
            guard files.fileExists(atPath: archive.path), files.fileExists(atPath: receipt.path) else { return nil }
            let attributes = try files.attributesOfItem(atPath: archive.path)
            let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            return .init(number: number, bytes: min(0x40000000, max(0, size)))
        }
        let workers = FullArchiveVerifier.workerCount(for: root)
        trace.phase("resume_verify_parallel", parts: jobs.count,
                    fields: ["workers": String(workers), "archives": String(jobs.count),
                             "bytes": String(jobs.reduce(0) { $0 + $1.bytes })])
        let checked = try FullArchiveVerifier.run(jobs: jobs, workers: workers, cancellation: cancellation,
            shouldStop: { !($0 is LauncherFailure) },
            verify: { job, update in
                try CASCStorage.verifiedArchive(in: stagedStorage, number: job.number,
                                               cancellation: cancellation, progress: update)
            }, progress: { item in
                trace.progress(item.checkedBytes, total: item.totalBytes, object: item.completed, objects: item.total)
                progress(.init(message: LF("Checking saved archives — %d/%d (%d workers)…", item.completed, item.total, item.workers),
                               completedBytes: item.checkedBytes, totalBytes: item.totalBytes,
                               bytesPerSecond: item.bytesPerSecond))
            })
        var verifiedArchives: [Int: CASCStorage.VerifiedArchive] = [:]
        for number in checked.keys.sorted() {
            switch checked[number]! {
            case .success(let verified): verifiedArchives[number] = verified
            case .failure(let error):
                if !(error is LauncherFailure) {
                    let index = number - checkpoint.firstArchive
                    trace.phase("resume_verify_failed", file: plan.transfers[index].part.file,
                                part: index + 1, parts: plan.transfers.count,
                                fields: ["local_archive": String(format: "data.%03d", number)])
                }
                trace.record("resume_archive_rejected", fields: ["archive": String(format: "data.%03d", number),
                             "error": error.localizedDescription])
                // A failed device read must preserve stored data and stop. A
                // fully read but invalid receipt/archive can be rebuilt below.
                if !(error is LauncherFailure) { throw error }
            }
        }
        trace.record("resume_verification_complete", fields: ["verified": String(verifiedArchives.count),
                     "candidates": String(jobs.count), "workers": String(workers)])
        var finished: Int64 = 0
        var remainingAfter = [Int64](repeating: 0, count: plan.transfers.count)
        var remaining: Int64 = 0
        for index in plan.transfers.indices.reversed() {
            remainingAfter[index] = remaining
            if verifiedArchives[checkpoint.firstArchive + index] == nil {
                let transfer = plan.transfers[index]
                remaining += GameDownloadEstimator.remainingBytes(expected: transfer.part.size,
                    destination: cache.appendingPathComponent(transfer.part.file))
            }
        }
        var archives: [Int] = []
        for (index, transfer) in plan.transfers.enumerated() {
            try autoreleasepool {
                try cancellation.check()
                let number = checkpoint.firstArchive + index
                guard number < 1024 else { throw LauncherFailure(L("The game data contains too many local archives for a full download.")) }
                archives.append(number)
                let complete = verifiedArchives[number] != nil
                try cancellation.check()
                trace.record(complete ? "resume_archive_valid" : "resume_archive_incomplete")
                if !complete {
                    let file = cache.appendingPathComponent(transfer.part.file)
                    if files.fileExists(atPath: file.path) {
                        trace.phase("verify_cached_part", file: transfer.part.file, part: index + 1, parts: plan.transfers.count)
                        if !(try Self.validPart(file, part: transfer.part, cancellation: cancellation, trace: trace)) {
                            trace.record("cached_part_rejected")
                            try files.removeItem(at: file)
                        }
                    }
                    if !files.fileExists(atPath: file.path) {
                        var estimator = GameDownloadEstimator()
                        try transport.fetch(transfer, to: file, cancellation: cancellation, trace: trace,
                                            index: index, count: plan.transfers.count, retry: {
                            estimator = GameDownloadEstimator()
                            progress(.init(message: LF("Connection interrupted. Retrying %@…", transfer.part.file),
                                           completedBytes: finished, totalBytes: plan.totalBytes, bytesPerSecond: 0))
                        }) { received, usingMirror in
                            let estimate = estimator.sample(completedBytes: received,
                                remainingBytes: max(0, transfer.part.size - received) + remainingAfter[index])
                            trace.progress(received, total: transfer.part.size)
                            progress(.init(message: (usingMirror ? "RU · " : "") + LF("Downloading %@…", transfer.part.file),
                                           completedBytes: finished + received, totalBytes: plan.totalBytes,
                                           bytesPerSecond: estimate.bytesPerSecond,
                                           estimatedRemainingSeconds: estimate.remainingSeconds, isNetworkTransfer: true))
                        }
                    }
                    progress(.init(message: LF("Installing %@…", transfer.part.file), completedBytes: finished + transfer.part.size,
                                   totalBytes: plan.totalBytes, bytesPerSecond: 0))
                    trace.phase("parse_patch", file: transfer.part.file, part: index + 1, parts: plan.transfers.count)
                    let entries = try CPatchArchive.read(file).filter { $0.kind == 1 }
                    trace.record("patch_parsed", fields: ["objects": String(entries.count), "content_bytes": String(entries.reduce(UInt64(0), { $0 + $1.length }))])
                    guard entries.count == transfer.part.files,
                          entries.reduce(UInt64(0), { $0 + $1.length }) == UInt64(transfer.part.content) else {
                        throw LauncherFailure(L("A full game archive does not match its manifest."))
                    }
                    let spans = entries.map { CASCSpan(key: $0.key, offset: $0.offset, length: $0.length) }
                    trace.phase("write_casc", file: transfer.part.file, part: index + 1, parts: plan.transfers.count,
                                fields: ["archive": String(format: "data.%03d", number), "objects": String(spans.count)])
                    try CASCStorage.writeArchive(in: stagedStorage, number: number, source: file,
                                                 objects: spans, cancellation: cancellation) { object, objects, bytes in
                        trace.progress(Int64(bytes), total: transfer.part.content + 30 * Int64(transfer.part.files), object: object, objects: objects)
                        trace.record("casc_progress", durable: false)
                    }
                    trace.record("casc_archive_committed")
                    progress(.init(message: LF("Checking %@…", transfer.part.file), completedBytes: finished + transfer.part.size,
                                   totalBytes: plan.totalBytes, bytesPerSecond: 0))
                    trace.phase("verify_written_archive", file: transfer.part.file, part: index + 1, parts: plan.transfers.count)
                    verifiedArchives[number] = try CASCStorage.verifiedArchive(in: stagedStorage, number: number,
                        cancellation: cancellation) { checked, total in
                            trace.progress(Int64(checked), total: Int64(total))
                        }
                    // At most one .cpatch container is retained; converted archives
                    // and their verified receipts survive pause and app restarts.
                    trace.phase("remove_container", file: transfer.part.file, part: index + 1, parts: plan.transfers.count)
                    try files.removeItem(at: file)
                }
                trace.record("part_complete")
            }
            finished += transfer.part.size
        }
        try cancellation.check()
        progress(.init(message: L("Building the full game data index…"), completedBytes: finished,
                       totalBytes: plan.totalBytes, bytesPerSecond: 0))
        trace.phase("finalize_indices", parts: plan.transfers.count)
        try CASCStorage.finalizeArchives(in: stagedStorage, numbers: archives, cancellation: cancellation,
                                        verifiedArchives: verifiedArchives) { completed, total in
            trace.progress(Int64(completed), total: Int64(total))
            trace.record("finalize_progress", durable: false)
        }
        trace.record("indices_complete")
        try JSONEncoder().encode(Completion(build: revision.build, locale: locale))
            .write(to: stagedData.appendingPathComponent(markerName), options: .atomic)
        try cancellation.check()
        try requireStopped()
        trace.phase("publish_data")
        try Self.publish(stagedData: stagedData, installedData: installedData)
        trace.record("data_published")
        // Publication committed. A cleanup failure must never report a failed
        // download or roll back a complete, usable Data directory.
        trace.phase("cleanup")
        try? files.removeItem(at: stage)
        progress(.init(message: L("Full game data installed. Ready to play."), completedBytes: finished,
                       totalBytes: plan.totalBytes, bytesPerSecond: 0))
    }

    /// One transport per download. If the mirror cannot serve a valid
    /// archive, stay on the primary for the rest of this run. Both sources
    /// share the same pinned manifest, partial file and verification path.
    struct Transport {
        var preferRussianMirror: Bool
        var sessionConfiguration: URLSessionConfiguration? = nil

        mutating func fetch(_ transfer: FullDownloadPlan.Transfer, to file: URL,
                            cancellation: InstallCancellation, trace: FullDownloadTrace?,
                            index: Int, count: Int, retry: () -> Void, report: @escaping (Int64, Bool) -> Void) throws {
            let part = transfer.part
            for attempt in 1...3 {
                try cancellation.check()
                let route = preferRussianMirror ? "ru_mirror" : "primary"
                let source = preferRussianMirror ? transfer.russianMirror : transfer.url
                trace?.phase("download_part", file: part.file, part: index + 1, parts: count,
                             fields: ["attempt": String(attempt), "route": route,
                                      "expected_size": String(part.size), "expected_md5": part.md5])
                do {
                    try StreamDownload(url: source, destination: file, expected: part.size,
                                       cancellation: cancellation, objectName: part.file,
                                       sessionConfiguration: sessionConfiguration, isMirror: preferRussianMirror,
                                       report: { [preferRussianMirror] bytes in
                                           report(bytes, preferRussianMirror)
                                       }).perform()
                    trace?.phase("verify_part", file: part.file, part: index + 1, parts: count, fields: ["route": route])
                    guard try FullClientDownloader.validPart(file, part: part, cancellation: cancellation, trace: trace) else {
                        try FileManager.default.removeItem(at: file)
                        throw StreamDownload.RemoteFailure(message: L("A full game archive failed its checksum. Retry the download."))
                    }
                    return
                } catch let error as StreamDownload.RemoteFailure {
                    try cancellation.check()
                    trace?.record("download_attempt_failed", fields: ["attempt": String(attempt), "route": route,
                                                                    "error": error.localizedDescription])
                    guard attempt < 3 else { throw error }
                    if preferRussianMirror {
                        trace?.record("download_route_fallback", fields: ["from": route, "to": "primary"])
                        preferRussianMirror = false
                    }
                    retry()
                }
            }
        }
    }

    static func hasPinnedBuild(_ text: String) -> Bool {
        GameDataRevision.detect(in: text) != nil
    }

    private func requireStopped() throws {
        guard !LauncherCore.gameIsRunning() else {
            throw LauncherFailure(L("Close all running copies of World of Warcraft first."))
        }
    }

    static func validPart(_ file: URL, part: FullDownloadPlan.Part, cancellation: InstallCancellation,
                          trace: FullDownloadTrace? = nil) throws -> Bool {
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.size] as? NSNumber)?.int64Value == part.size else { return false }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = Insecure.MD5()
        var checked: Int64 = 0
        while try autoreleasepool(invoking: { () throws -> Bool in
            try cancellation.check()
            guard let data = try handle.read(upToCount: 4 * 1024 * 1024), !data.isEmpty else { return false }
            hash.update(data: data)
            checked += Int64(data.count)
            trace?.progress(checked, total: part.size)
            return true
        }) {}
        let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
        trace?.record("part_checksum", fields: ["expected_md5": part.md5, "actual_md5": actual,
                                               "bytes": String(checked), "match": String(actual == part.md5)])
        return actual == part.md5
    }

    static func requireRegularTree(_ root: URL) throws {
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey]
        let values = try root.resourceValues(forKeys: Set(keys))
        var enumerationError: Error?
        guard values.isDirectory == true, values.isSymbolicLink != true,
              let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                  errorHandler: { _, error in enumerationError = error; return false }) else {
            throw LauncherFailure(L("The game data folder cannot be safely read."))
        }
        for case let entry as URL in entries {
            let v = try entry.resourceValues(forKeys: Set(keys))
            guard v.isSymbolicLink != true, v.isDirectory == true || v.isRegularFile == true else {
                throw LauncherFailure(L("Game data must contain regular files and folders without symbolic links."))
            }
        }
        if let enumerationError { throw enumerationError }
    }

    /// APFS atomically exchanges both directories: there is never a moment
    /// when an interrupted process leaves the installed Data path missing.
    static func publish(stagedData: URL, installedData: URL) throws {
        guard renameatx_np(AT_FDCWD, stagedData.path, AT_FDCWD, installedData.path, UInt32(RENAME_SWAP)) == 0 else {
            throw LauncherFailure(L("Could not activate the full game data. Your existing Data is unchanged; retry to resume."))
        }
    }

}
