import Foundation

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
        return assertions
    }

    private final class OperationResult: @unchecked Sendable {
        private let lock = NSLock()
        private var storedError: Error?
        var error: Error? { lock.lock(); defer { lock.unlock() }; return storedError }
        func finish(error: Error?) { lock.lock(); storedError = error; lock.unlock() }
    }

    private final class Stub: URLProtocol, @unchecked Sendable {
        private final class State: @unchecked Sendable {
            let lock = NSLock()
            var payload = Data()
            var pause = false
            var chunkSize = 0
            var requests = [String]()
        }
        private static let state = State()
        static var requests: [String] {
            state.lock.lock(); defer { state.lock.unlock() }; return state.requests
        }
        static func configure(payload: Data, stopAfterFirstChunk: Bool, chunkSize: Int) {
            state.lock.lock(); defer { state.lock.unlock() }
            state.payload = payload; state.pause = stopAfterFirstChunk; state.chunkSize = chunkSize
            state.requests = []
        }
        static func reset() { configure(payload: Data(), stopAfterFirstChunk: false, chunkSize: 0) }
        override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "download.firestorm-test.invalid" }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.state.lock.lock()
            let payload = Self.state.payload, pause = Self.state.pause, chunkSize = Self.state.chunkSize
            let range = request.value(forHTTPHeaderField: "Range") ?? ""
            Self.state.requests.append(range)
            Self.state.lock.unlock()
            let fields = range.replacingOccurrences(of: "bytes=", with: "").split(separator: "-")
            guard fields.count == 2, let start = Int(fields[0]), let end = Int(fields[1]),
                  start >= 0, end >= start, end < payload.count,
                  let response = HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: "HTTP/1.1",
                      headerFields: ["Content-Range": "bytes \(start)-\(end)/\(payload.count)",
                                     "Content-Length": "\(end - start + 1)", "Content-Encoding": "identity"]) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let deliveredEnd = pause ? min(end + 1, start + chunkSize) : end + 1
            client?.urlProtocol(self, didLoad: payload.subdata(in: start..<deliveredEnd))
            // The first transfer deliberately stays active until its progress
            // callback cancels it. The resumed transfer can finish immediately.
            if !pause { client?.urlProtocolDidFinishLoading(self) }
        }
        override func stopLoading() {}
    }
}
