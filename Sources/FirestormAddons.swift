import Foundation

struct FirestormAddon: Identifiable {
    let id: Int
    let title: String
    let description: String
    let author: String
    let downloads: Int
}

struct FirestormAddonPackage {
    let id: Int
    let filename: String
    let version: String
    let versionIndex: Int
    let url: URL
}

/// The catalog is pinned to the build advertised in the Windows launcher's
/// Midnight configuration. The RPC uses the shared public launcher identifier.
/// Completion callbacks run off the main queue.
final class FirestormAddonService {
    static let gameVersion = "12.0.7"
    static let pageSize = 24
    private static let cdnHost = "addons.launcher-cdn.firestorm-servers.com"

    enum Failure: LocalizedError {
        case invalidResponse
        case oversizedResponse
        case http(Int)
        case api

        var errorDescription: String? {
            switch self {
            case .invalidResponse: return L("Firestorm returned invalid addon information.")
            case .oversizedResponse: return L("Firestorm returned too much addon information.")
            case .http(let status): return LF("Firestorm could not load addon information (HTTP %d).", status)
            case .api: return L("Firestorm could not load addon information.")
            }
        }
    }

    @discardableResult
    func list(search: String, page: Int, completion: @escaping (Result<[FirestormAddon], Error>) -> Void) -> URLSessionDataTask? {
        FirestormAddonResponse { completion($0.flatMap { data in Result { try Self.decodeList(data) } }) }
            .start(Self.makeListRequest(search: search, page: page))
    }

    @discardableResult
    func package(id: Int, completion: @escaping (Result<FirestormAddonPackage, Error>) -> Void) -> URLSessionDataTask? {
        guard Self.isValidID(id) else {
            DispatchQueue.global(qos: .utility).async { completion(.failure(Failure.invalidResponse)) }
            return nil
        }
        return FirestormAddonResponse { completion($0.flatMap { data in Result { try Self.decodePackage(data, id: id) } }) }
            .start(Self.makePackageRequest(id: id))
    }

    static func makeListRequest(search: String, page: Int) -> URLRequest {
        let query = String(search.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        return FirestormAPI.makeRequest(method: "GetLauncherAddonsList",
                                        parameters: [gameVersion, query, pageSize, max(0, page), 0, 0])
    }

    static func makePackageRequest(id: Int) -> URLRequest {
        FirestormAPI.makeRequest(method: "GetLauncherAddonInfos", parameters: [id, gameVersion])
    }

    static func decodeList(_ data: Data) throws -> [FirestormAddon] {
        let result = try decodeResult(data)
        guard let rows = result["AddonsList"] as? [Any], rows.count <= pageSize else {
            throw Failure.invalidResponse
        }
        var seen = Set<Int>()
        let items = rows.compactMap { candidate -> FirestormAddon? in
            guard let row = candidate as? [String: Any], let id = FirestormAPI.integer(row["ID"]),
                  isValidID(id), let title = field(row["Title"], limit: 200), seen.insert(id).inserted else {
                return nil
            }
            return FirestormAddon(
                id: id,
                title: title,
                description: field(row["Description"], limit: 500) ?? "",
                author: field(row["Author"], limit: 120) ?? "",
                downloads: max(0, FirestormAPI.integer(row["DownloadCount"]) ?? 0)
            )
        }
        guard rows.isEmpty || !items.isEmpty else { throw Failure.invalidResponse }
        return items
    }

    static func decodePackage(_ data: Data, id: Int) throws -> FirestormAddonPackage {
        let result = try decodeResult(data)
        guard isValidID(id),
              let addon = result["AddonInfos"] as? [String: Any], FirestormAPI.integer(addon["ID"]) == id,
              let details = addon["Details"] as? [String: Any], FirestormAPI.integer(details["ID"]) == id,
              details["GameVersion"] as? String == gameVersion,
              let filename = details["Filename"] as? String, let url = packageURL(filename: filename),
              let version = field(details["AddonVersion"], limit: 120),
              let index = FirestormAPI.integer(details["AddonVersionIndex"]),
              (1...Int(UInt32.max)).contains(index) else {
            throw Failure.invalidResponse
        }
        return FirestormAddonPackage(id: id, filename: filename, version: version, versionIndex: index, url: url)
    }

    static func packageURL(filename: String) -> URL? {
        guard filename.utf8.count <= 255, filename.lowercased().hasSuffix(".zip"),
              !filename.contains(".."),
              filename.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._ +()-]*\z"#, options: .regularExpression) != nil else {
            return nil
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = cdnHost
        components.path = "/\(gameVersion)/\(filename)"
        return components.url
    }

    private static func decodeResult(_ data: Data) throws -> [String: Any] {
        guard data.count <= FirestormAddonResponse.maximumBytes else { throw Failure.oversizedResponse }
        do { return try FirestormAPI.decodeResult(data) }
        catch FirestormAPI.Failure.api(_) { throw Failure.api }
        catch { throw Failure.invalidResponse }
    }

    private static func isValidID(_ id: Int) -> Bool {
        (1...Int(UInt32.max)).contains(id)
    }

    private static func field(_ value: Any?, limit: Int) -> String? {
        guard let value = value as? String else { return nil }
        let text = String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit))
        return text.isEmpty ? nil : text
    }
}

/// The delegate limits bytes before buffering them, including responses
/// without a declared length. Each request owns its ephemeral session.
private final class FirestormAddonResponse: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let maximumBytes = 2 * 1024 * 1024
    private let completion: (Result<Data, Error>) -> Void
    private var data = Data()
    private var rejection: FirestormAddonService.Failure?

    init(completion: @escaping (Result<Data, Error>) -> Void) {
        self.completion = completion
    }

    func start(_ request: URLRequest) -> URLSessionDataTask {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 25
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        let task = session.dataTask(with: request)
        task.resume()
        return task
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse {
            if http.statusCode != 200 { rejection = .http(http.statusCode) }
            else if http.expectedContentLength > Int64(Self.maximumBytes) { rejection = .oversizedResponse }
        } else {
            rejection = .invalidResponse
        }
        completionHandler(rejection == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard data.count <= Self.maximumBytes - self.data.count else {
            rejection = .oversizedResponse
            dataTask.cancel()
            return
        }
        self.data.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { session.finishTasksAndInvalidate() }
        if let failure = rejection { completion(.failure(failure)) }
        else if let error { completion(.failure(error)) }
        else { completion(.success(data)) }
    }
}
