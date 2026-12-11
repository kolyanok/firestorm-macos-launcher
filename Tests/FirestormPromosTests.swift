import Foundation

private struct PromoTestFailure: Error, CustomStringConvertible {
    let description: String
}

/// Synthetic public RPC responses and an isolated URLProtocol transport. These
/// checks never call the server or use a player's account/session information.
enum FirestormPromosTests {
    static func run() throws -> Int {
        var checks = 0
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            checks += 1
            if !condition() { throw PromoTestFailure(description: message) }
        }
        func rejects(_ data: Data, _ message: String) throws {
            do { _ = try FirestormPromoService.decodeAPI(data, language: "en") }
            catch { checks += 1; return }
            throw PromoTestFailure(description: message)
        }

        let season = row(title: "<strong>Midnight</strong> &amp; the new season", link: "news/post/633")
        let items = try FirestormPromoService.decodeAPI(envelope([season]), language: "ru")
        try expect(items.count == 1, "A featured article displays even though it is absent from ordinary News")
        guard let promo = items.first else { throw PromoTestFailure(description: "Missing featured article") }
        try expect(promo.title == "Midnight & the new season", "Featured titles become plain native text")
        try expect(promo.eyebrow == "NEW SEASON", "Promo eyebrow is retained")
        try expect(promo.summary?.contains("Two raids") == true && promo.summary?.contains("Mythic+") == true,
                   "List-based promo descriptions keep both readable entries")
        try expect(promo.summary?.contains("raidsMythic") != true, "Adjacent list entries remain separated")
        try expect(promo.actionURL?.absoluteString == "https://firestorm-servers.com/ru/news/633", "Article CTA opens the localized canonical website URL")
        try expect(promo.actionTitle == "Learn more", "Server-side localized CTA label is retained")
        try expect(promo.imageURL?.absoluteString == "https://firestorm-servers.com/assets/img/promo/season.png", "Promo images use the original launcher's singular promo directory")
        let again = try FirestormPromoService.decodeAPI(envelope([season]), language: "ru")
        try expect(again.first?.id == promo.id, "Repeated decoding retains stable carousel identity")

        var russian = season
        russian["Title"] = "MIDNIGHT · ПЕРВЫЙ СЕЗОН НАЧАЛСЯ"
        russian["CtaLabel"] = "Подробнее"
        let translated = try FirestormPromoService.decodeAPI(envelope([russian]), language: "ru")
        try expect(translated.first?.title == "MIDNIGHT · ПЕРВЫЙ СЕЗОН НАЧАЛСЯ", "The RPC's already-localized Russian UTF-8 text is preserved")
        try expect(translated.first?.actionTitle == "Подробнее", "Already-localized Russian CTA text is preserved")

        var script = season
        script["Title"] = "Visible<script>mustNotRun()</script> headline"
        script["Eyebrow"] = "<style>hidden()</style>Category"
        script["Desc"] = "<ul><li>One</li><li>Two</li></ul><script>doNotRun()</script><template>doNotShow()</template>"
        script["CtaLabel"] = "Read<script>bad()</script> more"
        let safeText = try FirestormPromoService.decodeAPI(envelope([script]), language: "en")[0]
        try expect(!safeText.title.contains("mustNotRun") && !safeText.title.contains("<"), "Title HTML does not execute or leak script text")
        try expect(safeText.eyebrow == "Category", "Style text is excluded from category labels")
        try expect(safeText.summary?.contains("doNotRun") != true && safeText.summary?.contains("doNotShow") != true,
                   "Descriptions exclude script and inert template contents")
        try expect(safeText.actionTitle?.contains("bad()") != true, "CTA labels do not expose executable HTML")

        var missingTitle = season
        missingTitle["Title"] = NSNull()
        var emptyTitle = season
        emptyTitle["Title"] = "<script>onlyCode()</script>"
        var invalidOptional = row(title: "Still readable", link: "https://evil.invalid/steal")
        invalidOptional["Picture"] = "../other.png"
        invalidOptional["Eyebrow"] = 17
        invalidOptional["CtaLabel"] = NSNull()
        let siblings = try FirestormPromoService.decodeAPI(envelope([NSNull(), "bad", 17, missingTitle, emptyTitle, season, season, invalidOptional]), language: "en")
        try expect(siblings.count == 2 && siblings[0].title == promo.title, "Malformed rows and repeated promotions do not hide valid siblings or change their order")
        try expect(siblings[1].imageURL == nil && siblings[1].actionURL == nil, "Invalid optional image/action does not discard readable promo text")
        try expect(siblings[1].eyebrow == nil && siblings[1].actionTitle == nil, "Wrong optional text types become absent labels")
        var mobileOnly = season
        mobileOnly["Picture"] = ""
        mobileOnly["PictureMobile"] = "mobile.png"
        let mobile = try FirestormPromoService.decodeAPI(envelope([mobileOnly]), language: "en")[0]
        try expect(mobile.imageURL?.lastPathComponent == "mobile.png", "A missing desktop image falls back to the official mobile picture")

        let legacy = try FirestormPromoService.decodeAPI(json(["result": ["ErrorID": 0, "Promo": season]]), language: "en")
        try expect(legacy.count == 1, "Older singular Promo responses still work")
        let authoritativeEmpty = try FirestormPromoService.decodeAPI(json(["result": ["ErrorID": 0, "Promos": [], "Promo": season]]), language: "en")
        try expect(authoritativeEmpty.isEmpty, "An empty modern list does not resurrect the legacy promo")
        let legacyEmpty = try FirestormPromoService.decodeAPI(json(["result": ["ErrorID": 0, "Promo": NSNull()]]), language: "en")
        try expect(legacyEmpty.isEmpty, "A null legacy promo is a valid empty state")
        try rejects(json(["result": ["ErrorID": 0, "Promos": NSNull(), "Promo": season]]), "A malformed modern list must not silently use a legacy object")
        try rejects(json(["result": ["ErrorID": 0, "Promos": "changed"]]), "A changed list shape is rejected")
        try rejects(json(["result": ["ErrorID": 0, "Promo": []]]), "A changed singular shape is rejected")
        try rejects(json(["result": ["ErrorID": 0]]), "Missing promo payload is rejected")
        try rejects(json(["result": ["ErrorID": 6, "Promos": [season]]]), "API errors are not mistaken for valid empty content")
        try rejects(json(["error": ["code": -32603], "result": NSNull()]), "JSON-RPC errors are rejected")
        try rejects(Data("<html>Checking your browser</html>".utf8), "HTML challenge pages are not accepted as promo data")
        try rejects(Data("{broken".utf8), "Malformed JSON is rejected")
        let many = (1...30).map { row(title: "Promo \($0)", link: "news/post/\($0)") }
        let bounded = try FirestormPromoService.decodeAPI(envelope(many), language: "en")
        try expect(bounded.count == 12 && bounded.last?.title == "Promo 12", "Unexpectedly large lists have a bounded carousel count and preserve source order")

        let acceptedLinks: [(String, String)] = [
            ("news/post/633", "https://firestorm-servers.com/ru/news/633"),
            ("/news/post/633", "https://firestorm-servers.com/ru/news/633"),
            ("news/633", "https://firestorm-servers.com/ru/news/633"),
            ("/en/news/post/633", "https://firestorm-servers.com/ru/news/633"),
            ("https://www.firestorm-servers.com/en/news/post/633", "https://firestorm-servers.com/ru/news/633"),
            ("https://firestorm-servers.com:443/ru/news/633", "https://firestorm-servers.com/ru/news/633"),
            ("points/index", "https://firestorm-servers.com/ru/points/index"),
            (" /points/index ", "https://firestorm-servers.com/ru/points/index"),
            ("/en/points/index?item=42#offers", "https://firestorm-servers.com/ru/points/index?item=42#offers"),
        ]
        for (raw, expected) in acceptedLinks {
            try expect(FirestormPromoService.safeActionURL(raw, language: "ru")?.absoluteString == expected, "Official CTA is localized safely: \(raw)")
        }
        try expect(FirestormPromoService.safeActionURL("news/post/633", language: "unexpected")?.absoluteString == "https://firestorm-servers.com/en/news/633", "Unsupported interface locales normalize to English links")
        for raw in [
            "", " ", "//evil.invalid/news/633", "//firestorm-servers.com/news/633",
            "https://evil.invalid/news/633", "https://firestorm-servers.com.evil.invalid/news/633",
            "https://firestorm-servers.com@evil.invalid/news/633", "https://user:pass@firestorm-servers.com/news/633",
            "https://firestorm-servers.com:8443/news/633", "http://firestorm-servers.com/news/633",
            "javascript:alert(1)", "file:///tmp/app", "data:text/html,bad", "mailto:someone@example.invalid",
            "news/../633", "/news/%2e%2e/633", "/news/%252e%252e/633", "/news/%25252e%25252e/633",
            "/news/%5c633", "/news/%255c633", "news\\633", "news/\n633", "/news/%0a633", "/news/%250a633",
            "/news//633", "/news/%2f633", "/news/%252f633", "https:news/post/633", "/news/%zz/633",
        ] {
            try expect(FirestormPromoService.safeActionURL(raw, language: "en") == nil, "Unsafe CTA is rejected: \(raw.debugDescription)")
        }
        try expect(FirestormPromoService.safeActionURL(nil, language: "en") == nil, "A missing CTA is optional")
        for raw in ["../secret.png", "file:///tmp/picture", "https://evil.invalid/picture.png", "/assets/img/promo/file.png", "a/b.png", "a\\b.png", "x%2epng", "", "x..png"] {
            try expect(FirestormPromoService.imageURL(raw) == nil, "Image metadata must remain a safe filename: \(raw)")
        }

        for (language, locale) in [("en", 0), ("ru", 4), ("unexpected", 0)] {
            let request = FirestormPromoService.makeRequest(language: language)
            let rpc = try JSONSerialization.jsonObject(with: body(of: request)) as! [String: Any]
            let params = rpc["params"] as! [Any]
            try expect(request.url?.absoluteString == "https://api.firestorm-servers.com/cgi-bin/processACT", "Promo RPC uses the official HTTPS endpoint")
            try expect(request.httpMethod == "POST" && rpc["method"] as? String == "GetLauncherFeaturedPromo", "The original launcher's featured-promo method is requested")
            try expect(params.count == 2 && (params[1] as? NSNumber)?.intValue == locale, "Promo request includes only public client context and the normalized locale")
            try expect(request.value(forHTTPHeaderField: "Authorization") == nil, "Promo reading does not send account authorization")
        }

        // A server-localized promo cache must never reuse English JSON for a
        // Russian request. Repeated requests within one locale should reuse it.
        let state = PromoTransportState()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PromoURLProtocol.self]
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel(); PromoURLProtocol.configure(nil) }
        PromoURLProtocol.configure { request in
            let rpc = try JSONSerialization.jsonObject(with: body(of: request)) as! [String: Any]
            let params = rpc["params"] as! [Any]
            let locale = (params[1] as? NSNumber)?.intValue ?? -1
            state.record(locale: locale)
            return (200, envelope([row(title: locale == 4 ? "Русский баннер" : "English banner", link: "news/post/633")]))
        }
        let service = FirestormPromoService(session: session, now: { state.date })
        func load(_ language: String) throws -> (items: [FirestormPromoItem], usedNetwork: Bool) {
            let semaphore = DispatchSemaphore(value: 0)
            var received: Result<[FirestormPromoItem], Error>?
            let task = service.load(language: language) { result in received = result; semaphore.signal() }
            guard semaphore.wait(timeout: .now() + 5) == .success, let received else {
                throw PromoTestFailure(description: "Mock promo response timed out")
            }
            return (try received.get(), task != nil)
        }
        let firstEnglish = try load("en")
        let cachedEnglish = try load("en")
        let firstRussian = try load("ru")
        let cachedRussian = try load("ru")
        try expect(firstEnglish.usedNetwork && !cachedEnglish.usedNetwork, "A successful English promo response is cached")
        try expect(firstRussian.usedNetwork && !cachedRussian.usedNetwork, "Russian promos use a separate server-localized cache slot")
        try expect(firstEnglish.items.first?.title == "English banner" && firstRussian.items.first?.title == "Русский баннер", "Language switching cannot show a cached promo in the wrong language")
        try expect(state.locales == [0, 4], "Cache hits perform no network requests")
        state.advance(by: 30 * 60 + 1)
        let expired = try load("ru")
        try expect(expired.usedNetwork && state.locales == [0, 4, 4], "A 30-minute-old promo response is refreshed")
        service.invalidateCache()
        let refreshed = try load("en")
        try expect(refreshed.usedNetwork && state.locales == [0, 4, 4, 0], "Manual refresh invalidates the featured feed cache")
        service.invalidateCache()
        PromoURLProtocol.configure { _ in (503, Data()) }
        do { _ = try load("en"); throw PromoTestFailure(description: "HTTP failures must surface") }
        catch let error as PromoTestFailure { throw error }
        catch { checks += 1 }

        // A request already in flight when Refresh is pressed may finish, but
        // its stale response must not repopulate the newly invalidated cache.
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        PromoURLProtocol.configure { _ in
            entered.signal()
            guard release.wait(timeout: .now() + 5) == .success else {
                throw PromoTestFailure(description: "Mock in-flight response timed out")
            }
            return (200, envelope([row(title: "Old banner", link: "news/post/633")]))
        }
        _ = service.load(language: "en") { _ in finished.signal() }
        guard entered.wait(timeout: .now() + 5) == .success else {
            throw PromoTestFailure(description: "Mock in-flight request did not start")
        }
        service.invalidateCache()
        release.signal()
        guard finished.wait(timeout: .now() + 5) == .success else {
            throw PromoTestFailure(description: "Mock in-flight request did not finish")
        }
        PromoURLProtocol.configure { _ in (200, envelope([row(title: "Fresh banner", link: "news/post/633")])) }
        let afterInvalidation = try load("en")
        try expect(afterInvalidation.usedNetwork && afterInvalidation.items.first?.title == "Fresh banner",
                   "A pre-refresh response cannot repopulate the invalidated promo cache")
        return checks
    }

    private static func body(of request: URLRequest) throws -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else {
            throw PromoTestFailure(description: "Mock request has no JSON body")
        }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 1024)
        while true {
            let read = stream.read(&bytes, maxLength: bytes.count)
            if read == 0 { return data }
            guard read > 0, data.count + read <= 8192 else {
                throw PromoTestFailure(description: "Mock request body could not be read")
            }
            data.append(contentsOf: bytes.prefix(read))
        }
    }

    private static func json(_ value: Any) -> Data { try! JSONSerialization.data(withJSONObject: value) }
    private static func envelope(_ rows: [Any]) -> Data { json(["jsonrpc": "2.0", "id": 1, "result": ["ErrorID": 0, "Promos": rows]]) }
    private static func row(title: String, link: String) -> [String: Any] {
        ["Title": title, "Eyebrow": "NEW SEASON", "Desc": "<ul><li>Two raids</li><li>Mythic+</li></ul>",
         "Picture": "season.png", "CtaLabel": "Learn more", "CtaLink": link]
    }
}

private final class PromoTransportState {
    private let lock = NSLock()
    private var recorded: [Int] = []
    private var instant = Date(timeIntervalSince1970: 1_800_000_000)
    var locales: [Int] { lock.lock(); defer { lock.unlock() }; return recorded }
    var date: Date { lock.lock(); defer { lock.unlock() }; return instant }
    func record(locale: Int) { lock.lock(); recorded.append(locale); lock.unlock() }
    func advance(by seconds: TimeInterval) { lock.lock(); instant.addTimeInterval(seconds); lock.unlock() }
}

private final class PromoURLProtocol: URLProtocol {
    private static let handlerLock = NSLock()
    private static var handler: ((URLRequest) throws -> (Int, Data))?
    static func configure(_ value: ((URLRequest) throws -> (Int, Data))?) {
        handlerLock.lock(); handler = value; handlerLock.unlock()
    }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "api.firestorm-servers.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.handlerLock.lock(); let action = Self.handler; Self.handlerLock.unlock()
        do {
            guard let action else { throw PromoTestFailure(description: "Mock promo transport is unconfigured") }
            let (status, data) = try action(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
