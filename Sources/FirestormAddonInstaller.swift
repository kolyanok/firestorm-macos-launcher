import Compression
import Darwin
import Foundation

final class FirestormAddonInstaller {
    private let core: LauncherCore

    init(core: LauncherCore = LauncherCore()) {
        self.core = core
    }

    /// Downloads to private temporary storage before taking the client lock.
    /// The completion always runs on the main queue.
    func install(_ package: FirestormAddonPackage, in game: GameInstallation,
                 completion: @escaping (Result<[String], Error>) -> Void) {
        download(package, in: game, updating: false, completion: completion)
    }

    /// Replaces the owned module set only after the new archive is fully verified.
    func update(_ package: FirestormAddonPackage, in game: GameInstallation,
                completion: @escaping (Result<[String], Error>) -> Void) {
        download(package, in: game, updating: true, completion: completion)
    }

    private func download(_ package: FirestormAddonPackage, in game: GameInstallation, updating: Bool,
                          completion: @escaping (Result<[String], Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let fm = FileManager.default
            let work = fm.temporaryDirectory.appendingPathComponent("firestorm-addon-" + UUID().uuidString,
                                                                    isDirectory: true)
            do {
                guard let archiveURL = FirestormAddonService.packageURL(filename: package.filename),
                      archiveURL == package.url else {
                    throw LauncherFailure(L("The add-on download address is invalid."))
                }
                try fm.createDirectory(at: work, withIntermediateDirectories: false,
                                       attributes: [.posixPermissions: 0o700])
                let archive = work.appendingPathComponent("Addon.zip")
                do {
                    let download = try AddonDownload(url: archiveURL, destination: archive) { outcome in
                        DispatchQueue.global(qos: .userInitiated).async {
                            let result = Result {
                                try outcome.get()
                                return try self.core.withAddonInstallation(game) {
                                    if updating { return try Self.updateArchive(at: archive, package: package, in: game) }
                                    return try Self.installArchive(at: archive, in: game, addonID: package.id, package: package)
                                }
                            }
                            try? fm.removeItem(at: work)
                            DispatchQueue.main.async { completion(result) }
                        }
                    }
                    download.start()
                } catch {
                    try? fm.removeItem(at: work)
                    throw error
                }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    /// Only this private staging tree is changed until all entries and all
    /// destination names have been verified. The caller holds the client lock.
    static func installArchive(at archive: URL, in game: GameInstallation, addonID: Int? = nil,
                               package: FirestormAddonPackage? = nil) throws -> [String] {
        try recoverPendingUpdates(in: game)
        if let package, let addonID, package.id != addonID { throw changedFolders() }
        let fm = FileManager.default
        let entries = try LauncherUpdateInstaller.addonArchiveEntries(at: archive)
        let names = try moduleNames(in: entries)
        let interface = game.product.appendingPathComponent("Interface", isDirectory: true)
        let addons = interface.appendingPathComponent("AddOns", isDirectory: true)
        try LauncherCore.ensureMutablePath(addons, root: game.root)
        if fm.fileExists(atPath: addons.path) { try checkCollisions(names, in: addons) }
        try fm.createDirectory(at: interface, withIntermediateDirectories: true)
        let stage = interface.appendingPathComponent(".firestorm-addon-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        try extract(entries, from: archive, to: stage)
        if let addonID = package?.id ?? addonID {
            for name in names {
                try recordAddonID(addonID, versionIndex: package?.versionIndex,
                                  in: stage.appendingPathComponent(name, isDirectory: true))
            }
        }
        if let package { try recordReceipt(package, modules: names, in: stage) }
        try LauncherCore.ensureMutablePath(addons, root: game.root)
        if !fm.fileExists(atPath: addons.path) {
            try fm.createDirectory(at: addons, withIntermediateDirectories: false)
        }
        try checkCollisions(names, in: addons)
        var installed: [String] = []
        do {
            for name in names {
                try moveWithoutReplacing(stage.appendingPathComponent(name), addons.appendingPathComponent(name))
                installed.append(name)
            }
        } catch {
            var rollbackFailed = false
            for name in installed.reversed() {
                do {
                    try moveWithoutReplacing(addons.appendingPathComponent(name), stage.appendingPathComponent(name))
                } catch {
                    rollbackFailed = true
                }
            }
            if rollbackFailed {
                throw LauncherFailure(L("Could not roll back the add-on installation. Review the AddOns folder before retrying."))
            }
            throw error
        }
        return installed
    }

    struct DirectoryIdentity: Codable, Equatable {
        let volume: UInt64
        let file: UInt64
        let volumeUUID: String?

        static func == (lhs: Self, rhs: Self) -> Bool {
            guard lhs.file == rhs.file else { return false }
            // Device numbers can change when a managed APFS image is remounted.
            if let left = lhs.volumeUUID, let right = rhs.volumeUUID { return left == right }
            return lhs.volume == rhs.volume
        }
    }

    struct Module: Codable {
        let name: String
        let identity: DirectoryIdentity
    }

    struct UpdateJournal: Codable {
        var phase: String
        let addonsIdentity: DirectoryIdentity
        let old: [Module]
        let new: [Module]
        let receipt: FirestormAddonReceipt
        var operation: String? = nil
        var createdAt: Date? = nil
    }

    /// Tests may inject one failed move. Production moves never replace a path.
    /// The caller owns the installation lock and has checked that WoW is closed.
    static func updateArchive(at archive: URL, package: FirestormAddonPackage, in game: GameInstallation,
                              move: ((URL, URL) throws -> Void)? = nil) throws -> [String] {
        try recoverPendingUpdates(in: game)
        let fm = FileManager.default
        guard let installed = FirestormInstalledAddons.inventory(in: game)[package.id],
              !installed.folders.isEmpty else {
            throw LauncherFailure(L("This add-on is no longer installed."))
        }
        let status = FirestormAddonUpdates.status(installed: installed, package: package)
        if status == .newerInstalled {
            throw LauncherFailure(L("The installed add-on is newer than the catalog version. It was kept."))
        }
        if status == .current { return installed.folders.map(\.lastPathComponent).sorted() }

        let interface = game.product.appendingPathComponent("Interface", isDirectory: true)
        let addons = interface.appendingPathComponent("AddOns", isDirectory: true)
        try LauncherCore.ensureMutablePath(addons, root: game.root)
        let parentIdentity = try identity(of: addons)
        let oldNames = installed.folders.map(\.lastPathComponent).sorted()
        guard Set(oldNames.map(pathKey)).count == oldNames.count else { throw changedFolders() }
        let old = try oldNames.map { Module(name: $0, identity: try identity(of: addons.appendingPathComponent($0))) }

        let entries = try LauncherUpdateInstaller.addonArchiveEntries(at: archive)
        let names = try moduleNames(in: entries)
        try checkUpdateCollisions(names, owned: oldNames, in: addons)
        let backupRoot = interface.appendingPathComponent(".firestorm-addon-backups", isDirectory: true)
        try ensureDirectory(backupRoot, in: game)
        let transaction = backupRoot.appendingPathComponent("update-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: transaction, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let stage = transaction.appendingPathComponent("new", isDirectory: true)
        let originals = transaction.appendingPathComponent("original", isDirectory: true)
        var hasJournal = false
        do {
            try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(at: originals, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try extract(entries, from: archive, to: stage)
            for name in names {
                try recordAddonID(package.id, versionIndex: package.versionIndex,
                                  in: stage.appendingPathComponent(name, isDirectory: true))
            }
            try recordReceipt(package, modules: names, in: stage)
            let prepared = try names.map { Module(name: $0, identity: try identity(of: stage.appendingPathComponent($0))) }
            // Recheck all ownership and directory identities after extraction, before the first move.
            guard try identity(of: addons) == parentIdentity,
                  FirestormInstalledAddons.folders(in: game)[package.id]?.map(\.lastPathComponent).sorted() == oldNames else {
                throw changedFolders()
            }
            for module in old {
                try LauncherCore.ensureMutablePath(addons.appendingPathComponent(module.name), root: game.root)
                guard try identity(of: addons.appendingPathComponent(module.name)) == module.identity else { throw changedFolders() }
            }
            try checkUpdateCollisions(names, owned: oldNames, in: addons)
            let journal = UpdateJournal(phase: "committing", addonsIdentity: parentIdentity, old: old, new: prepared,
                                        receipt: FirestormAddonReceipt(package: package, modules: names), createdAt: Date())
            try writeJournal(journal, in: transaction)
            hasJournal = true
            try commitPrepared(journal, transaction: transaction, addons: addons, game: game, move: move)
            // Old modules and local edits stay in original/. The receipt is published with each new module.
            return names
        } catch {
            if !hasJournal { try? fm.removeItem(at: transaction) }
            throw error
        }
    }

    /// Shared publisher for validated update and explicit restore staging.
    /// The pending journal must already be durable before this method begins.
    static func commitPrepared(_ journal: UpdateJournal, transaction: URL, addons: URL,
                               game: GameInstallation, move: ((URL, URL) throws -> Void)? = nil) throws {
        let move = move ?? moveWithoutReplacing
        let stage = transaction.appendingPathComponent("new", isDirectory: true)
        let originals = transaction.appendingPathComponent("original", isDirectory: true)
        do {
            for module in journal.old {
                try requireParent(addons, identity: journal.addonsIdentity, game: game)
                let source = addons.appendingPathComponent(module.name)
                try LauncherCore.ensureMutablePath(source, root: game.root)
                guard try identity(of: source) == module.identity else { throw changedFolders() }
                try move(source, originals.appendingPathComponent(module.name))
            }
            for module in journal.new {
                try requireParent(addons, identity: journal.addonsIdentity, game: game)
                let source = stage.appendingPathComponent(module.name)
                guard try identity(of: source) == module.identity else { throw changedFolders() }
                try LauncherCore.ensureMutablePath(addons.appendingPathComponent(module.name), root: game.root)
                try move(source, addons.appendingPathComponent(module.name))
            }
            try requireParent(addons, identity: journal.addonsIdentity, game: game)
            for module in journal.new {
                guard try identity(of: addons.appendingPathComponent(module.name)) == module.identity else { throw changedFolders() }
            }
            var completed = journal
            completed.phase = "complete"
            try writeJournal(completed, in: transaction)
        } catch {
            do { try rollBack(journal, transaction: transaction, addons: addons, game: game, move: move) }
            catch { throw recoveryFailure() }
            throw error
        }
    }

    /// Recover only launcher-owned journals. Never follow a link or overwrite a
    /// directory changed after the interrupted transaction. Backups are retained.
    static func recoverPendingUpdates(in game: GameInstallation) throws {
        let fm = FileManager.default
        let interface = game.product.appendingPathComponent("Interface", isDirectory: true)
        let root = interface.appendingPathComponent(".firestorm-addon-backups", isDirectory: true)
        try LauncherCore.ensureMutablePath(root, root: game.root)
        guard fm.fileExists(atPath: root.path) else { return }
        _ = try identity(of: root)
        let addons = interface.appendingPathComponent("AddOns", isDirectory: true)
        for name in try fm.contentsOfDirectory(atPath: root.path).sorted() {
            guard name.hasPrefix("update-"), UUID(uuidString: String(name.dropFirst(7))) != nil else { continue }
            let transaction = root.appendingPathComponent(name, isDirectory: true)
            try LauncherCore.ensureMutablePath(transaction, root: game.root)
            _ = try identity(of: transaction)
            let journalURL = transaction.appendingPathComponent("journal.json")
            // A process may stop during preparation, before any installed file was changed.
            guard fm.fileExists(atPath: journalURL.path) else { continue }
            let journal: UpdateJournal
            do {
                journal = try JSONDecoder().decode(UpdateJournal.self, from: regularData(journalURL, maximum: 262_144))
                guard validJournal(journal) else { throw recoveryFailure() }
            } catch { throw recoveryFailure() }
            guard journal.phase == "committing" else { continue }
            do { try rollBack(journal, transaction: transaction, addons: addons, game: game) }
            catch { throw recoveryFailure() }
        }
    }

    private static func rollBack(_ journal: UpdateJournal, transaction: URL, addons: URL,
                                 game: GameInstallation, move: ((URL, URL) throws -> Void)? = nil) throws {
        let move = move ?? moveWithoutReplacing
        try LauncherCore.ensureMutablePath(transaction, root: game.root)
        try LauncherCore.ensureMutablePath(addons, root: game.root)
        guard validJournal(journal), try identity(of: addons) == journal.addonsIdentity else { throw changedFolders() }
        let stage = transaction.appendingPathComponent("new", isDirectory: true)
        let originals = transaction.appendingPathComponent("original", isDirectory: true)
        _ = try identity(of: stage)
        _ = try identity(of: originals)
        // Reset the durable state before rollback, including when publishing
        // the completion record itself failed after its atomic rename.
        var pending = journal
        pending.phase = "committing"
        try writeJournal(pending, in: transaction)
        for module in journal.new.reversed() {
            try requireParent(addons, identity: journal.addonsIdentity, game: game)
            let current = addons.appendingPathComponent(module.name)
            let staged = stage.appendingPathComponent(module.name)
            try LauncherCore.ensureMutablePath(current, root: game.root)
            let currentID = try optionalIdentity(of: current)
            let stagedID = try optionalIdentity(of: staged)
            if currentID == module.identity {
                guard stagedID == nil else { throw changedFolders() }
                try move(current, staged)
            } else {
                let oldID = journal.old.first { pathKey($0.name) == pathKey(module.name) }?.identity
                guard stagedID == module.identity, currentID == nil || currentID == oldID else { throw changedFolders() }
            }
        }
        for module in journal.old {
            try requireParent(addons, identity: journal.addonsIdentity, game: game)
            let current = addons.appendingPathComponent(module.name)
            let saved = originals.appendingPathComponent(module.name)
            try LauncherCore.ensureMutablePath(current, root: game.root)
            let currentID = try optionalIdentity(of: current)
            let savedID = try optionalIdentity(of: saved)
            if savedID == module.identity {
                guard currentID == nil else { throw changedFolders() }
                try move(saved, current)
            } else {
                guard savedID == nil, currentID == module.identity else { throw changedFolders() }
            }
        }
        var restored = journal
        try requireParent(addons, identity: journal.addonsIdentity, game: game)
        restored.phase = "rolledBack"
        try writeJournal(restored, in: transaction)
    }

    static func validJournal(_ journal: UpdateJournal) -> Bool {
        let phases = ["committing", "complete", "rolledBack"]
        guard phases.contains(journal.phase), journal.receipt.isValid,
              journal.operation == nil || journal.operation == "restore",
              journal.createdAt?.timeIntervalSince1970.isFinite != false,
              (!journal.old.isEmpty || journal.operation == "restore"), !journal.new.isEmpty, journal.old.count <= 512, journal.new.count <= 512,
              journal.new.map(\.name).sorted() == journal.receipt.modules.sorted() else { return false }
        for modules in [journal.old, journal.new] {
            let names = modules.map(\.name)
            guard names.allSatisfy(validModuleName), Set(names.map(pathKey)).count == names.count else { return false }
        }
        return true
    }

    private static func validModuleName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && !name.hasPrefix(".") && !name.contains("/") &&
            !name.contains("\\") && !name.contains(":") && !name.utf8.contains(0)
    }

    static func writeJournal(_ journal: UpdateJournal, in transaction: URL) throws {
        let data = try JSONEncoder().encode(journal)
        guard data.count <= 262_144, validJournal(journal) else { throw recoveryFailure() }
        let url = transaction.appendingPathComponent("journal.json")
        try data.write(to: url, options: .atomic)
        let file = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW, 0)
        guard file >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(file) }
        guard fsync(file) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let directory = Darwin.open(transaction.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW, 0)
        guard directory >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(directory) }
        guard fsync(directory) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }

    private static func recordReceipt(_ package: FirestormAddonPackage, modules: [String], in stage: URL) throws {
        let receipt = FirestormAddonReceipt(package: package, modules: modules)
        guard receipt.isValid else { throw changedFolders() }
        let data = try receipt.encoded()
        for module in modules {
            try data.write(to: stage.appendingPathComponent(module).appendingPathComponent(FirestormAddonReceipt.filename),
                           options: .atomic)
        }
    }

    static func ensureDirectory(_ url: URL, in game: GameInstallation) throws {
        try LauncherCore.ensureMutablePath(url, root: game.root)
        if FileManager.default.fileExists(atPath: url.path) { _ = try identity(of: url) }
        else { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
    }

    static func requireParent(_ addons: URL, identity expected: DirectoryIdentity,
                                      game: GameInstallation) throws {
        try LauncherCore.ensureMutablePath(addons, root: game.root)
        guard try identity(of: addons) == expected else { throw changedFolders() }
    }

    static func identity(of url: URL) throws -> DirectoryIdentity {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW, 0)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(descriptor) }
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let volumeUUID = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        return DirectoryIdentity(volume: UInt64(bitPattern: Int64(attributes.st_dev)), file: UInt64(attributes.st_ino),
                                 volumeUUID: volumeUUID)
    }

    static func optionalIdentity(of url: URL) throws -> DirectoryIdentity? {
        var attributes = stat()
        if lstat(url.path, &attributes) != 0 {
            if errno == ENOENT { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return try identity(of: url)
    }

    static func regularData(_ url: URL, maximum: Int) throws -> Data {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0)
        guard descriptor >= 0 else { throw recoveryFailure() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0, attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              attributes.st_size >= 0, attributes.st_size <= maximum else { throw recoveryFailure() }
        let data = try handle.read(upToCount: maximum + 1) ?? Data()
        guard data.count <= maximum else { throw recoveryFailure() }
        return data
    }

    static func checkUpdateCollisions(_ names: [String], owned: [String], in addons: URL) throws {
        let old = Set(owned)
        for existing in try FileManager.default.contentsOfDirectory(atPath: addons.path) {
            if names.contains(where: { pathKey($0) == pathKey(existing) }), !old.contains(existing) {
                throw LauncherFailure(LF("The add-on folder %@ belongs to another installation and was kept.", existing))
            }
        }
    }

    static func changedFolders() -> LauncherFailure {
        LauncherFailure(L("The add-on folders changed. Review them and try again."))
    }

    static func recoveryFailure() -> LauncherFailure {
        LauncherFailure(L("The interrupted add-on update could not be restored. Check Interface/.firestorm-addon-backups and AddOns before retrying."))
    }

    private static func recordAddonID(_ id: Int, versionIndex: Int? = nil, in folder: URL) throws {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
        let tocs = files.filter { FirestormInstalledAddons.isTOC($0.lastPathComponent, for: folder.lastPathComponent) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var knownIDs = Set<Int>()
        var stampTarget: (URL, Data)?
        var originals: [(URL, Data)] = []
        let prefix = Data("## X-Firestorm-AddonID: \(id)\n".utf8)
        for toc in tocs {
            guard let size = try toc.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size <= FirestormInstalledAddons.maxTOCBytes else { continue }
            let data = try Data(contentsOf: toc)
            originals.append((toc, data))
            knownIDs.formUnion(FirestormInstalledAddons.parseProjectIDs(String(decoding: data, as: UTF8.self)))
            if stampTarget == nil && data.count <= FirestormInstalledAddons.maxTOCBytes - prefix.count {
                stampTarget = (toc, data)
            }
        }
        if let versionIndex {
            guard originals.count == tocs.count, !originals.isEmpty,
                  knownIDs.isEmpty || knownIDs == [id] else {
                throw LauncherFailure(L("The archive contains conflicting or unreadable add-on identification."))
            }
            for (url, original) in originals {
                let bom = original.starts(with: [0xef, 0xbb, 0xbf])
                let content = bom ? original.dropFirst(3) : original[...]
                guard let text = String(data: Data(content), encoding: .utf8) else { throw corruptArchive() }
                let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
                    .components(separatedBy: "\n").filter { line in
                        let field = line.trimmingCharacters(in: .whitespaces)
                        guard field.hasPrefix("##"), let colon = field.firstIndex(of: ":") else { return true }
                        let key = field[field.index(field.startIndex, offsetBy: 2)..<colon]
                            .trimmingCharacters(in: .whitespaces).lowercased()
                        return key != "x-firestorm-addonid" && key != "x-firestorm-version"
                    }
                var stamped = bom ? Data([0xef, 0xbb, 0xbf]) : Data()
                stamped.append(Data("## X-Firestorm-AddonID: \(id)\n## X-Firestorm-Version: \(versionIndex)\n".utf8))
                stamped.append(Data(lines.joined(separator: "\n").utf8))
                guard stamped.count <= FirestormInstalledAddons.maxTOCBytes else { throw corruptArchive() }
                try stamped.write(to: url, options: .atomic)
            }
            return
        }
        if knownIDs == [id] { return }
        guard knownIDs.isEmpty, let (url, original) = stampTarget else {
            throw LauncherFailure(L("The archive contains conflicting or unreadable add-on identification."))
        }
        // Retain a UTF-8 BOM, when present, at the beginning of the .toc.
        var updated = original
        let offset = original.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0
        updated.replaceSubrange(offset..<offset, with: prefix)
        try updated.write(to: url, options: .atomic)
    }

    private static func moduleNames(in entries: [LauncherUpdateInstaller.ArchiveEntry]) throws -> [String] {
        var names = Set<String>()
        var modulesWithTOC = Set<String>()
        for entry in entries {
            let components = entry.path.split(separator: "/").map(String.init)
            let folder = components[0]
            names.insert(folder)
            if !entry.isDirectory, components.count == 2, components[1].lowercased().hasSuffix(".toc") {
                let stem = String(components[1].dropLast(4))
                if stem == folder || stem.hasPrefix(folder + "_") || stem.hasPrefix(folder + "-") {
                    modulesWithTOC.insert(folder)
                }
            }
        }
        guard !names.isEmpty, names == modulesWithTOC, Set(names.map(pathKey)).count == names.count else {
            throw LauncherFailure(L("The archive does not contain valid World of Warcraft add-on folders."))
        }
        return names.sorted()
    }

    private static func checkCollisions(_ names: [String], in addons: URL) throws {
        let existing = Set(try FileManager.default.contentsOfDirectory(atPath: addons.path).map(pathKey))
        if let duplicate = names.first(where: { existing.contains(pathKey($0)) }) {
            throw LauncherFailure(LF("The add-on folder %@ already exists. Existing add-ons were kept.", duplicate))
        }
    }

    static func pathKey(_ name: String) -> String {
        name.decomposedStringWithCanonicalMapping.lowercased()
    }

    static func moveWithoutReplacing(_ source: URL, _ destination: URL) throws {
        guard Darwin.renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            if code == EEXIST {
                throw LauncherFailure(LF("The add-on folder %@ already exists. Existing add-ons were kept.",
                                         destination.lastPathComponent))
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
    }

    private static func extract(_ entries: [LauncherUpdateInstaller.ArchiveEntry], from archive: URL,
                                to stage: URL) throws {
        let reader = try FileHandle(forReadingFrom: archive)
        defer { try? reader.close() }
        let fm = FileManager.default
        for entry in entries {
            let target = stage.appendingPathComponent(entry.path, isDirectory: entry.isDirectory)
            if entry.isDirectory {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }
            try reader.seek(toOffset: entry.dataOffset)
            let encoded = try reader.read(upToCount: entry.compressedSize) ?? Data()
            guard encoded.count == entry.compressedSize else { throw corruptArchive() }
            let data: Data
            if entry.isDeflated {
                data = try inflate(encoded, size: entry.size)
            } else {
                data = encoded
            }
            guard data.count == entry.size, crc32(data) == entry.checksum else { throw corruptArchive() }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: target, options: .withoutOverwriting)
        }
    }

    private static func inflate(_ encoded: Data, size: Int) throws -> Data {
        // One extra byte distinguishes a complete stream from a truncated
        // decode that filled its entire output buffer.
        var output = Data(count: size + 1)
        let written = output.withUnsafeMutableBytes { destination in
            encoded.withUnsafeBytes { source in
                compression_decode_buffer(destination.bindMemory(to: UInt8.self).baseAddress!, size + 1,
                                          source.bindMemory(to: UInt8.self).baseAddress!, encoded.count,
                                          nil, COMPRESSION_ZLIB)
            }
        }
        guard written == size else { throw corruptArchive() }
        output.removeLast()
        return output
    }

    private static let crcTable: [UInt32] = (0..<256).map { element in
        var remainder = UInt32(element)
        for _ in 0..<8 {
            remainder = (remainder >> 1) ^ (remainder & 1 == 0 ? 0 : 0xedb8_8320)
        }
        return remainder
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var checksum = UInt32.max
        data.withUnsafeBytes { raw in
            for byte in raw.bindMemory(to: UInt8.self) {
                checksum = (checksum >> 8) ^ crcTable[Int((checksum ^ UInt32(byte)) & 0xff)]
            }
        }
        return ~checksum
    }

    private static func corruptArchive() -> LauncherFailure {
        LauncherFailure(L("The add-on archive could not be unpacked or failed its checksum."))
    }
}

private final class AddonDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let url: URL
    private let file: FileHandle
    private let completion: (Result<Void, Error>) -> Void
    private var received = 0
    private var problem: Error?
    private let maximumSize = LauncherUpdateInstaller.maximumAddonArchiveSize

    init(url: URL, destination: URL, completion: @escaping (Result<Void, Error>) -> Void) throws {
        self.url = url
        self.completion = completion
        guard FileManager.default.createFile(atPath: destination.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw LauncherFailure(L("Could not create the add-on download file."))
        }
        file = try FileHandle(forWritingTo: destination)
    }

    func start() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 180
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        session.dataTask(with: url).resume()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, http.url == url, http.statusCode == 200 else {
            problem = LauncherFailure(L("The add-on CDN returned an invalid response."))
            completionHandler(.cancel)
            return
        }
        guard response.expectedContentLength <= Int64(maximumSize) else {
            problem = LauncherFailure(L("The add-on archive is too large."))
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard problem == nil else { return }
        guard data.count <= maximumSize - received else {
            problem = LauncherFailure(L("The add-on archive is too large."))
            dataTask.cancel()
            return
        }
        do {
            try file.write(contentsOf: data)
            received += data.count
        } catch {
            problem = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let result = Result {
            try file.close()
            if let issue = problem ?? error { throw issue }
            guard received > 0 else { throw LauncherFailure(L("The add-on CDN returned an invalid response.")) }
        }
        session.finishTasksAndInvalidate()
        completion(result)
    }
}
