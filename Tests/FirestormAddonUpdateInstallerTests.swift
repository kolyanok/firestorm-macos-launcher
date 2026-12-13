import Darwin
import Foundation

enum FirestormAddonUpdateInstallerTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func run() throws -> Int {
        let files = FileManager.default
        let work = files.temporaryDirectory.appendingPathComponent("firestorm-addon-update-tests-" + UUID().uuidString,
                                                                    isDirectory: true)
        try files.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: work) }
        var checks = 0
        func expect(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
            guard try value() else { throw Failure(description: message) }
            checks += 1
        }
        func rejects(_ message: String, _ operation: () throws -> Void) throws {
            do { try operation() } catch { checks += 1; return }
            throw Failure(description: "Expected rejection: " + message)
        }
        func write(_ data: Data, to destination: URL) throws {
            try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: destination)
        }
        func game(_ name: String) throws -> GameInstallation {
            let root = work.appendingPathComponent(name, isDirectory: true)
            let product = root.appendingPathComponent("_midnight_", isDirectory: true)
            try files.createDirectory(at: product, withIntermediateDirectories: true)
            return GameInstallation(root: root, product: product,
                                    app: product.appendingPathComponent("World of Warcraft.app"),
                                    version: GameInstallation.supportedVersion)
        }
        func addons(_ game: GameInstallation) -> URL {
            game.product.appendingPathComponent("Interface/AddOns", isDirectory: true)
        }
        func package(_ version: String, _ revision: Int) -> FirestormAddonPackage {
            let filename = "Fixture_\(revision)_v\(revision).zip"
            return FirestormAddonPackage(id: 12345, filename: filename, version: version,
                                         versionIndex: revision,
                                         url: FirestormAddonService.packageURL(filename: filename)!)
        }
        func archive(_ name: String, modules: [String], version: String, id: Int = 12345) throws -> URL {
            let fixture = work.appendingPathComponent("Fixture-" + name, isDirectory: true)
            for module in modules {
                let folder = fixture.appendingPathComponent(module, isDirectory: true)
                try write(Data("## Interface: 120007\n## X-Firestorm-AddonID: \(id)\n## Version: \(version)\n".utf8),
                          to: folder.appendingPathComponent(module + "_Mainline.toc"))
                try write(Data("-- \(module) \(version)\n".utf8), to: folder.appendingPathComponent(module + ".lua"))
            }
            let destination = work.appendingPathComponent(name + ".zip")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            process.currentDirectoryURL = fixture
            process.arguments = ["-X", "-q", "-r", "-0", destination.path] + modules
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw Failure(description: "Could not create update ZIP fixture") }
            return destination
        }
        func installOld(in game: GameInstallation) throws {
            _ = try FirestormAddonInstaller.installArchive(at: oldZIP, in: game, addonID: oldPackage.id,
                                                          package: oldPackage)
        }
        func originalContent(in game: GameInstallation) throws -> [String: Data] {
            var result: [String: Data] = [:]
            for module in ["Alpha", "Beta"] {
                for filename in [module + ".lua", module + "_Mainline.toc", FirestormAddonReceipt.filename] {
                    let path = module + "/" + filename
                    result[path] = try Data(contentsOf: addons(game).appendingPathComponent(path))
                }
            }
            return result
        }
        func move(_ source: URL, _ destination: URL) throws {
            guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }

        let oldPackage = package("1.0.0", 1)
        let newPackage = package("2.0.0", 2)
        let oldZIP = try archive("Old", modules: ["Alpha", "Beta"], version: "1.0.0")
        let newZIP = try archive("New", modules: ["Alpha", "Gamma"], version: "2.0.0")
        let wrongZIP = try archive("Wrong", modules: ["Alpha", "Gamma"], version: "2.0.0", id: 99999)

        let updated = try game("Updated")
        try installOld(in: updated)
        for module in ["Alpha", "Beta"] {
            let data = try Data(contentsOf: addons(updated).appendingPathComponent(module + "/" + FirestormAddonReceipt.filename))
            let receipt = try JSONDecoder().decode(FirestormAddonReceipt.self, from: data)
            try expect(receipt.id == oldPackage.id && receipt.filename == oldPackage.filename &&
                       receipt.version == oldPackage.version && receipt.versionIndex == oldPackage.versionIndex,
                       "Fresh package installs retain exact catalog provenance for every module")
            try expect(Set(receipt.modules) == ["Alpha", "Beta"], "Every module receipt describes the whole package")
        }
        let localEdit = Data("my local edit\n".utf8)
        try write(localEdit, to: addons(updated).appendingPathComponent("Alpha/custom.lua"))
        let savedVariables = updated.product.appendingPathComponent("WTF/Account/Fixture/SavedVariables/Alpha.lua")
        let settings = Data("AlphaSettings = { value = 42 }\n".utf8)
        try write(settings, to: savedVariables)
        let unrelated = addons(updated).appendingPathComponent("Manual/Manual.lua")
        let manual = Data("manual addon\n".utf8)
        try write(manual, to: unrelated)
        let modules = try FirestormAddonInstaller.updateArchive(at: newZIP, package: newPackage, in: updated)
        try expect(modules == ["Alpha", "Gamma"], "Update installs all modules from the new package")
        try expect(!files.fileExists(atPath: addons(updated).appendingPathComponent("Beta").path),
                   "A module dropped by the package is removed from AddOns")
        try expect(try String(contentsOf: addons(updated).appendingPathComponent("Alpha/Alpha.lua"), encoding: .utf8)
                       .contains("2.0.0"), "Existing module files are replaced by the new version")
        try expect(try Data(contentsOf: savedVariables) == settings, "Updating keeps account SavedVariables byte-for-byte")
        try expect(try Data(contentsOf: unrelated) == manual, "Updating leaves unrelated manually installed modules alone")
        let newReceipt = try JSONDecoder().decode(FirestormAddonReceipt.self,
            from: Data(contentsOf: addons(updated).appendingPathComponent("Gamma/" + FirestormAddonReceipt.filename)))
        try expect(newReceipt.version == "2.0.0" && newReceipt.filename == newPackage.filename,
                   "Updated modules record the exact installed catalog package")
        let backupRoot = updated.product.appendingPathComponent("Interface/.firestorm-addon-backups", isDirectory: true)
        let backupFiles = files.enumerator(at: backupRoot, includingPropertiesForKeys: [.isRegularFileKey])!
            .compactMap { $0 as? URL }
        try expect(backupFiles.contains { $0.lastPathComponent == "custom.lua" && (try? Data(contentsOf: $0)) == localEdit },
                   "The persistent backup retains local addon edits")
        try expect(backupFiles.contains { $0.lastPathComponent == "Beta.lua" },
                   "The persistent backup retains modules removed by the new package")
        try FirestormAddonInstaller.recoverPendingUpdates(in: updated)
        try expect(try Data(contentsOf: savedVariables) == settings &&
                   files.fileExists(atPath: addons(updated).appendingPathComponent("Gamma").path),
                   "Recovery does not roll back a successfully completed update")
        try rejects("older catalog packages must not overwrite a newer receipt") {
            _ = try FirestormAddonInstaller.updateArchive(at: oldZIP, package: oldPackage, in: updated)
        }
        try expect(try Data(contentsOf: savedVariables) == settings, "A rejected downgrade preserves settings")

        let wrong = try game("WrongID")
        try installOld(in: wrong)
        let wrongBefore = try originalContent(in: wrong)
        try rejects("a package with foreign TOC project IDs cannot update this addon") {
            _ = try FirestormAddonInstaller.updateArchive(at: wrongZIP, package: newPackage, in: wrong)
        }
        try expect(try originalContent(in: wrong) == wrongBefore, "Foreign identification is rejected before existing modules change")

        let collision = try game("Collision")
        try installOld(in: collision)
        let collisionBefore = try originalContent(in: collision)
        let foreign = addons(collision).appendingPathComponent("gAmMa/keep.txt")
        try write(manual, to: foreign)
        try rejects("new module names cannot replace an unrelated case-folded folder") {
            _ = try FirestormAddonInstaller.updateArchive(at: newZIP, package: newPackage, in: collision)
        }
        try expect(try originalContent(in: collision) == collisionBefore && Data(contentsOf: foreign) == manual,
                   "A foreign name collision preserves the complete old package and unrelated folder")

        let symlinked = try game("Symlink")
        try installOld(in: symlinked)
        let symlinkBefore = try originalContent(in: symlinked)
        let outside = work.appendingPathComponent("Outside", isDirectory: true)
        try files.createDirectory(at: outside, withIntermediateDirectories: false)
        try write(manual, to: outside.appendingPathComponent("keep.txt"))
        try files.createSymbolicLink(at: addons(symlinked).appendingPathComponent("Gamma"), withDestinationURL: outside)
        try rejects("new module paths cannot follow a symbolic link") {
            _ = try FirestormAddonInstaller.updateArchive(at: newZIP, package: newPackage, in: symlinked)
        }
        try expect(try originalContent(in: symlinked) == symlinkBefore &&
                   Data(contentsOf: outside.appendingPathComponent("keep.txt")) == manual,
                   "A symlink collision preserves the client and its outside target")

        let malformed = try game("Malformed")
        try installOld(in: malformed)
        let malformedBefore = try originalContent(in: malformed)
        var corrupted = try Data(contentsOf: newZIP)
        let payload = Data("-- Alpha 2.0.0\n".utf8)
        guard let range = corrupted.range(of: payload) else { throw Failure(description: "Missing ZIP fixture payload") }
        corrupted[range.lowerBound] ^= 1
        let corruptZIP = work.appendingPathComponent("Corrupt.zip")
        try corrupted.write(to: corruptZIP)
        try rejects("a corrupt new package cannot replace old modules") {
            _ = try FirestormAddonInstaller.updateArchive(at: corruptZIP, package: newPackage, in: malformed)
        }
        try expect(try originalContent(in: malformed) == malformedBefore, "CRC failure keeps all old addon files")

        let rollback = try game("Rollback")
        try installOld(in: rollback)
        let rollbackBefore = try originalContent(in: rollback)
        var operations = 0
        try rejects("a mid-commit rename failure is surfaced") {
            _ = try FirestormAddonInstaller.updateArchive(at: newZIP, package: newPackage, in: rollback) { source, destination in
                operations += 1
                if operations == 3 { throw Failure(description: "Injected rename failure") }
                try move(source, destination)
            }
        }
        try expect(operations >= 3, "The failure was injected after commit began")
        try expect(try originalContent(in: rollback) == rollbackBefore &&
                   !files.fileExists(atPath: addons(rollback).appendingPathComponent("Gamma").path),
                   "A failed commit restores every original module and removes new modules")
        try FirestormAddonInstaller.recoverPendingUpdates(in: rollback)
        try expect(try originalContent(in: rollback) == rollbackBefore, "Recovery after a completed rollback is idempotent")

        let interrupted = try game("Interrupted")
        try installOld(in: interrupted)
        let interruptedBefore = try originalContent(in: interrupted)
        var interruptedMoves = 0
        try rejects("a failure that also interrupts rollback leaves a recoverable transaction") {
            _ = try FirestormAddonInstaller.updateArchive(at: newZIP, package: newPackage, in: interrupted) { source, destination in
                interruptedMoves += 1
                if interruptedMoves >= 3 { throw Failure(description: "Injected persistent I/O failure") }
                try move(source, destination)
            }
        }
        try expect(interruptedMoves >= 3, "The interrupted transaction reached the directory commit")
        try FirestormAddonInstaller.recoverPendingUpdates(in: interrupted)
        try expect(try originalContent(in: interrupted) == interruptedBefore &&
                   !files.fileExists(atPath: addons(interrupted).appendingPathComponent("Gamma").path),
                   "The next operation recovers originals from the pending journal")
        try FirestormAddonInstaller.recoverPendingUpdates(in: interrupted)
        try expect(try originalContent(in: interrupted) == interruptedBefore,
                   "Repeating interrupted-transaction recovery is harmless")

        let legacy = try game("Legacy")
        _ = try FirestormAddonInstaller.installArchive(at: oldZIP, in: legacy, addonID: oldPackage.id)
        _ = try FirestormAddonInstaller.updateArchive(at: newZIP, package: newPackage, in: legacy)
        try expect(FirestormInstalledAddons.inventory(in: legacy)[newPackage.id]?.receipt?.filename == newPackage.filename,
                   "Updating a legacy installation adopts the exact catalog package receipt")

        let recoveryCollision = try game("RecoveryCollision")
        try installOld(in: recoveryCollision)
        let collisionRecoveryBefore = try originalContent(in: recoveryCollision)
        var recoveryMoves = 0
        try rejects("prepare a pending transaction for collision recovery") {
            _ = try FirestormAddonInstaller.updateArchive(at: newZIP, package: newPackage, in: recoveryCollision) { source, destination in
                recoveryMoves += 1
                if recoveryMoves >= 3 { throw Failure(description: "Interrupted commit") }
                try move(source, destination)
            }
        }
        let recoveryForeign = addons(recoveryCollision).appendingPathComponent("Gamma/keep.txt")
        try write(manual, to: recoveryForeign)
        try rejects("recovery cannot overwrite a foreign module created after interruption") {
            try FirestormAddonInstaller.recoverPendingUpdates(in: recoveryCollision)
        }
        try expect(try Data(contentsOf: recoveryForeign) == manual,
                   "A recovery collision preserves the foreign folder byte-for-byte")
        let collisionBackupRoot = recoveryCollision.product.appendingPathComponent("Interface/.firestorm-addon-backups")
        let preserved = files.enumerator(at: collisionBackupRoot, includingPropertiesForKeys: nil)!
            .compactMap { $0 as? URL }
        try expect(preserved.contains { $0.lastPathComponent == "Beta.lua" },
                   "Recovery failure retains original module backups")
        try files.removeItem(at: recoveryForeign.deletingLastPathComponent())
        try FirestormAddonInstaller.recoverPendingUpdates(in: recoveryCollision)
        try expect(try originalContent(in: recoveryCollision) == collisionRecoveryBefore,
                   "Recovery completes once the conflicting external change is resolved")

        for triggerMove in [2, 3, 4] {
            let changedParent = try game("ChangedParent-\(triggerMove)")
            try installOld(in: changedParent)
            let changedParentBefore = try originalContent(in: changedParent)
            let originalParent = addons(changedParent)
            let parkedParent = originalParent.deletingLastPathComponent().appendingPathComponent("ParkedAddOns")
            var parentMoves = 0
            try rejects("the AddOns parent identity cannot change during commit") {
                _ = try FirestormAddonInstaller.updateArchive(at: newZIP, package: newPackage, in: changedParent) { source, destination in
                    try move(source, destination)
                    parentMoves += 1
                    if parentMoves == triggerMove {
                        try move(originalParent, parkedParent)
                        try write(manual, to: originalParent.appendingPathComponent("Replacement/keep.txt"))
                    }
                }
            }
            let replacementFile = originalParent.appendingPathComponent("Replacement/keep.txt")
            try expect(try Data(contentsOf: replacementFile) == manual &&
                       Set(files.contentsOfDirectory(atPath: originalParent.path)) == ["Replacement"],
                       "A changed AddOns parent is never populated by commit or rollback")
            try rejects("recovery cannot write into a replaced AddOns parent") {
                try FirestormAddonInstaller.recoverPendingUpdates(in: changedParent)
            }
            try expect(try Data(contentsOf: replacementFile) == manual,
                       "Repeated recovery leaves the replacement parent unchanged")
            try files.removeItem(at: originalParent)
            try move(parkedParent, originalParent)
            try FirestormAddonInstaller.recoverPendingUpdates(in: changedParent)
            try expect(try originalContent(in: changedParent) == changedParentBefore,
                       "Restoring the original parent permits journal recovery without losing modules")
        }

        let changedModule = try game("ChangedModule")
        try installOld(in: changedModule)
        let changedModuleBefore = try originalContent(in: changedModule)
        let beta = addons(changedModule).appendingPathComponent("Beta")
        let parkedBeta = changedModule.product.appendingPathComponent("Interface/ParkedBeta")
        var moduleMoves = 0
        try rejects("a module directory identity cannot change during commit") {
            _ = try FirestormAddonInstaller.updateArchive(at: newZIP, package: newPackage, in: changedModule) { source, destination in
                try move(source, destination)
                moduleMoves += 1
                if moduleMoves == 1 {
                    try move(beta, parkedBeta)
                    try write(manual, to: beta.appendingPathComponent("keep.txt"))
                }
            }
        }
        try expect(try Data(contentsOf: beta.appendingPathComponent("keep.txt")) == manual,
                   "A replacement module is never moved into the old module backup")
        try rejects("recovery cannot overwrite a replacement module directory") {
            try FirestormAddonInstaller.recoverPendingUpdates(in: changedModule)
        }
        try expect(try Data(contentsOf: beta.appendingPathComponent("keep.txt")) == manual,
                   "Recovery preserves the replacement module's data")
        try files.removeItem(at: beta)
        try move(parkedBeta, beta)
        try FirestormAddonInstaller.recoverPendingUpdates(in: changedModule)
        try expect(try originalContent(in: changedModule) == changedModuleBefore,
                   "Restoring the original module permits safe journal recovery")

        return checks
    }
}
