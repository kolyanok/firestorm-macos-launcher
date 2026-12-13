import Darwin
import Foundation

enum FirestormAddonBackupsTests {
    private struct Failure: Error, CustomStringConvertible { let description: String }

    static func run() throws -> Int {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("firestorm-addon-backups-tests-" + UUID().uuidString)
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: work) }
        var checks = 0
        func expect(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
            guard try value() else { throw Failure(description: message) }
            checks += 1
        }
        func rejects(_ message: String, _ body: () throws -> Void) throws {
            do { try body() } catch { checks += 1; return }
            throw Failure(description: "Expected rejection: " + message)
        }
        func write(_ value: String, to path: URL) throws {
            try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(value.utf8).write(to: path)
        }
        func game(_ name: String) throws -> GameInstallation {
            let root = work.appendingPathComponent(name, isDirectory: true)
            let product = root.appendingPathComponent("_midnight_", isDirectory: true)
            try fm.createDirectory(at: product, withIntermediateDirectories: true)
            return GameInstallation(root: root, product: product,
                                    app: product.appendingPathComponent("World of Warcraft.app"),
                                    version: GameInstallation.supportedVersion)
        }
        func addons(_ game: GameInstallation) -> URL { game.product.appendingPathComponent("Interface/AddOns") }
        func backupRoot(_ game: GameInstallation) -> URL { game.product.appendingPathComponent("Interface/.firestorm-addon-backups") }
        func package(_ version: String, index: Int) -> FirestormAddonPackage {
            let filename = "Fixture_\(index)_v\(index).zip"
            return FirestormAddonPackage(id: 12345, filename: filename, version: version, versionIndex: index,
                                         url: FirestormAddonService.packageURL(filename: filename)!)
        }
        func archive(_ name: String, version: String, modules: [String]) throws -> URL {
            let fixture = work.appendingPathComponent("Zip-" + name)
            for module in modules {
                try write("## X-Firestorm-AddonID: 12345\n## Version: \(version)\n## Interface: 120007\n",
                          to: fixture.appendingPathComponent(module + "/" + module + ".toc"))
                try write("-- \(module) \(version)\n", to: fixture.appendingPathComponent(module + "/code.lua"))
            }
            let zip = work.appendingPathComponent(name + ".zip")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            process.currentDirectoryURL = fixture
            process.arguments = ["-X", "-q", "-r", "-0", zip.path] + modules
            try process.run(); process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw Failure(description: "Could not create fixture") }
            return zip
        }
        func makeUpdated(_ name: String) throws -> (GameInstallation, FirestormAddonBackups.Backup) {
            let installation = try game(name)
            _ = try FirestormAddonInstaller.installArchive(at: oldZip, in: installation, addonID: 12345, package: oldPackage)
            try write("local change\n", to: addons(installation).appendingPathComponent("Alpha/custom.lua"))
            _ = try FirestormAddonInstaller.updateArchive(at: newZip, package: newPackage, in: installation)
            guard let backup = try FirestormAddonBackups.latest(in: installation)[12345] else {
                throw Failure(description: "Backup not indexed")
            }
            return (installation, backup)
        }
        func content(_ installation: GameInstallation, module: String = "Alpha") throws -> String {
            try String(contentsOf: addons(installation).appendingPathComponent(module + "/code.lua"), encoding: .utf8)
        }
        func move(_ source: URL, _ destination: URL) throws {
            guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }

        let oldPackage = package("1.0.0", index: 1)
        let newPackage = package("2.0.0", index: 2)
        let oldZip = try archive("Old", version: "1.0.0", modules: ["Alpha", "Beta"])
        let newZip = try archive("New", version: "2.0.0", modules: ["Alpha", "Gamma"])
        let empty = try game("Empty")
        try expect(try FirestormAddonBackups.list(in: empty).isEmpty, "No backup directory is an empty list")

        let (updated, first) = try makeUpdated("Updated")
        try expect(first.addonID == 12345 && first.moduleNames == ["Alpha", "Beta"] && first.version == "1.0.0",
                   "Backup metadata describes the previous complete package")
        let firstJournalURL = backupRoot(updated).appendingPathComponent(first.identifier + "/journal.json")
        let firstJournal = try JSONDecoder().decode(FirestormAddonInstaller.UpdateJournal.self, from: Data(contentsOf: firstJournalURL))
        try expect(firstJournal.createdAt != nil, "New update journals record a stable creation timestamp")
        try expect(try FirestormAddonBackups.list(in: updated).count == 1, "Index a completed update backup")
        let savedVariables = updated.product.appendingPathComponent("WTF/Account/Fixture/SavedVariables/Alpha.lua")
        try write("settings = 42\n", to: savedVariables)
        let manual = addons(updated).appendingPathComponent("Manual/keep.txt")
        try write("unrelated\n", to: manual)
        try write("new local change\n", to: addons(updated).appendingPathComponent("Alpha/new-local.lua"))
        let restored = try FirestormAddonBackups.restoreLocked(first, in: updated)
        try expect(restored == ["Alpha", "Beta"], "Restore all modules from the old package")
        try expect(try content(updated).contains("1.0.0") && content(updated, module: "Beta").contains("1.0.0"),
                   "Old code becomes active")
        try expect(!fm.fileExists(atPath: addons(updated).appendingPathComponent("Gamma").path), "Drop a module added by the replaced version")
        try expect(try String(contentsOf: addons(updated).appendingPathComponent("Alpha/custom.lua"), encoding: .utf8) == "local change\n",
                   "Restore local edits saved before the update")
        try expect(try String(contentsOf: savedVariables, encoding: .utf8) == "settings = 42\n" &&
                   String(contentsOf: manual, encoding: .utf8) == "unrelated\n", "Keep settings and unrelated add-ons")
        try expect(FirestormInstalledAddons.inventory(in: updated)[12345]?.receipt?.version == "1.0.0",
                   "Original package provenance is restored without synthesized upgrade metadata")
        let backups = try FirestormAddonBackups.list(in: updated)
        try expect(backups.count == 2 && backups.contains(first), "The original restore point remains intact")
        guard let undo = backups.first, undo.identifier != first.identifier else { throw Failure(description: "Missing undo backup") }
        try expect(undo.version == "2.0.0" && undo.moduleNames == ["Alpha", "Gamma"], "Restoring creates a backup of the previously active version")
        let undoJournalURL = backupRoot(updated).appendingPathComponent(undo.identifier + "/journal.json")
        let undoJournal = try JSONDecoder().decode(FirestormAddonInstaller.UpdateJournal.self, from: Data(contentsOf: undoJournalURL))
        try expect(undoJournal.createdAt != nil && undoJournal.operation == "restore", "Restore journals also retain a stable creation timestamp")
        _ = try FirestormAddonBackups.restoreLocked(undo, in: updated)
        try expect(try content(updated).contains("2.0.0") && fm.fileExists(atPath: addons(updated).appendingPathComponent("Gamma").path),
                   "The restore itself can be undone")
        try expect(try String(contentsOf: addons(updated).appendingPathComponent("Alpha/new-local.lua"), encoding: .utf8) == "new local change\n",
                   "Undo restores local edits in the newer version")

        let (removed, removedBackup) = try makeUpdated("Removed")
        for module in ["Alpha", "Gamma"] { try fm.removeItem(at: addons(removed).appendingPathComponent(module)) }
        try expect(FirestormInstalledAddons.inventory(in: removed).isEmpty, "Fixture has no currently installed package")
        _ = try FirestormAddonBackups.restoreLocked(removedBackup, in: removed)
        try expect(try content(removed).contains("1.0.0"), "Restore can reinstate a removed package without any current modules")
        try FirestormAddonInstaller.recoverPendingUpdates(in: removed)
        try expect(try content(removed).contains("1.0.0"), "Completed empty-current restores are not replayed by recovery")

        let (collision, collisionBackup) = try makeUpdated("Collision")
        let foreign = addons(collision).appendingPathComponent("bETA/keep.txt")
        try write("foreign\n", to: foreign)
        try rejects("Restoration cannot overwrite an unrelated case-insensitive module") {
            _ = try FirestormAddonBackups.restoreLocked(collisionBackup, in: collision)
        }
        try expect(try content(collision).contains("2.0.0") && String(contentsOf: foreign, encoding: .utf8) == "foreign\n",
                   "Foreign collisions preserve both copies")

        let (linked, linkedBackup) = try makeUpdated("NestedLink")
        let outside = work.appendingPathComponent("Outside.txt")
        try write("outside\n", to: outside)
        let link = backupRoot(linked).appendingPathComponent(linkedBackup.identifier + "/original/Alpha/link.lua")
        try fm.createSymbolicLink(at: link, withDestinationURL: outside)
        try rejects("A nested backup symlink cannot redirect restore reads") {
            _ = try FirestormAddonBackups.restoreLocked(linkedBackup, in: linked)
        }
        try expect(try content(linked).contains("2.0.0") && String(contentsOf: outside, encoding: .utf8) == "outside\n",
                   "A rejected link leaves the client and outside target intact")

        let (stale, staleBackup) = try makeUpdated("Stale")
        let journalURL = backupRoot(stale).appendingPathComponent(staleBackup.identifier + "/journal.json")
        var bytes = try Data(contentsOf: journalURL); bytes.append(10); try bytes.write(to: journalURL)
        try rejects("A changed journal invalidates the selected backup snapshot") {
            _ = try FirestormAddonBackups.restoreLocked(staleBackup, in: stale)
        }
        try expect(try content(stale).contains("2.0.0"), "A stale selection never changes current modules")

        let (foreignID, idBackup) = try makeUpdated("ChangedIdentity")
        let originalTOC = backupRoot(foreignID).appendingPathComponent(idBackup.identifier + "/original/Alpha/Alpha.toc")
        try write("## X-Firestorm-AddonID: 99999\n## Version: 1.0.0\n", to: originalTOC)
        try expect(try FirestormAddonBackups.list(in: foreignID).isEmpty, "A backup with conflicting project identity is not offered")
        try rejects("Changed backup identification cannot be restored") {
            _ = try FirestormAddonBackups.restoreLocked(idBackup, in: foreignID)
        }

        let (failed, failedBackup) = try makeUpdated("Failed")
        var moves = 0
        try rejects("A failed restore publishes no partial package") {
            _ = try FirestormAddonBackups.restoreLocked(failedBackup, in: failed) { source, destination in
                moves += 1
                if moves == 3 { throw Failure(description: "Injected publish failure") }
                try move(source, destination)
            }
        }
        try expect(try content(failed).contains("2.0.0") && fm.fileExists(atPath: addons(failed).appendingPathComponent("Gamma").path),
                   "A handled restore failure rolls back the complete current package")
        try FirestormAddonInstaller.recoverPendingUpdates(in: failed)
        try expect(try content(failed).contains("2.0.0"), "Recovery after a handled restore failure is idempotent")
        let failedJournals = try fm.contentsOfDirectory(at: backupRoot(failed), includingPropertiesForKeys: nil)
            .map { try JSONDecoder().decode(FirestormAddonInstaller.UpdateJournal.self, from: Data(contentsOf: $0.appendingPathComponent("journal.json"))) }
        try expect(failedJournals.contains { $0.phase == "rolledBack" && $0.createdAt != nil },
                   "Rollback phase changes preserve the transaction's original timestamp")

        let (interrupted, interruptedBackup) = try makeUpdated("Interrupted")
        var interruptedMoves = 0
        try rejects("A persistent I/O error leaves the restore recoverable") {
            _ = try FirestormAddonBackups.restoreLocked(interruptedBackup, in: interrupted) { source, destination in
                interruptedMoves += 1
                if interruptedMoves >= 3 { throw Failure(description: "Injected persistent failure") }
                try move(source, destination)
            }
        }
        try FirestormAddonInstaller.recoverPendingUpdates(in: interrupted)
        try expect(try content(interrupted).contains("2.0.0") && fm.fileExists(atPath: addons(interrupted).appendingPathComponent("Gamma").path),
                   "Next operation restores the pre-restore package from the persistent journal")
        _ = try FirestormAddonBackups.restoreLocked(interruptedBackup, in: interrupted)
        try expect(try content(interrupted).contains("1.0.0"), "Restoration can be retried after recovery")

        let (source, sourceBackup) = try makeUpdated("TransferSource")
        let sourceJournal = backupRoot(source).appendingPathComponent(sourceBackup.identifier + "/journal.json")
        let sourceBytes = try Data(contentsOf: sourceJournal)
        let copiedRoot = work.appendingPathComponent("TransferCopy")
        try fm.copyItem(at: source.root, to: copiedRoot)
        let copiedProduct = copiedRoot.appendingPathComponent("_midnight_")
        let copied = GameInstallation(root: copiedRoot, product: copiedProduct,
                                      app: copiedProduct.appendingPathComponent("World of Warcraft.app"),
                                      version: GameInstallation.supportedVersion)
        try expect(try FirestormAddonBackups.list(in: copied).isEmpty, "Copied inode bindings are not blindly accepted")
        try FirestormAddonBackups.rebindCopiedBackups(from: source, to: copied)
        guard let copiedBackup = try FirestormAddonBackups.latest(in: copied)[12345] else { throw Failure(description: "Copied backup not rebound") }
        try expect(copiedBackup.version == "1.0.0", "Verified client transfer rebinds backup identities on the destination")
        _ = try FirestormAddonBackups.restoreLocked(copiedBackup, in: copied)
        try expect(try content(copied).contains("1.0.0") && content(source).contains("2.0.0"), "A rebound backup restores only the transferred client")
        try expect(try Data(contentsOf: sourceJournal) == sourceBytes, "Transfer rebinding never rewrites source journals")

        let (emptySource, _) = try makeUpdated("TransferWithoutAddOns")
        try fm.removeItem(at: addons(emptySource))
        let emptyCopiedRoot = work.appendingPathComponent("TransferWithoutAddOnsCopy")
        try fm.copyItem(at: emptySource.root, to: emptyCopiedRoot)
        let emptyCopiedProduct = emptyCopiedRoot.appendingPathComponent("_midnight_")
        let emptyCopy = GameInstallation(root: emptyCopiedRoot, product: emptyCopiedProduct,
                                        app: emptyCopiedProduct.appendingPathComponent("World of Warcraft.app"),
                                        version: GameInstallation.supportedVersion)
        try FirestormAddonBackups.rebindCopiedBackups(from: emptySource, to: emptyCopy)
        guard let emptyCopiedBackup = try FirestormAddonBackups.latest(in: emptyCopy)[12345] else {
            throw Failure(description: "Backup with no current AddOns was not rebound")
        }
        _ = try FirestormAddonBackups.restoreLocked(emptyCopiedBackup, in: emptyCopy)
        try expect(try content(emptyCopy).contains("1.0.0") && !fm.fileExists(atPath: addons(emptySource).path),
                   "Transfer supports backup-only clients and leaves the source directory absent")

        // Legacy journals used filesystem birth dates. Simulate directories
        // copied in UUID order with new dates, deliberately opposite to their
        // real history, and verify rebinding preserves the real restore order.
        let (legacySource, legacyFirst) = try makeUpdated("LegacyChronology")
        _ = try FirestormAddonBackups.restoreLocked(legacyFirst, in: legacySource)
        let legacyNames = try fm.contentsOfDirectory(atPath: backupRoot(legacySource).path).sorted()
        try expect(legacyNames.count == 2, "Chronology fixture has two completed restore points")
        let newestLegacyName = legacyNames[0]
        var legacySourceBytes: [String: Data] = [:]
        var expectedCreatedAt: [String: Date] = [:]
        for (index, name) in legacyNames.enumerated() {
            let folder = backupRoot(legacySource).appendingPathComponent(name)
            let url = folder.appendingPathComponent("journal.json")
            var object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
            object.removeValue(forKey: "createdAt")
            let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            try bytes.write(to: url)
            legacySourceBytes[name] = bytes
            let date = Date(timeIntervalSince1970: 1_600_000_000 - Double(index) * 86_400)
            try fm.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: folder.path)
            expectedCreatedAt[name] = try folder.resourceValues(forKeys: [.creationDateKey]).creationDate
        }
        let legacyIndex = try FirestormAddonBackups.list(in: legacySource)
        try expect(legacyIndex.first?.identifier == newestLegacyName, "Old-format journals remain readable in true creation order")
        let chronologyCopyRoot = work.appendingPathComponent("LegacyChronologyCopy")
        try fm.copyItem(at: legacySource.root, to: chronologyCopyRoot)
        let chronologyProduct = chronologyCopyRoot.appendingPathComponent("_midnight_")
        let chronologyCopy = GameInstallation(root: chronologyCopyRoot, product: chronologyProduct,
                                             app: chronologyProduct.appendingPathComponent("World of Warcraft.app"),
                                             version: GameInstallation.supportedVersion)
        for (index, name) in legacyNames.enumerated() {
            let folder = backupRoot(chronologyCopy).appendingPathComponent(name)
            let wrongDate = Date(timeIntervalSince1970: 1_700_000_000 + Double(index) * 86_400)
            try fm.setAttributes([.creationDate: wrongDate, .modificationDate: wrongDate], ofItemAtPath: folder.path)
        }
        try FirestormAddonBackups.rebindCopiedBackups(from: legacySource, to: chronologyCopy)
        let copiedLegacyIndex = try FirestormAddonBackups.list(in: chronologyCopy)
        try expect(copiedLegacyIndex.first?.identifier == newestLegacyName,
                   "Client transfer preserves latest-backup order instead of copied UUID directory order")
        for name in legacyNames {
            let originalURL = backupRoot(legacySource).appendingPathComponent(name + "/journal.json")
            let copiedURL = backupRoot(chronologyCopy).appendingPathComponent(name + "/journal.json")
            let migrated = try JSONDecoder().decode(FirestormAddonInstaller.UpdateJournal.self, from: Data(contentsOf: copiedURL))
            try expect(migrated.createdAt == expectedCreatedAt[name], "A copied legacy journal gets its original source creation date")
            try expect(try Data(contentsOf: originalURL) == legacySourceBytes[name], "Legacy source journals remain unchanged during timestamp migration")
        }

        let (linkedRoot, _) = try makeUpdated("LinkedRoot")
        let realRoot = backupRoot(linkedRoot)
        let parked = realRoot.deletingLastPathComponent().appendingPathComponent("ParkedBackups")
        try fm.moveItem(at: realRoot, to: parked)
        try fm.createSymbolicLink(at: realRoot, withDestinationURL: parked)
        try rejects("Listing cannot follow a linked backup root") { _ = try FirestormAddonBackups.list(in: linkedRoot) }
        return checks
    }
}
