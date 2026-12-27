import Foundation

/// These settings have separate scopes. Selecting a public archive mirror
/// must never change where the game connects or redirect arbitrary requests.
struct FirestormRouting {
    enum ArchiveSource: String, CaseIterable {
        case primary, automatic, russian

        var title: String {
            switch self {
            case .primary: return L("Primary (HTTPS)")
            case .automatic: return L("Automatic (Mac region)")
            case .russian: return L("Russian mirror (HTTP)")
            }
        }

        func usesMirror(region: String?) -> Bool {
            switch self {
            case .primary: return false
            case .automatic: return region?.uppercased() == "RU"
            case .russian: return true
            }
        }
    }

    /// An explicit, experimental choice of regional login name. Firestorm
    /// can resolve both names to the same address. This does not select a
    /// world server, change the locale, or configure a system-wide proxy.
    enum Portal: String, CaseIterable {
        case eu, ru
        var host: String { rawValue + ".mnight.fstorm.eu" }
        var title: String { self == .eu ? L("EU (default)") : L("RU (experimental)") }
    }

    static let shared = FirestormRouting()
    static var preferRussianMirror: Bool {
        shared.source.usesMirror(region: Locale.autoupdatingCurrent.region?.identifier)
    }

    private let defaults: UserDefaults
    private static let sourceKey = "FullGameArchiveSource"
    private static let portalKey = "MidnightLoginRegion"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var source: ArchiveSource {
        get { defaults.string(forKey: Self.sourceKey).flatMap(ArchiveSource.init(rawValue:)) ?? .primary }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.sourceKey) }
    }

    var portal: Portal {
        get { defaults.string(forKey: Self.portalKey).flatMap(Portal.init(rawValue:)) ?? .eu }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.portalKey) }
    }
}
