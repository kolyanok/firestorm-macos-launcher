import Foundation

/// Package provenance is stored in every module, so a partial or manually
/// combined installation cannot be mistaken for a complete managed package.
struct FirestormAddonReceipt: Codable, Equatable {
    static let filename = ".firestorm-addon.json"
    static let maximumBytes = 128 * 1024

    let id: Int
    let filename: String
    let version: String
    let versionIndex: Int
    let gameVersion: String
    let modules: [String]

    init(package: FirestormAddonPackage, modules: [String]) {
        id = package.id
        filename = package.filename
        version = package.version
        versionIndex = package.versionIndex
        gameVersion = FirestormAddonService.gameVersion
        self.modules = modules.sorted()
    }

    var isValid: Bool {
        guard (1...Int(UInt32.max)).contains(id),
              (1...Int(UInt32.max)).contains(versionIndex),
              gameVersion == FirestormAddonService.gameVersion,
              FirestormAddonService.packageURL(filename: filename) != nil,
              !version.isEmpty, version.utf8.count <= 480,
              version == version.trimmingCharacters(in: .whitespacesAndNewlines),
              !version.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !modules.isEmpty, modules.count <= 512,
              modules.allSatisfy(Self.validModule),
              Set(modules.map(Self.moduleKey)).count == modules.count else { return false }
        return true
    }

    func encoded() throws -> Data {
        guard isValid else { throw FirestormAddonService.Failure.invalidResponse }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        guard data.count <= Self.maximumBytes else { throw FirestormAddonService.Failure.oversizedResponse }
        return data
    }

    private static func validModule(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && !name.hasPrefix(".") &&
        !name.contains("/") && !name.contains("\\") && !name.contains(":") &&
        !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }

    private static func moduleKey(_ name: String) -> String {
        name.decomposedStringWithCanonicalMapping.lowercased()
    }
}

enum FirestormAddonUpdates {
    enum Status: Equatable {
        case current
        case updateAvailable
        case newerInstalled
        /// The catalog package can be installed explicitly, but its ordering
        /// is not known well enough for automatic or batch replacement.
        case unknown
    }

    static func status(installed: FirestormInstalledAddons.Installed,
                       package: FirestormAddonPackage) -> Status {
        guard !installed.metadataIsAmbiguous, installed.id == package.id,
              (1...Int(UInt32.max)).contains(package.id),
              (1...Int(UInt32.max)).contains(package.versionIndex),
              FirestormAddonService.packageURL(filename: package.filename) == package.url else { return .unknown }

        // A local manual upgrade must not be downgraded just because an older
        // launcher receipt remains beside its files.
        if let local = installed.version, let comparison = compareVersions(local, package.version), comparison > 0 {
            return .newerInstalled
        }

        if let receipt = installed.receipt, receipt.isValid, receipt.id == package.id {
            // The original launcher's GetLauncherAddonVersions RPC exposes this
            // per-project token independently of the archive name.
            if receipt.versionIndex > package.versionIndex { return .newerInstalled }
            if receipt.versionIndex < package.versionIndex { return .updateAvailable }
            return receipt.filename == package.filename && receipt.version == package.version ? .current : .unknown
        }

        if let index = installed.versionIndex, (1...Int(UInt32.max)).contains(index) {
            if index == package.versionIndex { return .current }
            return index < package.versionIndex ? .updateAvailable : .newerInstalled
        }

        guard let local = installed.version else { return .unknown }
        if local == package.version, meaningfulVersion(local) { return .current }
        guard let comparison = compareVersions(local, package.version) else { return .unknown }
        if comparison == 0 { return .current }
        return comparison < 0 ? .updateAvailable : .newerInstalled
    }

    /// Compare only unambiguous numeric release versions, not dates, hashes,
    /// placeholders, prerelease channels or arbitrary lexical identifiers.
    private static func compareVersions(_ lhs: String, _ rhs: String) -> Int? {
        guard let a = numericVersion(lhs), let b = numericVersion(rhs) else { return nil }
        for index in 0..<max(a.count, b.count) {
            let left = index < a.count ? a[index] : 0
            let right = index < b.count ? b[index] : 0
            if left != right { return left < right ? -1 : 1 }
        }
        return 0
    }

    private static func numericVersion(_ text: String) -> [UInt32]? {
        let value = text.hasPrefix("v") || text.hasPrefix("V") ? String(text.dropFirst()) : text
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...4).contains(parts.count) else { return nil }
        var result: [UInt32] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 6,
                  part.utf8.allSatisfy({ (48...57).contains($0) }),
                  part.count == 1 || part.first != "0", let number = UInt32(part) else { return nil }
            result.append(number)
        }
        // Calendar-style identifiers and build timestamps are intentionally
        // unknown. Equality still works without pretending to know ordering.
        guard result[0] < 1900 else { return nil }
        return result
    }

    private static func meaningfulVersion(_ text: String) -> Bool {
        !text.contains("@") && !text.contains("${") &&
        text.utf8.contains(where: { (48...57).contains($0) })
    }
}
