import Darwin
import Foundation

enum FirestormInstalledAddons {
    struct Installed: Equatable {
        let id: Int
        let folders: [URL]
        let version: String?
        let receipt: FirestormAddonReceipt?
        let versionIndex: Int?
        let metadataIsAmbiguous: Bool

        init(id: Int, folders: [URL], version: String?, receipt: FirestormAddonReceipt?, versionIndex: Int? = nil,
             metadataIsAmbiguous: Bool = false) {
            self.id = id
            self.folders = folders
            self.version = version
            self.receipt = receipt
            self.versionIndex = versionIndex
            self.metadataIsAmbiguous = metadataIsAmbiguous
        }
    }

    private struct Module {
        let url: URL
        let version: String?
        let receipt: FirestormAddonReceipt?
        let versionIndex: Int?
        let hasReceipt: Bool
        let hasLegacyMarker: Bool
    }

    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
    static let maxTOCBytes = 128 * 1024
    private static let projectTags: Set<String> = [
        "x-firestorm-addonid",
        "x-curse-project-id",
        "x-curseforge-project-id",
    ]

    static func ids(in game: GameInstallation) -> Set<Int> {
        Set(inventory(in: game).keys)
    }

    /// Index only direct, real AddOns subdirectories with an unambiguous project ID.
    /// Opening each path component relative to its parent keeps the scan inside the game.
    static func folders(in game: GameInstallation) -> [Int: [URL]] {
        inventory(in: game).mapValues(\.folders)
    }

    static func inventory(in game: GameInstallation) -> [Int: Installed] {
        guard game.root.isFileURL else { return [:] }
        let root = game.root.standardizedFileURL
        let rootDescriptor = Darwin.open(root.path, directoryFlags, 0)
        guard rootDescriptor >= 0 else { return [:] }
        defer { close(rootDescriptor) }
        let product = Darwin.openat(rootDescriptor, "_midnight_", directoryFlags, 0)
        guard product >= 0 else { return [:] }
        defer { close(product) }
        let interface = Darwin.openat(product, "Interface", directoryFlags, 0)
        guard interface >= 0 else { return [:] }
        defer { close(interface) }
        let addons = Darwin.openat(interface, "AddOns", directoryFlags, 0)
        guard addons >= 0 else { return [:] }
        defer { close(addons) }
        let addonsURL = root.appendingPathComponent("_midnight_/Interface/AddOns", isDirectory: true)

        var modules: [Int: [Module]] = [:]
        eachName(in: addons) { name in
            let folder = Darwin.openat(addons, name, directoryFlags, 0)
            guard folder >= 0 else { return }
            defer { close(folder) }
            var projectIDs = Set<Int>()
            var unreadableTOC = false
            var versions = Set<String>()
            var missingVersion = false
            var versionIndexes = Set<Int>()
            var missingIndex = false
            var hasLegacyMarker = false
            eachName(in: folder) { filename in
                guard isTOC(filename, for: name) else { return }
                guard let text = readTOC(filename, in: folder) else {
                    unreadableTOC = true
                    return
                }
                let tocIDs = parseProjectIDs(text)
                hasLegacyMarker = hasLegacyMarker || hasFirestormVersion(text)
                projectIDs.formUnion(tocIDs)
                if tocIDs.count == 1, let tocID = tocIDs.first,
                   let index = parseFirestormVersion(text, id: tocID) { versionIndexes.insert(index) }
                else { missingIndex = true }
                if let version = parseVersion(text) { versions.insert(version) }
                else { missingVersion = true }
            }
            if !unreadableTOC, projectIDs.count == 1, let id = projectIDs.first {
                let version = !missingVersion && versions.count == 1 ? versions.first : nil
                let versionIndex = !missingIndex && versionIndexes.count == 1 ? versionIndexes.first : nil
                let receipt: FirestormAddonReceipt?
                var receiptAttributes = stat()
                let hasReceipt = fstatat(folder, FirestormAddonReceipt.filename, &receiptAttributes, AT_SYMLINK_NOFOLLOW) == 0
                if let data = readRegularFile(FirestormAddonReceipt.filename, in: folder,
                                              maximumBytes: FirestormAddonReceipt.maximumBytes),
                   let decoded = try? JSONDecoder().decode(FirestormAddonReceipt.self, from: data),
                   decoded.isValid, decoded.id == id,
                   versionIndex == nil || decoded.versionIndex == versionIndex {
                    receipt = decoded
                } else { receipt = nil }
                modules[id, default: []].append(Module(url: addonsURL.appendingPathComponent(name, isDirectory: true),
                                                       version: version, receipt: receipt, versionIndex: versionIndex,
                                                       hasReceipt: hasReceipt, hasLegacyMarker: hasLegacyMarker))
            }
        }
        return Dictionary(uniqueKeysWithValues: modules.map { id, group in
            let sorted = group.sorted { $0.url.lastPathComponent < $1.url.lastPathComponent }
            let folders = sorted.map(\.url)
            let versions = Set(sorted.compactMap(\.version))
            let version = versions.count == 1 && sorted.allSatisfy({ $0.version != nil }) ? versions.first : nil
            let indexes = sorted.compactMap(\.versionIndex)
            let versionIndex = indexes.count == sorted.count && Set(indexes).count == 1 ? indexes.first : nil
            let receipt: FirestormAddonReceipt?
            if let first = sorted.first?.receipt,
               sorted.allSatisfy({ $0.receipt == first }),
               Set(first.modules) == Set(folders.map(\.lastPathComponent)) {
                receipt = first
            } else { receipt = nil }
            let ambiguous = (sorted.contains(where: \.hasReceipt) && receipt == nil) ||
                (sorted.contains(where: \.hasLegacyMarker) && versionIndex == nil)
            return (id, Installed(id: id, folders: folders, version: version, receipt: receipt,
                                  versionIndex: versionIndex, metadataIsAmbiguous: ambiguous))
        })
    }

    private static func eachName(in descriptor: Int32, _ visit: (String) -> Void) {
        let listing = Darwin.openat(descriptor, ".", directoryFlags, 0)
        guard listing >= 0 else { return }
        guard let directory = fdopendir(listing) else {
            close(listing)
            return
        }
        defer { closedir(directory) }
        while let entry = readdir(directory) {
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(bytes: $0.prefix(length), encoding: .utf8)
            }
            guard let name, !name.isEmpty, !name.hasPrefix(".") else { continue }
            visit(name)
        }
    }

    static func isTOC(_ filename: String, for folder: String) -> Bool {
        let name = filename.precomposedStringWithCanonicalMapping.lowercased()
        guard name.hasSuffix(".toc") else { return false }
        let stem = name.dropLast(4)
        let folderName = folder.precomposedStringWithCanonicalMapping.lowercased()
        return stem == folderName || stem.hasPrefix(folderName + "_") || stem.hasPrefix(folderName + "-")
    }

    private static func readTOC(_ name: String, in descriptor: Int32) -> String? {
        guard let data = readRegularFile(name, in: descriptor, maximumBytes: maxTOCBytes) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func readRegularFile(_ name: String, in descriptor: Int32, maximumBytes: Int) -> Data? {
        let file = Darwin.openat(descriptor, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0)
        guard file >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        var attributes = stat()
        guard fstat(file, &attributes) == 0, attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              attributes.st_size >= 0, attributes.st_size <= Int64(maximumBytes) else {
            return nil
        }
        do {
            let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
            return data.count <= maximumBytes ? data : nil
        } catch {
            return nil
        }
    }

    static func parseVersion(_ text: String) -> String? {
        let contents = text.first == "\u{FEFF}" ? text.dropFirst() : text[...]
        var versions = Set<String>()
        for line in contents.split(whereSeparator: \.isNewline) {
            let field = line.trimmingCharacters(in: .whitespaces)
            guard field.hasPrefix("##"), let separator = field.firstIndex(of: ":") else { continue }
            let label = field[field.index(field.startIndex, offsetBy: 2)..<separator]
                .trimmingCharacters(in: .whitespaces).lowercased()
            guard label == "version" else { continue }
            let value = field[field.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty, value.utf8.count <= 480,
                  !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
            versions.insert(value)
        }
        return versions.count == 1 ? versions.first : nil
    }

    /// Only an explicit Firestorm identity can authenticate the server's
    /// version-index namespace. A CurseForge ID plus a stray marker is not enough.
    static func parseFirestormVersion(_ text: String, id: Int) -> Int? {
        let contents = text.first == "\u{FEFF}" ? text.dropFirst() : text[...]
        var identities = Set<Int>()
        var indexes = Set<Int>()
        for line in contents.split(whereSeparator: \.isNewline) {
            let field = line.trimmingCharacters(in: .whitespaces)
            guard field.hasPrefix("##"), let separator = field.firstIndex(of: ":") else { continue }
            let label = field[field.index(field.startIndex, offsetBy: 2)..<separator]
                .trimmingCharacters(in: .whitespaces).lowercased()
            guard label == "x-firestorm-addonid" || label == "x-firestorm-version" else { continue }
            let value = field[field.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
                  let number = UInt32(value), number > 0 else { return nil }
            if label == "x-firestorm-addonid" { identities.insert(Int(number)) }
            else { indexes.insert(Int(number)) }
        }
        return identities == [id] && indexes.count == 1 ? indexes.first : nil
    }

    private static func hasFirestormVersion(_ text: String) -> Bool {
        let contents = text.first == "\u{FEFF}" ? text.dropFirst() : text[...]
        return contents.split(whereSeparator: \.isNewline).contains { line in
            let field = line.trimmingCharacters(in: .whitespaces)
            guard field.hasPrefix("##"), let separator = field.firstIndex(of: ":") else { return false }
            return field[field.index(field.startIndex, offsetBy: 2)..<separator]
                .trimmingCharacters(in: .whitespaces).lowercased() == "x-firestorm-version"
        }
    }

    static func parseProjectIDs(_ text: String) -> Set<Int> {
        let contents = text.first == "\u{FEFF}" ? text.dropFirst() : text[...]
        return Set(contents.split(whereSeparator: \.isNewline).compactMap { line in
            let field = line.trimmingCharacters(in: .whitespaces)
            guard field.hasPrefix("##"),
                  let separator = field.firstIndex(of: ":") else { return nil }
            let label = field[field.index(field.startIndex, offsetBy: 2)..<separator]
                .trimmingCharacters(in: .whitespaces).lowercased()
            let value = field[field.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            guard projectTags.contains(label), !value.isEmpty,
                  value.utf8.allSatisfy({ (48...57).contains($0) }),
                  let id = UInt32(value), id > 0 else { return nil }
            return Int(id)
        })
    }
}
