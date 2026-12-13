import CryptoKit
import Darwin
import Foundation

/// Explicit restore points reuse the add-on update publisher and recovery log.
/// Listing never mutates the client; restoration requires its installation lock.
enum FirestormAddonBackups {
    struct Backup: Equatable {
        let addonID: Int
        let identifier: String
        let createdAt: Date
        let version: String?
        let moduleNames: [String]
        let journalDigest: String
        let directoryToken: String
    }

    private typealias Installer = FirestormAddonInstaller
    private typealias Journal = FirestormAddonInstaller.UpdateJournal
    private typealias Module = FirestormAddonInstaller.Module
    private typealias Identity = FirestormAddonInstaller.DirectoryIdentity
    private static let maximumJournals = 2_048

    static func latest(in game: GameInstallation) throws -> [Int: Backup] {
        var result: [Int: Backup] = [:]
        for backup in try list(in: game) where result[backup.addonID] == nil { result[backup.addonID] = backup }
        return result
    }

    static func list(in game: GameInstallation) throws -> [Backup] {
        let root = backupRoot(in: game)
        try LauncherCore.ensureMutablePath(root, root: game.root)
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        _ = try Installer.identity(of: root)
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        guard names.count <= maximumJournals else { throw invalidBackup() }
        return names.compactMap { name -> Backup? in
            guard validIdentifier(name) else { return nil }
            return try? snapshot(name, in: game).backup
        }.sorted {
            $0.createdAt == $1.createdAt ? $0.identifier > $1.identifier : $0.createdAt > $1.createdAt
        }
    }

    static func restore(_ backup: Backup, in game: GameInstallation, core: LauncherCore) throws -> [String] {
        try core.withAddonInstallation(game) { try restoreLocked(backup, in: game) }
    }

    /// Injectable renames exercise interrupted restore recovery without changing a real client.
    static func restoreLocked(_ backup: Backup, in game: GameInstallation,
                              move: ((URL, URL) throws -> Void)? = nil) throws -> [String] {
        try Installer.recoverPendingUpdates(in: game)
        let selected = try snapshot(backup.identifier, in: game)
        guard selected.backup == backup else { throw invalidBackup() }
        let fm = FileManager.default
        let addons = game.product.appendingPathComponent("Interface/AddOns", isDirectory: true)
        try Installer.ensureDirectory(addons, in: game)
        let parent = try Installer.identity(of: addons)
        let current = FirestormInstalledAddons.folders(in: game)[backup.addonID] ?? []
        let oldNames = current.map(\.lastPathComponent).sorted()
        guard Set(oldNames.map(Installer.pathKey)).count == oldNames.count else { throw invalidBackup() }
        let old = try oldNames.map { Module(name: $0, identity: try Installer.identity(of: addons.appendingPathComponent($0))) }
        try Installer.checkUpdateCollisions(backup.moduleNames, owned: oldNames, in: addons)

        let transaction = backupRoot(in: game).appendingPathComponent("update-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: transaction, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let stage = transaction.appendingPathComponent("new", isDirectory: true)
        let originals = transaction.appendingPathComponent("original", isDirectory: true)
        var journalWritten = false
        do {
            try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(at: originals, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            var remainingBytes: Int64 = 2 * 1_024 * 1_024 * 1_024
            var remainingEntries = 100_000
            for module in selected.journal.old {
                let source = selected.transaction.appendingPathComponent("original").appendingPathComponent(module.name)
                try LauncherCore.ensureMutablePath(source, root: game.root)
                guard try Installer.identity(of: source) == module.identity else { throw invalidBackup() }
                try copyTree(source, to: stage.appendingPathComponent(module.name),
                             remainingBytes: &remainingBytes, remainingEntries: &remainingEntries)
            }
            // Neither a changed backup nor externally replaced current modules can be committed.
            guard try snapshot(backup.identifier, in: game).backup == backup,
                  (FirestormInstalledAddons.folders(in: game)[backup.addonID]?.map(\.lastPathComponent).sorted() ?? []) == oldNames else {
                throw invalidBackup()
            }
            try Installer.requireParent(addons, identity: parent, game: game)
            for module in old {
                guard try Installer.identity(of: addons.appendingPathComponent(module.name)) == module.identity else { throw invalidBackup() }
            }
            try Installer.checkUpdateCollisions(backup.moduleNames, owned: oldNames, in: addons)
            _ = try inspectModules(backup.moduleNames, at: stage, id: backup.addonID, game: game)
            let prepared = try backup.moduleNames.map {
                Module(name: $0, identity: try Installer.identity(of: stage.appendingPathComponent($0)))
            }
            // This receipt only binds the recovery journal. Restored files retain
            // their actual original receipts/TOCs, including unmanaged metadata.
            let previous = selected.journal.receipt
            let package = FirestormAddonPackage(id: backup.addonID, filename: previous.filename,
                                                version: backup.version ?? "Restored backup",
                                                versionIndex: previous.versionIndex,
                                                url: FirestormAddonService.packageURL(filename: previous.filename)!)
            var journal = Journal(phase: "committing", addonsIdentity: parent, old: old, new: prepared,
                                  receipt: FirestormAddonReceipt(package: package, modules: backup.moduleNames))
            journal.operation = "restore"
            journal.createdAt = Date()
            try Installer.writeJournal(journal, in: transaction)
            journalWritten = true
            try Installer.commitPrepared(journal, transaction: transaction, addons: addons, game: game, move: move)
            return backup.moduleNames
        } catch {
            if !journalWritten { try? fm.removeItem(at: transaction) }
            throw error
        }
    }

    /// Client transfer calls this only after a complete byte-verified copy while
    /// both installations are locked. Historical complete logs are never replayed.
    static func rebindCopiedBackups(from source: GameInstallation, to destination: GameInstallation) throws {
        let sourceRoot = backupRoot(in: source)
        let destinationRoot = backupRoot(in: destination)
        try LauncherCore.ensureMutablePath(sourceRoot, root: source.root)
        try LauncherCore.ensureMutablePath(destinationRoot, root: destination.root)
        guard FileManager.default.fileExists(atPath: sourceRoot.path) else { return }
        _ = try Installer.identity(of: sourceRoot)
        _ = try Installer.identity(of: destinationRoot)
        let names = try FileManager.default.contentsOfDirectory(atPath: sourceRoot.path)
        guard names.count <= maximumJournals else { throw invalidBackup() }
        let destinationAddons = destination.product.appendingPathComponent("Interface/AddOns", isDirectory: true)
        try Installer.ensureDirectory(destinationAddons, in: destination)
        let destinationParent = try Installer.identity(of: destinationAddons)
        for name in names.sorted() where validIdentifier(name) {
            let original = sourceRoot.appendingPathComponent(name)
            let copy = destinationRoot.appendingPathComponent(name)
            try LauncherCore.ensureMutablePath(original, root: source.root)
            try LauncherCore.ensureMutablePath(copy, root: destination.root)
            _ = try Installer.identity(of: original)
            _ = try Installer.identity(of: copy)
            let journalURL = original.appendingPathComponent("journal.json")
            guard FileManager.default.fileExists(atPath: journalURL.path) else { continue }
            let bytes = try Installer.regularData(journalURL, maximum: 262_144)
            guard bytes == (try Installer.regularData(copy.appendingPathComponent("journal.json"), maximum: 262_144)),
                  let journal = try? JSONDecoder().decode(Journal.self, from: bytes),
                  Installer.validJournal(journal), journal.phase != "committing" else { throw invalidBackup() }
            func rebound(_ modules: [Module], first: String) throws -> [Module] {
                try modules.map { module in
                    let firstSource = original.appendingPathComponent(first).appendingPathComponent(module.name)
                    let fallbackSource = source.product.appendingPathComponent("Interface/AddOns").appendingPathComponent(module.name)
                    let target: URL?
                    if (try? Installer.optionalIdentity(of: firstSource)) == module.identity {
                        target = copy.appendingPathComponent(first).appendingPathComponent(module.name)
                    } else if (try? Installer.optionalIdentity(of: fallbackSource)) == module.identity {
                        target = destinationAddons.appendingPathComponent(module.name)
                    } else { target = nil }
                    guard let target else { return module }
                    try LauncherCore.ensureMutablePath(target, root: destination.root)
                    return Module(name: module.name, identity: try Installer.identity(of: target))
                }
            }
            let old = try rebound(journal.old, first: "original")
            let new = try rebound(journal.new, first: "new")
            var reboundJournal = Journal(phase: journal.phase, addonsIdentity: destinationParent, old: old, new: new,
                                         receipt: journal.receipt)
            reboundJournal.operation = journal.operation
            let sourceDates = try original.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            reboundJournal.createdAt = journal.createdAt ?? sourceDates.creationDate ?? sourceDates.contentModificationDate
            try Installer.writeJournal(reboundJournal, in: copy)
        }
    }

    private static func snapshot(_ name: String, in game: GameInstallation) throws -> (backup: Backup, journal: Journal, transaction: URL) {
        guard validIdentifier(name) else { throw invalidBackup() }
        let transaction = backupRoot(in: game).appendingPathComponent(name, isDirectory: true)
        try LauncherCore.ensureMutablePath(transaction, root: game.root)
        let identity = try Installer.identity(of: transaction)
        let data = try Installer.regularData(transaction.appendingPathComponent("journal.json"), maximum: 262_144)
        let journal = try JSONDecoder().decode(Journal.self, from: data)
        guard Installer.validJournal(journal), journal.phase == "complete", !journal.old.isEmpty else { throw invalidBackup() }
        let originals = transaction.appendingPathComponent("original", isDirectory: true)
        try LauncherCore.ensureMutablePath(originals, root: game.root)
        _ = try Installer.identity(of: originals)
        for module in journal.old {
            let folder = originals.appendingPathComponent(module.name)
            try LauncherCore.ensureMutablePath(folder, root: game.root)
            guard try Installer.identity(of: folder) == module.identity else { throw invalidBackup() }
        }
        let names = journal.old.map(\.name).sorted()
        let version = try inspectModules(names, at: originals, id: journal.receipt.id, game: game)
        let date = try transaction.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        let token = (identity.volumeUUID ?? String(identity.volume)) + ":" + String(identity.file)
        let backup = Backup(addonID: journal.receipt.id, identifier: name,
                            createdAt: journal.createdAt ?? date.creationDate ?? date.contentModificationDate ?? .distantPast,
                            version: version, moduleNames: names,
                            journalDigest: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                            directoryToken: token)
        return (backup, journal, transaction)
    }

    private static func inspectModules(_ names: [String], at root: URL, id: Int, game: GameInstallation) throws -> String? {
        var versions = Set<String>()
        var unknownVersion = false
        for name in names {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            try LauncherCore.ensureMutablePath(folder, root: game.root)
            _ = try Installer.identity(of: folder)
            let tocs = try FileManager.default.contentsOfDirectory(atPath: folder.path)
                .filter { FirestormInstalledAddons.isTOC($0, for: name) }
            guard !tocs.isEmpty else { throw invalidBackup() }
            var ids = Set<Int>()
            for toc in tocs {
                let data = try Installer.regularData(folder.appendingPathComponent(toc), maximum: FirestormInstalledAddons.maxTOCBytes)
                let text = String(decoding: data, as: UTF8.self)
                ids.formUnion(FirestormInstalledAddons.parseProjectIDs(text))
                if let version = FirestormInstalledAddons.parseVersion(text) { versions.insert(version) }
                else { unknownVersion = true }
            }
            guard ids == [id] else { throw invalidBackup() }
        }
        return !unknownVersion && versions.count == 1 ? versions.first : nil
    }

    private static func copyTree(_ source: URL, to destination: URL, remainingBytes: inout Int64,
                                 remainingEntries: inout Int) throws {
        let descriptor = Darwin.open(source.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW, 0)
        guard descriptor >= 0 else { throw invalidBackup() }
        defer { close(descriptor) }
        try copyDirectory(descriptor, to: destination, remainingBytes: &remainingBytes, remainingEntries: &remainingEntries)
    }

    private static func copyDirectory(_ descriptor: Int32, to destination: URL, remainingBytes: inout Int64,
                                      remainingEntries: inout Int) throws {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        let listing = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW, 0)
        guard listing >= 0 else { throw invalidBackup() }
        guard let directory = fdopendir(listing) else { close(listing); throw invalidBackup() }
        defer { closedir(directory) }
        while let entry = readdir(directory) {
            let count = Int(entry.pointee.d_namlen)
            guard let name = withUnsafeBytes(of: &entry.pointee.d_name, { String(bytes: $0.prefix(count), encoding: .utf8) }) else {
                throw invalidBackup()
            }
            guard name != ".", name != ".." else { continue }
            remainingEntries -= 1
            guard remainingEntries >= 0 else { throw invalidBackup() }
            let file = openat(descriptor, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0)
            guard file >= 0 else { throw invalidBackup() }
            defer { close(file) }
            var attributes = stat()
            guard fstat(file, &attributes) == 0 else { throw invalidBackup() }
            let kind = attributes.st_mode & mode_t(S_IFMT)
            let target = destination.appendingPathComponent(name, isDirectory: kind == mode_t(S_IFDIR))
            if kind == mode_t(S_IFDIR) {
                try copyDirectory(file, to: target, remainingBytes: &remainingBytes, remainingEntries: &remainingEntries)
            } else {
                guard kind == mode_t(S_IFREG), attributes.st_size >= 0, Int64(attributes.st_size) <= remainingBytes else { throw invalidBackup() }
                remainingBytes -= Int64(attributes.st_size)
                let output = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
                guard output >= 0 else { throw invalidBackup() }
                defer { close(output) }
                guard fcopyfile(file, output, nil, copyfile_flags_t(COPYFILE_ALL)) == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                var after = stat()
                guard fstat(file, &after) == 0, after.st_ino == attributes.st_ino,
                      after.st_size == attributes.st_size,
                      after.st_mtimespec.tv_sec == attributes.st_mtimespec.tv_sec,
                      after.st_mtimespec.tv_nsec == attributes.st_mtimespec.tv_nsec else { throw invalidBackup() }
            }
        }
    }

    private static func backupRoot(in game: GameInstallation) -> URL {
        game.product.appendingPathComponent("Interface/.firestorm-addon-backups", isDirectory: true)
    }

    private static func validIdentifier(_ name: String) -> Bool {
        name.hasPrefix("update-") && UUID(uuidString: String(name.dropFirst(7))) != nil
    }

    private static func invalidBackup() -> LauncherFailure {
        LauncherFailure(L("The add-on backup changed or could not be read. Existing files were kept."))
    }
}
