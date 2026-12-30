import SwiftUI
import CoreBluetooth

/// Standalone diagnostic client. Never sends a light frame or stores the pairing code.
private final class C3Client: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    enum Phase { case idle, preparing, scanning, connecting, services, channels, identity, pairing, ready, writing, reading }
    private static let service = CBUUID(string: "03781420-0555-497a-a326-8e136cc11c30")
    private static let identity = CBUUID(string: "03781421-0555-497a-a326-8e136cc11c30")
    private static let control = CBUUID(string: "03781422-0555-497a-a326-8e136cc11c30")
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var message = "请给 C3 通电，断开车机或其他手机。"
    @Published private(set) var count = 0
    @Published private(set) var successful = false
    private var manager: CBCentralManager?
    private var board: CBPeripheral?
    private var control: CBCharacteristic?
    private var reply: Data?
    private var timer: DispatchWorkItem?
    private var generation = 0
    private var sentAt: TimeInterval = 0

    private func step(_ next: Phase, _ text: String) {
        generation += 1
        timer?.cancel()
        timer = nil
        phase = next
        message = text
        successful = false
        guard next != .idle, next != .ready else { return }
        let token = generation
        let task = DispatchWorkItem { [weak self] in
            guard let self = self, self.generation == token else { return }
            switch next {
            case .scanning: self.finish("未找到 C3。请靠近已通电的控制器，确认其他设备已断开。")
            case .pairing: self.finish("等待配对超时。请核对六位码，重新连接。")
            default: self.finish("蓝牙响应超时，请检查控制器供电后重试。")
            }
        }
        timer = task
        DispatchQueue.main.asyncAfter(deadline: .now() + ((next == .pairing || next == .preparing) ? 60 : 15), execute: task)
    }

    func start() {
        guard phase == .idle else { return }
        count = 0
        step(.preparing, "正在检查蓝牙权限…")
        manager = CBCentralManager(delegate: self, queue: .main)
    }

    func finish(_ message: String = "已断开，可连接车机。") {
        let previous = board
        board = nil
        previous?.delegate = nil
        control = nil
        reply = nil
        if let central = manager {
            central.delegate = nil
            if central.state == .poweredOn {
                if central.isScanning { central.stopScan() }
                if let device = previous { central.cancelPeripheralConnection(device) }
            }
        }
        manager = nil
        step(.idle, message)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === manager else { return }
        switch central.state {
        case .poweredOn:
            guard phase == .preparing else { return }
            step(.scanning, "正在查找 SCAR-C3…")
            central.scanForPeripherals(withServices: [Self.service])
        case .unauthorized: finish("请在 iPhone 设置中允许「Scar 日志」使用蓝牙。")
        case .poweredOff: finish("请打开 iPhone 蓝牙，再试一次。")
        case .unsupported: finish("此设备不支持低功耗蓝牙。")
        default: if phase != .preparing { finish("蓝牙已重置，请重新连接。") }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard central === manager, phase == .scanning else { return }
        central.stopScan()
        board = peripheral
        peripheral.delegate = self
        step(.connecting, "已找到 C3，正在连接…")
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === manager, peripheral === board, phase == .connecting else { return }
        step(.services, "正在检查灯带服务…")
        peripheral.discoverServices([Self.service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if central === manager && peripheral === board { finish("连接失败，请靠近 C3 后重试。") }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if central === manager && peripheral === board { finish("连接中断，请检查控制器供电和系统配对。") }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === board, phase == .services else { return }
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == Self.service })
        else { finish("没有找到灯带服务。"); return }
        step(.channels, "正在检查蓝牙通道…")
        peripheral.discoverCharacteristics([Self.identity, Self.control], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === board, phase == .channels, service.uuid == Self.service else { return }
        guard error == nil, let values = service.characteristics,
              let id = values.first(where: { $0.uuid == Self.identity }),
              let channel = values.first(where: { $0.uuid == Self.control }),
              id.properties.contains(.read), channel.properties.contains([.read, .write])
        else { finish("缺少读写通道，请核对联动固件。"); return }
        control = channel
        step(.identity, "正在核对控制器…")
        peripheral.readValue(for: id)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === board else { return }
        switch phase {
        case .identity where characteristic.uuid == Self.identity:
            guard error == nil, let bytes = characteristic.value, bytes.count == 18,
                  bytes.starts(with: "SC3V3-".utf8), bytes.dropFirst(6).allSatisfy({ (48...57).contains($0) || (65...70).contains($0) }),
                  let channel = control else { finish("控制器标识不符，请使用 SC3V3.1 联动固件。"); return }
            step(.pairing, "请在系统配对窗口输入六位码。已配对时可能直接通过。")
            peripheral.readValue(for: channel)
        case .pairing where characteristic === control:
            guard error == nil, characteristic.value?.isEmpty == false else {
                finish("加密读取失败，请核对配对码和蓝牙授权。"); return
            }
            step(.ready, "加密读取成功。点「测试收发」核对回执。")
        case .reading where characteristic === control:
            guard error == nil, let expected = reply, characteristic.value == expected else {
                reply = nil
                step(.ready, "未收到匹配回执，请确认板子已刷入 SC3V3.1。")
                return
            }
            reply = nil
            count += 1
            let ms = Int((ProcessInfo.processInfo.systemUptime - sentAt) * 1000)
            step(.ready, "收发成功 · 第 \(count) 次 · 往返 \(ms) 毫秒")
            successful = true
        default: break
        }
    }

    func test() {
        guard phase == .ready, let device = board, let channel = control else { return }
        let nonce = (0..<4).map { _ in UInt8.random(in: .min ... .max) }
        let request = Data("?C3!".utf8) + Data(nonce)
        reply = Data("+C3!".utf8) + Data(nonce)
        step(.writing, "正在发送测试数据…")
        sentAt = ProcessInfo.processInfo.systemUptime
        device.writeValue(request, for: channel, type: .withResponse)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === board, phase == .writing, characteristic === control else { return }
        guard error == nil else { finish("写入失败，请重新连接。"); return }
        step(.reading, "正在核对回执…")
        peripheral.readValue(for: characteristic)
    }
}

struct C3TestView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var link = C3Client()

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: link.successful ? "checkmark.circle.fill" : "antenna.radiowaves.left.and.right")
                    .font(.system(size: 50, weight: .medium))
                    .foregroundColor(link.successful ? .green : .accentColor)
                    .padding(.top, 22)
                Text("SCAR-C3").font(.title2.bold())
                Text(link.message)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: 68)
                    .accessibilityLabel(Text(link.message))
                if link.phase != .idle && link.phase != .ready { ProgressView() }
                if link.phase == .idle {
                    Button { link.start() } label: { Text("查找并配对").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button { link.test() } label: { Text("测试收发").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent).disabled(link.phase != .ready)
                    Button(role: .destructive) { link.finish() } label: { Text("断开连接").frame(maxWidth: .infinity) }
                        .buttonStyle(.bordered)
                }
                VStack(alignment: .leading, spacing: 12) {
                    Label("无需连接车机或输入 IP。附近只保留一块待测板。", systemImage: "iphone")
                    Label("六位码在电脑上运行「查看配对码.bat」获取。只在系统配对窗口输入。", systemImage: "lock")
                    Label("仅验证通信，不会点灯。离开本页即断开，车机需单独配对。", systemImage: "lightbulb")
                }
                .font(.subheadline).foregroundColor(.secondary)
                .padding().background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
            }
            .controlSize(.large)
            .padding(.horizontal, 22)
        }
        .navigationTitle("灯带蓝牙测试")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: scenePhase) { phase in
            if phase == .background && link.phase != .idle { link.finish("已在后台断开，请重新连接。") }
        }
        .onDisappear { link.finish() }
    }
}
