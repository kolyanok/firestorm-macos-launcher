import Foundation

private struct GuidanceTestFailure: Error, CustomStringConvertible {
    let description: String
}

enum LauncherGuidanceTests {
    static func run() throws -> Int {
        var checks = 0
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            checks += 1
            if !condition() { throw GuidanceTestFailure(description: message) }
        }
        let files = FileManager.default
        let temporary = files.temporaryDirectory.appendingPathComponent("firestorm-guidance-tests-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: temporary) }
        let root = temporary.appendingPathComponent("Game", isDirectory: true)
        let data = root.appendingPathComponent("Data", isDirectory: true)
        let marker = data.appendingPathComponent(".firestorm-full-data.json")
        try files.createDirectory(at: data, withIntermediateDirectories: true)
        func state(_ locale: String = "ruRU", build: String = CleanInstaller.build) -> LauncherGuidance.InstallationState {
            LauncherGuidance.inspect(root: root, locale: locale, build: build)
        }
        func writeMarker(build: String = CleanInstaller.build, locale: String = "ruRU") throws {
            let json = try JSONSerialization.data(withJSONObject: ["build": build, "locale": locale])
            try json.write(to: marker, options: .atomic)
        }
        let initial = state()
        let ready = LauncherGuidance.OfferContext()
        try expect(initial.isAvailable && initial.isSupportedLocale, "An existing client with Data is eligible for guidance")
        try expect(!initial.fullDataInstalled, "A missing completion marker is not mistaken for full data")
        try expect(LauncherGuidance.shouldOfferFullData(initial, context: ready), "A fresh starter client receives a preload offer")
        try expect(!LauncherGuidance.shouldOfferFullData(nil, context: ready), "No selected client means no preload offer")
        try expect(initial.identity.count == 64, "Preference identities use a fixed-size digest rather than storing the client path")
        try expect(state().identity == initial.identity, "Repeated inspection keeps the same installation identity")

        let fsbuild = root.appendingPathComponent(".fsbuild")
        let current = CleanInstaller.buildInfo(locale: "ruRU").replacingOccurrences(of: "\n", with: "\r\n")
        let previous = current.replacingOccurrences(of: CleanInstaller.build, with: CleanInstaller.previousBuild)
                              .replacingOccurrences(of: CleanInstaller.cdn, with: CleanInstaller.previousCDN)
        try previous.write(to: fsbuild, atomically: true, encoding: .utf8)
        let oldStarter = state()
        try expect(LauncherGuidance.shouldOfferUpdate(oldStarter, context: ready, offeredThisSession: []),
                   "A starter D client gets the update first")
        try expect(!LauncherGuidance.shouldOfferFullData(oldStarter, context: ready), "D upgrade takes priority over 130 GB")
        try writeMarker(build: CleanInstaller.previousBuild)
        let oldFull = state()
        try expect(oldFull.fullDataInstalled && oldFull.updateAvailable, "Completed D still qualifies for the update")
        try expect(!LauncherGuidance.shouldOfferUpdate(oldFull, context: ready, offeredThisSession: [oldFull.identity]), "Later lasts for the session")
        for blocked in [LauncherGuidance.OfferContext(gameIsRunning: true), .init(busy: true), .init(hasAttachedSheet: true),
                        .init(installationPending: true), .init(volumeAvailable: false), .init(windowIsVisible: false)] {
            try expect(!LauncherGuidance.shouldOfferUpdate(oldFull, context: blocked, offeredThisSession: []),
                       "No update sheet while unavailable, in use, hidden or presenting a sheet")
        }
        let stage = root.appendingPathComponent(".firestorm-full-download")
        try files.createDirectory(at: stage, withIntermediateDirectories: false)
        func checkpoint(ready: Bool) throws {
            let record: [String: Any] = ["root": root.resolvingSymlinksInPath().path, "build": CleanInstaller.previousBuild,
                                        "locale": "ruRU", "firstArchive": 1, "snapshotReady": ready]
            try JSONSerialization.data(withJSONObject: record).write(to: stage.appendingPathComponent("checkpoint.json"))
        }
        try checkpoint(ready: true)
        try expect(state().updateAvailable, "A stale checkpoint after publication does not block an update")
        try files.removeItem(at: marker)
        try expect(!state().updateAvailable && state().fullDownloadPending && !LauncherGuidance.shouldOfferFullData(state(), context: ready),
                   "A partial D download remains resumable without a competing offer")
        try checkpoint(ready: false)
        try expect(state().updateAvailable, "A failed preflight alone does not strand the client on D")
        try files.removeItem(at: stage)
        let parsed = GameBuildMetadata(previous)
        try expect(parsed?.updating(to: .current, source: .primary) == current, "Upgrade keeps CRLF and tags intact")
        let custom = previous.replacingOccurrences(of: FirestormRouting.StreamingSource.primary.host, with: "custom.example:123")
        let result = GameBuildMetadata(custom)?.updating(to: .current, source: .russian)
        try expect(result == current.replacingOccurrences(of: FirestormRouting.StreamingSource.primary.host, with: "custom.example:123"),
                   "Revision changes preserve custom hosts")
        try current.write(to: fsbuild, atomically: true, encoding: .utf8)
        try expect(!state().updateAvailable && state().identity != oldFull.identity, "E needs no repeat upgrade")
        try files.removeItem(at: fsbuild)
        try expect(CleanInstaller.objects.reduce(Int64(0)) { $0 + $1.size } == 296_985_735, "Pinned E starter size")
        try expect(GameDataUpdate.supplemental.reduce(Int64(0)) { $0 + $1.size } == 62_479_877, "Only missing bootstrap objects and config accompany the patch")

        try writeMarker()
        try expect(state().fullDataInstalled, "Completion requires the supported build and selected game locale")
        try expect(!LauncherGuidance.shouldOfferFullData(state(), context: ready), "A completed client is not asked to download again")
        try expect(state().identity == initial.identity, "A successful preload does not change the installation identity")
        try expect(!state("enUS").fullDataInstalled, "A Russian preload does not claim to cover English assets")
        try expect(state("enUS").identity != initial.identity, "Game languages have independent reminder preferences")
        try expect(state(build: "another-build").identity != initial.identity, "A new data build has an independent reminder identity")
        try expect(!state(build: "another-build").fullDataInstalled, "An older completion marker cannot claim a different build")
        try writeMarker(locale: "enUS")
        try expect(state("enUS").fullDataInstalled, "English US completion is recognized for English US")
        try expect(!state("enGB").fullDataInstalled, "English UK uses the downloader's exact requested-locale completion contract")
        try writeMarker(locale: "enGB")
        try expect(state("enGB").fullDataInstalled, "English UK completion is recognized for English UK")
        try writeMarker(build: "obsolete", locale: "ruRU")
        try expect(!state().fullDataInstalled, "An obsolete build marker leaves the preload offer available")

        try Data("{broken".utf8).write(to: marker, options: .atomic)
        try expect(!state().fullDataInstalled, "Malformed completion JSON does not suppress guidance")
        try Data("{\"build\":true,\"locale\":\"ruRU\"}".utf8).write(to: marker, options: .atomic)
        try expect(!state().fullDataInstalled, "Wrong marker field types are not accepted")
        try Data(repeating: 32, count: 4097).write(to: marker, options: .atomic)
        try expect(!state().fullDataInstalled, "Oversized metadata is ignored without reading an archive-sized file")
        try files.removeItem(at: marker)
        try files.createDirectory(at: marker, withIntermediateDirectories: false)
        try expect(!state().fullDataInstalled, "A directory in place of the marker is not read as completion metadata")
        try files.removeItem(at: marker)
        let externalMarker = temporary.appendingPathComponent("external-completion.json")
        try JSONSerialization.data(withJSONObject: ["build": CleanInstaller.build, "locale": "ruRU"]).write(to: externalMarker)
        try files.createSymbolicLink(at: marker, withDestinationURL: externalMarker)
        try expect(!state().fullDataInstalled, "A marker symlink is not trusted as a completed transaction")
        try files.removeItem(at: marker)

        try Data("Changed settings".utf8).write(to: root.appendingPathComponent("settings.txt"))
        try expect(state().identity == initial.identity, "Ordinary client file changes do not reset the reminder identity")
        let alias = temporary.appendingPathComponent("GameAlias", isDirectory: true)
        try files.createSymbolicLink(at: alias, withDestinationURL: root)
        try expect(LauncherGuidance.inspect(root: alias, locale: "ruRU").identity == initial.identity,
                   "Canonical aliases refer to the same installation reminder")

        let incomplete = state()
        try expect(!LauncherGuidance.shouldOfferFullData(incomplete, context: ready, suppressed: [incomplete.identity]),
                   "An explicit remembered dismissal suppresses the same installation and language")
        try expect(!LauncherGuidance.shouldOfferFullData(incomplete, context: ready, offeredThisSession: [incomplete.identity]),
                   "Choosing Later does not open the same offer again during the session")
        try expect(LauncherGuidance.shouldOfferFullData(incomplete, context: ready, suppressed: ["unrelated"]),
                   "A dismissal for another installation does not suppress this one")
        try expect(LauncherGuidance.shouldOfferFullData(incomplete, context: ready),
                   "A new session can offer again when the user chose Later without permanent suppression")

        var busy = ready; busy.busy = true
        var running = ready; running.gameIsRunning = true
        var pending = ready; pending.installationPending = true
        var unavailable = ready; unavailable.volumeAvailable = false
        var sheet = ready; sheet.hasAttachedSheet = true
        var hidden = ready; hidden.windowIsVisible = false
        for (context, reason) in [(busy, "another operation"), (running, "a running game"), (pending, "unfinished starter installation"),
                                  (unavailable, "a disconnected game volume"), (sheet, "an existing modal sheet"), (hidden, "a hidden window")] {
            try expect(!LauncherGuidance.shouldOfferFullData(incomplete, context: context), "No unsolicited prompt interrupts \(reason)")
        }

        let unsupported = state("unexpected")
        try expect(!unsupported.isSupportedLocale && !LauncherGuidance.shouldOfferFullData(unsupported, context: ready),
                   "An unsupported game locale does not offer a download the downloader cannot perform")
        let oldRoot = temporary.appendingPathComponent("PreviousGame", isDirectory: true)
        try files.moveItem(at: root, to: oldRoot)
        try files.createDirectory(at: data, withIntermediateDirectories: true)
        let replacement = state()
        try expect(replacement.identity != initial.identity, "A fresh installation at the same path is not permanently hidden by the old dismissal")
        try expect(LauncherGuidance.shouldOfferFullData(replacement, context: ready, suppressed: [initial.identity]),
                   "The old installation's saved choice does not suppress a replacement installation")
        try files.removeItem(at: data)
        try expect(!state().isAvailable && !LauncherGuidance.shouldOfferFullData(state(), context: ready),
                   "A client missing its Data directory cannot trigger a preload offer")
        try files.createSymbolicLink(at: data, withDestinationURL: oldRoot.appendingPathComponent("Data", isDirectory: true))
        try expect(!state().isAvailable, "A redirected Data directory is not accepted as locally installed data for guidance")
        return checks
    }
}
