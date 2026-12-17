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
        let task: URLSessionDataTask
        let expectedInfo: UpdateInfo
        let stagingURL: URL
        let completion: DownloadCompletion
        var handle: FileHandle?
        var digest = Insecure.MD5()
        var received: Int64 = 0
        var accepted = false
        init(task: URLSessionDataTask, expectedInfo: UpdateInfo, stagingURL: URL,
             handle: FileHandle, completion: @escaping DownloadCompletion) {
            self.task = task; self.expectedInfo = expectedInfo; self.stagingURL = stagingURL
            self.handle = handle; self.completion = completion
        }
    }

    init(endpoint: UpdateEndpoint = .production, directory: URL,
         configuration: URLSessionConfiguration = .ephemeral) {
        self.endpoint = endpoint; self.directory = directory
        queue = OperationQueue()
        queue.name = "ScarLog.Updater"
        queue.maxConcurrentOperationCount = 1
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

    private static func request(_ url: URL, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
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
                let task = self.session.dataTask(with: Self.request(url, timeout: 60))
                self.package = PackageTransfer(task: task, expectedInfo: expectedInfo, stagingURL: staging,
                                               handle: handle, completion: completion)
                task.resume()
            } catch let error as UpdateFailure { self.deliver(.failure(error), to: completion) }
            catch { self.deliver(.failure(.saveFailed), to: completion) }
        }
    }

    fileprivate func received(_ response: URLResponse, task: URLSessionDataTask,
                              completion: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard manifest?.task === task || package?.task === task else { completion(.cancel); return }
        let failure: UpdateFailure?
        if let http = response as? HTTPURLResponse {
            if http.statusCode != 200 { failure = .httpStatus(http.statusCode) }
            else if http.url != task.originalRequest?.url { failure = .invalidResponse }
            else { failure = nil }
        } else { failure = .invalidResponse }
        if let failure {
            completion(.cancel)
            if manifest?.task === task { finishManifest(.failure(failure)) }
            if package?.task === task { failPackage(failure) }
            return
        }
        if let current = manifest, current.task === task { current.accepted = true }
        if let current = package, current.task === task { current.accepted = true }
        completion(.allow)
    }

    fileprivate func received(_ data: Data, task: URLSessionDataTask) {
        if let current = manifest, current.task === task, current.accepted {
            guard data.count <= Self.maximumManifestBytes - current.bytes.count else {
                task.cancel(); finishManifest(.failure(.manifestTooLarge)); return
            }
            current.bytes.append(data)
        } else if let current = package, current.task === task, current.accepted {
            guard let expectedSize = current.expectedInfo.size,
                  Int64(data.count) <= expectedSize - current.received else {
                task.cancel(); failPackage(.sizeMismatch); return
            }
            do {
                guard let handle = current.handle else { throw UpdateFailure.saveFailed }
                try handle.write(contentsOf: data)
                current.digest.update(data: data)
                current.received += Int64(data.count)
            } catch { task.cancel(); failPackage(.saveFailed) }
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
        } else if let current = package, current.task === task {
            guard error == nil else { failPackage(.transport); return }
            guard current.accepted else { failPackage(.invalidResponse); return }
            guard let expectedSize = current.expectedInfo.size, current.received == expectedSize
            else { failPackage(.sizeMismatch); return }
            let md5 = current.digest.finalize().map { String(format: "%02x", $0) }.joined()
            guard md5 == current.expectedInfo.md5?.lowercased() else { failPackage(.md5Mismatch); return }
            do {
                try current.handle?.close(); current.handle = nil
                let destination = directory.appendingPathComponent("ScarLog-\(current.expectedInfo.version).ipa")
                if FileManager.default.fileExists(atPath: destination.path) {
                    let values = try destination.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard values.isRegularFile == true, values.isSymbolicLink != true else { throw UpdateFailure.saveFailed }
                    _ = try FileManager.default.replaceItemAt(destination, withItemAt: current.stagingURL)
                } else { try FileManager.default.moveItem(at: current.stagingURL, to: destination) }
                package = nil
                deliver(.success(destination), to: current.completion)
            } catch { failPackage(.saveFailed) }
        }
    }

    private func finishManifest(_ result: Result<UpdateInfo, UpdateFailure>) {
        guard let current = manifest else { return }
        manifest = nil
        deliver(result, to: current.completion)
    }

    private func failPackage(_ failure: UpdateFailure) {
        guard let current = package else { return }
        package = nil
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
