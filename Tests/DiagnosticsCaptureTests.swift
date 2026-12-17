import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Run on macOS without XCTest, SwiftUI, or an iOS simulator:
// swiftc -swift-version 5 ScarLog/DiagnosticsCapture.swift Tests/DiagnosticsCaptureTests.swift -o /tmp/capture-tests
// /tmp/capture-tests
private enum TestFailure: Error, CustomStringConvertible {
    case failed(String)
    var description: String { if case .failed(let text) = self { return text }; return "failed" }
}
private func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw TestFailure.failed(message) }
}
private func until(_ description: String, timeout: TimeInterval = 4, _ condition: () -> Bool) throws {
    let end = Date().addingTimeInterval(timeout)
    while !condition() && Date() < end { _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
    try require(condition(), "Timed out: \(description)")
}
private func drive(_ seconds: TimeInterval) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
}
private func awaitResult<T>(_ action: (@escaping (Result<T, Error>) -> Void) -> Void) throws -> T {
    var result: Result<T, Error>?
    var main = false
    action { value in main = Thread.isMainThread; result = value }
    try until("local completion") { result != nil }
    try require(main, "Share/copy completion must be on main")
    return try result!.get()
}
private func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }
private func occurrences(_ needle: String, in value: String) -> Int { value.components(separatedBy: needle).count - 1 }

private final class CaptureHTTP: URLProtocol {
    struct Reply {
        var status = 200
        var mime = "text/plain; charset=utf-8"
        var body = Data()
        var delay: TimeInterval = 0.01
        var error: Error? = nil
        var neverFinishes = false
        init(_ text: String, status: Int = 200, delay: TimeInterval = 0.01,
             mime: String = "text/plain; charset=utf-8") {
            body = Data(text.utf8); self.status = status; self.delay = delay; self.mime = mime
        }
    }
    private static let guardLock = NSLock()
    private static var route: (URLRequest) -> Reply = { _ in Reply("not found", status: 404) }
    private static var requests: [URLRequest] = []
    private static var running: [UUID: String] = [:]
    private static var peaks: [String: Int] = [:]
    private let instanceLock = NSLock()
    private var stopped = false
    private let id = UUID()

    static func reset(_ handler: @escaping (URLRequest) -> Reply) {
        guardLock.lock(); defer { guardLock.unlock() }
        route = handler; requests = []; running = [:]; peaks = [:]
    }
    static var allRequests: [URLRequest] {
        guardLock.lock(); defer { guardLock.unlock() }; return requests
    }
    static var maxConcurrentByURL: [String: Int] {
        guardLock.lock(); defer { guardLock.unlock() }; return peaks
    }
    static var activeCount: Int {
        guardLock.lock(); defer { guardLock.unlock() }; return running.count
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.guardLock.lock()
        let handler = Self.route
        Self.requests.append(request)
        let key = request.url!.absoluteString
        Self.running[id] = key
        let active = Self.running.values.filter { $0 == key }.count
        Self.peaks[key] = max(Self.peaks[key] ?? 0, active)
        Self.guardLock.unlock()
        let reply = handler(request)
        guard !reply.neverFinishes else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + reply.delay) { [self] in
            instanceLock.lock()
            guard !stopped else { instanceLock.unlock(); return }
            stopped = true
            instanceLock.unlock()
            Self.ended(id)
            if let error = reply.error {
                client?.urlProtocol(self, didFailWithError: error)
                return
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: reply.status,
                                           httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": reply.mime,
                                                          "Content-Length": String(reply.body.count)])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            var offset = 0
            while offset < reply.body.count {
                let end = min(offset + 32768, reply.body.count)
                client?.urlProtocol(self, didLoad: reply.body.subdata(in: offset..<end))
                offset = end
            }
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {
        instanceLock.lock(); stopped = true; instanceLock.unlock()
        Self.ended(id)
    }
    private static func ended(_ id: UUID) {
        guardLock.lock(); running.removeValue(forKey: id); guardLock.unlock()
    }
}

private func standardReply(_ request: URLRequest) -> CaptureHTTP.Reply {
    let url = request.url!
    if url.port == 8889 && url.path == "/log" { return CaptureHTTP.Reply("SCAR-FIRST\nSCAR-LAST\n") }
    if url.port == 8889 && url.path == "/diag" {
        return CaptureHTTP.Reply("Scar full\ncrash.log: none\nkill.log: none\n")
    }
    if url.path == "/state" { return CaptureHTTP.Reply("{\"src\":{\"apkVer\":\"Scar test\"}}", mime: "application/json") }
    return CaptureHTTP.Reply("RAW \(url.port!) \(url.path)\n")
}

@main
private struct DiagnosticsCaptureTests {
    private static var tempFolders: [URL] = []
    private static func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ScarCaptureTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        tempFolders.append(url)
        return url
    }
    private static func engine(_ folder: URL, scar: TimeInterval = 100,
                               deadline: TimeInterval = 3) -> DiagnosticsCapture {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CaptureHTTP.self]
        return DiagnosticsCapture(configuration: config, documentsDirectory: folder,
                                  scarInterval: scar,
                                  requestTimeout: 1, resourceTimeout: 2, diagnosticTimeout: deadline)
    }
    private static func stop(_ engine: DiagnosticsCapture) throws {
        engine.disconnect()
        try until("cancelled requests") { CaptureHTTP.activeCount == 0 }
        drive(0.03)
    }

    static func main() {
        let tests: [(String, () throws -> Void)] = [
            ("strict host / no scan / direct GET", validationAndDirectHost),
            ("single flight / immutable local sharing / gap", journalAndShare),
            ("host reconnect ignores cancelled and queued callbacks", reconnectIsolation),
            ("partial diagnostic / HTTP HTML dump timeout / busy", partialDiagnostic),
            ("bounded whole-run deadline and local sharing during network wait", deadlineAndLocalShare),
            ("multi-megabyte bytes preserved / bounded preview / restore", largeLogAndRestore),
            ("FIFO marker survives immediate host switch without stale poll", markerThenHostSwitch),
            ("diagnostic finish includes concurrent marker and background gap", diagnosticJournalAtFinish),
            ("Scar append growth vs restart preserves previous bytes", scarRestartArchive),
            ("file failure and untrusted metadata are not success", fileAndMetadataFailure)
        ]
        do {
            for (name, test) in tests {
                try test()
                print("PASS \(name)")
            }
            print("PASS \(tests.count) capture behavior scenarios")
            // Clean only this executable's UUID temporary directories, never application storage.
            for folder in tempFolders { try? FileManager.default.removeItem(at: folder) }
        } catch {
            fputs("FAIL: \(error)\nEvidence retained in: \(tempFolders.map { $0.path }.joined(separator: ", "))\n", stderr)
            exit(1)
        }
    }

    private static func validationAndDirectHost() throws {
        CaptureHTTP.reset(standardReply)
        let capture = engine(try directory())
        var updates = 0
        capture.onUpdate = { _ in updates += 1 }
        try until("initial replay") { updates > 0 }
        let invalid = ["", "car.local", "192.168.1", "192.168.1.256", "192.168.1.-1",
                       "192.168.01.2", "192.168.1.2:8889", "http://192.168.1.2",
                       "192.168.1.2/path", " 192.168.1.2", "192.168.1.2\n", "１.2.3.4"]
        for host in invalid {
            do { try capture.connect(host: host); throw TestFailure.failed("Accepted \(host)") }
            catch DiagnosticsCapture.CaptureError.invalidHost { }
            do { try capture.collectDiagnostic(host: host); throw TestFailure.failed("Diagnostic accepted \(host)") }
            catch DiagnosticsCapture.CaptureError.invalidHost { }
        }
        try require(CaptureHTTP.allRequests.isEmpty, "Init/validation must not scan/fetch")
        try capture.connect(host: "192.168.8.42")
        try until("first snapshot") { capture.latestLogURL != nil }
        try stop(capture)
        let requests = CaptureHTTP.allRequests
        try require(requests.count == 1, "One Scar initial request only")
        try require(requests.allSatisfy { $0.url?.host == "192.168.8.42" && $0.httpMethod == "GET" }, "Direct host read-only GET")
        try require(Set(requests.map { $0.url!.path }) == Set(["/log"]), "Only agreed endpoints")
    }

    private static func journalAndShare() throws {
        CaptureHTTP.reset { request in
            var reply = standardReply(request)
            reply.delay = 0.10
            return reply
        }
        let capture = engine(try directory(), scar: 0.02)
        var callbackOnMain = true
        var backgroundAcknowledged = false
        capture.onUpdate = { update in
            callbackOnMain = callbackOnMain && Thread.isMainThread
            if update.status?.hasPrefix("后台暂停采样") == true { backgroundAcknowledged = true }
        }
        try capture.connect(host: "192.168.8.42")
        try until("repeated Scar snapshots") { CaptureHTTP.allRequests.filter { $0.url?.path == "/log" }.count >= 2 }
        // Pause a request known to have started, then await the IO queue's pause acknowledgement.
        // An idle transport count alone does not prove the queued foreground change has run.
        try until("in-flight request to pause") { CaptureHTTP.activeCount == 1 }
        capture.mark("未导航 · HUD无时间")
        capture.setForeground(false)
        try until("paused requests") { backgroundAcknowledged && CaptureHTTP.activeCount == 0 }
        let count = CaptureHTTP.allRequests.count
        drive(0.12)
        try require(CaptureHTTP.allRequests.count == count, "No sampling in background")
        let first: URL = try awaitResult { capture.prepareLogShare(completion: $0) }
        let firstData = try Data(contentsOf: first)
        let firstText = String(decoding: firstData, as: UTF8.self)
        try require(firstText.contains("MARK: 未导航 · HUD无时间") && firstText.contains("GAP-BEGIN"), "Markers are persisted")
        capture.setForeground(true)
        try until("resumed request") { CaptureHTTP.allRequests.count > count }
        drive(0.15)
        try stop(capture)
        let afterDisconnect = CaptureHTTP.allRequests.count
        let second: URL = try awaitResult { capture.prepareLogShare(completion: $0) }
        let copied: String = try awaitResult { capture.readLogText(completion: $0) }
        try require(CaptureHTTP.allRequests.count == afterDisconnect, "Share/copy after disconnect must not fetch")
        let firstAfter = try Data(contentsOf: first)
        try require(first != second && firstAfter == firstData, "Unique immutable share files")
        try require(try text(second).contains("GAP-END"), "Resume records the observation gap")
        try require(copied.contains("SCAR-FIRST") && copied.contains("GAP-BEGIN"), "Copy includes full Scar and journal")
        try require(CaptureHTTP.maxConcurrentByURL.values.allSatisfy { $0 == 1 }, "Each poll is single flight when busy")
        try require(callbackOnMain, "All update callbacks on main")
    }

    private static func reconnectIsolation() throws {
        CaptureHTTP.reset { request in
            let host = request.url!.host!
            if request.url!.path == "/log" && request.url!.port == 8889 {
                return CaptureHTTP.Reply(host == "10.0.0.1" ? "OLD-HOST-LATE\n" : "NEW-HOST-ONLY\n",
                                         delay: host == "10.0.0.1" ? 0.4 : 0.02)
            }
            return standardReply(request)
        }
        let capture = engine(try directory())
        var afterSwitch = false
        var staleUpdate = false
        capture.onUpdate = { update in
            if afterSwitch && (update.logPreview?.contains("OLD-HOST-LATE") == true
                               || update.status?.contains("10.0.0.1") == true) { staleUpdate = true }
        }
        try capture.connect(host: "10.0.0.1")
        try until("first host request") { CaptureHTTP.allRequests.contains { $0.url?.host == "10.0.0.1" } }
        capture.disconnect()
        afterSwitch = true
        try capture.connect(host: "10.0.0.2")
        try until("new host snapshot") { capture.latestLogURL != nil }
        drive(0.45)
        try stop(capture)
        let url: URL = try awaitResult { capture.prepareLogShare(completion: $0) }
        let report = try text(url)
        try require(report.contains("NEW-HOST-ONLY") && !report.contains("OLD-HOST-LATE"), "Old completion cannot overwrite new host data")
        try require(!staleUpdate, "Old callbacks cannot contaminate new UI state")
        // Control commands queued without running the IO queue must retain their order too.
        try capture.connect(host: "10.0.0.3")
        capture.setForeground(false)
        capture.setForeground(true)
        try until("immediate connect/pause/resume host") { CaptureHTTP.allRequests.contains { $0.url?.host == "10.0.0.3" } }
        try stop(capture)
    }

    private static func partialDiagnostic() throws {
        CaptureHTTP.reset { request in
            let url = request.url!
            if url.port == 8889 { return CaptureHTTP.Reply("SCAR-DIAG-PRESERVED\n") }
            if url.path == "/diag" { return CaptureHTTP.Reply("BRIDGE-503-RAW\n", status: 503) }
            if url.path == "/state" { return CaptureHTTP.Reply("<html>TEST-LOGIN-ERROR</html>", mime: "text/html") }
            if url.path == "/logcat" {
                var reply = CaptureHTTP.Reply("")
                reply.error = URLError(.timedOut)
                return reply
            }
            return CaptureHTTP.Reply("BRIDGE-LOG-KEPT\n")
        }
        let capture = engine(try directory())
        capture.context = "ScarLog test-phone-version"
        var collecting = false
        var status = ""
        capture.onUpdate = { update in
            if let value = update.isCollecting { collecting = value }
            if let value = update.status { status = value }
        }
        try capture.collectDiagnostic(host: "10.0.0.4")
        try capture.collectDiagnostic(host: "10.0.0.4")
        try until("partial report") { capture.currentDiagnosticURL != nil && !collecting }
        let count = CaptureHTTP.allRequests.count
        let url: URL = try awaitResult { capture.prepareDiagnosticShare(completion: $0) }
        let report = try text(url)
        try require(count == 5 && CaptureHTTP.allRequests.count == count, "Busy diagnostic cannot duplicate requests; share is local")
        for raw in ["SCAR-DIAG-PRESERVED", "BRIDGE-503-RAW", "TEST-LOGIN-ERROR", "BRIDGE-LOG-KEPT"] {
            try require(report.contains(raw), "Keep each raw body: \(raw)")
        }
        try require(occurrences("Request URL:", in: report) >= 5, "Every segment records request URL")
        try require(occurrences("Phone start ISO:", in: report) >= 5 && occurrences("Phone end ISO:", in: report) >= 5, "Every segment timestamps")
        try require(report.contains("HTTP status: 503") && report.contains("网络失败"), "HTTP and timeout are explicit")
        try require(report.contains("部分诊断：3/5") && status.contains("部分诊断"), "Never classify partial as complete success")
        try require(report.contains("test-phone-version"), "Context in artifact")
        try stop(capture)
    }

    private static func deadlineAndLocalShare() throws {
        CaptureHTTP.reset(standardReply)
        let capture = engine(try directory(), deadline: 0.25)
        try capture.connect(host: "10.0.0.5")
        try until("saved log") { capture.latestLogURL != nil }
        try capture.collectDiagnostic(host: "10.0.0.5")
        try until("first complete diagnostic") { capture.currentDiagnosticURL != nil }
        let old = capture.currentDiagnosticURL!
        let oldBytes = try Data(contentsOf: old)
        CaptureHTTP.reset { request in
            if request.url?.port == 8765 && request.url?.path == "/diag" {
                var reply = CaptureHTTP.Reply(""); reply.neverFinishes = true; return reply
            }
            return standardReply(request)
        }
        let started = Date()
        try capture.collectDiagnostic(host: "10.0.0.5")
        try until("hanging diagnostic request") { CaptureHTTP.activeCount == 1 }
        let count = CaptureHTTP.allRequests.count
        let log: URL = try awaitResult { capture.prepareLogShare(completion: $0) }
        let diagnostic: URL = try awaitResult { capture.prepareDiagnosticShare(completion: $0) }
        let oldAfterShare = try Data(contentsOf: old)
        try require(diagnostic == old && oldAfterShare == oldBytes, "Share old immutable diagnostic while new run waits")
        try require(try text(log).contains("SCAR-FIRST"), "Local log share works during network wait")
        try require(CaptureHTTP.allRequests.count == count, "Neither share starts requests")
        try until("whole-run deadline", timeout: 2) { capture.currentDiagnosticURL != old }
        try require(Date().timeIntervalSince(started) < 1.5, "Whole diagnostic has bounded deadline")
        let partial = try text(capture.currentDiagnosticURL!)
        try require(partial.contains("达到总时限") && occurrences("Request URL:", in: partial) >= 5, "Deadline preserves all uncompleted segment reasons")
        try require(try Data(contentsOf: old) == oldBytes, "New report never mutates old file")
        try stop(capture)
    }

    private static func largeLogAndRestore() throws {
        let directory = try directory()
        let body = "FIRST-EXACT-BYTE\n" + String(repeating: "中文大日志-1234567890\n", count: 100000)
            + String(repeating: "长", count: 30000) + "\nLAST-EXACT-BYTE\n"
        let expected = Data(body.utf8)
        CaptureHTTP.reset { request in
            if request.url?.port == 8889 && request.url?.path == "/log" { return CaptureHTTP.Reply(body) }
            return standardReply(request)
        }
        var capture: DiagnosticsCapture? = engine(directory)
        var preview = ""
        capture!.onUpdate = { update in if let value = update.logPreview { preview = value } }
        try capture!.connect(host: "10.0.0.6")
        try until("large preview") { !preview.isEmpty }
        let rawURL = capture!.latestLogURL!
        try require(try Data(contentsOf: rawURL) == expected, "Downloaded large snapshot bytes preserved exactly")
        try require(preview.utf8.count <= 65536 && preview.split(separator: "\n", omittingEmptySubsequences: false).count <= 500, "Bounded byte and line preview")
        try require(preview.hasSuffix("LAST-EXACT-BYTE\n"), "Preview includes tail")
        let shared: URL = try awaitResult { capture!.prepareLogShare(completion: $0) }
        try require(try Data(contentsOf: shared).range(of: expected) != nil, "Share streams all full bytes")
        capture!.mark("BEFORE-RESTART-STAGE")
        try capture!.collectDiagnostic(host: "10.0.0.6")
        try until("diagnostic saved for recovery") { capture!.currentDiagnosticURL != nil }
        let savedDiagnostic = capture!.currentDiagnosticURL!
        try stop(capture!)
        capture = nil
        let beforeRestore = CaptureHTTP.allRequests.count
        let restored = engine(directory)
        // Bind after init's restoration has had a chance to finish; setter must replay state.
        drive(0.1)
        var replayHasLog = false
        var replayDiagnostic: URL?
        restored.onUpdate = { update in
            replayHasLog = update.hasLog == true
            replayDiagnostic = update.diagnosticReady
        }
        try until("restored replay") { replayHasLog && replayDiagnostic != nil }
        let restoredShare: URL = try awaitResult { restored.prepareLogShare(completion: $0) }
        try require(restored.latestLogURL == rawURL && replayDiagnostic == savedDiagnostic, "Recover known local references")
        try require(try Data(contentsOf: restoredShare).range(of: expected) != nil, "Recovered sharing preserves full log")
        try require(CaptureHTTP.allRequests.count == beforeRestore, "Restore/share must never auto-connect")
        restored.mark("AFTER-RESTART-STAGE")
        try restored.collectDiagnostic(host: "10.0.0.6")
        try until("same-host diagnostic after restart") { restored.currentDiagnosticURL != savedDiagnostic }
        let recoveredDiagnostic = try text(restored.currentDiagnosticURL!)
        try require(recoveredDiagnostic.contains("BEFORE-RESTART-STAGE")
                    && recoveredDiagnostic.contains("AFTER-RESTART-STAGE")
                    && recoveredDiagnostic.contains("RESTART / GAP"), "Restart one-key report retains prior session journal")
        let validReport = restored.currentDiagnosticURL!
        try stop(restored)
        // Remove only the known UUID test fixture, leaving valid journal/diagnostic files in place.
        try FileManager.default.removeItem(at: rawURL)
        let degraded = engine(directory)
        try until("partial file recovery") { degraded.currentDiagnosticURL != nil }
        let available: URL = try awaitResult { degraded.prepareDiagnosticShare(completion: $0) }
        try require(available == validReport && degraded.latestLogURL == nil && degraded.hasLog,
                    "Missing log must not hide remaining journal or finished diagnostic")
        try stop(degraded)
    }

    private static func markerThenHostSwitch() throws {
        CaptureHTTP.reset { request in
            if request.url?.path == "/log" && request.url?.port == 8889 {
                let value = request.url?.host == "10.0.0.12" ? "OLD-SCAR-LATE" : "NEW-SCAR-ONLY"
                return CaptureHTTP.Reply(value + "\n", delay: 0.12)
            }
            return standardReply(request)
        }
        let capture = engine(try directory())
        var status = ""
        capture.onUpdate = { update in if let value = update.status { status = value } }
        try capture.connect(host: "10.0.0.12")
        try until("old host saved") { capture.latestLogURL != nil }
        let oldJournal = capture.latestLogURL!.deletingLastPathComponent().appendingPathComponent("journal.txt")
        let oldLog = capture.latestLogURL!
        capture.mark("STAGE-BEFORE-HOST-SWITCH")
        try capture.connect(host: "10.0.0.13")
        try until("new host saved") { capture.latestLogURL != oldLog }
        drive(0.3)
        try stop(capture)
        let shared: URL = try awaitResult { capture.prepareLogShare(completion: $0) }
        let current = try text(shared)
        try require(try text(oldJournal).contains("STAGE-BEFORE-HOST-SWITCH"), "Marker is written to the session before the queued connect")
        try require(current.contains("NEW-SCAR-ONLY") && !current.contains("OLD-SCAR-LATE")
                    && !current.contains("STAGE-BEFORE-HOST-SWITCH"), "Old marker/poll cannot migrate to new host")
    }

    private static func diagnosticJournalAtFinish() throws {
        CaptureHTTP.reset { request in
            if request.url?.port == 8765 && request.url?.path == "/diag" {
                var reply = CaptureHTTP.Reply("")
                reply.neverFinishes = true
                return reply
            }
            return standardReply(request)
        }
        let capture = engine(try directory())
        try capture.connect(host: "10.0.0.11")
        try until("local Scar before diagnostic") { capture.latestLogURL != nil }
        try capture.collectDiagnostic(host: "10.0.0.11")
        try until("diagnostic is waiting on a hanging segment") {
            CaptureHTTP.allRequests.contains { $0.url?.port == 8765 && $0.url?.path == "/diag" }
        }
        capture.mark("DURING-DIAGNOSTIC-STAGE")
        capture.setForeground(false)
        try until("background partial report") { capture.currentDiagnosticURL != nil }
        let report = try text(capture.currentDiagnosticURL!)
        try require(report.contains("DURING-DIAGNOSTIC-STAGE") && report.contains("GAP-BEGIN"), "Final journal includes markers and pause after collection started")
        try require(report.contains("SCAR-FIRST\nSCAR-LAST\n") && report.contains("Phone file modified ISO:")
                    && report.contains("非本次 /diag 应答"), "Failed network diagnostic still includes same-session local Scar bytes with provenance")
        try require(report.contains("部分诊断：4/5"), "Remaining segments are explicitly incomplete")
        try stop(capture)
    }

    private static func scarRestartArchive() throws {
        let lock = NSLock()
        var revision = 0
        let versions = ["OLD-START\nOLD-END\n", "OLD-START\nOLD-END\nAPPEND-ONLY\n", "REBOOT-NEW\n"]
        CaptureHTTP.reset { request in
            if request.url?.port == 8889 && request.url?.path == "/log" {
                lock.lock(); let index = revision; lock.unlock()
                return CaptureHTTP.Reply(versions[index])
            }
            return standardReply(request)
        }
        let capture = engine(try directory(), scar: 0.04)
        var preview = ""
        capture.onUpdate = { update in if let value = update.logPreview { preview = value } }
        try capture.connect(host: "10.0.0.10")
        try until("initial Scar") { preview.contains("OLD-END") }
        lock.lock(); revision = 1; lock.unlock()
        try until("append growth Scar") { preview.contains("APPEND-ONLY") }
        let parent = capture.latestLogURL!.deletingLastPathComponent()
        let before = try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
        try require(!before.contains { $0.lastPathComponent.hasPrefix("scar-archive-") }, "Append growth must not duplicate full snapshots")
        lock.lock(); revision = 2; lock.unlock()
        try until("restarted Scar") { preview.contains("REBOOT-NEW") }
        try stop(capture)
        let output: URL = try awaitResult { capture.prepareLogShare(completion: $0) }
        let report = try text(output)
        try require(report.contains("OLD-START\nOLD-END\nAPPEND-ONLY\n") && report.contains("REBOOT-NEW"), "Restart must preserve prior complete snapshot in share")
        let after = try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
        try require(after.filter { $0.lastPathComponent.hasPrefix("scar-archive-") }.count == 1, "Only divergent snapshot needs archive")
    }

    private static func fileAndMetadataFailure() throws {
        CaptureHTTP.reset(standardReply)
        let blocked = try directory()
        // A regular file at the capture-root path reliably fails even when the test user is root.
        try Data("not a directory".utf8).write(to: blocked.appendingPathComponent("诊断"))
        let broken = engine(blocked)
        var failure = ""
        broken.onUpdate = { update in if let value = update.status { failure = value } }
        try broken.connect(host: "10.0.0.8")
        try until("file failure") { failure.contains("文件操作失败") }
        try require(!broken.hasLog && CaptureHTTP.allRequests.isEmpty, "Disk setup failure cannot claim success or start network")
        do {
            let _: URL = try awaitResult { broken.prepareLogShare(completion: $0) }
            throw TestFailure.failed("Broken storage shared a file")
        } catch DiagnosticsCapture.CaptureError.noLocalLog { }
        try stop(broken)

        let unsafe = try directory()
        let root = unsafe.appendingPathComponent("诊断")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let metadata = """
        {"version":1,"log":{"session":"../outside","name":"secret.txt","host":"10.0.0.9"},"lastSync":"","scarStatus":"x"}
        """
        try Data(metadata.utf8).write(to: root.appendingPathComponent("latest.json"))
        let guarded = engine(unsafe)
        var rejected = false
        guarded.onUpdate = { update in rejected = rejected || update.status?.contains("索引") == true }
        try until("unsafe metadata rejection") { rejected }
        try require(guarded.latestLogURL == nil && !guarded.hasLog, "Metadata cannot read arbitrary paths")
        try require(CaptureHTTP.allRequests.isEmpty, "Failed restoration does not scan")
        try stop(guarded)
    }
}
