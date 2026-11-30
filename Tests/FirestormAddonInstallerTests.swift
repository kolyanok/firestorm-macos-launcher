import Foundation

enum FirestormAddonInstallerTests {
    private struct TestFailure: Error, CustomStringConvertible {
        let description: String
    }

    static func run() throws -> Int {
        var checks = 0
        func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
            checks += 1
            if try !condition() { throw TestFailure(description: message) }
        }
        func rejects(_ message: String, _ operation: () throws -> Void) throws {
            do { try operation() } catch { checks += 1; return }
            throw TestFailure(description: "Expected rejection: " + message)
        }

        let files = FileManager.default
        let work = files.temporaryDirectory.appendingPathComponent("firestorm-addon-tests-" + UUID().uuidString)
        try files.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: work) }
        let fixture = work.appendingPathComponent("Fixture", isDirectory: true)
        let reference = Data("## Interface: 120007\n".utf8) + Data(repeating: 65, count: 10_000)
        for name in ["Alpha", "Beta"] {
            let folder = fixture.appendingPathComponent(name, isDirectory: true)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try reference.write(to: folder.appendingPathComponent(name + "_Mainline.toc"))
        }
        let stored = try makeFixtureArchive(in: fixture, at: work.appendingPathComponent("Stored.zip"),
                                            arguments: ["-0"], folders: ["Alpha", "Beta"])
        let compressed = try makeFixtureArchive(in: fixture, at: work.appendingPathComponent("Compressed.zip"),
                                                arguments: [], folders: ["Alpha", "Beta"])

        func game(_ name: String) throws -> GameInstallation {
            let root = work.appendingPathComponent(name, isDirectory: true)
            let product = root.appendingPathComponent("_midnight_", isDirectory: true)
            try files.createDirectory(at: product, withIntermediateDirectories: true)
            return GameInstallation(root: root, product: product, app: product.appendingPathComponent("World of Warcraft.app"),
                                    version: GameInstallation.supportedVersion)
        }
        func addons(_ game: GameInstallation) -> URL {
            game.product.appendingPathComponent("Interface/AddOns", isDirectory: true)
        }

        let target = try game("Install")
        let manual = addons(target).appendingPathComponent("ManualAddon", isDirectory: true)
        try files.createDirectory(at: manual, withIntermediateDirectories: true)
        let untouched = manual.appendingPathComponent("keep.txt")
        try Data("manual".utf8).write(to: untouched)
        let installed = try FirestormAddonInstaller.installArchive(at: compressed, in: target)
        try expect(installed == ["Alpha", "Beta"], "Install every top-level add-on folder in a package")
        let toc = addons(target).appendingPathComponent("Beta/Beta_Mainline.toc")
        try expect(try Data(contentsOf: toc) == reference, "Decode and verify raw deflate data")
        try expect(try Data(contentsOf: untouched) == Data("manual".utf8), "Keep unrelated manually installed add-ons")
        try rejects("repeat install must never replace an existing folder") {
            _ = try FirestormAddonInstaller.installArchive(at: stored, in: target)
        }
        try expect(try Data(contentsOf: toc) == reference, "A repeated install keeps the previous copy")

        let marked = try game("Marked")
        _ = try FirestormAddonInstaller.installArchive(at: compressed, in: marked, addonID: 12345)
        try expect(FirestormInstalledAddons.folders(in: marked)[12345]?.count == 2,
                   "A catalog install records the ID for every module even if the archive omitted it")

        let collision = try game("Collision")
        try files.createDirectory(at: addons(collision).appendingPathComponent("BETA"), withIntermediateDirectories: true)
        try rejects("case-insensitive collision in any folder blocks whole package") {
            _ = try FirestormAddonInstaller.installArchive(at: stored, in: collision)
        }
        try expect(!files.fileExists(atPath: addons(collision).appendingPathComponent("Alpha").path),
                   "An earlier folder is not installed when a later folder would collide")

        let corrupt = work.appendingPathComponent("Corrupt.zip")
        var changed = try Data(contentsOf: stored)
        guard let source = changed.range(of: reference) else { throw TestFailure(description: "Invalid stored test fixture") }
        changed[source.lowerBound] = 66
        try changed.write(to: corrupt)
        let failing = try game("Failed")
        try rejects("stored entry checksum mismatch rejects the entire package") {
            _ = try FirestormAddonInstaller.installArchive(at: corrupt, in: failing)
        }
        try expect(!files.fileExists(atPath: addons(failing).path), "Archive failure leaves no installed folders")

        let linked = try game("Linked")
        let outside = work.appendingPathComponent("Outside", isDirectory: true)
        try files.createDirectory(at: outside, withIntermediateDirectories: false)
        try files.createDirectory(at: addons(linked).deletingLastPathComponent(), withIntermediateDirectories: false)
        try files.createSymbolicLink(at: addons(linked), withDestinationURL: outside)
        try rejects("add-ons directory symlinks cannot redirect installation") {
            _ = try FirestormAddonInstaller.installArchive(at: stored, in: linked)
        }
        try expect(try files.contentsOfDirectory(atPath: outside.path).isEmpty, "Symlink target stays empty")

        if let archive = ProcessInfo.processInfo.environment["FIRESTORM_TEST_ADDON_ZIP"] {
            let live = try game("Live")
            let modules = try FirestormAddonInstaller.installArchive(at: URL(fileURLWithPath: archive), in: live, addonID: 3358)
            try expect(modules.count == 9 && modules.contains("DBM-Core"), "All nine Firestorm CDN DBM modules install")
            try expect(FirestormInstalledAddons.folders(in: live)[3358]?.count == 9,
                       "The real Firestorm DBM package is listed as installed")
            let liveTOC = addons(live).appendingPathComponent("DBM-Core/DBM-Core_Mainline.toc")
            try expect(try String(contentsOf: liveTOC, encoding: .utf8).contains("120007"),
                       "The real package preserves its Midnight interface declaration")
        }
        return checks
    }

    private static func makeFixtureArchive(in workingDirectory: URL, at archive: URL,
                                           arguments: [String], folders: [String]) throws -> URL {
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = workingDirectory
        zip.arguments = ["-X", "-q", "-r"] + arguments + [archive.path] + folders
        try zip.run()
        zip.waitUntilExit()
        guard zip.terminationStatus == 0 else { throw TestFailure(description: "Could not create add-on ZIP fixture") }
        return archive
    }
}
