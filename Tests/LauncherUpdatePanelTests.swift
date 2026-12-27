import AppKit

/// Exercise the actual AppKit panel offscreen with a synthetic GitHub response.
enum LauncherUpdatePanelTests {
    private final class Reply: URLProtocol, @unchecked Sendable {
        static var metadata = Data()
        static var status = 200
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let response = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: "HTTP/1.1",
                                           headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.metadata)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    @MainActor
    static func run(release: Data) throws -> Int {
        _ = NSApplication.shared
        Reply.metadata = release
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Reply.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let service = LauncherUpdateService(session: session)
        var count = 0
        func expect(_ success: Bool, _ label: String) throws {
            guard success else { throw LauncherFailure("Update panel: " + label) }
            count += 1
        }
        func labels(_ view: NSView) -> [String] {
            if let field = view as? NSTextField { return [field.stringValue] }
            return view.subviews.flatMap { labels($0) }
        }

        for (status, expected) in [(200, LF("Firestorm Launcher %@ is available", "1.2.0")),
                                   (404, LF("You’re up to date. Firestorm Launcher %@ is installed.", "1.1.9")),
                                   (503, LF("Could not check for launcher updates. %@", LauncherUpdateError.http(503).localizedDescription))] {
            for joinBackground in [false, true] {
                Reply.status = status
                let panel = LauncherUpdatesView(service: service, currentVersion: "1.1.9")
                var selections = 0
                panel.showGamePane = { selections += 1 }
                if joinBackground {
                    panel.checkForUpdates(manual: false)
                    try expect(selections == 0 && panel.isHidden, "background checks leave the selected tab alone")
                }
                panel.checkForUpdates()
                try expect(selections == 1 && panel.isShowingManualCheck &&
                           labels(panel).contains(L("Checking for launcher updates…")), "manual progress is visible")
                let deadline = Date().addingTimeInterval(3)
                while !labels(panel).contains(expected), Date() < deadline {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                }
                try expect(!panel.isHidden && labels(panel).contains(expected), "missing result for HTTP \(status)")
                try expect(selections == 1, "completion never steals focus a second time")
            }
        }
        return count
    }
}
