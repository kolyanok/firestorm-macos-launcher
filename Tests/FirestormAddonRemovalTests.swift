import Foundation

enum FirestormAddonRemovalTests {
    private struct TestFailure: Error, CustomStringConvertible {
        let description: String
    }

    static func run() throws -> Int {
        let files = FileManager.default
        let work = files.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("firestorm-addon-removal-tests-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: work) }
        var checks = 0

        func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            checks += 1
            if !condition() { throw TestFailure(description: message) }
        }
        func rejects(_ message: String, _ operation: () throws -> Void) throws {
            do { try operation() } catch { checks += 1; return }
            throw TestFailure(description: "Expected rejection: " + message)
        }
        func game(_ name: String) throws -> GameInstallation {
            let root = work.appendingPathComponent(name, isDirectory: true)
            let product = root.appendingPathComponent("_midnight_", isDirectory: true)
            try files.createDirectory(at: product, withIntermediateDirectories: true)
            return GameInstallation(root: root, product: product, app: product.appendingPathComponent("World of Warcraft.app"),
                                    version: GameInstallation.supportedVersion)
        }
        func addon(_ name: String, id: Int, in game: GameInstallation) throws -> URL {
            let folder = game.product.appendingPathComponent("Interface/AddOns/" + name, isDirectory: true)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("## Interface: 120007\n## X-Firestorm-AddonID: \(id)\n".utf8)
                .write(to: folder.appendingPathComponent(name + "_Mainline.toc"))
            return folder
        }
        func exists(_ url: URL) -> Bool {
            files.fileExists(atPath: url.path)
        }
        let trash = work.appendingPathComponent("SimulatedTrash", isDirectory: true)
        try files.createDirectory(at: trash, withIntermediateDirectories: false)
        func move(_ folder: URL) throws -> URL? {
            let destination = trash.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try files.moveItem(at: folder, to: destination)
            return destination
        }

        let chosen = try game("Chosen")
        let alpha = try addon("Alpha", id: 482, in: chosen)
        let beta = try addon("Beta", id: 482, in: chosen)
        let other = try addon("Other", id: 952, in: chosen)
        let unrelated = try addon("Elsewhere", id: 482, in: game("Second"))
        let settings = chosen.product.appendingPathComponent("WTF/Account/Test/SavedVariables/Alpha.lua")
        try files.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("preserve".utf8).write(to: settings)

        let target = try FirestormAddonRemoval.target(id: 482, in: chosen)
        try expect(target.folders.map(\.path) == [alpha.path, beta.path], "Confirm every folder belonging to one package")
        try rejects("confirmation does not follow a client switch") {
            let another = try game("Third")
            _ = try addon("SomewhereElse", id: 482, in: another)
            try FirestormAddonRemoval.trash(target, in: another, moveToTrash: move)
        }

        try rejects("a second move failure is propagated") {
            try FirestormAddonRemoval.trash(target, in: chosen) { folder in
                if folder.path == beta.path {
                    throw TestFailure(description: "Simulated trash failure")
                }
                return try move(folder)
            }
        }
        try expect(exists(alpha) && exists(beta), "Rollback restores modules moved before the failing operation")
        try FirestormAddonRemoval.trash(target, in: chosen, moveToTrash: move)
        try expect(!exists(alpha) && !exists(beta), "Remove all confirmed modules together")
        try expect(exists(other) && exists(unrelated) && exists(settings),
                   "Names from other packages, clients and WTF settings stay in place")

        _ = try addon("Alpha", id: 482, in: chosen)
        let original = try FirestormAddonRemoval.target(id: 482, in: chosen)
        let displaced = work.appendingPathComponent("Displaced", isDirectory: true)
        try files.moveItem(at: alpha, to: displaced)
        _ = try addon("Alpha", id: 482, in: chosen)
        try rejects("the original folder was exchanged after confirmation") {
            try FirestormAddonRemoval.trash(original, in: chosen, moveToTrash: move)
        }
        try expect(exists(alpha) && exists(displaced), "A changed inode is refused without moving either folder")
        return checks
    }
}
