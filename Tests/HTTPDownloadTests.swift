import Foundation
import CryptoKit

/// Exercises real URLSession delegate callbacks and partial files without a CDN.
enum HTTPDownloadTests {
    static func run() throws -> Int {
        var assertions = 0
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            guard condition() else { throw LauncherFailure(message) }
            assertions += 1
        }
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("firestorm-http-tests-\(UUID().uuidString)")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder); Stub.reset() }
        let destination = folder.appendingPathComponent("client-data")
        let part = destination.appendingPathExtension("part")
        let payload = Data((0..<131_072).map { UInt8(truncatingIfNeeded: $0 * 31 + 7) })
        let firstChunk = 16_384
        let url = URL(string: "https://download.firestorm-test.invalid/client-data")!
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Stub.self]
        let cancellation = InstallCancellation()
        Stub.configure(payload: payload, stopAfterFirstChunk: true, chunkSize: firstChunk)
        let started = Date()
        let paused = OperationResult()
        let pausedDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            do {
                try StreamDownload(url: url, destination: destination, expected: Int64(payload.count),
                    cancellation: cancellation, objectName: "test data", sessionConfiguration: configuration) { received in
                        if received > 0 { cancellation.cancel() }
                    }.perform()
                paused.finish(error: nil)
            } catch { paused.finish(error: error) }
            pausedDone.signal()
        }
        guard pausedDone.wait(timeout: .now() + 3) == .success else {
            cancellation.cancel()
            throw LauncherFailure("Pausing the HTTP transfer did not finish promptly")
        }
        try expect(Date().timeIntervalSince(started) < 3, "Pause returns promptly after progress cancellation")
        try expect(paused.error != nil && cancellation.isCancelled, "Pause exits with cancellation rather than publishing success")
        try expect(!files.fileExists(atPath: destination.path), "Pause never publishes an incomplete destination")
        let saved = try Data(contentsOf: part)
        try expect(saved.count > 0 && saved.count < payload.count, "Pause retains a nonempty resumable partial file")
        try expect(saved == payload.prefix(saved.count), "The saved partial file contains the exact downloaded prefix")
        try expect(Stub.requests == ["bytes=0-\(payload.count - 1)"], "The initial request uses the bounded range from zero")

        Stub.configure(payload: payload, stopAfterFirstChunk: false, chunkSize: firstChunk)
        let resumed = OperationResult()
        let resumeDone = DispatchSemaphore(value: 0)
        let resumeCancellation = InstallCancellation()
        DispatchQueue.global().async {
            do {
                try StreamDownload(url: url, destination: destination, expected: Int64(payload.count),
                    cancellation: resumeCancellation, objectName: "test data", sessionConfiguration: configuration) { _ in }.perform()
                resumed.finish(error: nil)
            } catch { resumed.finish(error: error) }
            resumeDone.signal()
        }
        guard resumeDone.wait(timeout: .now() + 3) == .success else {
            resumeCancellation.cancel()
            throw LauncherFailure("Resuming the HTTP transfer did not finish promptly")
        }
        try expect(resumed.error == nil, "A fresh cancellation token resumes the paused transfer")
        try expect(Stub.requests == ["bytes=\(saved.count)-\(payload.count - 1)"], "Resume requests exactly the saved byte offset")
        let completed = try Data(contentsOf: destination)
        try expect(completed == payload, "Resume publishes byte-exact complete data")
        try expect(!files.fileExists(atPath: part.path), "Successful completion moves away the partial file")

        // Same pinned file, two independent hosts. A partial left by either
        // source must be usable after a route change, including a restart.
        let mirror = URL(string: "http://mirror.firestorm-test.invalid/client-data")!
        let transfer = FullDownloadPlan.Transfer(part: .init(file: "client-data", size: Int64(payload.count),
            md5: Insecure.MD5.hash(data: payload).map { String(format: "%02x", $0) }.joined(), files: 0, content: 0),
            url: url, russianMirror: mirror)
        var transport = FullClientDownloader.Transport(preferRussianMirror: true, sessionConfiguration: configuration)
        var retries = 0
        var observedRoutes = [Bool]()
        func fetch(_ target: URL, cancellation: InstallCancellation = InstallCancellation(),
                   report: @escaping (Int64) -> Void = { _ in }) throws {
            try transport.fetch(transfer, to: target, cancellation: cancellation, trace: nil, index: 0, count: 1,
                                retry: { retries += 1 }) { received, usingMirror in
                if observedRoutes.last != usingMirror { observedRoutes.append(usingMirror) }
                report(received)
            }
        }
        let routed = folder.appendingPathComponent("routed")
        let range = "bytes=\(saved.count)-\(payload.count - 1)"
        for reply in [Stub.MirrorReply.success, .timeout, .interrupted, .truncated, .badRange, .ignoreRange, .rejectRange, .corrupt] {
            Stub.configure(payload: payload, stopAfterFirstChunk: false, chunkSize: firstChunk, mirror: reply)
            transport.preferRussianMirror = true
            retries = 0
            observedRoutes = []
            try saved.write(to: routed.appendingPathExtension("part"))
            try fetch(routed)
            let downloaded = try Data(contentsOf: routed)
            try expect(downloaded == payload, "Only verified content accepted after mirror reply \(reply)")
            try files.removeItem(at: routed)
            try expect(observedRoutes == (reply == .success ? [true] : [true, false]),
                       "Progress identifies the active source, including fallback")
            if reply == .success {
                try expect(Stub.urls == [mirror] && Stub.requests == [range] && retries == 0,
                           "A working RU mirror resumes directly from the saved prefix")
            } else {
                let offset = reply == .corrupt ? 0 : saved.count + ((reply == .interrupted || reply == .truncated) ? firstChunk : 0)
                let fallback = "bytes=\(offset)-\(payload.count - 1)"
                let expectedURLs = reply == .interrupted ? [mirror, mirror, url] : [mirror, url]
                let expectedRanges = reply == .interrupted ? [range, fallback, fallback] : [range, fallback]
                try expect(Stub.urls == expectedURLs && Stub.requests == expectedRanges && retries == 1,
                           "Incorrect fallback after \(reply). Expected \(expectedRanges), got \(Stub.requests)")
            }
        }
        Stub.configure(payload: payload, stopAfterFirstChunk: false, chunkSize: firstChunk)
        try fetch(routed)
        try expect(Stub.urls == [url], "After a failed mirror, subsequent parts stay on the primary CDN")
        try files.removeItem(at: routed)
        transport.preferRussianMirror = true
        retries = 0
        Stub.configure(payload: payload, stopAfterFirstChunk: false, chunkSize: firstChunk)
        let token = InstallCancellation()
        var pausedMirror = false
        do {
            try fetch(routed, cancellation: token) { if $0 > 0 { token.cancel() } }
        } catch where token.isCancelled { pausedMirror = true }
        try expect(pausedMirror && Stub.urls == [mirror] && retries == 0 && transport.preferRussianMirror,
                   "A pause does not trigger a route change or a second request")
        let missing = folder.appendingPathComponent("missing/client-data")
        var localFailure = false
        do { try fetch(missing) } catch { localFailure = true }
        try expect(localFailure && Stub.urls == [mirror] && retries == 0 && transport.preferRussianMirror,
                   "An unavailable destination stops before any retry")

        // Cancellation can race with task creation. InstallCancellation.attach
        // must cancel a task even if cancel() ran before the task was attached.
        let beforeAttach = InstallCancellation()
        beforeAttach.cancel()
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: url)
        beforeAttach.attach(task)
        try expect(task.state == .canceling || task.state == .completed,
                   "A task attached to an already cancelled token is immediately cancelled")
        beforeAttach.attach(nil)
        let cancelledDestination = folder.appendingPathComponent("cancelled-before-start")
        let requestsBefore = Stub.requests.count
        do {
            try StreamDownload(url: url, destination: cancelledDestination, expected: Int64(payload.count),
                cancellation: beforeAttach, objectName: "test data", sessionConfiguration: configuration) { _ in }.perform()
            throw LauncherFailure("A transfer with a cancelled token unexpectedly completed")
        } catch {
            try expect(beforeAttach.isCancelled && !files.fileExists(atPath: cancelledDestination.path),
                       "Cancellation before perform prevents destination creation")
        }
        try expect(Stub.requests.count == requestsBefore, "Cancellation before perform makes no HTTP request")

        // Pace one real delegate callback without a CDN. Suspending the task
        // must still allow the queued completion to finish after it is resumed.
        let suite = "firestorm-http-limit-tests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = GameDownloadPreferences(defaults: defaults)
        preferences.limit = .oneMB
        let limiter = GameDownloadLimiter(preferences: preferences)
        let limitedDestination = folder.appendingPathComponent("limited")
        Stub.configure(payload: payload, stopAfterFirstChunk: false, chunkSize: firstChunk)
        let limitedStart = Date()
        try StreamDownload(url: url, destination: limitedDestination, expected: Int64(payload.count),
            cancellation: InstallCancellation(), objectName: "limited test data", sessionConfiguration: configuration,
            limiter: limiter) { _ in }.perform()
        try expect(Date().timeIntervalSince(limitedStart) >= 0.12,
                   "A real delegate transfer is paced rather than only changing the displayed speed")
        let limitedBytes = try Data(contentsOf: limitedDestination)
        try expect(limitedBytes == payload,
                   "Pacing preserves the exact HTTP response bytes and completion")

        let limitPause = InstallCancellation()
        let pauseDestination = folder.appendingPathComponent("paused-while-limited")
        let pauseStart = Date()
        let limitedPaused = OperationResult()
        let limitedPauseDone = DispatchSemaphore(value: 0)
        let pauseLimiter = GameDownloadLimiter(preferences: preferences)
        DispatchQueue.global().async {
            do {
                try StreamDownload(url: url, destination: pauseDestination, expected: Int64(payload.count),
                    cancellation: limitPause, objectName: "limited pause data", sessionConfiguration: configuration,
                    limiter: pauseLimiter) { received in
                        if received > 0 { limitPause.cancel() }
                    }.perform()
                limitedPaused.finish(error: nil)
            } catch { limitedPaused.finish(error: error) }
            limitedPauseDone.signal()
        }
        guard limitedPauseDone.wait(timeout: .now() + 3) == .success else {
            limitPause.cancel(); throw LauncherFailure("Limited transfer pause did not finish promptly")
        }
        try expect(limitedPaused.error != nil && Date().timeIntervalSince(pauseStart) < 3,
                   "Pause remains responsive while the game-download limit is active")
        try expect(!files.fileExists(atPath: pauseDestination.path) &&
                   files.fileExists(atPath: pauseDestination.appendingPathExtension("part").path),
                   "A limited pause keeps a resumable prefix and does not publish success")

        // A server can deliver its initial bytes and then stall indefinitely.
        // Progress heartbeats must continue without another delegate data event.
        Stub.configure(payload: payload, stopAfterFirstChunk: true, chunkSize: firstChunk)
        let stalledProgress = ProgressObservations()
        let stallCancellation = InstallCancellation()
        let stallDestination = folder.appendingPathComponent("stalled")
        let stallDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            do {
                try StreamDownload(url: url, destination: stallDestination, expected: Int64(payload.count),
                    cancellation: stallCancellation, objectName: "stalled data", sessionConfiguration: configuration) { received in
                        stalledProgress.record(received)
                        if received > 0 && stalledProgress.elapsed >= 1.1 { stallCancellation.cancel() }
                    }.perform()
            } catch {}
            stalledProgress.finished()
            stallDone.signal()
        }
        guard stallDone.wait(timeout: .now() + 3) == .success else {
            stallCancellation.cancel(); throw LauncherFailure("Stalled progress did not emit cancellation heartbeat")
        }
        try expect(stalledProgress.repeatedPositiveSamples >= 4,
                   "A stalled HTTP response emits short repeated progress ticks without new bytes")
        try expect(stalledProgress.lastRate == 0, "No-byte heartbeats clear a stale transfer speed")
        Thread.sleep(forTimeInterval: 0.35)
        try expect(!stalledProgress.hadLateReport, "No download heartbeat fires after perform returns to verification")
        return assertions
    }

    private final class OperationResult: @unchecked Sendable {
        private let lock = NSLock()
        private var storedError: Error?
        var error: Error? { lock.lock(); defer { lock.unlock() }; return storedError }
        func finish(error: Error?) { lock.lock(); storedError = error; lock.unlock() }
    }

    private final class ProgressObservations: @unchecked Sendable {
        private let lock = NSLock()
        private let start = ProcessInfo.processInfo.systemUptime
        private var estimator = GameDownloadEstimator()
        private var positive = 0
        private var rate: Double = -1
        private var stopped = false
        private var late = false
        var elapsed: TimeInterval { ProcessInfo.processInfo.systemUptime - start }
        var repeatedPositiveSamples: Int { lock.lock(); defer { lock.unlock() }; return positive }
        var lastRate: Double { lock.lock(); defer { lock.unlock() }; return rate }
        var hadLateReport: Bool { lock.lock(); defer { lock.unlock() }; return late }
        func record(_ received: Int64) {
            lock.lock(); defer { lock.unlock() }
            if stopped { late = true }
            if received > 0 { positive += 1 }
            rate = estimator.sample(completedBytes: received, remainingBytes: 1_000_000,
                                    at: ProcessInfo.processInfo.systemUptime).bytesPerSecond
        }
        func finished() { lock.lock(); stopped = true; lock.unlock() }
    }

    private final class Stub: URLProtocol, @unchecked Sendable {
        enum MirrorReply { case success, timeout, interrupted, truncated, badRange, ignoreRange, rejectRange, corrupt }
        private final class State: @unchecked Sendable {
            let lock = NSLock()
            var payload = Data()
            var pause = false
            var chunkSize = 0
            var requests = [String]()
            var urls = [URL]()
            var mirror = MirrorReply.success
        }
        private static let state = State()
        static var requests: [String] {
            state.lock.lock(); defer { state.lock.unlock() }; return state.requests
        }
        static var urls: [URL] {
            state.lock.lock(); defer { state.lock.unlock() }; return state.urls
        }
        static func configure(payload: Data, stopAfterFirstChunk: Bool, chunkSize: Int,
                              mirror: MirrorReply = .success) {
            state.lock.lock(); defer { state.lock.unlock() }
            state.payload = payload; state.pause = stopAfterFirstChunk; state.chunkSize = chunkSize
            state.requests = []; state.urls = []; state.mirror = mirror
        }
        static func reset() { configure(payload: Data(), stopAfterFirstChunk: false, chunkSize: 0) }
        override class func canInit(with request: URLRequest) -> Bool {
            request.url?.host?.hasSuffix(".firestorm-test.invalid") == true
        }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.state.lock.lock()
            let payload = Self.state.payload, pause = Self.state.pause, chunkSize = Self.state.chunkSize
            let range = request.value(forHTTPHeaderField: "Range") ?? ""
            Self.state.requests.append(range)
            Self.state.urls.append(request.url!)
            let requestNumber = Self.state.urls.count
            let reply: MirrorReply = request.url?.host == "mirror.firestorm-test.invalid" ? Self.state.mirror : .success
            Self.state.lock.unlock()
            if reply == .timeout {
                client?.urlProtocol(self, didFailWithError: URLError(.timedOut)); return
            }
            if reply == .interrupted && requestNumber > 1 {
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)); return
            }
            let status = reply == .ignoreRange ? 200 : reply == .rejectRange ? 416 : 206
            let fields = range.replacingOccurrences(of: "bytes=", with: "").split(separator: "-")
            guard fields.count == 2, let start = Int(fields[0]), let requestedEnd = Int(fields[1]) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
            }
            let end = reply == .interrupted ? min(requestedEnd, start + chunkSize - 1) : requestedEnd
            guard start >= 0, end >= start, end < payload.count,
                  let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                      headerFields: ["Content-Range": "bytes \(reply == .badRange ? 0 : start)-\(end)/\(payload.count)",
                                     "Content-Length": "\(end - start + 1)", "Content-Encoding": "identity"]) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let deliveredEnd = (pause || reply == .truncated) ? min(end + 1, start + chunkSize) : end + 1
            var body = payload.subdata(in: start..<deliveredEnd)
            if reply == .corrupt { body[0] ^= 1 }
            client?.urlProtocol(self, didLoad: body)
            // The first transfer deliberately stays active until its progress
            // callback cancels it. The resumed transfer can finish immediately.
            if !pause { client?.urlProtocolDidFinishLoading(self) }
        }
        override func stopLoading() {}
    }
}
