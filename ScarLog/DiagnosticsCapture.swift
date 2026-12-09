import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Incremental UI values. Callbacks are always delivered on the main queue.
struct CaptureUpdate {
    var logPreview: String? = nil
    var status: String? = nil
    var diagnosticPreview: String? = nil
    var diagnosticReady: URL? = nil
    var isCollecting: Bool? = nil
    var lastSync: String? = nil
    var hasLog: Bool? = nil
}

/// Foundation-only capture engine. Public methods do not wait for network or disk IO.
/// Full response bodies live on disk; only bounded previews cross to the main queue.
final class DiagnosticsCapture {
    enum CaptureError: LocalizedError {
        case invalidHost, noLocalLog, noDiagnostic, invalidMetadata, io(String)
        var errorDescription: String? {
            switch self {
            case .invalidHost: return "请输入规范 IPv4 地址（例如 192.168.1.100），不要带端口、空格或网址"
            case .noLocalLog: return "尚无本地日志，请先连接车机或记录阶段"
            case .noDiagnostic: return "尚无已保存的诊断文件"
            case .invalidMetadata: return "上次采集索引无效，未读取索引外的文件"
            case .io(let text): return "文件操作失败：\(text)"
            }
        }
    }

    private struct Reference: Codable {
        var session: String
        var name: String
        var host: String
    }
    private struct Metadata: Codable {
        var version = 1
        var log: Reference?
        var journal: Reference?
        var diagnostic: Reference?
        var lastSync = ""
        var scarStatus = "Scar：尚未同步"
        var hudStatus = "HUD：尚未采样"
    }
    private final class CaptureSession {
        let id: String
        let host: String
        let folder: URL
        var journal: URL { folder.appendingPathComponent("hud-journal.txt") }
        init(id: String, host: String, folder: URL) {
            self.id = id; self.host = host; self.folder = folder
        }
    }
    private struct Endpoint {
        let title: String
        let port: Int
        let path: String
        var isHUD: Bool { path.hasPrefix("/logdump?") }
        func url(_ host: String) -> URL { URL(string: "http://\(host):\(port)\(path)")! }
    }
    private struct ResponseInfo {
        let endpoint: Endpoint
        let url: URL
        let start: String
        let end: String
        let status: Int?
        let result: String
        let success: Bool
        var header: String {
            "\n===== \(endpoint.title) =====\nRequest URL: \(url.absoluteString)\nPhone start ISO: \(start)\nPhone end ISO: \(end)\nHTTP status: \(status.map(String.init) ?? "unavailable")\nResult: \(result)\n----- raw response -----\n"
        }
    }
    private final class DiagnosticRun {
        let id = UUID()
        let epoch: UInt64
        let session: CaptureSession
        let draft: URL
        let destination: URL
        var index = 0
        var failures = 0
        var requestStarted: String?
        init(epoch: UInt64, session: CaptureSession) {
            self.epoch = epoch; self.session = session
            let name = "diagnostic-\(UUID().uuidString).txt"
            destination = session.folder.appendingPathComponent(name)
            draft = session.folder.appendingPathComponent("\(name).partial")
        }
    }
    /// Never follow a redirect to another host/path, scan an address, or accept credentials.
    private final class NetworkPolicy: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let scar = Endpoint(title: "Scar 完整运行日志", port: 8889, path: "/log")
    private static let hud = Endpoint(title: "HUD / Double 系统日志快照", port: 8765,
                                      path: "/logdump?pkg=Double-&n=6000")
    private static let endpoints = [
        hud, // Preserve the short-lived OEM ring before downloading the large Scar report.
        Endpoint(title: "Scar 运行日志 + crash.log + kill.log", port: 8889, path: "/diag"),
        Endpoint(title: "CarDash 桥接诊断", port: 8765, path: "/diag"),
        Endpoint(title: "CarDash 当前状态", port: 8765, path: "/state"),
        Endpoint(title: "CarDash logcat 信号摘要", port: 8765, path: "/logcat"),
        Endpoint(title: "CarDash 桥接日志", port: 8765, path: "/log")
    ]
    private static let notes = """
    采集说明：所有 HTTP 请求均为只读 GET，直接访问用户填写的 IPv4；不扫描网络、不发送 Android 控制命令。
    Scar /log 是车机当前完整缓冲快照，并非无限历史；分享保留收到的全部字节。只有新快照完整保留旧快照作为字节前缀时才直接替换；缩短、重启或缓冲滑动会归档旧快照（可能重叠，不能累加事件数）。归档和旧会话不自动删除。
    HUD /logdump 旧接口只从系统最近 6000 行筛选 Double-（含 Double-HUDData、Double-IPData、CaDouble-）。
    brief 原文没有原车事件时间；手机 ISO 抓取时间不等于事件时刻。每次原始快照独立保留，不按相同文本去重；重复快照可能有重叠，不能据此统计事件次数。
    没有匹配不证明原车没有回包，也可能是日志未打印、权限受限或缓冲已覆盖。HTTP 2xx 也不保证业务 dump 成功。
    iOS 后台会暂停采样；GAP 标记表示未观察区间，恢复后无法补回已被车机覆盖的日志。进程被系统终止时也可能存在未标定的空档。
    预览最多 500 行 / 64 KiB；完整原文在文件中。分享和复制只读取本地文件，采集中仍可分享已有文件。
    """

    private let io = DispatchQueue(label: "ScarLog.capture.io", qos: .utility)
    private let lock = NSLock()
    private let root: URL
    private let scarInterval: TimeInterval
    private let hudInterval: TimeInterval
    private let requestTimeout: TimeInterval
    private let diagnosticTimeout: TimeInterval
    private let network: URLSession
    private let networkPolicy: NetworkPolicy
    // lock-protected public snapshots / cancellation gates; never hold this lock during IO.
    private var callback: ((CaptureUpdate) -> Void)?
    private var snapshot = CaptureUpdate(logPreview: "", status: "尚未连接", diagnosticPreview: "",
                                         isCollecting: false, lastSync: "", hasLog: false)
    private var publicLog: URL?
    private var publicDiagnostic: URL?
    private var connectionEpoch: UInt64 = 0
    private var diagnosticEpoch: UInt64 = 0
    private var contextValue = ""
    // The following state is exclusively owned by io (including URLSession completions).
    private var metadata = Metadata()
    private var active: CaptureSession?
    private var foreground = true
    private var connected = false
    private var controlEpoch: UInt64 = 0 // Epoch of the control command already processed by io.
    private var pausedAt: String?
    private var scarTimer: DispatchSourceTimer?
    private var hudTimer: DispatchSourceTimer?
    private var scarTask: URLSessionDownloadTask?
    private var hudTask: URLSessionDownloadTask?
    private var diagnosticTask: URLSessionDownloadTask?
    private var diagnostic: DiagnosticRun?
    private var diagnosticDeadline: DispatchSourceTimer?
    private var storageWarning: String?

    var onUpdate: ((CaptureUpdate) -> Void)? {
        get { locked { callback } }
        set {
            locked { callback = newValue }
            // Queue behind restoration so a callback bound after init still receives recovered state.
            io.async { [weak self] in self?.replay() }
        }
    }
    var context: String {
        get { locked { contextValue } }
        set { locked { contextValue = newValue } }
    }
    var hasLog: Bool { locked { snapshot.hasLog == true } }
    var latestLogURL: URL? { locked { publicLog } }
    var currentDiagnosticURL: URL? { locked { publicDiagnostic } }

    init(configuration: URLSessionConfiguration = .ephemeral, documentsDirectory: URL? = nil,
         scarInterval: TimeInterval = 2, hudInterval: TimeInterval = 3,
         requestTimeout: TimeInterval = 20, resourceTimeout: TimeInterval = 30,
         diagnosticTimeout: TimeInterval = 60,
         onUpdate: ((CaptureUpdate) -> Void)? = nil) {
        let documents = documentsDirectory ?? FileManager.default.urls(for: .documentDirectory,
                                                                       in: .userDomainMask)[0]
        root = documents.appendingPathComponent("诊断", isDirectory: true)
        self.scarInterval = max(0.01, scarInterval)
        self.hudInterval = max(0.01, hudInterval)
        self.requestTimeout = max(0.05, requestTimeout)
        self.diagnosticTimeout = max(0.05, diagnosticTimeout)
        callback = onUpdate
        let config = configuration.copy() as! URLSessionConfiguration
        config.timeoutIntervalForRequest = max(0.05, requestTimeout)
        config.timeoutIntervalForResource = max(0.05, resourceTimeout)
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpMaximumConnectionsPerHost = 3
        let operations = OperationQueue()
        operations.maxConcurrentOperationCount = 1
        operations.underlyingQueue = io
        networkPolicy = NetworkPolicy()
        network = URLSession(configuration: config, delegate: networkPolicy, delegateQueue: operations)
        io.async { [weak self] in self?.restore() }
    }

    deinit {
        scarTimer?.cancel(); hudTimer?.cancel(); diagnosticDeadline?.cancel()
        network.invalidateAndCancel()
    }

    /// Strict canonical dotted decimal; normalization and remembering the address belong to the UI.
    static func validateHost(_ host: String) throws {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ part in
            !part.isEmpty && part.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
                && (part.count == 1 || part.first != "0")
                && part.count <= 3 && (Int(part).map { $0 <= 255 } ?? false)
        }) else { throw CaptureError.invalidHost }
    }

    func connect(host: String) throws {
        try Self.validateHost(host)
        let epochs = invalidate(connection: true, diagnostics: true)
        io.async { [weak self] in
            guard let self = self else { return }
            self.controlEpoch = epochs.0
            self.stopConnection(reason: "重新连接，结束上一轮采样")
            self.cancelDiagnostic(reason: "连接已更换，诊断中止")
            do {
                let session = try self.makeSession(host: host)
                self.active = session
                self.connected = true
                self.metadata.journal = self.reference(session, "hud-journal.txt")
                self.metadata.scarStatus = "Scar：等待 \(host) 同步（旧快照仍可分享）"
                self.metadata.hudStatus = "HUD：等待首次采样"
                try self.persist()
                self.publish(CaptureUpdate(status: self.status(), hasLog: true), connection: epochs.0)
                if self.foreground { self.startTimers(epoch: epochs.0) }
                else { self.recordGapStart() }
            } catch { self.fileFailure(error, connection: epochs.0) }
        }
    }

    /// Cancels network/timers immediately by epoch, retaining all existing local files.
    func disconnect() {
        let epochs = invalidate(connection: true, diagnostics: true)
        io.async { [weak self] in
            guard let self = self else { return }
            self.controlEpoch = epochs.0
            self.stopConnection(reason: "已断开；本地日志保留，可随时分享")
            self.cancelDiagnostic(reason: "已断开，诊断中止")
            self.publish(CaptureUpdate(status: "已断开；\(self.status())", isCollecting: false),
                         connection: epochs.0)
        }
    }

    func setForeground(_ value: Bool) {
        // Invalidate on BOTH transitions, before any pending main-queue callback can run.
        let epochs = invalidate(connection: true, diagnostics: !value)
        io.async { [weak self] in
            guard let self = self else { return }
            self.controlEpoch = epochs.0
            let changed = self.foreground != value
            self.foreground = value
            self.cancelPolling()
            if !value {
                if changed { self.recordGapStart() }
                self.cancelDiagnostic(reason: "进入后台，诊断中止；尚未收到的段落不可补全")
                self.publish(CaptureUpdate(status: "后台暂停采样（有空档）；\(self.status())",
                                           isCollecting: false), connection: epochs.0)
            } else {
                if let start = self.pausedAt {
                    self.appendEvent("GAP-END: 后台暂停开始 \(start)，现在恢复；此区间没有连续采样")
                    self.pausedAt = nil
                }
                if self.connected { self.startTimers(epoch: epochs.0) }
                self.pumpDiagnostic()
            }
        }
    }

    func mark(_ text: String) {
        io.async { [weak self] in
            guard let self = self else { return }
            // A marker is a durable FIFO action, even when a later control invalidated network callbacks.
            let epoch = self.controlEpoch
            guard self.active != nil else {
                self.publish(CaptureUpdate(status: "请先连接车机或采集一次诊断，再记录阶段")); return
            }
            let bounded = String(text.prefix(2048))
            if self.appendEvent("MARK: \(bounded)") {
                self.publish(CaptureUpdate(status: "阶段已保存；\(self.status())", hasLog: true),
                             connection: epoch)
                if self.connected && self.foreground { self.pollHUD(epoch: epoch) }
            }
        }
    }

    /// May run without connect(). Sequential requests; a second click never starts another run.
    func collectDiagnostic(host: String) throws {
        try Self.validateHost(host)
        let epoch = locked { diagnosticEpoch }
        io.async { [weak self] in
            guard let self = self, self.validDiagnostic(epoch) else { return }
            guard self.diagnostic == nil else {
                self.publish(CaptureUpdate(status: "诊断正在采集；已有本地文件仍可分享")); return
            }
            guard self.foreground else {
                self.publish(CaptureUpdate(status: "请回到前台后再采集诊断")); return
            }
            do {
                let session: CaptureSession
                if let active = self.active, active.host == host { session = active }
                else {
                    session = try self.makeSession(host: host)
                    if !self.connected {
                        self.active = session
                        self.metadata.journal = self.reference(session, "hud-journal.txt")
                        try self.persist()
                    }
                }
                let run = DiagnosticRun(epoch: epoch, session: session)
                try self.createFile(run.draft, text: self.reportHeader(kind: "一键诊断", host: host))
                self.diagnostic = run
                let deadline = DispatchSource.makeTimerSource(queue: self.io)
                deadline.schedule(deadline: .now() + self.diagnosticTimeout)
                deadline.setEventHandler { [weak self, weak run] in
                    guard let self = self, let run = run, self.diagnostic?.id == run.id else { return }
                    self.cancelDiagnostic(reason: "整轮诊断达到总时限（\(self.diagnosticTimeout) 秒），未完成段落已标记")
                }
                self.diagnosticDeadline = deadline
                deadline.resume()
                self.publish(CaptureUpdate(status: "正在采集诊断（逐段保存，已有文件可分享）",
                                           isCollecting: true, hasLog: self.metadata.journal != nil),
                             diagnostic: epoch)
                self.pumpDiagnostic()
            } catch { self.fileFailure(error, diagnostic: epoch) }
        }
    }

    func prepareLogShare(completion: @escaping (Result<URL, Error>) -> Void) {
        io.async { [weak self] in
            guard let self = self else { return }
            do { self.deliver(.success(try self.buildLogShare()), completion) }
            catch { self.deliver(.failure(error), completion) }
        }
    }
    func prepareDiagnosticShare(completion: @escaping (Result<URL, Error>) -> Void) {
        io.async { [weak self] in
            guard let self = self else { return }
            do {
                guard let ref = self.metadata.diagnostic else { throw CaptureError.noDiagnostic }
                // Finished reports have UUID names and are never changed after publication.
                let url = try self.resolve(ref, kind: "diagnostic")
                try self.checkFile(url)
                self.deliver(.success(url), completion)
            } catch { self.deliver(.failure(error), completion) }
        }
    }
    /// Explicit user action only: allocates the full text on IO, then hands it to the clipboard UI.
    func readLogText(completion: @escaping (Result<String, Error>) -> Void) {
        io.async { [weak self] in
            guard let self = self else { return }
            do {
                let url = try self.buildLogShare()
                self.deliver(.success(try String(contentsOf: url, encoding: .utf8)), completion)
            } catch { self.deliver(.failure(error), completion) }
        }
    }
    func readDiagnosticText(completion: @escaping (Result<String, Error>) -> Void) {
        io.async { [weak self] in
            guard let self = self else { return }
            do {
                guard let ref = self.metadata.diagnostic else { throw CaptureError.noDiagnostic }
                let url = try self.resolve(ref, kind: "diagnostic")
                self.deliver(.success(try String(contentsOf: url, encoding: .utf8)), completion)
            } catch { self.deliver(.failure(error), completion) }
        }
    }

    // MARK: - Polling (all operations below run on io)
    private func startTimers(epoch: UInt64) {
        guard validConnection(epoch), connected, foreground else { return }
        cancelPolling()
        scarTimer = timer(every: scarInterval) { [weak self] in self?.pollScar(epoch: epoch) }
        hudTimer = timer(every: hudInterval) { [weak self] in self?.pollHUD(epoch: epoch) }
        pollScar(epoch: epoch); pollHUD(epoch: epoch)
    }
    private func timer(every interval: TimeInterval, action: @escaping () -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: io)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler(handler: action)
        timer.resume()
        return timer
    }
    private func cancelPolling() {
        scarTimer?.cancel(); scarTimer = nil
        hudTimer?.cancel(); hudTimer = nil
        scarTask?.cancel(); scarTask = nil
        hudTask?.cancel(); hudTask = nil
    }
    private func stopConnection(reason: String) {
        cancelPolling()
        if connected { appendEvent("STOP: \(reason)") }
        connected = false
    }
    private func recordGapStart() {
        guard pausedAt == nil else { return }
        pausedAt = iso()
        appendEvent("GAP-BEGIN: iOS 进入后台，停止计时器及请求；开始 \(pausedAt!)")
    }
    private func pollScar(epoch: UInt64) {
        guard validConnection(epoch), connected, foreground, scarTask == nil,
              let session = active else { return }
        let start = iso()
        scarTask = download(Self.scar, host: session.host) { [weak self] file, response, error in
            guard let self = self, self.validConnection(epoch) else { return }
            self.scarTask = nil
            do {
                let info = try self.inspect(Self.scar, host: session.host, start: start,
                                            file: file, response: response, error: error)
                if info.success, let file = file {
                    let destination = session.folder.appendingPathComponent("scar-latest.txt")
                    if let archived = try self.replaceSnapshot(file, at: destination) {
                        try self.append(session.journal, text: "\n[Phone ISO \(self.iso())] Scar 非追加变化，旧完整快照已归档：\(archived.lastPathComponent)；可能重叠，不可累计事件数。\n")
                    }
                    guard self.validConnection(epoch) else { return }
                    self.metadata.log = self.reference(session, "scar-latest.txt")
                    self.metadata.lastSync = info.end
                    self.metadata.scarStatus = "Scar：\(info.end) 已保存完整快照"
                    // Record provenance, not another copy of every Scar snapshot.
                    try self.append(session.journal, text: info.header + "[完整原文存于 scar-latest.txt；随后成功快照会替换此文件]\n")
                    try self.persist()
                    self.locked { self.publicLog = destination }
                    self.publish(CaptureUpdate(logPreview: try self.preview(destination),
                                               status: self.status(), lastSync: info.end, hasLog: true),
                                 connection: epoch)
                } else {
                    self.metadata.scarStatus = "Scar：\(info.result)；保留上次成功快照"
                    try self.appendResponse(info, file: file, to: session.journal)
                    try self.persist()
                    self.publish(CaptureUpdate(status: self.status(), hasLog: true), connection: epoch)
                }
            } catch { self.fileFailure(error, connection: epoch) }
        }
    }
    private func pollHUD(epoch: UInt64) {
        guard validConnection(epoch), connected, foreground, hudTask == nil,
              let session = active else { return }
        if let run = diagnostic, run.index < Self.endpoints.count,
           Self.endpoints[run.index].isHUD { return }
        let start = iso()
        hudTask = download(Self.hud, host: session.host) { [weak self] file, response, error in
            guard let self = self, self.validConnection(epoch) else { return }
            self.hudTask = nil
            do {
                let info = try self.inspect(Self.hud, host: session.host, start: start,
                                            file: file, response: response, error: error)
                // Intentionally append every snapshot, including repeated identical brief text.
                try self.appendResponse(info, file: file, to: session.journal)
                self.metadata.hudStatus = "HUD：\(info.result)（手机 \(info.end)）"
                try self.persist()
                self.publish(CaptureUpdate(status: self.status(), hasLog: true), connection: epoch)
            } catch { self.fileFailure(error, connection: epoch) }
            self.pumpDiagnostic()
        }
    }

    private func pumpDiagnostic() {
        guard let run = diagnostic, validDiagnostic(run.epoch), diagnosticTask == nil else { return }
        guard run.index < Self.endpoints.count else { finishDiagnostic(run); return }
        let endpoint = Self.endpoints[run.index]
        // A pending diagnostic HUD request gets the next slot after an existing poll completes.
        if endpoint.isHUD && hudTask != nil { return }
        let start = iso()
        run.requestStarted = start
        diagnosticTask = download(endpoint, host: run.session.host) { [weak self, weak run] file, response, error in
            guard let self = self, let run = run, self.validDiagnostic(run.epoch),
                  self.diagnostic?.id == run.id else { return }
            self.diagnosticTask = nil
            do {
                let info = try self.inspect(endpoint, host: run.session.host, start: start,
                                            file: file, response: response, error: error)
                try self.appendResponse(info, file: file, to: run.draft)
                if endpoint.isHUD {
                    try self.appendResponse(info, file: file, to: run.session.journal)
                    if self.active?.id == run.session.id {
                        self.metadata.hudStatus = "HUD：\(info.result)（手机 \(info.end)）"
                        try self.persist()
                    }
                }
                if !info.success { run.failures += 1 }
                run.requestStarted = nil
                run.index += 1
                self.pumpDiagnostic()
            } catch {
                self.diagnostic = nil
                self.diagnosticDeadline?.cancel(); self.diagnosticDeadline = nil
                self.fileFailure(error, diagnostic: run.epoch)
            }
        }
    }
    private func cancelDiagnostic(reason: String) {
        diagnosticTask?.cancel(); diagnosticTask = nil
        diagnosticDeadline?.cancel(); diagnosticDeadline = nil
        guard let run = diagnostic else { return }
        do {
            while run.index < Self.endpoints.count {
                let endpoint = Self.endpoints[run.index]
                let info = ResponseInfo(endpoint: endpoint, url: endpoint.url(run.session.host),
                                        start: run.requestStarted ?? "未请求", end: iso(), status: nil,
                                        result: reason, success: false)
                try appendResponse(info, file: nil, to: run.draft)
                run.failures += 1; run.index += 1; run.requestStarted = nil
            }
            // Publish a usable partial report; never erase an older completed report on failure.
            finishDiagnostic(run, cancellation: true)
        } catch { diagnostic = nil; fileFailure(error) }
    }
    private func finishDiagnostic(_ run: DiagnosticRun, cancellation: Bool = false) {
        diagnosticDeadline?.cancel(); diagnosticDeadline = nil
        do {
            let summary = run.failures == 0
                ? "全部 \(Self.endpoints.count) 段已收到；仍受上述接口范围限制，不保证定位所有问题"
                : "部分诊断：\(run.failures)/\(Self.endpoints.count) 段失败、无匹配或未完成；已保留其余原文"
            try appendArchives(in: run.session.folder, host: run.session.host, to: run.draft)
            let localLog = run.session.folder.appendingPathComponent("scar-latest.txt")
            if FileManager.default.fileExists(atPath: localLog.path) {
                try checkFile(localLog)
                let savedAt = try localLog.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                try append(run.draft, text: "\n===== 本轮已保存 Scar 完整快照（Host: \(run.session.host)） =====\n来源：上次成功 /log 轮询保存，非本次 /diag 应答；可能与网络段重叠。\nPhone file modified ISO: \(savedAt.map { iso($0) } ?? "unknown")\n")
                try copyBytes(localLog, to: run.draft)
                try append(run.draft, text: "\n===== 本地 Scar 快照结束 =====\n")
            } else {
                try append(run.draft, text: "\n[本轮没有已保存的 Scar /log 完整快照；未混入其它会话或 host 的文件]\n")
            }
            try append(run.draft, text: "\n===== 本轮 journal 截至 \(iso())（Host: \(run.session.host)） =====\n包含诊断期间的采样/阶段/GAP/STOP；与上方 HUD 单段可能重叠，不能累加事件数。\n")
            try copyBytes(run.session.journal, to: run.draft)
            try append(run.draft, text: "\n===== 采集结果 =====\n\(summary)\nPhone finished ISO: \(iso())\n")
            try FileManager.default.moveItem(at: run.draft, to: run.destination)
            metadata.diagnostic = reference(run.session, run.destination.lastPathComponent)
            try persist()
            diagnostic = nil
            let preview = try self.preview(run.destination)
            locked { publicDiagnostic = run.destination }
            publish(CaptureUpdate(status: summary, diagnosticPreview: preview,
                                  diagnosticReady: run.destination, isCollecting: false),
                    diagnostic: cancellation ? nil : run.epoch)
        } catch { diagnostic = nil; fileFailure(error) }
    }

    private func download(_ endpoint: Endpoint, host: String,
                          completion: @escaping (URL?, URLResponse?, Error?) -> Void) -> URLSessionDownloadTask {
        var request = URLRequest(url: endpoint.url(host))
        request.httpMethod = "GET"
        request.timeoutInterval = requestTimeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("text/plain, application/json", forHTTPHeaderField: "Accept")
        let task = network.downloadTask(with: request, completionHandler: completion)
        task.resume()
        return task
    }

    private func inspect(_ endpoint: Endpoint, host: String, start: String, file: URL?,
                         response: URLResponse?, error: Error?) throws -> ResponseInfo {
        let http = response as? HTTPURLResponse
        let status = http?.statusCode
        var success = true
        var result = "已保存原文"
        let prefix: String
        if let file = file {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            prefix = String(decoding: try handle.read(upToCount: 65536) ?? Data(), as: UTF8.self)
        } else { prefix = "" }
        let lower = prefix.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let error = error { success = false; result = "网络失败：\(error.localizedDescription)" }
        else if status == nil { success = false; result = "缺少 HTTP 响应" }
        else if !(200...299).contains(status!) { success = false; result = "HTTP \(status!) 非成功响应" }
        else if file == nil { success = false; result = "响应没有可保存文件" }
        else if http?.mimeType?.lowercased() == "text/html" || lower.hasPrefix("<!doctype html")
                    || lower.hasPrefix("<html") { success = false; result = "收到 HTML 错误页，非日志" }
        else if lower == "not found" || lower.hasPrefix("404 not found") {
            success = false; result = "接口不存在（原文已保留）"
        } else if endpoint.isHUD {
            if prefix.contains("dump logcat 失败") || lower.contains("permission denied") {
                success = false; result = "系统日志 dump 失败（原文已保留）"
            } else if prefix.contains("没有匹配") || prefix.contains("共 0 行") {
                success = false; result = "没有匹配（不代表原车无回包；原文已保留）"
            } else if !prefix.hasPrefix("logcat 中匹配 \"Double-\" 的行：共 ") {
                success = false; result = "无法确认旧 logdump 响应格式（原文已保留）"
            }
        } else if prefix.isEmpty { success = false; result = "空响应（原文已保留）" }
        else if endpoint.path == "/logcat" && prefix.contains("监听未启动") {
            success = false; result = "logcat 监听未启动（原文已保留）"
        }
        return ResponseInfo(endpoint: endpoint, url: endpoint.url(host), start: start, end: iso(),
                            status: status, result: result, success: success)
    }

    // MARK: - Streaming files and safe restoration
    private func makeSession(host: String) throws -> CaptureSession {
        let id = UUID().uuidString
        let folder = root.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let session = CaptureSession(id: id, host: host, folder: folder)
        try createFile(session.journal, text: reportHeader(kind: "本轮 HUD 采样记录", host: host))
        return session
    }
    private func reference(_ session: CaptureSession, _ name: String) -> Reference {
        Reference(session: session.id, name: name, host: session.host)
    }
    private func reportHeader(kind: String, host: String) -> String {
        "ScarLog \(kind)\nPhone created ISO: \(iso())\nHost: \(host)\nContext: \(context)\n\n\(Self.notes)\n"
    }
    private func createFile(_ url: URL, text: String) throws {
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw CaptureError.io("目标文件已存在：\(url.lastPathComponent)")
        }
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CaptureError.io("无法创建 \(url.lastPathComponent)")
        }
        try append(url, text: text)
    }
    private func append(_ url: URL, text: String) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }
    private func copyBytes(_ source: URL, to destination: URL) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        try output.seekToEnd()
        while let chunk = try input.read(upToCount: 65536), !chunk.isEmpty {
            try output.write(contentsOf: chunk)
        }
    }
    private func appendResponse(_ info: ResponseInfo, file: URL?, to destination: URL) throws {
        try append(destination, text: info.header)
        if let file = file { try copyBytes(file, to: destination) }
        else { try append(destination, text: "[无响应正文]\n") }
        try append(destination, text: "\n----- end raw response -----\n")
    }
    /// Exact streamed prefix comparison avoids losing earlier received bytes on ring rollover/restart.
    /// Append-only growth reuses the latest snapshot; divergent snapshots are retained once, by rename.
    private func replaceSnapshot(_ source: URL, at destination: URL) throws -> URL? {
        let folder = destination.deletingLastPathComponent()
        let staging = folder.appendingPathComponent("scar-\(UUID().uuidString).tmp")
        try FileManager.default.copyItem(at: source, to: staging)
        var archive: URL?
        if FileManager.default.fileExists(atPath: destination.path) {
            if try !isPrefix(destination, of: staging) {
                archive = folder.appendingPathComponent("scar-archive-\(UUID().uuidString).txt")
            }
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: staging,
                backupItemName: archive?.lastPathComponent, options: .withoutDeletingBackupItem)
        } else { try FileManager.default.moveItem(at: staging, to: destination) }
        return archive
    }
    private func isPrefix(_ previous: URL, of incoming: URL) throws -> Bool {
        let old = try FileHandle(forReadingFrom: previous)
        defer { try? old.close() }
        let new = try FileHandle(forReadingFrom: incoming)
        defer { try? new.close() }
        if try old.seekToEnd() > new.seekToEnd() { return false }
        try old.seek(toOffset: 0)
        try new.seek(toOffset: 0)
        while let before = try old.read(upToCount: 65536), !before.isEmpty {
            guard let after = try new.read(upToCount: before.count), before == after else { return false }
        }
        return true
    }
    private func appendArchives(in folder: URL, host: String, to destination: URL) throws {
        let files = try FileManager.default.contentsOfDirectory(at: folder,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = file.lastPathComponent
            guard name.hasPrefix("scar-archive-"), name.hasSuffix(".txt") else { continue }
            let id = String(name.dropFirst("scar-archive-".count).dropLast(4))
            guard UUID(uuidString: id)?.uuidString == id else { continue }
            try checkFile(file)
            try append(destination, text: "\n===== Scar 保全快照 \(name)（Host: \(host)，可能重叠） =====\n")
            try copyBytes(file, to: destination)
            try append(destination, text: "\n===== 保全快照结束 =====\n")
        }
    }
    @discardableResult private func appendEvent(_ event: String) -> Bool {
        guard let session = active else { return false }
        do {
            try append(session.journal, text: "\n[Phone ISO \(iso())] Host: \(session.host) \(event)\n")
            return true
        } catch { fileFailure(error); return false }
    }
    private func appendLocalJournal(to destination: URL) throws {
        if let ref = metadata.journal {
            try append(destination, text: "\n===== 本地本轮 journal（Host: \(ref.host)，此刻快照） =====\n")
            try copyBytes(resolve(ref, kind: "journal"), to: destination)
        }
    }
    private func buildLogShare() throws -> URL {
        guard metadata.log != nil || metadata.journal != nil else { throw CaptureError.noLocalLog }
        let folder = root.appendingPathComponent("Shares", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = "scar-log-\(UUID().uuidString).txt"
        let partial = folder.appendingPathComponent("\(name).partial")
        let destination = folder.appendingPathComponent(name)
        try createFile(partial, text: reportHeader(kind: "本地日志分享", host: active?.host ?? metadata.journal?.host ?? metadata.log?.host ?? "unknown"))
        try append(partial, text: "\n状态：\(status())\n最近 Scar 成功时间：\(metadata.lastSync)\n")
        if let ref = metadata.log {
            let source = try resolve(ref, kind: "log")
            try appendArchives(in: source.deletingLastPathComponent(), host: ref.host, to: partial)
            try append(partial, text: "\n===== 最近成功 Scar 完整快照（Host: \(ref.host)） =====\n")
            try copyBytes(source, to: partial)
            try append(partial, text: "\n===== Scar 快照结束 =====\n")
        } else { try append(partial, text: "\n[尚未收到成功的 Scar 完整日志；以下保留本轮 HUD/错误/阶段记录]\n") }
        try appendLocalJournal(to: partial)
        try FileManager.default.moveItem(at: partial, to: destination)
        return destination
    }
    /// Bounded byte tail first, then line tail. Handles a single multi-megabyte line without growth.
    private func preview(_ url: URL) throws -> String {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let length = try input.seekToEnd()
        let limit: UInt64 = 65536
        try input.seek(toOffset: length > limit ? length - limit : 0)
        var bytes = try input.read(upToCount: Int(limit)) ?? Data()
        // The tail may begin within a UTF-8 scalar. Drop only continuation bytes at this boundary.
        if length > limit {
            while let first = bytes.first, first & 0xC0 == 0x80 { bytes.removeFirst() }
        }
        var result = String(decoding: bytes, as: UTF8.self)
        let lines = result.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count > 500 { result = lines.suffix(500).joined(separator: "\n") }
        // Malformed UTF-8 replacement characters can expand; never publish more than 64 KiB.
        if result.utf8.count > Int(limit) {
            var tail = Array(result.utf8.suffix(Int(limit)))
            while let first = tail.first, first & 0xC0 == 0x80 { tail.removeFirst() }
            result = String(decoding: tail, as: UTF8.self)
        }
        return result
    }
    private func persist() throws {
        let data = try JSONEncoder().encode(metadata)
        try data.write(to: root.appendingPathComponent("latest.json"), options: .atomic)
    }
    private func checkFile(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw CaptureError.invalidMetadata
        }
    }
    private func resolve(_ ref: Reference, kind: String) throws -> URL {
        guard let uuid = UUID(uuidString: ref.session), uuid.uuidString == ref.session else {
            throw CaptureError.invalidMetadata
        }
        try Self.validateHost(ref.host)
        let goodName: Bool
        if kind == "log" { goodName = ref.name == "scar-latest.txt" }
        else if kind == "journal" { goodName = ref.name == "hud-journal.txt" }
        else {
            let prefix = "diagnostic-"
            let suffix = ".txt"
            let middle = ref.name.hasPrefix(prefix) && ref.name.hasSuffix(suffix)
                ? String(ref.name.dropFirst(prefix.count).dropLast(suffix.count)) : ""
            goodName = UUID(uuidString: middle)?.uuidString == middle
        }
        guard goodName else { throw CaptureError.invalidMetadata }
        let folder = root.appendingPathComponent(ref.session, isDirectory: true)
        let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw CaptureError.invalidMetadata
        }
        let url = folder.appendingPathComponent(ref.name)
        try checkFile(url)
        return url
    }
    private func restore() {
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let rootValues = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard rootValues.isDirectory == true, rootValues.isSymbolicLink != true else {
                throw CaptureError.invalidMetadata
            }
            let index = root.appendingPathComponent("latest.json")
            guard FileManager.default.fileExists(atPath: index.path) else { replay(); return }
            try checkFile(index)
            let handle = try FileHandle(forReadingFrom: index)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: 16385) ?? Data()
            guard data.count <= 16384 else { throw CaptureError.invalidMetadata }
            var restored = try JSONDecoder().decode(Metadata.self, from: data)
            guard restored.version == 1 else { throw CaptureError.invalidMetadata }
            var warnings: [String] = []
            func recover(_ ref: Reference?, kind: String) -> URL? {
                do { return try ref.map { try resolve($0, kind: kind) } }
                catch { warnings.append("\(kind)：\(error.localizedDescription)"); return nil }
            }
            let log = recover(restored.log, kind: "log")
            let journal = recover(restored.journal, kind: "journal")
            let diag = recover(restored.diagnostic, kind: "diagnostic")
            if log == nil { restored.log = nil }
            if journal == nil { restored.journal = nil }
            if diag == nil { restored.diagnostic = nil }
            if !warnings.isEmpty { storageWarning = "部分本地文件未能恢复：" + warnings.joined(separator: "；") }
            let logPreview = try (log ?? journal).map { try preview($0) } ?? ""
            let diagPreview = try diag.map { try preview($0) } ?? ""
            metadata = restored
            if let ref = restored.journal, let journal = journal {
                active = CaptureSession(id: ref.session, host: ref.host, folder: journal.deletingLastPathComponent())
                try append(journal, text: "\n[Phone ISO \(iso())] Host: \(ref.host) RESTART / GAP: App 重新打开；前次结束至今没有连续采样，未自动连接。\n")
            }
            locked { publicLog = log; publicDiagnostic = diag }
            publish(CaptureUpdate(logPreview: logPreview, status: "已恢复上次本地文件（未自动连接）；\(status())",
                                  diagnosticPreview: diagPreview, diagnosticReady: diag,
                                  isCollecting: false, lastSync: metadata.lastSync,
                                  hasLog: log != nil || journal != nil))
        } catch { fileFailure(error) }
    }

    // MARK: - Small synchronized snapshots / generation fencing
    @discardableResult private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }; return body()
    }
    private func invalidate(connection: Bool, diagnostics: Bool) -> (UInt64, UInt64) {
        locked {
            if connection { connectionEpoch &+= 1 }
            if diagnostics { diagnosticEpoch &+= 1 }
            return (connectionEpoch, diagnosticEpoch)
        }
    }
    private func validConnection(_ epoch: UInt64) -> Bool { locked { connectionEpoch == epoch } }
    private func validDiagnostic(_ epoch: UInt64) -> Bool { locked { diagnosticEpoch == epoch } }
    private func status() -> String {
        let basic = "\(metadata.scarStatus)\n\(metadata.hudStatus)"
        return storageWarning.map { "\(basic)\n\($0)" } ?? basic
    }
    private func fileFailure(_ error: Error, connection: UInt64? = nil, diagnostic: UInt64? = nil) {
        storageWarning = "文件操作失败，未标为成功：\(error.localizedDescription)"
        publish(CaptureUpdate(status: status(),
                              isCollecting: self.diagnostic != nil),
                connection: connection, diagnostic: diagnostic)
    }
    private func publish(_ update: CaptureUpdate, connection: UInt64? = nil, diagnostic: UInt64? = nil) {
        if let connection = connection, !validConnection(connection) { return }
        if let diagnostic = diagnostic, !validDiagnostic(diagnostic) { return }
        locked {
            if let value = update.logPreview { snapshot.logPreview = value }
            if let value = update.status { snapshot.status = value }
            if let value = update.diagnosticPreview { snapshot.diagnosticPreview = value }
            if let value = update.diagnosticReady { snapshot.diagnosticReady = value }
            if let value = update.isCollecting { snapshot.isCollecting = value }
            if let value = update.lastSync { snapshot.lastSync = value }
            if let value = update.hasLog { snapshot.hasLog = value }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if let connection = connection, !self.validConnection(connection) { return }
            if let diagnostic = diagnostic, !self.validDiagnostic(diagnostic) { return }
            self.locked { self.callback }?(update)
        }
    }
    private func replay() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let pair = self.locked { (self.callback, self.snapshot) }
            pair.0?(pair.1)
        }
    }
    private func deliver<T>(_ result: Result<T, Error>, _ completion: @escaping (Result<T, Error>) -> Void) {
        DispatchQueue.main.async { completion(result) }
    }
    private func iso(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}
