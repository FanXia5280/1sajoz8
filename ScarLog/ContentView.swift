import SwiftUI
import UIKit

/// File-backed capture keeps network work and full log rendering off the main thread.
private final class CaptureModel: ObservableObject {
    @Published var logPreview = ""
    @Published var diagnosticPreview = ""
    @Published var status = ""
    @Published var lastSync = ""
    @Published var hasLog = false
    @Published var hasDiagnostic = false
    @Published var collecting = false
    let capture = DiagnosticsCapture()

    init() {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"
        capture.context = "ScarLog \(version) (\(build)); iOS \(UIDevice.current.systemVersion)"
        capture.onUpdate = { [weak self] update in
            guard let self else { return }
            if let value = update.logPreview { self.logPreview = value }
            if let value = update.diagnosticPreview { self.diagnosticPreview = value }
            if let value = update.status { self.status = value }
            if let value = update.lastSync { self.lastSync = value }
            if let value = update.hasLog { self.hasLog = value }
            if update.diagnosticReady != nil { self.hasDiagnostic = true }
            if let value = update.isCollecting { self.collecting = value }
        }
    }
}

private struct SharedLogFile: Identifiable {
    let id = UUID()
    let url: URL
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = CaptureModel()
    @StateObject private var updater = Updater()
    @State private var ip = UserDefaults.standard.string(forKey: "carIP") ?? "192.168.1.100"
    @State private var connected = false
    @State private var mode = 0
    @State private var message = ""
    @State private var sharedFile: SharedLogFile?
    @State private var preparingFile = false
    @State private var pkgText = ""
    @State private var pkgFetching = false
    @State private var packageTask: URLSessionDataTask?
    @State private var packageRequest = UUID()
    @State private var stage = "未导航"
    @State private var hudVisible = false

    var body: some View {
        NavigationView {
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    TextField("车机 IP", text: $ip)
                        .textFieldStyle(.roundedBorder)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(connected || model.collecting)
                    Button(connected ? "断开" : "连接车机") { toggleConnect() }
                        .buttonStyle(.borderedProminent)
                        .tint(connected ? .red : .accentColor)
                        .disabled(!connected && model.collecting)
                }
                .padding(.horizontal)

                Picker("内容", selection: $mode) {
                    Text("日志").tag(0)
                    Text("应用列表").tag(1)
                    Text("诊断").tag(2)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)

                if connected {
                    Text(model.lastSync.isEmpty
                         ? "正在连接填写的地址…"
                         : "持续采集中 · 最近同步 \(model.lastSync)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                if mode == 2 {
                    Text("连接后自动保存 HUD 系统日志。请保持本 App 在前台，复现问题后点「一键诊断」。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.horizontal)
                    if connected {
                        HStack(spacing: 8) {
                            Menu(stage) {
                                ForEach(["未导航", "开始导航", "已返回 Scar", "结束导航"], id: \.self) { item in
                                    Button(item) { stage = item }
                                }
                            }
                            .buttonStyle(.bordered)
                            Toggle("HUD 有时间", isOn: $hudVisible)
                                .font(.caption)
                            Button("记录") {
                                model.capture.mark("\(stage) · HUD\(hudVisible ? "有" : "无")时间")
                                message = ""
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.horizontal)
                    }
                }

                contentPane
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(10)
                    .padding(.horizontal)

                if mode == 0 {
                    HStack(spacing: 18) {
                        Button("复制") { copyCaptured(diagnostic: false) }
                        Button("分享") { shareCaptured(diagnostic: false) }
                    }
                    .disabled(!model.hasLog || preparingFile)
                } else if mode == 1 {
                    HStack(spacing: 18) {
                        Button(pkgFetching ? "提取中…" : "提取") { fetchPackages() }
                            .disabled(pkgFetching)
                        Button("复制") {
                            UIPasteboard.general.string = pkgText
                            message = "已复制应用列表"
                        }
                        .disabled(pkgText.isEmpty)
                        Button("分享") { sharePackages() }
                            .disabled(pkgText.isEmpty || preparingFile)
                    }
                } else {
                    HStack(spacing: 18) {
                        Button(model.collecting ? "采集中…" : "一键诊断") { collectDiagnostic() }
                            .disabled(model.collecting)
                        Button("复制") { copyCaptured(diagnostic: true) }
                            .disabled(!model.hasDiagnostic || preparingFile)
                        Button("分享") { shareCaptured(diagnostic: true) }
                            .disabled(!model.hasDiagnostic || preparingFile)
                    }
                }

                if preparingFile { ProgressView("正在准备本地文件…").font(.caption) }
                if !model.status.isEmpty {
                    Text(model.status).font(.caption).foregroundColor(.secondary).padding(.horizontal)
                }
                if !message.isEmpty {
                    Text(message).font(.caption).foregroundColor(.secondary).padding(.horizontal)
                }
                HStack {
                    Text("已保存的日志可直接分享")
                        .font(.caption2).foregroundColor(.secondary)
                    Spacer()
                    Button("检查更新") { updater.check() }.font(.footnote)
                }
                .padding(.horizontal)
                if let text = updater.message {
                    Text(text).font(.caption).foregroundColor(.secondary)
                }
                if updater.downloading { ProgressView() }
            }
            .padding(.vertical)
            .navigationTitle("Scar 日志")
            .navigationBarTitleDisplayMode(.inline)
            .alert("发现新版本 \(updater.info?.version ?? "")", isPresented: $updater.showUpdate) {
                Button("稍后") { updater.info = nil }
                Button("立即更新") { updater.download() }
            } message: {
                Text(updater.info?.notes ?? "更新详情")
            }
            .sheet(item: $sharedFile) { file in
                ActivityView(items: [file.url])
            }
            .sheet(isPresented: $updater.showShare) {
                if let url = updater.downloadedURL { ActivityView(items: [url]) }
            }
            .onChange(of: scenePhase) { phase in
                // A share sheet can make the scene inactive; only background suspends capture.
                if phase == .background { model.capture.setForeground(false) }
                if phase == .active { model.capture.setForeground(true) }
            }
        }
    }

    @ViewBuilder private var contentPane: some View {
        if mode == 0 {
            ScrollViewReader { proxy in
                ScrollView {
                    Text(model.logPreview.isEmpty
                         ? "输入或保留上次车机 IP，点「连接车机」。\n日志会自动保存；分享不需要等待网络。"
                         : model.logPreview)
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                    Color.clear.frame(height: 1).id("logBottom")
                }
                .onChange(of: model.logPreview) { _ in proxy.scrollTo("logBottom", anchor: .bottom) }
            }
        } else {
            ScrollView {
                Text(mode == 1
                     ? (pkgText.isEmpty ? "点「提取」读取车机的应用列表。" : pkgText)
                     : (model.diagnosticPreview.isEmpty
                        ? "一键诊断包含：\n• Scar 运行、崩溃和被杀日志\n• Double-HUDData、Double-IPData、CaDouble 等原厂 HUD 记录\n• 连接期间的系统日志与阶段标记\n• 桥接状态、版本和每项读取结果\n\n系统缓冲区与读取权限可能限制内容；失败或无匹配会保留在报告里。"
                        : model.diagnosticPreview))
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
        }
    }

    private func validatedHost() -> String? {
        let host = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ part in
            guard !part.isEmpty, part.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
                  let value = Int(part), (0...255).contains(value) else { return false }
            return String(value) == part
        }) else {
            message = "请输入车机的 IPv4 地址，例如 192.168.1.100"
            return nil
        }
        return host
    }

    private func toggleConnect() {
        if connected {
            model.capture.disconnect()
            connected = false
            message = "已停止采集，保存的日志仍可分享"
            return
        }
        guard let host = validatedHost() else { return }
        do {
            try model.capture.connect(host: host)
            ip = host
            UserDefaults.standard.set(host, forKey: "carIP")
            connected = true
            message = ""
        } catch { message = error.localizedDescription }
    }

    private func collectDiagnostic() {
        guard let host = validatedHost() else { return }
        do {
            try model.capture.collectDiagnostic(host: host)
            ip = host
            UserDefaults.standard.set(host, forKey: "carIP")
            message = "正在汇总诊断，已保存的内容仍可分享"
        } catch { message = error.localizedDescription }
    }

    private func shareCaptured(diagnostic: Bool) {
        preparingFile = true
        let completed: (Result<URL, Error>) -> Void = { result in
            preparingFile = false
            switch result {
            case .success(let url): sharedFile = SharedLogFile(url: url)
            case .failure(let error): message = error.localizedDescription
            }
        }
        if diagnostic { model.capture.prepareDiagnosticShare(completion: completed) }
        else { model.capture.prepareLogShare(completion: completed) }
    }

    private func copyCaptured(diagnostic: Bool) {
        preparingFile = true
        let completed: (Result<String, Error>) -> Void = { result in
            preparingFile = false
            switch result {
            case .success(let text):
                UIPasteboard.general.string = text
                message = "已复制完整\(diagnostic ? "诊断" : "日志")"
            case .failure(let error): message = error.localizedDescription
            }
        }
        if diagnostic { model.capture.readDiagnosticText(completion: completed) }
        else { model.capture.readLogText(completion: completed) }
    }

    private func fetchPackages() {
        guard let host = validatedHost(), !pkgFetching,
              let url = URL(string: "http://\(host):8889/packages") else { return }
        let requestID = UUID()
        packageRequest = requestID
        pkgFetching = true
        message = ""
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        packageTask = URLSession.shared.dataTask(with: request) { data, response, error in
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            DispatchQueue.main.async {
                guard packageRequest == requestID else { return }
                pkgFetching = false
                packageTask = nil
                guard (200...299).contains(code), error == nil,
                      let data, let text = String(data: data, encoding: .utf8), !text.isEmpty else {
                    message = "应用列表读取失败：\(error?.localizedDescription ?? "HTTP \(code)")"
                    return
                }
                pkgText = "车机：\(host)\n采集时间：\(ISO8601DateFormatter().string(from: Date()))\n\n\(text)"
            }
        }
        packageTask?.resume()
    }

    private func sharePackages() {
        let text = pkgText
        preparingFile = true
        DispatchQueue.global(qos: .userInitiated).async {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("scar-packages-\(UUID().uuidString).txt")
            let result: Result<URL, Error> = Result {
                try text.write(to: url, atomically: true, encoding: .utf8)
                return url
            }
            DispatchQueue.main.async {
                preparingFile = false
                switch result {
                case .success(let url): sharedFile = SharedLogFile(url: url)
                case .failure(let error): message = error.localizedDescription
                }
            }
        }
    }
}
