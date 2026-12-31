import Foundation
import CoreFoundation

/// One explicit choice controls game traffic. Login, streaming and full
/// archives still use different endpoints and their own transfer policies.
struct FirestormRouting {
    enum ArchiveSource {
        case primary, russian
    }

    enum StreamingSource: CaseIterable {
        case primary, russian

        var host: String { self == .primary ? "57.129.6.7:105" : "\(FirestormRouting.proxyHost):93" }
        var server: String { "http://" + host }
    }

    enum Portal {
        case eu, ruProxy

        // WoW and the launcher's reachability check use the standard login port.
        var host: String { self == .eu ? "eu.mnight.fstorm.eu" : FirestormRouting.proxyHost }
    }

    static let shared = FirestormRouting()
    static var preferRussianMirror: Bool { shared.source == .russian }

    private static let proxyHost = "212.41.10.248"
    private static let proxyKey = "FirestormRUProxyEnabled"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// Ignore the three independent preview preferences. None of them
    /// granted permission to switch every connection to the proxy.
    var proxyEnabled: Bool {
        get {
            guard let value = defaults.object(forKey: Self.proxyKey) as? NSNumber,
                  CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
            return value.boolValue
        }
        nonmutating set { defaults.set(newValue, forKey: Self.proxyKey) }
    }

    var source: ArchiveSource { proxyEnabled ? .russian : .primary }
    var streamingSource: StreamingSource { proxyEnabled ? .russian : .primary }
    var portal: Portal { proxyEnabled ? .ruProxy : .eu }
}
