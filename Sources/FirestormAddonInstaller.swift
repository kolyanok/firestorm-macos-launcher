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
                                    try Self.installArchive(at: archive, in: game, addonID: package.id)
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
    static func installArchive(at archive: URL, in game: GameInstallation, addonID: Int? = nil) throws -> [String] {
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
        if let addonID {
            for name in names {
                try recordAddonID(addonID, in: stage.appendingPathComponent(name, isDirectory: true))
            }
        }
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

    private static func recordAddonID(_ id: Int, in folder: URL) throws {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
        let tocs = files.filter { FirestormInstalledAddons.isTOC($0.lastPathComponent, for: folder.lastPathComponent) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var knownIDs = Set<Int>()
        var stampTarget: (URL, Data)?
        let prefix = Data("## X-Firestorm-AddonID: \(id)\n".utf8)
        for toc in tocs {
            guard let size = try toc.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size <= FirestormInstalledAddons.maxTOCBytes else { continue }
            let data = try Data(contentsOf: toc)
            knownIDs.formUnion(FirestormInstalledAddons.parseProjectIDs(String(decoding: data, as: UTF8.self)))
            if stampTarget == nil && data.count <= FirestormInstalledAddons.maxTOCBytes - prefix.count {
                stampTarget = (toc, data)
            }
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

    private static func pathKey(_ name: String) -> String {
        name.decomposedStringWithCanonicalMapping.lowercased()
    }

    private static func moveWithoutReplacing(_ source: URL, _ destination: URL) throws {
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
