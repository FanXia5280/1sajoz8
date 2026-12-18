import Foundation
import CryptoKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// macOS, no UIKit/XCTest/simulator and no real network:
// swiftc -swift-version 5 -parse-as-library ScarLog/Updater.swift Tests/UpdaterTests.swift -o /tmp/updater-tests
private enum TestFailure: Error, CustomStringConvertible {
    case failed(String)
    var description: String { if case .failed(let text) = self { return text }; return "failed" }
}
private func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw TestFailure.failed(message) }
}
private func until(_ label: String, _ condition: () -> Bool) throws {
    let deadline = Date().addingTimeInterval(5)
    while !condition() && Date() < deadline {
        _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
    try require(condition(), "Timed out: \(label)")
}
private func awaitResult<Value>(_ start: (@escaping (Result<Value, UpdateFailure>) -> Void) -> Void)
    throws -> Result<Value, UpdateFailure> {
    var result: Result<Value, UpdateFailure>?
    var mainThread = false
    start { value in mainThread = Thread.isMainThread; result = value }
    try until("transfer completion") { result != nil }
    try require(mainThread, "Completion must run on main")
    return result!
}
private func expectFailure<Value>(_ result: Result<Value, UpdateFailure>, _ expected: UpdateFailure) throws {
    switch result {
    case .failure(let error): try require(error == expected, "Unexpected failure type")
    case .success: throw TestFailure.failed("Failed transfer was reported as success")
    }
}
private func md5(_ bytes: Data) -> String {
    Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

/// URLProtocol intercepts every request, so these tests cannot contact the Worker or B2.
private final class UpdateHTTP: URLProtocol {
    struct Reply {
        var data: Data
        var status = 200
        var delay: TimeInterval = 0.01
        var error: Error?
        var responseURL: URL?
        var chunkBytes = 32768
        var hold = false
        var responseHeaders: [String: String] = [:]
    }
    private static let lock = NSLock()
    private static var route: (URLRequest) -> Reply = { _ in Reply(data: Data(), status: 404) }
    private static var recorded: [URLRequest] = []
    private static var held: [() -> Void] = []
    private let instanceLock = NSLock()
    private var stopped = false
    static func reset(_ handler: @escaping (URLRequest) -> Reply) {
        lock.lock(); defer { lock.unlock() }; route = handler; recorded = []
    }
    static var requests: [URLRequest] {
        lock.lock(); defer { lock.unlock() }; return recorded
    }
    static func releaseHeld() {
        lock.lock(); let pending = held; held = []; lock.unlock()
        for release in pending { release() }
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); let handler = Self.route; Self.recorded.append(request); Self.lock.unlock()
        let reply = handler(request)
        let deliver = { [self] in self.deliver(reply) }
        if reply.hold { Self.lock.lock(); Self.held.append(deliver); Self.lock.unlock() }
        else { deliver() }
    }
    private func deliver(_ reply: Reply) {
        DispatchQueue.global().asyncAfter(deadline: .now() + reply.delay) { [self] in
            instanceLock.lock()
            guard !stopped else { instanceLock.unlock(); return }
            instanceLock.unlock()
            if let error = reply.error { client?.urlProtocol(self, didFailWithError: error); return }
            var responseBody = reply.data
            var responseHeaders = reply.responseHeaders
            if reply.status == 206, let raw = request.value(forHTTPHeaderField: "Range") {
                let bounds = raw.replacingOccurrences(of: "bytes=", with: "").split(separator: "-")
                if bounds.count == 2, let start = Int(bounds[0]), let end = Int(bounds[1]),
                   start >= 0, end >= start, end < reply.data.count {
                    responseBody = reply.data.subdata(in: start..<(end + 1))
                    if responseHeaders["Content-Range"] == nil {
                        responseHeaders["Content-Range"] = "bytes \(start)-\(end)/\(reply.data.count)"
                    }
                }
            }
            if responseHeaders["Content-Length"] == nil { responseHeaders["Content-Length"] = String(responseBody.count) }
            let response = HTTPURLResponse(url: reply.responseURL ?? request.url!, statusCode: reply.status,
                                           httpVersion: "HTTP/1.1", headerFields: responseHeaders)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            var offset = 0
            while offset < responseBody.count {
                instanceLock.lock(); let cancelled = stopped; instanceLock.unlock()
                if cancelled { return }
                let end = min(offset + reply.chunkBytes, responseBody.count)
                client?.urlProtocol(self, didLoad: responseBody.subdata(in: offset..<end)); offset = end
            }
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { instanceLock.lock(); stopped = true; instanceLock.unlock() }
}

@main
private struct UpdaterTests {
    private static let endpoint = UpdateEndpoint(readToken: "offline-test-read-key")
    private static var folders: [URL] = []
    private static let body = Data(("PK\u{03}\u{04}" + String(repeating: "ScarLog IPA test bytes\n", count: 5000)).utf8)
    private static func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ScarUpdaterTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        folders.append(url); return url
    }
    private static func client(_ directory: URL) -> UpdateClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UpdateHTTP.self]
        return UpdateClient(endpoint: endpoint, directory: directory, configuration: config)
    }
    private static func info(_ version: String = "1.0.11", bytes: Data = body) -> UpdateInfo {
        var parts = URLComponents(string: "https://update.fanxia.icu/scar/ScarLog.ipa")!
        parts.queryItems = [URLQueryItem(name: "k", value: endpoint.readToken), URLQueryItem(name: "v", value: version)]
        return UpdateInfo(version: version, url: parts.url!.absoluteString, size: Int64(bytes.count), notes: "offline", md5: md5(bytes))
    }
    private static func manifest(_ info: UpdateInfo) throws -> Data { try JSONEncoder().encode(info) }
    private static func check(_ client: UpdateClient) throws -> Result<UpdateInfo, UpdateFailure> {
        try awaitResult { client.check(completion: $0) }
    }
    private static func download(_ client: UpdateClient, _ info: UpdateInfo) throws -> Result<URL, UpdateFailure> {
        try awaitResult { client.download(info, completion: $0) }
    }
    private static func noPartialFiles(_ directory: URL) throws {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        try require(!files.contains(where: { $0.pathExtension == "part" }), "Incomplete staging file left behind")
    }
    static func main() {
        let tests: [(String, () throws -> Void)] = [
            ("numeric versions and legacy manifest decode", versionsAndSchema),
            ("fixed Worker host/path and retained k/v query", endpointValidation),
            ("manifest request and complete metadata", manifestSuccess),
            ("HTTP errors cannot mean latest or permit download", manifestHTTPFailures),
            ("invalid JSON/size/MD5 and bounded manifest", manifestValidationFailures),
            ("verified streaming download and atomic replacement", verifiedDownload),
            ("server ignoring Range falls back to one full response", singleConnectionFallback),
            ("range retries and malformed headers preserve the existing IPA", rangeRetriesAndMalformedHeaders),
            ("HTTP/size/MD5 failures preserve successful IPA", failedDownloadsPreserveIPA),
            ("immutable expectedInfo during a new check and duplicate download", immutableDownloadIdentity),
            ("wrong response host and transport failure stay failures", responseAndTransportFailures),
            ("save failure does not replace existing destination", saveFailure),
            ("all redirect callbacks refuse forwarding", redirectRejection)
        ]
        do {
            for (name, test) in tests { try test(); print("PASS \(name)") }
            print("PASS \(tests.count) updater behavior scenarios")
            // Only remove UUID directories created by this executable.
            for url in folders { try? FileManager.default.removeItem(at: url) }
        } catch {
            fputs("FAIL: \(error)\nEvidence retained in test UUID folders\n", stderr); exit(1)
        }
    }

    private static func versionsAndSchema() throws {
        try require(UpdateClient.isNewer("1.0.11", than: "1.0.10"), "Numeric patch comparison")
        try require(UpdateClient.isNewer("1.10", than: "1.9"), "Multi-digit comparison")
        try require(!UpdateClient.isNewer("1.0.11.0", than: "1.0.11"), "Zero suffix equality")
        try require(!UpdateClient.isNewer("1.0.9", than: "1.0.11"), "No downgrade")
        for invalid in ["", "1..2", "1.a.2", "-1.2", "1.0/../2", "1.0.11\n", "1.2.3.4.5", "99999999999"] {
            try require(UpdateClient.versionParts(invalid) == nil, "Unsafe version accepted")
        }
        let legacy = Data("{\"version\":\"1.0.10\",\"url\":\"https://old.invalid/old.ipa\",\"size\":123}".utf8)
        let decoded = try JSONDecoder().decode(UpdateInfo.self, from: legacy)
        try require(decoded.version == "1.0.10" && decoded.md5 == nil, "Legacy fields remain decodable")
        do { _ = try endpoint.packageURL(for: decoded); throw TestFailure.failed("Missing MD5 accepted for transfer") }
        catch UpdateFailure.invalidManifest { }
    }

    private static func endpointValidation() throws {
        let valid = info()
        try require(try endpoint.packageURL(for: valid).absoluteString == valid.url, "Publisher query must survive unchanged")
        let manifestURL = try endpoint.manifestURL()
        try require(manifestURL.scheme == "https" && manifestURL.host == UpdateEndpoint.host && manifestURL.path == UpdateEndpoint.manifestPath, "Manifest endpoint is fixed")
        try require(URLComponents(url: manifestURL, resolvingAgainstBaseURL: false)?.queryItems == [URLQueryItem(name: "k", value: endpoint.readToken)], "Manifest query authentication")
        let invalidURLs = [
            valid.url.replacingOccurrences(of: "https://", with: "http://"),
            valid.url.replacingOccurrences(of: "update.fanxia.icu", with: "example.invalid"),
            valid.url.replacingOccurrences(of: "update.fanxia.icu", with: "update.fanxia.icu.evil.invalid"),
            valid.url.replacingOccurrences(of: "update.fanxia.icu", with: "update.fanxia.icu:443"),
            valid.url.replacingOccurrences(of: "update.fanxia.icu", with: "user@update.fanxia.icu"),
            valid.url.replacingOccurrences(of: "/scar/ScarLog.ipa", with: "/other/ScarLog.ipa"),
            valid.url.replacingOccurrences(of: "/scar/ScarLog.ipa", with: "/scar/%53carLog.ipa"),
            valid.url.replacingOccurrences(of: "/scar/ScarLog.ipa", with: "/scar/../scar/ScarLog.ipa"),
            valid.url + "#fragment", valid.url + "&k=duplicate", valid.url + "&v=duplicate",
            valid.url + "&redirect=elsewhere", valid.url.replacingOccurrences(of: endpoint.readToken, with: "wrong-key"),
            "https://update.fanxia.icu/scar/ScarLog.ipa"
        ]
        for url in invalidURLs {
            var value = valid; value.url = url
            do { _ = try endpoint.packageURL(for: value); throw TestFailure.failed("Unsafe package URL accepted") }
            catch UpdateFailure.invalidURL { }
        }
        try require(UpdateHTTP.requests.isEmpty, "Validation must not issue network requests")
    }

    private static func manifestSuccess() throws {
        let expected = info(); let data = try manifest(expected); let engine = client(try folder())
        UpdateHTTP.reset { _ in UpdateHTTP.Reply(data: data) }
        let received = try check(engine).get()
        try require(received == expected, "Manifest field compatibility")
        try require(UpdateHTTP.requests.count == 1, "One manifest request")
        let request = UpdateHTTP.requests[0]
        let expectedURL = try endpoint.manifestURL()
        try require(request.httpMethod == "GET" && request.url == expectedURL, "Fixed manifest GET")
        try require(request.value(forHTTPHeaderField: "Authorization") == nil, "No old Gitee Bearer header")
        try require(request.value(forHTTPHeaderField: "Cache-Control") == "no-cache", "Uncached manifest")
    }

    private static func manifestHTTPFailures() throws {
        let engine = client(try folder()); let data = try manifest(info())
        for code in [204, 206, 301, 302, 401, 403, 404, 429, 500] {
            UpdateHTTP.reset { _ in UpdateHTTP.Reply(data: data, status: code) }
            try expectFailure(try check(engine), .httpStatus(code))
            try require(UpdateHTTP.requests.count == 1, "Error must not trigger package request")
        }
    }

    private static func manifestValidationFailures() throws {
        let engine = client(try folder())
        var invalid: [UpdateInfo] = []
        var value = info(); value.size = nil; invalid.append(value)
        value = info(); value.size = 0; invalid.append(value)
        value = info(); value.size = -1; invalid.append(value)
        value = info(); value.size = UpdateEndpoint.maximumPackageBytes + 1; invalid.append(value)
        value = info(); value.md5 = nil; invalid.append(value)
        value = info(); value.md5 = "not-a-digest"; invalid.append(value)
        value = info(); value.version = "../1"; invalid.append(value)
        for candidate in invalid {
            let bytes = try manifest(candidate); UpdateHTTP.reset { _ in UpdateHTTP.Reply(data: bytes) }
            try expectFailure(try check(engine), .invalidManifest)
        }
        UpdateHTTP.reset { _ in UpdateHTTP.Reply(data: Data("<html>error</html>".utf8)) }
        try expectFailure(try check(engine), .invalidManifest)
        UpdateHTTP.reset { _ in UpdateHTTP.Reply(data: Data(repeating: 32, count: 65537)) }
        try expectFailure(try check(engine), .manifestTooLarge)
        var wrong = info(); wrong.url = "https://example.invalid/ScarLog.ipa"
        let wrongData = try manifest(wrong); UpdateHTTP.reset { _ in UpdateHTTP.Reply(data: wrongData) }
        try expectFailure(try check(engine), .invalidURL)
        try require(UpdateHTTP.requests.allSatisfy { $0.url?.host == UpdateEndpoint.host }, "Untrusted manifest must not fetch a foreign host")
    }

    private static func verifiedDownload() throws {
        let directory = try folder(); let engine = client(directory); var expected = info()
        expected.md5 = expected.md5!.uppercased()
        let old = directory.appendingPathComponent("ScarLog-1.0.11.ipa")
        try Data("previous verified IPA".utf8).write(to: old)
        UpdateHTTP.reset { _ in UpdateHTTP.Reply(data: body, status: 206, chunkBytes: 113) }
        let url = try download(engine, expected).get()
        let saved = try Data(contentsOf: url)
        try require(url == old && saved == body, "Only verified bytes replace successful file")
        let packageRequests = UpdateHTTP.requests.filter { $0.url?.path == UpdateEndpoint.packagePath }
        try require(packageRequests.count == 6 && packageRequests.allSatisfy { $0.url?.absoluteString == expected.url }, "Six ranges preserve the download k/v")
        let expectedRanges = (0..<6).map { index -> String in
            let partSize = (Int64(body.count) + 5) / 6
            let start = Int64(index) * partSize
            return "bytes=\(start)-\(min(Int64(body.count) - 1, start + partSize - 1))"
        }
        try require(Set(packageRequests.compactMap { $0.value(forHTTPHeaderField: "Range") }) == Set(expectedRanges), "All six exact ranges are requested")
        try require(packageRequests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil }, "No Bearer header on IPA")
        try noPartialFiles(directory)
    }

    private static func singleConnectionFallback() throws {
        let directory = try folder(); let engine = client(directory); let expected = info()
        UpdateHTTP.reset { _ in UpdateHTTP.Reply(data: body, status: 200, chunkBytes: 211) }
        let url = try download(engine, expected).get()
        try require(try Data(contentsOf: url) == body, "Ignored Range body is verified as one full package")
        let requests = UpdateHTTP.requests.filter { $0.url?.path == UpdateEndpoint.packagePath }
        try require(requests.count == 1, "Range fallback uses one connection")
        let partSize = (Int64(body.count) + 5) / 6
        try require(requests[0].value(forHTTPHeaderField: "Range") == "bytes=0-\(partSize - 1)", "Fallback begins with the range capability probe")
        try noPartialFiles(directory)
    }

    private static func rangeRetriesAndMalformedHeaders() throws {
        let directory = try folder(); let engine = client(directory); let expected = info()
        let destination = directory.appendingPathComponent("ScarLog-1.0.11.ipa")
        let previous = Data("previous verified IPA remains shareable".utf8)
        try previous.write(to: destination)
        let partSize = (Int64(body.count) + 5) / 6
        let probe = "bytes=0-\(partSize - 1)"
        var probeAttempts = 0
        UpdateHTTP.reset { request in
            if request.value(forHTTPHeaderField: "Range") == probe && probeAttempts == 0 {
                probeAttempts += 1
                return UpdateHTTP.Reply(data: Data(), status: 503)
            }
            return UpdateHTTP.Reply(data: body, status: 206)
        }
        let ranged = try download(engine, expected).get()
        try require(try Data(contentsOf: ranged) == body, "A failed probe retries and then completes all ranges")
        let requests = UpdateHTTP.requests.filter { $0.url?.path == UpdateEndpoint.packagePath }
        try require(requests.count == 7, "One failed probe is retried before the five remaining ranges")
        try require(requests.filter { $0.value(forHTTPHeaderField: "Range") == probe }.count == 2, "Probe has one retry")

        try previous.write(to: destination)
        let badHeaders = ["Content-Range": "bytes 1-2/\(body.count)"]
        UpdateHTTP.reset { _ in UpdateHTTP.Reply(data: body, status: 206, responseHeaders: badHeaders) }
        try expectFailure(try download(engine, expected), .invalidResponse)
        try require(try Data(contentsOf: destination) == previous, "Malformed Content-Range preserves prior IPA")
        try require(UpdateHTTP.requests.filter { $0.url?.path == UpdateEndpoint.packagePath }.count == 4,
                    "Malformed Content-Range permits an initial attempt plus three retries")
        try noPartialFiles(directory)

        try previous.write(to: destination)
        UpdateHTTP.reset { _ in UpdateHTTP.Reply(data: body, status: 206, responseHeaders: ["Content-Length": "1"]) }
        try expectFailure(try download(engine, expected), .invalidResponse)
        try require(try Data(contentsOf: destination) == previous, "Wrong range length preserves prior IPA")
        try noPartialFiles(directory)
    }

    private static func failedDownloadsPreserveIPA() throws {
        let directory = try folder(); let engine = client(directory); let expected = info()
        let destination = directory.appendingPathComponent("ScarLog-1.0.11.ipa")
        let good = Data("previous successful IPA remains shareable".utf8); try good.write(to: destination)
        for code in [302, 401, 403, 404, 500] {
            UpdateHTTP.reset { _ in UpdateHTTP.Reply(data: body, status: code) }
            try expectFailure(try download(engine, expected), .httpStatus(code))
            try require(try Data(contentsOf: destination) == good, "HTTP failure overwrote successful IPA")
            try noPartialFiles(directory)
        }
        for bad in [Data(body.dropLast()), body + Data([1])] {
            UpdateHTTP.reset { _ in UpdateHTTP.Reply(data: bad) }
            try expectFailure(try download(engine, expected), .sizeMismatch)
            try require(try Data(contentsOf: destination) == good, "Size failure overwrote successful IPA")
            try noPartialFiles(directory)
        }
        var tampered = body; tampered[0] ^= 1
        UpdateHTTP.reset { _ in UpdateHTTP.Reply(data: tampered) }
        try expectFailure(try download(engine, expected), .md5Mismatch)
        try require(try Data(contentsOf: destination) == good, "MD5 failure overwrote successful IPA")
        try noPartialFiles(directory)
    }

    private static func immutableDownloadIdentity() throws {
        let directory = try folder(); let engine = client(directory)
        let first = info("1.0.11"); let newerBytes = Data("newer different bytes".utf8)
        let next = info("1.0.12", bytes: newerBytes); let nextManifest = try manifest(next)
        UpdateHTTP.reset { request in
            if request.url?.path == UpdateEndpoint.manifestPath { return UpdateHTTP.Reply(data: nextManifest) }
            return UpdateHTTP.Reply(data: body, hold: true)
        }
        defer { UpdateHTTP.releaseHeld() }
        var selected = first; var finished: Result<URL, UpdateFailure>?
        engine.download(selected) { value in finished = value }
        try until("first download started") { !UpdateHTTP.requests.isEmpty }
        selected = try check(engine).get()
        try require(selected == next, "Concurrent check returns newer info")
        try expectFailure(try download(engine, selected), .busy)
        UpdateHTTP.releaseHeld()
        try until("original download finished") { finished != nil }
        let url = try finished!.get()
        let saved = try Data(contentsOf: url)
        try require(url.lastPathComponent == "ScarLog-1.0.11.ipa" && saved == body, "Download must use immutable expectedInfo")
        try require(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("ScarLog-1.0.12.ipa").path), "New check must not rename old download")
        try require(UpdateHTTP.requests.filter { $0.url?.path == UpdateEndpoint.packagePath }.count == 1, "Duplicate transfer cannot start")
        try noPartialFiles(directory)
    }

    private static func responseAndTransportFailures() throws {
        let directory = try folder(); let engine = client(directory); let expected = info()
        UpdateHTTP.reset { _ in UpdateHTTP.Reply(data: body, responseURL: URL(string: "https://example.invalid/package")) }
        try expectFailure(try download(engine, expected), .invalidResponse)
        try noPartialFiles(directory)
        UpdateHTTP.reset { _ in UpdateHTTP.Reply(data: Data(), error: URLError(.cannotConnectToHost)) }
        try expectFailure(try download(engine, expected), .transport)
        try expectFailure(try check(engine), .transport)
        try require((UpdateFailure.transport.errorDescription ?? "").contains("连接失败"), "Transport errors must be sanitized")
        try noPartialFiles(directory)
    }

    private static func saveFailure() throws {
        let directory = try folder(); let engine = client(directory)
        let collision = directory.appendingPathComponent("ScarLog-1.0.11.ipa", isDirectory: true)
        try FileManager.default.createDirectory(at: collision, withIntermediateDirectories: true)
        let sentinel = collision.appendingPathComponent("do-not-replace.txt"); try Data("keep".utf8).write(to: sentinel)
        UpdateHTTP.reset { _ in UpdateHTTP.Reply(data: body) }
        try expectFailure(try download(engine, info()), .saveFailed)
        try require(try Data(contentsOf: sentinel) == Data("keep".utf8), "Save failure destroyed existing destination")
        try noPartialFiles(directory)
    }

    private static func redirectRejection() throws {
        let delegate = UpdateSessionDelegate(); let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let original = try endpoint.manifestURL(); let task = session.dataTask(with: original)
        for location in ["https://example.invalid/steal", info().url] {
            let response = HTTPURLResponse(url: original, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: nil)!
            var called = false; var forwarded = true
            delegate.urlSession(session, task: task, willPerformHTTPRedirection: response,
                                newRequest: URLRequest(url: URL(string: location)!)) { request in
                called = true; forwarded = request != nil
            }
            try require(called && !forwarded, "Redirect may not forward read key, even on same host")
        }
        task.cancel()
    }
}
