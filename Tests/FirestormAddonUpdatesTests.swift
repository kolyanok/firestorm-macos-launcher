import Foundation

enum FirestormAddonUpdatesTests {
    static func run() throws -> Int {
        var checks = 0
        func expect(_ value: @autoclosure () -> Bool, _ message: String) throws {
            guard value() else { throw LauncherFailure(message) }
            checks += 1
        }
        func package(version: String = "1.2.3", index: Int = 4,
                     filename: String = "Example_100_v4.zip", id: Int = 42) -> FirestormAddonPackage {
            FirestormAddonPackage(id: id, filename: filename, version: version, versionIndex: index,
                                 url: FirestormAddonService.packageURL(filename: filename)!)
        }
        func installed(version: String?, receipt: FirestormAddonReceipt? = nil,
                       index: Int? = nil) -> FirestormInstalledAddons.Installed {
            .init(id: 42, folders: [], version: version, receipt: receipt, versionIndex: index)
        }
        func status(_ local: String?, _ remote: String) -> FirestormAddonUpdates.Status {
            FirestormAddonUpdates.status(installed: installed(version: local), package: package(version: remote))
        }

        let currentPackage = package()
        let receipt = FirestormAddonReceipt(package: currentPackage, modules: ["Beta", "Alpha"])
        try expect(receipt.isValid && receipt.modules == ["Alpha", "Beta"], "Receipts sort and validate their module list")
        let encoded = try receipt.encoded()
        let decoded = try JSONDecoder().decode(FirestormAddonReceipt.self, from: encoded)
        try expect(decoded == receipt, "Receipt JSON round trips with the exact package identity")
        try expect(!FirestormAddonReceipt(package: currentPackage, modules: []).isValid, "Empty module receipts are invalid")
        for bad in ["../outside", ".hidden", "A/B", "A\\B", "A:B", "A\u{0}B", String(repeating: "a", count: 256)] {
            try expect(!FirestormAddonReceipt(package: currentPackage, modules: [bad]).isValid,
                       "Receipt module names cannot escape or exceed filesystem limits")
        }
        try expect(!FirestormAddonReceipt(package: currentPackage, modules: ["Alpha", "ALPHA"]).isValid,
                   "Case-equivalent module names are ambiguous")
        try expect(!FirestormAddonReceipt(package: currentPackage, modules: ["café", "cafe\u{301}"]).isValid,
                   "Canonically equivalent module names are ambiguous")
        var invalidFields = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        invalidFields["gameVersion"] = "11.2.7"
        let wrongGame = try JSONDecoder().decode(FirestormAddonReceipt.self,
                                                from: JSONSerialization.data(withJSONObject: invalidFields))
        try expect(!wrongGame.isValid, "Receipt provenance is pinned to the supported game version")

        try expect(status("1.2.2", "1.2.3") == .updateAvailable, "Numeric release versions identify upgrades")
        try expect(status("1.10.0", "1.9.9") == .newerInstalled, "Numeric comparison does not sort lexically")
        try expect(status("v1.2.3", "1.2.3.0") == .current, "Equivalent numeric releases ignore a v prefix and trailing zero")
        try expect(status(nil, "1.2.3") == .unknown, "Missing local version needs explicit adoption")
        try expect(status("@project-version@", "@project-version@") == .unknown,
                   "Equal unexpanded placeholders do not establish a version")
        try expect(status("development", "development") == .unknown,
                   "An equal non-version label does not establish a version")
        try expect(status("Details.20260731.15263.172", "Details.20260731.15263.172") == .current,
                   "Exact opaque versions can be recognized without guessing their ordering")
        for pair in [("Details.20260730.1", "Details.20260731.2"), ("2026.11.1", "2026.12.1"),
                     ("20261101", "20261201"), ("1.2.3-beta", "1.2.3"), ("@project-version@", "1.2.3"),
                     ("01.2.3", "1.2.4"), ("1..3", "1.2.4"), ("1.2.9999999", "1.3.0"),
                     (" 1.2.3", "1.2.4"), ("1.2.3+build7", "1.2.4")] {
            try expect(status(pair.0, pair.1) == .unknown, "Unordered or malformed versions are not automatic updates")
        }
        try expect(FirestormAddonUpdates.status(installed: installed(version: nil, receipt: receipt),
                                                package: currentPackage) == .current,
                   "Matching managed receipt recognizes an installed package even with opaque TOC versions")
        try expect(FirestormAddonUpdates.status(installed: installed(version: nil, receipt: receipt),
                                                package: package(index: 5, filename: "Example_200_v5.zip")) == .updateAvailable,
                   "Firestorm's per-project index identifies a newer catalog package")
        try expect(FirestormAddonUpdates.status(installed: installed(version: nil, receipt: receipt),
                                                package: package(index: 3)) == .newerInstalled,
                   "Older server indexes never downgrade a managed package")
        try expect(FirestormAddonUpdates.status(installed: installed(version: nil, receipt: receipt),
                                                package: package(filename: "Example_200_v4.zip")) == .unknown,
                   "An equal index with a changed archive is a conflict, not a proven update")
        try expect(FirestormAddonUpdates.status(installed: installed(version: nil, receipt: receipt),
                                                package: package(version: "1.2.4")) == .unknown,
                   "An equal index with a changed version needs explicit replacement")
        try expect(FirestormAddonUpdates.status(installed: installed(version: "2.0.0", receipt: receipt),
                                                package: package(version: "1.5.0", index: 5)) == .newerInstalled,
                   "A local manual upgrade overrides a stale receipt when preventing downgrade")
        try expect(FirestormAddonUpdates.status(installed: installed(version: nil, index: 3),
                                                package: currentPackage) == .updateAvailable,
                   "Original Windows launcher version markers support update checks")
        try expect(FirestormAddonUpdates.status(installed: installed(version: nil, index: 4),
                                                package: currentPackage) == .current,
                   "A matching original-launcher index identifies the catalog version")
        try expect(FirestormAddonUpdates.status(installed: installed(version: nil, index: 5),
                                                package: currentPackage) == .newerInstalled,
                   "A newer original-launcher index prevents downgrade")
        try expect(FirestormAddonUpdates.status(installed: installed(version: "1.0.0"),
                                                package: package(id: 43)) == .unknown,
                   "Package and installed project identities must match")

        try expect(FirestormInstalledAddons.parseVersion("\u{FEFF}## Version: v1.2.3\r\n") == "v1.2.3",
                   "TOC versions accept BOM and CRLF")
        try expect(FirestormInstalledAddons.parseVersion("## Version: 1.0\n## Version: 2.0\n") == nil,
                   "Conflicting TOC versions are unknown")
        try expect(FirestormInstalledAddons.parseFirestormVersion("## X-Curse-Project-ID: 42\n## X-Firestorm-Version: 4\n", id: 42) == nil,
                   "A CurseForge ID alone does not authenticate a Firestorm version token")
        try expect(FirestormInstalledAddons.parseFirestormVersion("## X-Firestorm-AddonID: 42\n## X-Firestorm-Version: 4\n", id: 42) == 4,
                   "Explicit Firestorm identity binds the legacy version token")
        try expect(FirestormInstalledAddons.parseFirestormVersion("## X-Firestorm-AddonID: 43\n## X-Firestorm-Version: 4\n", id: 42) == nil,
                   "Legacy version token must match the scanned project identity")
        for bad in ["0", "-1", "true", "4294967296", "4\n## X-Firestorm-Version: 5"] {
            try expect(FirestormInstalledAddons.parseFirestormVersion("## X-Firestorm-AddonID: 42\n## X-Firestorm-Version: \(bad)\n", id: 42) == nil,
                       "Malformed or conflicting legacy version tokens are unknown")
        }

        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("firestorm-addon-versions-" + UUID().uuidString,
                                                                isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: work) }
        let product = work.appendingPathComponent("_midnight_", isDirectory: true)
        let game = GameInstallation(root: work, product: product, app: product.appendingPathComponent("World of Warcraft.app"),
                                    version: GameInstallation.supportedVersion)
        let addons = product.appendingPathComponent("Interface/AddOns", isDirectory: true)
        func toc(_ module: String, version: String = "1.2.3", index: Int? = nil) throws {
            let folder = addons.appendingPathComponent(module, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let marker = index.map { "## X-Firestorm-Version: \($0)\n" } ?? ""
            try Data("## X-Firestorm-AddonID: 42\n## Version: \(version)\n\(marker)".utf8)
                .write(to: folder.appendingPathComponent(module + ".toc"))
        }
        func writeReceipt(_ module: String, data: Data = encoded) throws {
            try data.write(to: addons.appendingPathComponent(module).appendingPathComponent(FirestormAddonReceipt.filename))
        }
        func scan() -> FirestormInstalledAddons.Installed? { FirestormInstalledAddons.inventory(in: game)[42] }

        try toc("Alpha"); try toc("Beta")
        try expect(scan()?.folders.map(\.lastPathComponent) == ["Alpha", "Beta"] && scan()?.version == "1.2.3",
                   "Inventory groups modules and a unanimous upstream version")
        try expect(scan()?.receipt == nil && scan()?.versionIndex == nil, "Older installs remain recognizable without provenance")
        try writeReceipt("Alpha"); try writeReceipt("Beta")
        try expect(scan()?.receipt == receipt, "Unanimous receipts across the full module list are accepted")
        try fm.removeItem(at: addons.appendingPathComponent("Beta").appendingPathComponent(FirestormAddonReceipt.filename))
        try expect(scan()?.receipt == nil && scan()?.folders.count == 2, "Missing provenance never hides an installed module")
        try expect(scan()?.metadataIsAmbiguous == true && FirestormAddonUpdates.status(installed: scan()!,
                   package: package(version: "1.3.0", index: 5)) == .unknown,
                   "Partial managed provenance never falls back to a semantic automatic update")
        try writeReceipt("Beta", data: Data("not JSON".utf8))
        try expect(scan()?.receipt == nil, "Malformed module receipts are ignored")
        try writeReceipt("Beta", data: Data(repeating: 32, count: FirestormAddonReceipt.maximumBytes + 1))
        try expect(scan()?.receipt == nil, "Oversized receipts are bounded before decoding")
        let receiptPath = addons.appendingPathComponent("Beta").appendingPathComponent(FirestormAddonReceipt.filename)
        try fm.removeItem(at: receiptPath)
        let externalReceipt = work.appendingPathComponent("external.json")
        try encoded.write(to: externalReceipt)
        try fm.createSymbolicLink(at: receiptPath, withDestinationURL: externalReceipt)
        try expect(scan()?.receipt == nil, "Receipt symlinks cannot import provenance from outside the module")
        try fm.removeItem(at: receiptPath)
        try fm.createDirectory(at: receiptPath, withIntermediateDirectories: false)
        try expect(scan()?.receipt == nil, "Only regular receipt files are read")
        try fm.removeItem(at: receiptPath)
        let mixedReceipt = try FirestormAddonReceipt(package: package(index: 5), modules: ["Alpha", "Beta"]).encoded()
        try writeReceipt("Beta", data: mixedReceipt)
        try expect(scan()?.receipt == nil, "Mixed managed package generations are not treated as one version")
        let incomplete = try FirestormAddonReceipt(package: currentPackage, modules: ["Alpha", "Beta", "Gamma"]).encoded()
        try writeReceipt("Alpha", data: incomplete); try writeReceipt("Beta", data: incomplete)
        try expect(scan()?.receipt == nil, "A receipt claiming a missing module is not complete")
        try writeReceipt("Alpha"); try writeReceipt("Beta")
        try toc("Beta", version: "1.2.4")
        try expect(scan()?.version == nil, "Different module upstream versions are reported as unknown")
        try toc("Alpha", index: 4); try toc("Beta", index: 4)
        try expect(scan()?.versionIndex == 4 && scan()?.receipt == receipt,
                   "Matching official version markers coexist with the exact receipt")
        try toc("Beta", index: 5)
        try expect(scan()?.versionIndex == nil && scan()?.receipt == nil,
                   "A mixed official index rejects stale managed provenance")
        try expect(scan()?.metadataIsAmbiguous == true && FirestormAddonUpdates.status(installed: scan()!,
                   package: package(version: "1.3.0", index: 6)) == .unknown,
                   "Mixed official package generations need explicit repair, not batch replacement")
        try toc("Alpha", index: 5)
        try expect(scan()?.versionIndex == 5 && scan()?.receipt == nil,
                   "A unanimous official index survives receipt conflict for safe no-downgrade handling")
        return checks
    }
}
