import Darwin
import Foundation

enum FirestormAddonRemoval {
    fileprivate struct DirectoryIdentity: Equatable {
        let volume: UInt64
        let file: UInt64
    }

    struct Target: Equatable {
        let folders: [URL]
        fileprivate let id: Int
        fileprivate let identities: [DirectoryIdentity]
    }

    static func target(id: Int, in game: GameInstallation) throws -> Target {
        let addons = game.product.appendingPathComponent("Interface/AddOns", isDirectory: true).standardizedFileURL
        guard let installed = FirestormInstalledAddons.folders(in: game)[id], !installed.isEmpty else {
            throw LauncherFailure(L("This add-on is no longer installed."))
        }
        let folders = installed.map(\.standardizedFileURL).sorted { $0.path < $1.path }
        let identities = try folders.map { folder in
            guard folder.deletingLastPathComponent().path == addons.path else {
                throw changedFolders()
            }
            try LauncherCore.ensureMutablePath(folder, root: game.root)
            return try identity(of: folder)
        }
        return Target(folders: folders, id: id, identities: identities)
    }

    static func trash(_ target: Target, in game: GameInstallation, core: LauncherCore) throws {
        try core.withAddonInstallation(game) {
            try FirestormAddonInstaller.recoverPendingUpdates(in: game)
            try trash(target, in: game) { folder in
                var location: NSURL?
                try FileManager.default.trashItem(at: folder, resultingItemURL: &location)
                return location.map { $0 as URL }
            }
        }
    }

    /// The caller owns the installation lock. The move is injectable for
    /// testing without moving test files into the user's Trash.
    static func trash(_ target: Target, in game: GameInstallation,
                      moveToTrash: (URL) throws -> URL?) throws {
        guard (try? self.target(id: target.id, in: game)) == target else {
            throw changedFolders()
        }
        var moved: [(folder: URL, trash: URL?, identity: DirectoryIdentity)] = []
        do {
            for (folder, originalIdentity) in zip(target.folders, target.identities) {
                try LauncherCore.ensureMutablePath(folder, root: game.root)
                guard try identity(of: folder) == originalIdentity else {
                    throw changedFolders()
                }
                let location = try moveToTrash(folder)
                moved.append((folder, location, originalIdentity))
            }
        } catch {
            var failedToRestore = false
            for item in moved.reversed() {
                do {
                    try LauncherCore.ensureMutablePath(item.folder, root: game.root)
                    guard let location = item.trash, try identity(of: location) == item.identity,
                          renamex_np(location.path, item.folder.path, UInt32(RENAME_EXCL)) == 0 else {
                        failedToRestore = true
                        continue
                    }
                } catch {
                    failedToRestore = true
                }
            }
            if failedToRestore {
                throw LauncherFailure(L("Some add-on folders could not be restored. Check the Trash and the AddOns folder."))
            }
            throw error
        }
    }

    private static func changedFolders() -> LauncherFailure {
        LauncherFailure(L("The add-on folders changed. Review them and try again."))
    }

    private static func identity(of folder: URL) throws -> DirectoryIdentity {
        let attributes = try FileManager.default.attributesOfItem(atPath: folder.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              let volume = attributes[.systemNumber] as? NSNumber,
              let file = attributes[.systemFileNumber] as? NSNumber else {
            throw changedFolders()
        }
        return DirectoryIdentity(volume: volume.uint64Value, file: file.uint64Value)
    }
}
