import Foundation

enum FirestormAddonCatalogTests {
    static func run() throws -> Int {
        var assertions = 0
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            guard condition() else { throw LauncherFailure(message) }
            assertions += 1
        }

        let list = Data("""
            {"result":{"ErrorID":0,"AddonsList":[
                {"ID":61284,"Title":"Details! Damage Meter","Description":"Damage meter",
                 "Author":"Terciob","MainTag":1,"DownloadCount":68534}
            ]}}
            """.utf8)
        let addons = try FirestormAddonService.decodeList(list)
        try expect(addons.first?.id == 61284 && addons.first?.downloads == 68534,
                   "Add-on list decodes numeric fields from Firestorm")

        let metadata = Data("""
            {"result":{"ErrorID":0,"AddonInfos":{
                "ID":"61284","Title":"Details! Damage Meter","Details":{
                    "ID":"61284","GameVersion":"12.0.7","Filename":"Details_8547627_v1.zip",
                    "AddonVersion":"Details.20260731.15263.172","AddonVersionIndex":"1"
                }
            }}}
            """.utf8)
        let package = try FirestormAddonService.decodePackage(metadata, id: 61284)
        try expect(package.url.absoluteString ==
                   "https://addons.launcher-cdn.firestorm-servers.com/12.0.7/Details_8547627_v1.zip",
                   "Package URL stays on the known Firestorm CDN")
        try expect(package.versionIndex == 1, "Package version index decodes from string metadata")
        try expect((try? FirestormAddonService.decodePackage(metadata, id: 3358)) == nil,
                   "Package response must match the requested add-on")

        let untrusted = Data(String(decoding: metadata, as: UTF8.self)
            .replacingOccurrences(of: "Details_8547627_v1.zip", with: "../other.zip").utf8)
        try expect((try? FirestormAddonService.decodePackage(untrusted, id: 61284)) == nil,
                   "Package filenames cannot escape the CDN version directory")
        return assertions
    }
}
