import AppKit
import ImageIO

private struct NewsCardRenderState: Equatable {
    let language: String
    let items: [Item]

    struct Item: Equatable {
        let id: String
        let title: String
        let imageURL: URL?
        let articleURL: URL
        let publishedAt: Date?

        init(_ item: FirestormNewsItem) {
            id = item.id
            title = item.title
            imageURL = item.imageURL
            articleURL = item.articleURL
            publishedAt = item.publishedAt
        }
    }
}

private struct PromoCardRenderState: Equatable {
    let language: String
    let id: String
    let title: String
    let eyebrow: String?
    let summary: String?
    let imageURL: URL?
    let actionTitle: String?
    let actionURL: URL?

    init(_ item: FirestormPromoItem, language: String) {
        self.language = language
        id = item.id
        title = item.title
        eyebrow = item.eyebrow
        summary = item.summary
        imageURL = item.imageURL
        actionTitle = item.actionTitle
        actionURL = item.actionURL
    }
}

/// Official Firestorm articles are displayed as native controls. Article HTML is
/// never executed in the launcher; links open in the user's default browser.
@MainActor
final class FirestormNewsView: NSView {
    private let service = FirestormNewsService()
    private let promoService = FirestormPromoService()
    private let heading = NSTextField(labelWithString: "")
    private let refresh = NSButton()
    private let allNews = NSButton()
    private let message = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let cards = NSStackView()
    private let featured = NSStackView()
    private let promoNavigation = NSStackView()
    private let previousPromo = NSButton()
    private let nextPromo = NSButton()
    private let promoPage = NSTextField(labelWithString: "")
    private var promoCard: FirestormPromoCard?
    private var renderedNews: NewsCardRenderState?
    private var renderedPromo: PromoCardRenderState?
    private var promos: [FirestormPromoItem] = []
    private var promoIndex = 0
    private var promoRequest: URLSessionDataTask?
    private var promosLoading = false
    private var promosFailed = false
    private var cardsHeight: NSLayoutConstraint!
    private var items: [FirestormNewsItem] = []
    private var request: URLSessionDataTask?
    private var requestID = UUID()
    private var attemptedLanguage: String?
    private var currentLanguage = "en"
    private var loading = false
    private var failed = false
    private var lastNewsRequestAt = Date.distantPast
    private var lastPromoRequestAt: [String: Date] = [:]
    private var refreshTimer: Timer?
    private var carouselTimer: Timer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        heading.font = .systemFont(ofSize: 16, weight: .semibold)
        refresh.target = self
        refresh.action = #selector(refreshNews)
        refresh.bezelStyle = .rounded
        refresh.controlSize = .small
        allNews.target = self
        allNews.action = #selector(openAllNews)
        allNews.bezelStyle = .rounded
        allNews.controlSize = .small
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        message.font = .systemFont(ofSize: 11)
        message.textColor = .secondaryLabelColor
        message.maximumNumberOfLines = 2

        previousPromo.title = "‹"
        previousPromo.target = self
        previousPromo.action = #selector(showPreviousPromo)
        nextPromo.title = "›"
        nextPromo.target = self
        nextPromo.action = #selector(showNextPromo)
        for button in [previousPromo, nextPromo] {
            button.bezelStyle = .rounded
            button.controlSize = .small
        }
        promoPage.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        promoPage.textColor = .secondaryLabelColor
        promoNavigation.orientation = .horizontal
        promoNavigation.alignment = .centerY
        promoNavigation.spacing = 4
        [previousPromo, promoPage, nextPromo].forEach { promoNavigation.addArrangedSubview($0) }
        featured.orientation = .vertical
        featured.alignment = .leading

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [heading, spacer, promoNavigation, spinner, refresh, allNews])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8
        heading.setContentCompressionResistancePriority(.required, for: .horizontal)

        cards.orientation = .horizontal
        cards.alignment = .top
        cards.distribution = .fillEqually
        cards.spacing = 10
        let stack = NSStackView(views: [header, message, featured, cards])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        cardsHeight = cards.heightAnchor.constraint(equalToConstant: 170)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            header.widthAnchor.constraint(equalTo: stack.widthAnchor),
            message.widthAnchor.constraint(equalTo: stack.widthAnchor),
            featured.widthAnchor.constraint(equalTo: stack.widthAnchor),
            cards.widthAnchor.constraint(equalTo: stack.widthAnchor),
            cardsHeight,
        ])
        render()
        // The view survives interface rebuilds, so there is only one timer.
        // Check visibility periodically and refresh after 30 minutes, including
        // after a manual refresh, without waking a hidden launcher to fetch.
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isOnscreen, !self.loading, !self.promosLoading else { return }
                let earliest = min(self.lastNewsRequestAt, self.lastPromoRequestAt[self.currentLanguage] ?? .distantPast)
                guard Date().timeIntervalSince(earliest) >= 30 * 60 else { return }
                self.reload(language: self.currentLanguage, force: true)
            }
        }
        carouselTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isOnscreen, self.promos.count > 1,
                      self.promoCard?.isHovered != true,
                      !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
                if let responder = self.window?.firstResponder as? NSView,
                   responder.isDescendant(of: self.featured) || responder.isDescendant(of: self.promoNavigation) { return }
                self.advancePromo(by: 1)
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { refreshTimer?.invalidate(); carouselTimer?.invalidate() }

    private var isOnscreen: Bool {
        window?.isVisible == true && !isHiddenOrHasHiddenAncestor && !visibleRect.isEmpty
    }

    func reload(language: String, force: Bool = false) {
        currentLanguage = language == "ru" ? "ru" : "en"
        if force { service.invalidateCache(); promoService.invalidateCache() }
        if !force && attemptedLanguage == currentLanguage {
            render()
            return
        }
        requestID = UUID()
        let generation = requestID
        request?.cancel()
        request = nil
        promoRequest?.cancel()
        promoRequest = nil
        if attemptedLanguage != currentLanguage { items.removeAll(); promos.removeAll(); promoIndex = 0 }
        attemptedLanguage = currentLanguage
        failed = false
        loading = true
        promosLoading = true
        promosFailed = false
        render()
        let requestedAt = Date()
        request = service.load(language: currentLanguage) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.requestID == generation else { return }
                self.request = nil
                self.loading = false
                switch result {
                case .success(let articles):
                    self.items = Array(articles.prefix(3))
                    self.failed = false
                case .failure:
                    self.failed = true
                }
                self.render()
            }
        }
        promoRequest = promoService.load(language: currentLanguage) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.requestID == generation else { return }
                self.promoRequest = nil
                self.promosLoading = false
                switch result {
                case .success(let promos):
                    let previousID = self.promos.indices.contains(self.promoIndex) ? self.promos[self.promoIndex].id : nil
                    self.promos = promos
                    self.promoIndex = previousID.flatMap { id in promos.firstIndex(where: { $0.id == id }) } ?? 0
                    self.promosFailed = false
                    self.carouselTimer?.fireDate = Date().addingTimeInterval(10)
                case .failure:
                    self.promosFailed = true
                }
                self.render()
            }
        }
        // A locale-only decode may reuse the service's cached response. Keep
        // the age of that response rather than delaying the next real refresh.
        if request != nil { lastNewsRequestAt = requestedAt }
        if promoRequest != nil { lastPromoRequestAt[currentLanguage] = requestedAt }
    }

    private func render() {
        heading.stringValue = L("Firestorm news")
        refresh.title = L("Refresh")
        refresh.toolTip = L("Refresh news")
        refresh.setAccessibilityLabel(L("Refresh news"))
        refresh.isEnabled = !loading && !promosLoading
        allNews.title = L("All news ↗")
        if loading || promosLoading {
            spinner.startAnimation(nil)
            message.stringValue = L("Loading Firestorm news…")
        } else {
            spinner.stopAnimation(nil)
            message.stringValue = failed || promosFailed
                ? L("Some Firestorm news could not be loaded. Try Refresh or open the Firestorm website.")
                : L("No news is available yet.")
        }
        let hasContent = !items.isEmpty || !promos.isEmpty
        // A background refresh needs only the small spinner. Retaining the
        // existing content avoids moving the page while either feed finishes.
        message.isHidden = hasContent && ((loading || promosLoading) || (!failed && !promosFailed))
        renderFeatured()
        renderNewsCards()
    }

    private func renderNewsCards() {
        let state = NewsCardRenderState(language: currentLanguage, items: items.map(NewsCardRenderState.Item.init))
        guard state != renderedNews else { return }
        renderedNews = state
        for card in cards.arrangedSubviews {
            cards.removeArrangedSubview(card)
            card.removeFromSuperview()
        }
        for item in items {
            let card = FirestormNewsCard(item: item, language: currentLanguage)
            cards.addArrangedSubview(card)
            card.heightAnchor.constraint(equalToConstant: 170).isActive = true
        }
        cards.isHidden = items.isEmpty
        cardsHeight.isActive = !items.isEmpty
    }

    private func renderFeatured() {
        previousPromo.setAccessibilityLabel(L("Previous announcement"))
        nextPromo.setAccessibilityLabel(L("Next announcement"))
        promoNavigation.isHidden = promos.count < 2
        featured.isHidden = promos.isEmpty
        guard !promos.isEmpty else {
            guard promoCard != nil else { return }
            for view in featured.arrangedSubviews {
                featured.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
            promoCard = nil
            renderedPromo = nil
            return
        }
        promoIndex = max(0, min(promoIndex, promos.count - 1))
        promoPage.stringValue = "\(promoIndex + 1) / \(promos.count)"
        let state = PromoCardRenderState(promos[promoIndex], language: currentLanguage)
        guard state != renderedPromo else { return }
        renderedPromo = state
        for view in featured.arrangedSubviews {
            featured.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        promoCard = nil
        let card = FirestormPromoCard(item: promos[promoIndex])
        featured.addArrangedSubview(card)
        NSLayoutConstraint.activate([
            card.widthAnchor.constraint(equalTo: featured.widthAnchor),
            card.heightAnchor.constraint(equalToConstant: 176),
        ])
        promoCard = card
    }

    private func advancePromo(by offset: Int) {
        guard promos.count > 1 else { return }
        promoIndex = (promoIndex + offset + promos.count) % promos.count
        renderFeatured()
    }

    @objc private func showPreviousPromo() {
        advancePromo(by: -1)
        carouselTimer?.fireDate = Date().addingTimeInterval(10)
    }

    @objc private func showNextPromo() {
        advancePromo(by: 1)
        carouselTimer?.fireDate = Date().addingTimeInterval(10)
    }

    @objc private func refreshNews() { reload(language: currentLanguage, force: true) }

    @objc private func openAllNews() {
        if let url = URL(string: "https://firestorm-servers.com/\(currentLanguage)/news") {
            NSWorkspace.shared.open(url)
        }
    }
}

@MainActor
private final class FirestormPromoCard: NSView {
    private let item: FirestormPromoItem
    private var hoverArea: NSTrackingArea?
    private(set) var isHovered = false

    init(item: FirestormPromoItem) {
        self.item = item
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedRed: 0.09, green: 0.106, blue: 0.14, alpha: 1).cgColor
        layer?.cornerRadius = 10
        let image = FirestormNewsImageView(url: item.imageURL)
        let eyebrow = NSTextField(labelWithString: item.eyebrow ?? "")
        eyebrow.font = .systemFont(ofSize: 10, weight: .bold)
        eyebrow.textColor = .systemOrange
        eyebrow.isHidden = item.eyebrow?.isEmpty != false
        let title = NSTextField(wrappingLabelWithString: item.title)
        title.font = .systemFont(ofSize: 16, weight: .semibold)
        title.maximumNumberOfLines = 2
        title.cell?.truncatesLastVisibleLine = true
        title.toolTip = item.title
        let summary = NSTextField(wrappingLabelWithString: item.summary ?? "")
        summary.font = .systemFont(ofSize: 11)
        summary.textColor = .secondaryLabelColor
        summary.maximumNumberOfLines = 2
        summary.cell?.truncatesLastVisibleLine = true
        summary.isHidden = item.summary?.isEmpty != false
        summary.toolTip = item.summary
        let read = NSButton(title: item.actionTitle ?? L("Read article ↗"), target: self, action: #selector(openAnnouncement))
        read.bezelStyle = .rounded
        read.controlSize = .small
        read.contentTintColor = .systemOrange
        read.isHidden = item.actionURL == nil
        read.toolTip = item.actionURL?.absoluteString
        read.setAccessibilityLabel("\(read.title): \(item.title)")
        let text = NSStackView(views: [eyebrow, title, summary, read])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 7
        let content = NSStackView(views: [image, text])
        content.orientation = .horizontal
        content.alignment = .centerY
        content.spacing = 16
        addSubview(content)
        content.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            content.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            image.widthAnchor.constraint(equalTo: widthAnchor, multiplier: 0.43),
            image.heightAnchor.constraint(equalTo: content.heightAnchor),
            title.widthAnchor.constraint(equalTo: text.widthAnchor),
            summary.widthAnchor.constraint(equalTo: text.widthAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    @objc private func openAnnouncement() {
        if let url = item.actionURL { NSWorkspace.shared.open(url) }
    }
}

@MainActor
private final class FirestormNewsCard: NSView {
    private let item: FirestormNewsItem

    init(item: FirestormNewsItem, language: String) {
        self.item = item
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedRed: 0.09, green: 0.106, blue: 0.14, alpha: 1).cgColor
        layer?.cornerRadius = 10
        let image = FirestormNewsImageView(url: item.imageURL)
        let title = NSTextField(wrappingLabelWithString: item.title)
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.maximumNumberOfLines = 2
        title.lineBreakMode = .byWordWrapping
        title.cell?.truncatesLastVisibleLine = true
        title.toolTip = item.title
        let date = NSTextField(labelWithString: "")
        date.font = .systemFont(ofSize: 10)
        date.textColor = .secondaryLabelColor
        if let publishedAt = item.publishedAt {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: language == "ru" ? "ru_RU" : "en_US")
            formatter.dateStyle = .medium
            date.stringValue = formatter.string(from: publishedAt)
        }
        let read = NSButton(title: L("Read article ↗"), target: self, action: #selector(openArticle))
        read.isBordered = false
        read.font = .systemFont(ofSize: 11, weight: .medium)
        read.contentTintColor = NSColor(calibratedRed: 1, green: 0.66, blue: 0.27, alpha: 1)
        read.alignment = .left
        read.toolTip = item.articleURL.absoluteString
        read.setAccessibilityLabel("\(L("Read article ↗")): \(item.title)")
        let content = NSStackView(views: [image, title, date, read])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 5
        addSubview(content)
        content.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            content.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            content.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -8),
            image.widthAnchor.constraint(equalTo: content.widthAnchor),
            image.heightAnchor.constraint(equalToConstant: 68),
            title.widthAnchor.constraint(equalTo: content.widthAnchor),
            title.heightAnchor.constraint(equalToConstant: 32),
            date.widthAnchor.constraint(equalTo: content.widthAnchor),
            date.heightAnchor.constraint(equalToConstant: 13),
            read.widthAnchor.constraint(equalTo: content.widthAnchor),
            read.heightAnchor.constraint(equalToConstant: 17),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func openArticle() { NSWorkspace.shared.open(item.articleURL) }
}

@MainActor
private final class FirestormNewsImageView: NSView {
    private static let cache = NSCache<NSURL, NSImage>()
    private var image: NSImage?
    private var loader: FirestormNewsImageLoader?

    init(url: URL?) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor(calibratedRed: 0.14, green: 0.17, blue: 0.22, alpha: 1).cgColor
        setAccessibilityElement(false)
        guard let url, url.scheme?.lowercased() == "https", url.host != nil,
              url.user == nil, url.password == nil else { return }
        if let cached = Self.cache.object(forKey: url as NSURL) {
            image = cached
            return
        }
        loader = FirestormNewsImageLoader(url: url) { [weak self] decoded in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.loader = nil
                guard let decoded else { return }
                let image = NSImage(cgImage: decoded, size: NSSize(width: decoded.width, height: decoded.height))
                Self.cache.setObject(image, forKey: url as NSURL, cost: decoded.width * decoded.height * 4)
                Self.cache.totalCostLimit = 12 * 1024 * 1024
                self.image = image
                self.needsDisplay = true
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { loader?.cancel() }

    override func draw(_ dirtyRect: NSRect) {
        guard let image, image.size.width > 0, image.size.height > 0 else { return }
        let scale = max(bounds.width / image.size.width, bounds.height / image.size.height)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        let rect = NSRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
    }
}

/// Image requests have a byte limit and decode only a thumbnail, so an article
/// image cannot allocate a full-resolution bitmap or block the main thread.
private final class FirestormNewsImageLoader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let maximumBytes = 4 * 1024 * 1024
    private var data = Data()
    private var session: URLSession!
    private var finished = false
    private let completion: (CGImage?) -> Void

    init(url: URL, completion: @escaping (CGImage?) -> Void) {
        self.completion = completion
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 20
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        session.dataTask(with: url).resume()
    }

    func cancel() { session?.invalidateAndCancel() }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, url.scheme?.lowercased() == "https", url.user == nil, url.password == nil else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              response.mimeType?.lowercased().hasPrefix("image/") == true,
              response.expectedContentLength <= Int64(Self.maximumBytes) else {
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard self.data.count <= Self.maximumBytes - data.count else {
            dataTask.cancel()
            return
        }
        self.data.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !finished else { return }
        finished = true
        defer { session.finishTasksAndInvalidate() }
        guard error == nil, !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            completion(nil)
            return
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 640,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        completion(CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary))
    }
}
