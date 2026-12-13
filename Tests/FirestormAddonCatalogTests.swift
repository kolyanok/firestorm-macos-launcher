import Foundation

enum FirestormAddonCatalogTests {
    static func run() throws -> Int {
        var assertions = 0
        func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
            guard try condition() else { throw LauncherFailure(message) }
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

        let versions = Data("""
            {"result":{"ErrorID":0,"Versions":[
                {"ID":61284,"AddonVersionIndex":2},
                {"ID":"3358","AddonVersionIndex":"1"}
            ]}}
            """.utf8)
        try expect(try FirestormAddonService.decodeVersions(versions, ids: [61284, 3358]) == [61284: 2, 3358: 1],
                   "Batch update tokens decode from both numeric and decimal-string fields")
        let partialVersions = Data("{\"result\":{\"ErrorID\":0,\"Versions\":[{\"ID\":3358,\"AddonVersionIndex\":1}]}}".utf8)
        try expect(try FirestormAddonService.decodeVersions(partialVersions, ids: [61284, 3358]) == [3358: 1],
                   "Missing installed projects remain absent rather than being reported current")
        let emptyVersions = Data("{\"result\":{\"ErrorID\":0,\"Versions\":[]}}".utf8)
        try expect(try FirestormAddonService.decodeVersions(emptyVersions, ids: [61284]).isEmpty,
                   "An empty successful update response is a valid unsupported-project result")
        for badIndex in ["true", "false", "0", "-1", "1.5", "4294967296", "\"v2\"", "null"] {
            let bad = Data("{\"result\":{\"ErrorID\":0,\"Versions\":[{\"ID\":61284,\"AddonVersionIndex\":\(badIndex)}]}}".utf8)
            try expect((try? FirestormAddonService.decodeVersions(bad, ids: [61284])) == nil,
                       "Reject an invalid batch revision token: \(badIndex)")
        }
        let foreignVersion = Data("{\"result\":{\"ErrorID\":0,\"Versions\":[{\"ID\":12345,\"AddonVersionIndex\":1}]}}".utf8)
        try expect((try? FirestormAddonService.decodeVersions(foreignVersion, ids: [61284])) == nil,
                   "Version results cannot substitute another project ID")
        let duplicateVersion = Data("{\"result\":{\"ErrorID\":0,\"Versions\":[{\"ID\":61284,\"AddonVersionIndex\":1},{\"ID\":61284,\"AddonVersionIndex\":2}]}}".utf8)
        try expect((try? FirestormAddonService.decodeVersions(duplicateVersion, ids: [61284, 3358])) == nil,
                   "Ambiguous duplicate version rows are rejected")
        let apiFailure = Data("{\"result\":{\"ErrorID\":4,\"Versions\":[]}}".utf8)
        try expect((try? FirestormAddonService.decodeVersions(apiFailure, ids: [61284])) == nil,
                   "An API failure cannot look like an empty successful update check")
        try expect((try? FirestormAddonService.decodeVersions(list, ids: [61284])) == nil,
                   "A catalog payload cannot be mistaken for update tokens")

        let request = try FirestormAddonService.makeVersionsRequest(ids: [61284, 3358, 3358])
        let requestBody = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
        let parameters = requestBody["params"] as! [Any]
        try expect(requestBody["method"] as? String == "GetLauncherAddonVersions" && request.httpMethod == "POST",
                   "Use the official anonymous batch-version RPC")
        try expect(parameters.count == 3 && parameters[1] as? String == "12.0.7" && parameters[2] as? [Int] == [3358, 61284],
                   "Batch requests preserve game-version argument order and deduplicate project IDs")
        try expect(request.value(forHTTPHeaderField: "Authorization") == nil && request.value(forHTTPHeaderField: "Cookie") == nil,
                   "Installed-version queries contain no player authorization or cookies")
        for ids in [[], [0], [-1], [Int(UInt32.max) + 1], Array(1...101)] {
            try expect((try? FirestormAddonService.makeVersionsRequest(ids: ids)) == nil,
                       "Reject invalid or oversized batch-version queries")
            try expect((try? FirestormAddonService.makeListByIDsRequest(ids: ids)) == nil,
                       "Reject invalid or oversized installed-catalog queries")
        }

        let batchItems = try FirestormAddonService.decodeListByIDs(list, ids: [61284, 3358])
        try expect(batchItems.count == 1 && batchItems.first?.id == 61284,
                   "Resolve only returned installed-project metadata without assuming every project is supported")
        try expect((try? FirestormAddonService.decodeListByIDs(list, ids: [3358])) == nil,
                   "An installed-project catalog response cannot include unrequested projects")
        let rows = (1...25).map { ["ID": $0, "Title": "Add-on \($0)"] as [String: Any] }
        let largeBatch = try JSONSerialization.data(withJSONObject: ["result": ["ErrorID": 0, "AddonsList": rows]])
        try expect(try FirestormAddonService.decodeListByIDs(largeBatch, ids: Array(1...25)).count == 25,
                   "The installed-project batch is not limited to one 24-item catalog page")
        try expect((try? FirestormAddonService.decodeList(largeBatch)) == nil,
                   "Ordinary catalog pages retain their existing size limit")
        let batchRequest = try FirestormAddonService.makeListByIDsRequest(ids: [61284, 3358])
        let batchBody = try JSONSerialization.jsonObject(with: batchRequest.httpBody!) as! [String: Any]
        try expect(batchBody["method"] as? String == "GetLauncherAddonsByIds",
                   "Installed-project names use the official by-ID catalog RPC")
        return assertions
    }
}
