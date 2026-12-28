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

    /// The launcher downloads the starter files from the same CDN that
    /// WoW reads from .fsbuild. This selection never changes the login portal.
    enum StreamingSource: String, CaseIterable {
        case primary, russian

        var title: String { self == .primary ? L("Primary (HTTP)") : L("Russian mirror (HTTP)") }
        var host: String { self == .primary ? "57.129.6.7:105" : "212.41.10.248:93" }
        var server: String { "http://" + host }
    }

    /// Keep the hostname logged by the Windows game distinct from the
    /// observed RU login peer. Never migrate a saved preference to a new
    /// login destination. WoW handles sign-in and subsequent realm selection.
    enum Portal: String, CaseIterable {
        case eu, ru, windows
        case ruProxy = "ru_proxy"

        var host: String {
            switch self {
            case .eu, .ru: return rawValue + ".mnight.fstorm.eu"
            case .windows: return "eu.sl.logon.firestorm-servers.com"
            case .ruProxy: return "212.41.10.248"
            }
        }

        var title: String {
            switch self {
            case .eu: return L("EU (default)")
            case .ru: return L("RU hostname (experimental)")
            case .windows: return L("Windows hostname (experimental)")
            case .ruProxy: return LF("RU proxy (test) · %@", host)
            }
        }
    }

    static let shared = FirestormRouting()
    static var preferRussianMirror: Bool {
        shared.source.usesMirror(region: Locale.autoupdatingCurrent.region?.identifier)
    }

    private let defaults: UserDefaults
    private static let sourceKey = "FullGameArchiveSource"
    private static let streamingKey = "MidnightStreamingSource"
    private static let portalKey = "MidnightLoginRegion"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var source: ArchiveSource {
        get { defaults.string(forKey: Self.sourceKey).flatMap(ArchiveSource.init(rawValue:)) ?? .primary }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.sourceKey) }
    }

    var streamingSource: StreamingSource {
        get { defaults.string(forKey: Self.streamingKey).flatMap(StreamingSource.init(rawValue:)) ?? .primary }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.streamingKey) }
    }

    var portal: Portal {
        get { defaults.string(forKey: Self.portalKey).flatMap(Portal.init(rawValue:)) ?? .eu }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.portalKey) }
    }
}
