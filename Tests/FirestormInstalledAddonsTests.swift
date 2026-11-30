import Foundation

enum FirestormInstalledAddonsTests {
    static func run() throws -> Int {
        let files = FileManager.default
        let work = files.temporaryDirectory.appendingPathComponent("firestorm-inventory-" + UUID().uuidString,
                                                                    isDirectory: true)
        try files.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: work) }
        var checks = 0

        func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            guard condition() else { throw LauncherFailure(message) }
            checks += 1
        }
        func game(_ name: String) -> GameInstallation {
            let root = work.appendingPathComponent(name, isDirectory: true)
            let product = root.appendingPathComponent("_midnight_", isDirectory: true)
            return GameInstallation(root: root, product: product, app: product.appendingPathComponent("World of Warcraft.app"),
                                    version: GameInstallation.supportedVersion)
        }
        func addons(_ installation: GameInstallation) -> URL {
            installation.product.appendingPathComponent("Interface/AddOns", isDirectory: true)
        }
        func write(_ installation: GameInstallation, _ path: String, _ contents: String) throws {
            let destination = addons(installation).appendingPathComponent(path)
            try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: destination)
        }

        let first = game("First")
        let second = game("Second")
        try expect(FirestormInstalledAddons.ids(in: first).isEmpty, "Missing AddOns directory is an empty inventory")
        try write(first, "DBM-Core/dbm-core_Mainline.TOC", "\u{FEFF}## x-Firestorm-AddonID: 3358\r\n## X-Curse-Project-ID: 3358\r\n")
        try write(first, "DBM-Lairs/DBM-Lairs-Mainline.toc", "## X-Firestorm-AddonID: 3358\n")
        try write(first, "HandyNotes/HandyNotes.toc", "## X-Curse-Project-ID: 14154\n")
        try write(first, "Manual/Manual.toc", "## X-CurseForge-Project-ID: 45100\n")
        try write(first, "Unknown/Unknown.toc", "## Title: Unknown\n## X-Wago-ID: 123\n")
        try write(first, "WrongName/Unrelated.toc", "## X-Firestorm-AddonID: 11111\n")
        try write(first, "Nested/Library/Nested.toc", "## X-Firestorm-AddonID: 22222\n")
        try write(first, "Mixed/Mixed.toc", "## X-Firestorm-AddonID: 220\n")
        try write(first, "Mixed/Mixed_Mainline.toc", "## X-Curse-Project-ID: 221\n")
        try write(first, "Conflicting/Conflicting.toc", "## X-Firestorm-AddonID: 330\n## X-Curse-Project-ID: 331\n")
        try write(first, "Invalid/Invalid.toc", "## X-Firestorm-AddonID: 0\n## X-Curse-Project-ID: 4294967296\n")
        try write(first, "Oversized/Oversized.toc", "## X-Firestorm-AddonID: 61284\n" + String(repeating: "X", count: 132_000))
        try write(second, "Separate/Separate.toc", "## X-Firestorm-AddonID: 61284\n")

        let inventory = FirestormInstalledAddons.folders(in: first)
        try expect(Set(inventory.keys) == Set([3358, 14154, 45100]),
                   "Index only recognized unambiguous project IDs from the selected client's top-level TOCs")
        try expect(inventory[3358]?.map(\.lastPathComponent) == ["DBM-Core", "DBM-Lairs"],
                   "Group and stably order every eligible component of one Firestorm add-on")
        try expect(FirestormInstalledAddons.ids(in: second) == [61284], "Clients have separate installed inventories")

        let linked = game("Linked")
        try files.createDirectory(at: addons(linked).deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createSymbolicLink(at: addons(linked), withDestinationURL: addons(second))
        try expect(FirestormInstalledAddons.ids(in: linked).isEmpty, "A symlinked AddOns directory is ignored")
        try files.createSymbolicLink(at: addons(first).appendingPathComponent("Separate"),
                                     withDestinationURL: addons(second).appendingPathComponent("Separate"))
        let localFolder = addons(first).appendingPathComponent("LinkedTOC", isDirectory: true)
        try files.createDirectory(at: localFolder, withIntermediateDirectories: false)
        try files.createSymbolicLink(at: localFolder.appendingPathComponent("LinkedTOC.toc"),
                                     withDestinationURL: addons(second).appendingPathComponent("Separate/Separate.toc"))
        try expect(FirestormInstalledAddons.ids(in: first) == [3358, 14154, 45100],
                   "Symlinked packages and TOCs cannot import projects from another client")

        try files.removeItem(at: addons(first).appendingPathComponent("HandyNotes"))
        try expect(FirestormInstalledAddons.ids(in: first) == [3358, 45100],
                   "A fresh inventory reflects packages removed from disk")
        return checks
    }
}
