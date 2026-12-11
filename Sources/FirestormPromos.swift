import Foundation

struct FirestormPromoItem: Identifiable {
    let id: String
    let title: String
    let eyebrow: String?
    let summary: String?
    let imageURL: URL?
    let actionTitle: String?
    let actionURL: URL?
}

/// The original launcher's featured carousel is a separate public RPC from its
/// ordinary news grid. Unlike news, promo text is already localized server-side.
final class FirestormPromoService {
    enum Failure: Error {
        case invalidResponse
        case http(Int)
        case oversizedResponse
    }

    private let session: URLSession
    private let now: () -> Date
    private let cacheLock = NSLock()
    private var cachedResponses: [String: (data: Data, date: Date)] = [:]
    private var cacheGeneration: UInt64 = 0
    private static let maximumBytes = 8 * 1024 * 1024
    private static let freshness: TimeInterval = 30 * 60

    init(session: URLSession? = nil, now: @escaping () -> Date = Date.init) {
        self.now = now
        if let session { self.session = session }
        else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 15
            configuration.timeoutIntervalForResource = 30
            configuration.httpShouldSetCookies = false
            configuration.httpCookieStorage = nil
            configuration.urlCredentialStorage = nil
            self.session = URLSession(configuration: configuration)
        }
    }

    func invalidateCache() {
        cacheLock.lock()
        cachedResponses.removeAll()
        cacheGeneration &+= 1
        cacheLock.unlock()
    }

    @discardableResult
    func load(language: String, completion: @escaping (Result<[FirestormPromoItem], Error>) -> Void) -> URLSessionDataTask? {
        let language = language == "ru" ? "ru" : "en"
        cacheLock.lock()
        let cached = cachedResponses[language]
        let generation = cacheGeneration
        cacheLock.unlock()
        if let cached, now().timeIntervalSince(cached.date) < Self.freshness {
            DispatchQueue.global(qos: .utility).async {
                completion(Result { try Self.decodeAPI(cached.data, language: language) })
            }
            return nil
        }
        let task = session.dataTask(with: Self.makeRequest(language: language)) { [weak self] data, response, error in
            do {
                if let error { throw error }
                guard let response = response as? HTTPURLResponse else { throw Failure.invalidResponse }
                guard (200..<300).contains(response.statusCode) else { throw Failure.http(response.statusCode) }
                guard let data else { throw Failure.invalidResponse }
                guard data.count <= Self.maximumBytes else { throw Failure.oversizedResponse }
                let promos = try Self.decodeAPI(data, language: language)
                if let self {
                    self.cacheLock.lock()
                    if self.cacheGeneration == generation {
                        self.cachedResponses[language] = (data, self.now())
                    }
                    self.cacheLock.unlock()
                }
                completion(.success(promos))
            } catch { completion(.failure(error)) }
        }
        task.resume()
        return task
    }

    static func makeRequest(language: String) -> URLRequest {
        FirestormAPI.makeRequest(method: "GetLauncherFeaturedPromo", parameters: [language == "ru" ? 4 : 0])
    }

    static func decodeAPI(_ data: Data, language: String) throws -> [FirestormPromoItem] {
        let result = try FirestormAPI.decodeResult(data)
        let rows: [Any]
        if let value = result["Promos"] {
            // An empty modern list is authoritative; the legacy singular field
            // often repeats its first entry and must not resurrect expired ads.
            guard let list = value as? [Any] else { throw Failure.invalidResponse }
            rows = list
        } else if let value = result["Promo"] {
            if value is NSNull { rows = [] }
            else if let row = value as? [String: Any] { rows = [row] }
            else { throw Failure.invalidResponse }
        } else { throw Failure.invalidResponse }

        var seen = Set<String>()
        var promos: [FirestormPromoItem] = []
        for candidate in rows {
            guard let row = candidate as? [String: Any],
                  let title = plainText(row["Title"]) else { continue }
            let action = safeActionURL(row["CtaLink"] as? String, language: language)
            let picture = imageURL(row["Picture"] as? String) ?? imageURL(row["PictureMobile"] as? String)
            let identity = [title, action?.absoluteString ?? "", picture?.absoluteString ?? ""].joined(separator: "\u{1f}")
            guard seen.insert(identity).inserted else { continue }
            let summary = (row["Desc"] as? String).flatMap { value -> String? in
                let text = FirestormAPI.blockText(withoutCode(value))
                    .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
                return text.isEmpty ? nil : String(text.prefix(1200))
            }
            promos.append(FirestormPromoItem(
                id: identity, title: title,
                eyebrow: plainText(row["Eyebrow"]), summary: summary,
                imageURL: picture, actionTitle: plainText(row["CtaLabel"]), actionURL: action
            ))
            if promos.count == 12 { break }
        }
        return promos
    }

    /// Link metadata is restricted to the official web origin. The launcher
    /// never treats an API-provided CTA as a local file or executable command.
    static func safeActionURL(_ raw: String?, language: String) -> URL? {
        guard let raw, raw.count <= 4096,
              raw.rangeOfCharacter(from: .controlCharacters) == nil,
              !raw.contains("\\") else { return nil }
        let value = raw.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty, !value.hasPrefix("//"),
              let components = URLComponents(string: value),
              components.user == nil, components.password == nil else { return nil }
        if let scheme = components.scheme {
            guard scheme.lowercased() == "https",
                  let host = components.host?.lowercased(),
                  host == "firestorm-servers.com" || host == "www.firestorm-servers.com",
                  components.port == nil || components.port == 443 else { return nil }
        } else {
            guard components.host == nil, components.port == nil else { return nil }
        }

        // Decode repeatedly before checking segments so both literal and
        // nested percent-encoded traversal/control sequences fail closed.
        var decoded = components.percentEncodedPath
        for _ in 0..<5 {
            guard let next = decoded.removingPercentEncoding else { return nil }
            if next == decoded { break }
            decoded = next
        }
        guard !decoded.contains("%"), !decoded.contains("\\"),
              decoded.rangeOfCharacter(from: .controlCharacters) == nil,
              !decoded.hasPrefix("//") else { return nil }
        var parts = decoded.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if parts.first == "" { parts.removeFirst() }
        if parts.last == "" { parts.removeLast() }
        guard !parts.isEmpty,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        if let first = parts.first, ["en", "ru", "fr", "es", "pt", "de", "it", "cn"].contains(first.lowercased()) {
            parts.removeFirst()
        }
        guard !parts.isEmpty else { return nil }
        if parts.count == 3, parts[0] == "news", parts[1] == "post",
           parts[2].range(of: #"^[1-9][0-9]*$"#, options: .regularExpression) != nil {
            parts.remove(at: 1)
        }
        var destination = URLComponents()
        destination.scheme = "https"
        destination.host = "firestorm-servers.com"
        destination.path = "/\(language == "ru" ? "ru" : "en")/" + parts.joined(separator: "/")
        destination.percentEncodedQuery = components.percentEncodedQuery
        destination.percentEncodedFragment = components.percentEncodedFragment
        return destination.url
    }

    static func imageURL(_ filename: String?) -> URL? {
        guard let filename, filename.count <= 255,
              filename.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil,
              !filename.contains("..") else { return nil }
        return URL(string: "https://firestorm-servers.com/assets/img/promo/\(filename)")
    }

    private static func withoutCode(_ value: String) -> String {
        value.replacingOccurrences(
            of: #"(?is)<(script|style|noscript|template)\b[^>]*>.*?(?:</\1\s*>|$)"#,
            with: "", options: .regularExpression
        )
    }

    private static func plainText(_ value: Any?) -> String? {
        guard let raw = value as? String else { return nil }
        let text = FirestormAPI.plainText(withoutCode(raw))
        return text.isEmpty ? nil : String(text.prefix(600))
    }
}
