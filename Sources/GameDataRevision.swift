import Foundation

// These revisions share the same game version. Match the active build/CDN
// pair before changing either field or choosing a full download plan.
enum GameDataRevision: CaseIterable {
    case previous, current

    var build: String { self == .current ? CleanInstaller.build : CleanInstaller.previousBuild }
    var cdn: String { self == .current ? CleanInstaller.cdn : CleanInstaller.previousCDN }

    static func detect(in metadata: String) -> Self? { GameBuildMetadata(metadata)?.revision }
}

struct GameBuildMetadata {
    private let original: String
    private let row: Substring
    private let fields: [String]
    private let buildIndex, cdnIndex, hostsIndex, serversIndex: Int
    let revision: GameDataRevision

    init?(_ metadata: String) {
        let lines = metadata.split(whereSeparator: \.isNewline)
        guard let header = lines.first else { return nil }
        let columns = header.components(separatedBy: "|").map { $0.prefix { $0 != "!" } }
        guard Set(columns).count == columns.count,
              let active = columns.firstIndex(of: "Active"), let product = columns.firstIndex(of: "Product"),
              let branch = columns.firstIndex(of: "Branch"), let version = columns.firstIndex(of: "Version"),
              let buildKey = columns.firstIndex(of: "Build Key"), let cdnKey = columns.firstIndex(of: "CDN Key"),
              let path = columns.firstIndex(of: "CDN Path"), let hosts = columns.firstIndex(of: "CDN Hosts"),
              let servers = columns.firstIndex(of: "CDN Servers") else { return nil }

        var target: (row: Substring, fields: [String])?
        for line in lines.dropFirst() {
            let fields = line.components(separatedBy: "|")
            guard fields.count == columns.count else { return nil }
            guard fields[active] == "1", fields[product] == "wow" else { continue }
            guard target == nil else { return nil }
            target = (line, fields)
        }
        guard let target, target.fields[branch] == "eu", target.fields[version] == GameInstallation.supportedVersion,
              target.fields[path] == "tpr/wow", let revision = GameDataRevision.allCases.first(where: {
                  target.fields[buildKey] == $0.build && target.fields[cdnKey] == $0.cdn
              }) else { return nil }
        self.revision = revision
        original = metadata
        row = target.row
        fields = target.fields
        buildIndex = buildKey
        cdnIndex = cdnKey
        hostsIndex = hosts
        serversIndex = servers
    }

    func updating(to revision: GameDataRevision, source: FirestormRouting.StreamingSource) -> String {
        var values = fields
        values[buildIndex] = revision.build
        values[cdnIndex] = revision.cdn
        if FirestormRouting.StreamingSource.allCases.contains(where: {
            values[hostsIndex] == $0.host && values[serversIndex] == $0.server
        }) {
            values[hostsIndex] = source.host
            values[serversIndex] = source.server
        }
        var updated = original
        updated.replaceSubrange(row.startIndex..<row.endIndex, with: values.joined(separator: "|"))
        return updated
    }
}
