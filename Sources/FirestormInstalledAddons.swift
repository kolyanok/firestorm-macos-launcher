import Darwin
import Foundation

enum FirestormInstalledAddons {
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
    static let maxTOCBytes = 128 * 1024
    private static let projectTags: Set<String> = [
        "x-firestorm-addonid",
        "x-curse-project-id",
        "x-curseforge-project-id",
    ]

    static func ids(in game: GameInstallation) -> Set<Int> {
        Set(folders(in: game).keys)
    }

    /// Index only direct, real AddOns subdirectories with an unambiguous project ID.
    /// Opening each path component relative to its parent keeps the scan inside the game.
    static func folders(in game: GameInstallation) -> [Int: [URL]] {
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

        var result: [Int: [URL]] = [:]
        eachName(in: addons) { name in
            let folder = Darwin.openat(addons, name, directoryFlags, 0)
            guard folder >= 0 else { return }
            defer { close(folder) }
            var projectIDs = Set<Int>()
            var unreadableTOC = false
            eachName(in: folder) { filename in
                guard isTOC(filename, for: name) else { return }
                guard let text = readTOC(filename, in: folder) else {
                    unreadableTOC = true
                    return
                }
                projectIDs.formUnion(parseProjectIDs(text))
            }
            if !unreadableTOC, projectIDs.count == 1, let id = projectIDs.first {
                result[id, default: []].append(addonsURL.appendingPathComponent(name, isDirectory: true))
            }
        }
        return result.mapValues { $0.sorted { $0.lastPathComponent < $1.lastPathComponent } }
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
        let file = Darwin.openat(descriptor, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0)
        guard file >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        var attributes = stat()
        guard fstat(file, &attributes) == 0, attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              attributes.st_size >= 0, attributes.st_size <= Int64(maxTOCBytes) else {
            return nil
        }
        do {
            let data = try handle.read(upToCount: maxTOCBytes + 1) ?? Data()
            return data.count <= maxTOCBytes ? String(decoding: data, as: UTF8.self) : nil
        } catch {
            return nil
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
