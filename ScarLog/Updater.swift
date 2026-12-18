import Foundation
import CryptoKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit
#endif

/// Worker 清单保留原有字段；旧清单可解码，但下载必须有有效的 size 与 md5。
struct UpdateInfo: Codable, Equatable {
    var version: String
    var url: String
    var size: Int64?
    var notes: String?
    var md5: String? = nil
}

enum UpdateFailure: Error, LocalizedError, Equatable {
    case invalidConfiguration, invalidManifest, invalidURL, invalidResponse
    case httpStatus(Int), transport, manifestTooLarge, sizeMismatch, md5Mismatch, saveFailed, busy

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration: return "更新地址配置无效"
        case .invalidManifest: return "更新清单无效或缺少完整校验信息"
        case .invalidURL: return "更新地址无效"
        case .invalidResponse: return "更新服务返回异常"
        case .httpStatus(let code): return "更新服务返回 HTTP \(code)"
        case .transport: return "更新连接失败，请稍后重试"
        case .manifestTooLarge: return "更新清单过大"
        case .sizeMismatch: return "安装包大小校验失败"
        case .md5Mismatch: return "安装包 MD5 校验失败"
        case .saveFailed: return "安装包保存失败"
        case .busy: return "更新任务正在进行"
        }
    }
}

/// 只向固定 HTTPS Worker 发送读取密钥，不随重定向访问其他站点。
struct UpdateEndpoint {
    static let host = "update.fanxia.icu"
    static let manifestPath = "/scar-ios-update.json"
    static let packagePath = "/scar/ScarLog.ipa"
    static let maximumPackageBytes: Int64 = 512 * 1024 * 1024
    static let production = UpdateEndpoint(readToken: "3v9cg4TNFHiHllX-eZKbAE7ykU9KuyukJuzaxHNcpJGSVk6P")
    let readToken: String

    func manifestURL() throws -> URL {
        guard !readToken.isEmpty else { throw UpdateFailure.invalidConfiguration }
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = Self.host
        parts.path = Self.manifestPath
        parts.queryItems = [URLQueryItem(name: "k", value: readToken)]
        guard let url = parts.url else { throw UpdateFailure.invalidConfiguration }
        return url
    }

    func packageURL(for info: UpdateInfo) throws -> URL {
        guard UpdateClient.versionParts(info.version) != nil,
              let size = info.size, size > 0, size <= Self.maximumPackageBytes,
              let md5 = info.md5, md5.utf8.count == 32,
              md5.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
        else { throw UpdateFailure.invalidManifest }
        guard let parts = URLComponents(string: info.url), parts.scheme == "https",
              parts.host?.lowercased() == Self.host, parts.port == nil,
              parts.user == nil, parts.password == nil, parts.fragment == nil,
              parts.percentEncodedPath == Self.packagePath, let url = parts.url,
              !readToken.isEmpty else { throw UpdateFailure.invalidURL }
        let query = parts.queryItems ?? []
        guard query.count >= 1, query.count <= 2,
              query.filter({ $0.name == "k" }).count == 1,
              query.first(where: { $0.name == "k" })?.value == readToken,
              query.allSatisfy({ $0.name == "k" || $0.name == "v" }),
              query.filter({ $0.name == "v" }).count <= 1 else { throw UpdateFailure.invalidURL }
        if let version = query.first(where: { $0.name == "v" }) {
            guard let value = version.value, !value.isEmpty, value.utf8.count <= 128,
                  value.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) })
            else { throw UpdateFailure.invalidURL }
        }
        // Keep the publisher's k/v query exactly; do not reconstruct or strip it.
        return url
    }
}

/// Foundation/CryptoKit core compiled and executed directly by the macOS CI tests.
/// All mutable transfer state belongs to one delegate queue; completions are on main.
final class UpdateClient {
    typealias ManifestCompletion = (Result<UpdateInfo, UpdateFailure>) -> Void
    typealias DownloadCompletion = (Result<URL, UpdateFailure>) -> Void
    private static let maximumManifestBytes = 64 * 1024
    private static let rangeConcurrency = 6
    private static let maximumRangeRetries = 3
    private let endpoint: UpdateEndpoint
    private let directory: URL
    private let queue: OperationQueue
    private let delegate: UpdateSessionDelegate
    private var session: URLSession!
    private var manifest: ManifestTransfer?
    private var package: PackageTransfer?

    private final class ManifestTransfer {
        let task: URLSessionDataTask
        let completion: ManifestCompletion
        var accepted = false
        var bytes = Data()
        init(task: URLSessionDataTask, completion: @escaping ManifestCompletion) {
            self.task = task; self.completion = completion
        }
    }

    private final class PackageTransfer {
        let url: URL
        let expectedInfo: UpdateInfo
        let stagingURL: URL
        let completion: DownloadCompletion
        var handle: FileHandle?
        let partSize: Int64
        let partCount: Int
        var segments: [Int: PackageSegment] = [:]
        var completedSegments: Set<Int> = []
        var rangeSupported = false
        var fallback = false

        init(url: URL, expectedInfo: UpdateInfo, stagingURL: URL, handle: FileHandle,
             partSize: Int64, partCount: Int, completion: @escaping DownloadCompletion) {
            self.url = url; self.expectedInfo = expectedInfo; self.stagingURL = stagingURL
            self.handle = handle; self.partSize = partSize; self.partCount = partCount
            self.completion = completion
        }
    }

    private final class PackageSegment {
        var task: URLSessionDataTask
        let index: Int
        let start: Int64
        let end: Int64
        var received: Int64 = 0
        var retries = 0
        var accepted = false
        var fallback = false

        init(task: URLSessionDataTask, index: Int, start: Int64, end: Int64) {
            self.task = task; self.index = index; self.start = start; self.end = end
        }
        var length: Int64 { end - start + 1 }
    }

    init(endpoint: UpdateEndpoint = .production, directory: URL,
         configuration: URLSessionConfiguration = .ephemeral) {
        self.endpoint = endpoint; self.directory = directory
        queue = OperationQueue()
        queue.name = "ScarLog.Updater"
        queue.maxConcurrentOperationCount = 1
        configuration.httpMaximumConnectionsPerHost = Self.rangeConcurrency
        delegate = UpdateSessionDelegate()
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 600
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        delegate.owner = self
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
    }

    deinit { session?.invalidateAndCancel() }

    static func versionParts(_ version: String) -> [UInt64]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count), parts.allSatisfy({
            !$0.isEmpty && $0.utf8.count <= 9 && $0.utf8.allSatisfy({ (48...57).contains($0) })
        }) else { return nil }
        let numbers = parts.compactMap { UInt64($0) }
        return numbers.count == parts.count ? numbers : nil
    }

    static func isNewer(_ remote: String, than local: String) -> Bool {
        guard let r = versionParts(remote), let l = versionParts(local) else { return false }
        for index in 0..<max(r.count, l.count) {
            let rv = index < r.count ? r[index] : 0
            let lv = index < l.count ? l[index] : 0
            if rv != lv { return rv > lv }
        }
        return false
    }

    private static func request(_ url: URL, timeout: TimeInterval, range: String? = nil) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let range { request.setValue(range, forHTTPHeaderField: "Range") }
        return request
    }

    private func deliver<Value>(_ result: Result<Value, UpdateFailure>,
                                to completion: @escaping (Result<Value, UpdateFailure>) -> Void) {
        DispatchQueue.main.async { completion(result) }
    }

    func check(completion: @escaping ManifestCompletion) {
        queue.addOperation { [weak self] in
            guard let self else { return }
            guard self.manifest == nil else { self.deliver(.failure(.busy), to: completion); return }
            do {
                let task = self.session.dataTask(with: Self.request(try self.endpoint.manifestURL(), timeout: 15))
                self.manifest = ManifestTransfer(task: task, completion: completion)
                task.resume()
            } catch { self.deliver(.failure(.invalidConfiguration), to: completion) }
        }
    }

    func download(_ expectedInfo: UpdateInfo, completion: @escaping DownloadCompletion) {
        queue.addOperation { [weak self] in
            guard let self else { return }
            guard self.package == nil else { self.deliver(.failure(.busy), to: completion); return }
            do {
                let url = try self.endpoint.packageURL(for: expectedInfo)
                try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
                let staging = self.directory.appendingPathComponent(".ScarLog-\(UUID().uuidString).part")
                guard FileManager.default.createFile(atPath: staging.path, contents: nil) else { throw UpdateFailure.saveFailed }
                let handle: FileHandle
                do { handle = try FileHandle(forWritingTo: staging) }
                catch { try? FileManager.default.removeItem(at: staging); throw UpdateFailure.saveFailed }
                guard let size = expectedInfo.size, size > 0 else {
                    try? handle.close(); try? FileManager.default.removeItem(at: staging)
                    throw UpdateFailure.invalidManifest
                }
                do { try handle.truncate(atOffset: UInt64(size)) }
                catch {
                    try? handle.close(); try? FileManager.default.removeItem(at: staging)
                    throw UpdateFailure.saveFailed
                }
                let partSize = (size + Int64(Self.rangeConcurrency) - 1) / Int64(Self.rangeConcurrency)
                let partCount = Int((size + partSize - 1) / partSize)
                let transfer = PackageTransfer(url: url, expectedInfo: expectedInfo, stagingURL: staging,
                                               handle: handle, partSize: partSize, partCount: partCount,
                                               completion: completion)
                let end = min(size - 1, partSize - 1)
                let task = self.session.dataTask(with: Self.request(url, timeout: 60,
                                                                   range: "bytes=0-\(end)"))
                transfer.segments[task.taskIdentifier] = PackageSegment(task: task, index: 0, start: 0, end: end)
                self.package = transfer
                task.resume()
            } catch let error as UpdateFailure { self.deliver(.failure(error), to: completion) }
            catch { self.deliver(.failure(.saveFailed), to: completion) }
        }
    }

    fileprivate func received(_ response: URLResponse, task: URLSessionDataTask,
                              completion: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let current = manifest, current.task === task {
            guard let http = response as? HTTPURLResponse else {
                completion(.cancel); finishManifest(.failure(.invalidResponse)); return
            }
            guard http.statusCode == 200 else {
                completion(.cancel); finishManifest(.failure(.httpStatus(http.statusCode))); return
            }
            guard http.url == task.originalRequest?.url else {
                completion(.cancel); finishManifest(.failure(.invalidResponse)); return
            }
            current.accepted = true
            completion(.allow)
            return
        }

        guard let current = package,
              let segment = current.segments[task.taskIdentifier], segment.task === task,
              let size = current.expectedInfo.size,
              let http = response as? HTTPURLResponse,
              http.url == current.url else {
            completion(.cancel)
            if let current = package, let segment = current.segments[task.taskIdentifier] {
                retryPackageSegment(segment, failure: .invalidResponse)
            }
            return
        }

        if segment.index == 0 && !current.rangeSupported && http.statusCode == 200 {
            guard hasContentLength(http, equal: size) else {
                completion(.cancel); retryPackageSegment(segment, failure: .sizeMismatch); return
            }
            segment.fallback = true; segment.accepted = true; current.fallback = true
            completion(.allow)
            return
        }

        guard http.statusCode == 206 else {
            completion(.cancel); retryPackageSegment(segment, failure: .httpStatus(http.statusCode)); return
        }
        guard hasContentRange(http.value(forHTTPHeaderField: "Content-Range"),
                              start: segment.start, end: segment.end, total: size),
              hasContentLength(http, equal: segment.length) else {
            completion(.cancel); retryPackageSegment(segment, failure: .invalidResponse); return
        }

        segment.accepted = true
        let startsRemaining = segment.index == 0 && !current.rangeSupported
        if startsRemaining { current.rangeSupported = true }
        completion(.allow)
        if startsRemaining { startRemainingSegments(current) }
    }

    fileprivate func received(_ data: Data, task: URLSessionDataTask) {
        if let current = manifest, current.task === task, current.accepted {
            guard data.count <= Self.maximumManifestBytes - current.bytes.count else {
                task.cancel(); finishManifest(.failure(.manifestTooLarge)); return
            }
            current.bytes.append(data)
        } else if let current = package,
                  let segment = current.segments[task.taskIdentifier], segment.task === task,
                  segment.accepted, let handle = current.handle,
                  let expectedSize = current.expectedInfo.size {
            let expected = segment.fallback ? expectedSize : segment.length
            guard Int64(data.count) <= expected - segment.received else {
                retryPackageSegment(segment, failure: .sizeMismatch); return
            }
            do {
                let offset = segment.fallback ? segment.received : segment.start + segment.received
                try handle.seek(toOffset: UInt64(offset))
                try handle.write(contentsOf: data)
                segment.received += Int64(data.count)
            } catch { failPackage(.saveFailed) }
        }
    }

    fileprivate func completed(_ task: URLSessionTask, error: Error?) {
        if let current = manifest, current.task === task {
            guard error == nil else { finishManifest(.failure(.transport)); return }
            guard current.accepted else { finishManifest(.failure(.invalidResponse)); return }
            do {
                let info = try JSONDecoder().decode(UpdateInfo.self, from: current.bytes)
                _ = try endpoint.packageURL(for: info)
                finishManifest(.success(info))
            } catch let failure as UpdateFailure { finishManifest(.failure(failure)) }
            catch { finishManifest(.failure(.invalidManifest)) }
        } else if let current = package,
                  let segment = current.segments[task.taskIdentifier], segment.task === task {
            guard error == nil else { retryPackageSegment(segment, failure: .transport); return }
            guard segment.accepted else { retryPackageSegment(segment, failure: .invalidResponse); return }
            let expected = segment.fallback ? current.expectedInfo.size ?? 0 : segment.length
            guard segment.received == expected else {
                retryPackageSegment(segment, failure: .sizeMismatch); return
            }
            current.segments.removeValue(forKey: task.taskIdentifier)
            if segment.fallback {
                current.completedSegments.insert(0)
            } else {
                current.completedSegments.insert(segment.index)
            }
            if current.fallback || current.completedSegments.count == current.partCount {
                finishPackage(current)
            }
        }
    }

    private func startRemainingSegments(_ current: PackageTransfer) {
        guard package === current, let size = current.expectedInfo.size else { return }
        for index in 1..<current.partCount {
            let start = Int64(index) * current.partSize
            let end = min(size - 1, start + current.partSize - 1)
            let task = session.dataTask(with: Self.request(current.url, timeout: 60,
                                                           range: "bytes=\(start)-\(end)"))
            current.segments[task.taskIdentifier] = PackageSegment(task: task, index: index,
                                                                   start: start, end: end)
            task.resume()
        }
    }

    private func retryPackageSegment(_ segment: PackageSegment, failure: UpdateFailure) {
        guard let current = package, current.segments[segment.task.taskIdentifier] === segment else { return }
        current.segments.removeValue(forKey: segment.task.taskIdentifier)
        segment.task.cancel()
        if segment.retries >= Self.maximumRangeRetries {
            failPackage(failure)
            return
        }
        segment.retries += 1
        segment.received = 0; segment.accepted = false; segment.fallback = false
        let range = "bytes=\(segment.start)-\(segment.end)"
        let task = session.dataTask(with: Self.request(current.url, timeout: 60, range: range))
        segment.task = task
        current.segments[task.taskIdentifier] = segment
        task.resume()
    }

    private func hasContentRange(_ value: String?, start: Int64, end: Int64, total: Int64) -> Bool {
        guard let value else { return false }
        let components = value.split(separator: " ", omittingEmptySubsequences: false)
        guard components.count == 2, components[0] == "bytes" else { return false }
        let totalParts = components[1].split(separator: "/", omittingEmptySubsequences: false)
        guard totalParts.count == 2 else { return false }
        let bounds = totalParts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2,
              let actualStart = decimal(bounds[0]), let actualEnd = decimal(bounds[1]),
              let actualTotal = decimal(totalParts[1]) else { return false }
        return actualStart == start && actualEnd == end && actualTotal == total
    }

    private func decimal(_ value: Substring) -> Int64? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int64(value)
    }

    private func hasContentLength(_ response: HTTPURLResponse, equal expected: Int64) -> Bool {
        guard let value = response.value(forHTTPHeaderField: "Content-Length") else { return true }
        guard let length = Int64(value) else { return false }
        return length == expected
    }

    private func finishPackage(_ current: PackageTransfer) {
        guard package === current, let expectedSize = current.expectedInfo.size else { return }
        do {
            try current.handle?.synchronize()
            try current.handle?.close(); current.handle = nil
            let attributes = try FileManager.default.attributesOfItem(atPath: current.stagingURL.path)
            guard (attributes[.size] as? NSNumber)?.int64Value == expectedSize else {
                throw UpdateFailure.sizeMismatch
            }
            let md5 = try packageMD5(current.stagingURL)
            guard md5 == current.expectedInfo.md5?.lowercased() else { throw UpdateFailure.md5Mismatch }
            let destination = directory.appendingPathComponent("ScarLog-\(current.expectedInfo.version).ipa")
            if FileManager.default.fileExists(atPath: destination.path) {
                let values = try destination.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { throw UpdateFailure.saveFailed }
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: current.stagingURL)
            } else { try FileManager.default.moveItem(at: current.stagingURL, to: destination) }
            package = nil
            deliver(.success(destination), to: current.completion)
        } catch let failure as UpdateFailure { failPackage(failure) }
        catch { failPackage(.saveFailed) }
    }

    private func packageMD5(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var digest = Insecure.MD5()
        while true {
            let data = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if data.isEmpty { break }
            digest.update(data: data)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func finishManifest(_ result: Result<UpdateInfo, UpdateFailure>) {
        guard let current = manifest else { return }
        manifest = nil
        deliver(result, to: current.completion)
    }

    private func failPackage(_ failure: UpdateFailure) {
        guard let current = package else { return }
        package = nil
        let tasks = current.segments.values.map(\.task)
        current.segments.removeAll()
        for task in tasks { task.cancel() }
        try? current.handle?.close()
        try? FileManager.default.removeItem(at: current.stagingURL)
        deliver(.failure(failure), to: current.completion)
    }
}

/// Weak forwarding avoids a client/session/delegate retain cycle. No redirects are followed,
/// including same-host redirects: the Worker must stream the manifest and IPA itself.
final class UpdateSessionDelegate: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {
    weak var owner: UpdateClient?
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let owner else { completionHandler(.cancel); return }
        owner.received(response, task: dataTask, completion: completionHandler)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        owner?.received(data, task: dataTask)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        owner?.completed(task, error: error)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

#if canImport(SwiftUI) && canImport(UIKit)
/// 检查 → 原有弹窗 → 校验 IPA 后分享给 LCsgn 自签名，界面接口保持不变。
final class Updater: ObservableObject {
    @Published var info: UpdateInfo?
    @Published var message: String?
    @Published var downloading = false
    @Published var downloadedURL: URL?
    @Published var showUpdate = false
    @Published var showShare = false
    private var checking = false
    private var downloadRequest: UUID?
    private let client: UpdateClient

    init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        client = UpdateClient(directory: documents.appendingPathComponent("下载", isDirectory: true))
    }
    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }
    static func isNewer(_ remote: String, than local: String) -> Bool {
        UpdateClient.isNewer(remote, than: local)
    }
    func check() {
        guard !checking else { return }
        checking = true; message = nil; showUpdate = false
        client.check { [weak self] result in
            guard let self else { return }
            self.checking = false
            switch result {
            case .success(let value):
                if Self.isNewer(value.version, than: Self.currentVersion) {
                    self.info = value; self.showUpdate = true
                } else { self.info = nil; self.message = "已是最新版本" }
            case .failure(let error):
                self.info = nil; self.showUpdate = false
                self.message = "检查失败：\(error.localizedDescription)"
            }
        }
    }
    func download() {
        guard !downloading else { return }
        guard let expectedInfo = info else { message = "下载地址无效"; return }
        let request = UUID()
        downloadRequest = request; downloading = true; message = nil; showShare = false
        client.download(expectedInfo) { [weak self] result in
            guard let self, self.downloadRequest == request else { return }
            self.downloadRequest = nil; self.downloading = false
            switch result {
            case .success(let url):
                self.downloadedURL = url
                self.message = "已下载，请在分享页导入 LCsgn 签名安装"
                self.showShare = true
            case .failure(let error):
                // A failed transfer never replaces a previously verified IPA or opens sharing.
                self.message = "下载失败：\(error.localizedDescription)"; self.showShare = false
            }
        }
    }
}

/// 系统分享面板（把日志 txt / 下载好的 IPA 导出，用户导入 LCsgn 自签名）。
struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
#endif
