import Foundation
import CryptoKit

enum FullDownloadTests {
    static func run() throws -> Int {
        var checks = 0
        func expect(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
            checks += 1
            if try !value() { throw LauncherFailure("Full download test failed: " + message) }
        }
        func rejects(_ name: String, _ body: () throws -> Void) throws {
            checks += 1
            do { try body() } catch { return }
            throw LauncherFailure("Full download accepted " + name)
        }
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let resources = project.appendingPathComponent("Resources")
        let prior = try FullDownloadPlan.bundled(in: resources, locale: "ruRU", revision: .previous)
        try expect(prior.totalBytes == 129_844_776_835 && prior.transfers.count == 128, "D checkpoints keep their original Russian plan")
        try expect(prior.transfers.first?.url.path.hasPrefix("/68974/full/") == true, "base endpoint")
        try expect(prior.transfers.last?.url.path.hasPrefix("/68974/casc-a-to-d/") == true, "A to D endpoint")
        let plan = try FullDownloadPlan.bundled(in: resources, locale: "ruRU")
        let latest = try FullDownloadPlan.revisionPatch(in: resources)
        try expect(latest.url.path == "/68974/casc-d-to-e/midnight-68974d-68974e.common.001.cpatch" &&
                   latest.part.size == 339_887_235 && latest.part.md5 == "c126e037222acf98dc8528b3df4974db" &&
                   latest.part.files == 112 && latest.part.content == 339_222_844, "pinned D to E common archive")
        try expect(plan.transfers.map { $0.url } == prior.transfers.map { $0.url } + [latest.url] &&
                   plan.totalBytes == prior.totalBytes + latest.part.size, "E appends only the common archive in the same order")
        try expect(plan.transfers.allSatisfy {
            $0.url.scheme == "https" && $0.url.host == "midnight-1207.launcher-cdn.firestorm-servers.com" &&
            $0.russianMirror.scheme == "http" && $0.russianMirror.host == "midnight-1207.launcher-cdn-proxy.firestorm-servers.com" &&
            $0.russianMirror.path == $0.url.path && $0.russianMirror.lastPathComponent == $0.part.file
        }, "the RU mirror serves the same pinned base and delta archives")
        try expect(plan.transfers.allSatisfy { !$0.part.file.contains("enUS") }, "unselected languages omitted")
        let currentMetadata = CleanInstaller.buildInfo(locale: "ruRU")
        let mixedMetadata = currentMetadata.replacingOccurrences(of: GameDataRevision.current.build, with: GameDataRevision.previous.build)
        let priorMetadata = mixedMetadata.replacingOccurrences(of: GameDataRevision.current.cdn, with: GameDataRevision.previous.cdn)
        try expect(GameDataRevision.detect(in: currentMetadata) == .current, "new installations use E")
        try expect(GameDataRevision.detect(in: priorMetadata) == .previous, "existing installations retain D")
        try expect(!FullClientDownloader.hasPinnedBuild(mixedMetadata), "mismatched build and CDN rejected")
        try expect(!FullClientDownloader.hasPinnedBuild(currentMetadata.replacingOccurrences(of: CleanInstaller.build, with: String(repeating: "f", count: 32))), "different data build rejected")
        let enUS = try FullDownloadPlan.bundled(in: resources, locale: "enUS")
        let enGB = try FullDownloadPlan.bundled(in: resources, locale: "enGB")
        try expect(enGB.transfers.map { $0.part.file } == enUS.transfers.map { $0.part.file }, "UK fallback to official English content")
        try expect(plan.requiredFreeBytes > plan.totalBytes, "conversion headroom")
        let baseURL = resources.appendingPathComponent("FullDownload/midnight-68974-full.json")
        let full = try Data(contentsOf: baseURL)
        let delta = try Data(contentsOf: resources.appendingPathComponent("FullDownload/midnight-68974a-68974d.json"))
        try rejects("unsupported locale") { _ = try FullDownloadPlan(full: full, delta: delta, locale: "../../tmp") }
        let wrongDelta = Data(String(decoding: delta, as: UTF8.self).replacingOccurrences(of: GameDataRevision.previous.build, with: String(repeating: "f", count: 32)).utf8)
        try rejects("mismatching delta") { _ = try FullDownloadPlan(full: full, delta: wrongDelta, locale: "enUS") }
        let unsafe = Data(String(decoding: full, as: UTF8.self).replacingOccurrences(of: "midnight-68974.common.001.cpatch", with: "../attack.cpatch").utf8)
        try rejects("archive traversal") { _ = try FullDownloadPlan(full: unsafe, delta: delta, locale: "enUS") }

        let latestName = "midnight-68974d-68974e.json"
        let latestBytes = try Data(contentsOf: resources.appendingPathComponent("FullDownload/" + latestName))
        for (field, value) in [
            (GameDataRevision.previous.build, GameDataRevision.current.build),
            (GameDataRevision.current.build, GameDataRevision.previous.build),
            (GameDataRevision.current.cdn, GameDataRevision.previous.cdn),
            (latest.part.file, "../wrong.cpatch"),
            (#""files": 0, "content": 0"#, #""files": 1, "content": 9"#)
        ] {
            let invalid = Data(String(decoding: latestBytes, as: UTF8.self).replacingOccurrences(of: field, with: value).utf8)
            try rejects("invalid D to E manifest field \(field)") {
                _ = try FullDownloadPlan.parseRevisionPatch(invalid)
            }
        }

        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent("firestorm-full-tests-" + UUID().uuidString)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }
        let manifests = temp.appendingPathComponent("FullDownload")
        try fm.createDirectory(at: manifests, withIntermediateDirectories: false)
        try full.write(to: manifests.appendingPathComponent(baseURL.lastPathComponent))
        try delta.write(to: manifests.appendingPathComponent("midnight-68974a-68974d.json"))
        try (latestBytes + Data([0x20])).write(to: manifests.appendingPathComponent(latestName))
        try rejects("changed E manifest checksum in standalone update") {
            _ = try FullDownloadPlan.revisionPatch(in: temp)
        }
        try rejects("changed E manifest checksum in full download") {
            _ = try FullDownloadPlan.bundled(in: temp, locale: "ruRU")
        }
        let resumed = try FullDownloadPlan.bundled(in: temp, locale: "ruRU", revision: .previous)
        try expect(resumed.totalBytes == prior.totalBytes, "resuming D does not require the E manifest")
        let file = temp.appendingPathComponent("download.cpatch")
        let bytes = Data(repeating: 0x41, count: 128)
        try bytes.write(to: file)
        let part = FullDownloadPlan.Part(file: "download.cpatch", size: Int64(bytes.count),
            md5: Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), files: 0, content: 0)
        try expect(FullClientDownloader.validPart(file, part: part, cancellation: InstallCancellation()), "part checksum")
        var corrupt = bytes; corrupt[0] ^= 1; try corrupt.write(to: file)
        try expect(!FullClientDownloader.validPart(file, part: part, cancellation: InstallCancellation()), "same-sized corruption")
        try bytes.write(to: file)
        let cancel = InstallCancellation(); cancel.cancel()
        try rejects("cancelled verification") { _ = try FullClientDownloader.validPart(file, part: part, cancellation: cancel) }
        let native = temp.appendingPathComponent("Data")
        let staged = temp.appendingPathComponent("Staged")
        for folder in [native, staged] { try fm.createDirectory(at: folder, withIntermediateDirectories: false) }
        try Data("original".utf8).write(to: native.appendingPathComponent("archive"))
        try Data("full".utf8).write(to: staged.appendingPathComponent("archive"))
        try FullClientDownloader.publish(stagedData: staged, installedData: native)
        try expect(String(contentsOf: native.appendingPathComponent("archive")) == "full", "atomic publication")
        try expect(String(contentsOf: staged.appendingPathComponent("archive")) == "original", "original remains recoverable after exchange")
        try rejects("missing staged data") { try FullClientDownloader.publish(stagedData: temp.appendingPathComponent("Missing"), installedData: native) }
        try expect(String(contentsOf: native.appendingPathComponent("archive")) == "full", "failed publication retains active data")
        try fm.createSymbolicLink(at: staged.appendingPathComponent("link"), withDestinationURL: file)
        try rejects("linked data tree") { try FullClientDownloader.requireRegularTree(staged) }
        let disconnectedRoot = temp.appendingPathComponent("disconnected-volume/Firestorm Midnight")
        let product = disconnectedRoot.appendingPathComponent("_midnight_")
        let disconnected = GameInstallation(root: disconnectedRoot, product: product,
                                           app: product.appendingPathComponent("World of Warcraft.app"),
                                           version: GameInstallation.supportedVersion)
        let diagnosticsDirectory = temp.appendingPathComponent("persistent-diagnostics")
        try rejects("client inspection after volume disappearance") {
            try FullClientDownloader(resources: resources, diagnosticsDirectory: diagnosticsDirectory)
                .download(in: disconnected, locale: "ruRU", cancellation: InstallCancellation()) { _ in }
        }
        let failureSummary = FullDownloadTrace.summary(for: disconnectedRoot, localDirectory: diagnosticsDirectory) ?? ""
        try expect(failureSummary.contains("Status: failed") && failureSummary.contains("Last phase: inspect_client"),
                   "downloader records an early opening failure outside the unavailable game volume")
        try expect(fm.fileExists(atPath: FullDownloadTrace.logURL(for: disconnectedRoot, localDirectory: diagnosticsDirectory).path),
                   "early download failures have a persistent local journal")
        try expect(!fm.fileExists(atPath: disconnectedRoot.deletingLastPathComponent().path),
                   "early diagnostic logging never recreates a disappeared mount path")
        return checks
    }
}
