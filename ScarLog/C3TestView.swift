import SwiftUI
import UIKit
import CoreBluetooth

struct C3LightConfig: Equatable {
    enum Effect: Int {
        case solid, gradient, breathe
    }

    var effect: Effect = .solid
    var level: Int = 35
    var primary: UInt32 = 0x001CFF
    var secondary: UInt32 = 0xFF1C00
    var turn: UInt32 = 0xFF6600
    var turnMask: UInt8 = 0
    var turnSync: Bool = false
    var turnLit: Bool = true
}

/// Standalone diagnostic client: pairing, encrypted echo, and direct BLE strip control.
private final class C3Client: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    enum Phase { case idle, preparing, scanning, connecting, services, channels, identity, pairing, ready, writing, reading }
    private enum Operation { case echo, lightOn, lightOff }
    private static let service = CBUUID(string: "03781420-0555-497a-a326-8e136cc11c30")
    private static let identity = CBUUID(string: "03781421-0555-497a-a326-8e136cc11c30")
    private static let control = CBUUID(string: "03781422-0555-497a-a326-8e136cc11c30")
    private static let retryReply = Data("RETRY".utf8)
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var message = "请给 C3 通电，断开车机或其他手机。"
    @Published private(set) var count = 0
    @Published private(set) var successful = false
    @Published private(set) var isLit = false
    @Published private(set) var renewing = false
    @Published private(set) var lightStatus = "灯带未点亮"
    @Published private(set) var lightAckCount = 0
    private var manager: CBCentralManager?
    private var board: CBPeripheral?
    private var control: CBCharacteristic?
    private var timer: DispatchWorkItem?
    private var replyTimer: DispatchWorkItem?
    private var renewTimer: DispatchWorkItem?
    private var generation = 0
    private var replyGeneration = 0
    private var renewGeneration = 0
    private var sentAt: TimeInterval = 0
    private var operation: Operation?
    private var expectedReply: Data?
    private var inFlight = false
    private var echoRequested = false
    private var needsOff = false
    private var needsRefresh = false
    private var currentConfig = C3LightConfig()
    private var nextSequence: UInt16 = 0

    var paired: Bool { phase == .ready || phase == .writing || phase == .reading }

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
        cancelRenew()
        cancelReplyTimer()
        operation = nil
        expectedReply = nil
        inFlight = false
        echoRequested = false
        needsOff = false
        needsRefresh = false
        isLit = false
        renewing = false
        lightStatus = "灯带未点亮"
        let previous = board
        board = nil
        previous?.delegate = nil
        control = nil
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
        if characteristic === control, inFlight, let op = operation {
            guard error == nil, let value = characteristic.value else {
                inFlight = false
                operation = nil
                expectedReply = nil
                finish("读取回执失败，请重新连接。")
                return
            }
            if value == expectedReply {
                complete(op)
            } else if value == Self.retryReply {
                handleRetry(op)
            } else {
                handleMismatch(op, value: value)
            }
            return
        }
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
            step(.ready, "加密读写就绪。可先「测试收发」，或直接点「点亮灯带」。")
        default: break
        }
    }

    func test() {
        guard phase == .ready, board != nil, control != nil else { return }
        if inFlight {
            echoRequested = true
            return
        }
        startEcho()
    }

    private func startEcho() {
        guard phase == .ready, let device = board, let channel = control, !inFlight else { return }
        cancelRenew()
        let nonce = (0..<4).map { _ in UInt8.random(in: .min ... .max) }
        let request = Data("?C3!".utf8) + Data(nonce)
        expectedReply = Data("+C3!".utf8) + Data(nonce)
        operation = .echo
        inFlight = true
        sentAt = ProcessInfo.processInfo.systemUptime
        step(.writing, "正在发送测试数据…")
        device.writeValue(request, for: channel, type: .withResponse)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === board, characteristic === control, let op = operation, inFlight else { return }
        switch op {
        case .echo:
            guard phase == .writing else { return }
            guard error == nil else { finish("写入失败，请重新连接。"); return }
            step(.reading, "正在核对回执…")
            peripheral.readValue(for: characteristic)
        case .lightOn, .lightOff:
            guard error == nil else {
                inFlight = false
                operation = nil
                expectedReply = nil
                finish("写入失败，请重新连接。")
                return
            }
            peripheral.readValue(for: characteristic)
        }
    }

    private func complete(_ op: Operation) {
        inFlight = false
        operation = nil
        expectedReply = nil
        cancelReplyTimer()
        let ms = Int((ProcessInfo.processInfo.systemUptime - sentAt) * 1000)
        switch op {
        case .echo:
            count += 1
            step(.ready, "收发成功 · 第 \(count) 次 · 往返 \(ms) 毫秒")
            successful = true
            resumeLighting()
        case .lightOn:
            lightAckCount += 1
            if needsOff {
                startLightIfIdle()
            } else if echoRequested {
                echoRequested = false
                startEcho()
            } else if isLit && renewing {
                if needsRefresh {
                    startLightIfIdle()
                } else {
                    let power = currentConfig.level == 0 ? "亮度 0%（固件全灭）" : "亮度 \(currentConfig.level)%"
                    lightStatus = "已点亮（\(power)）· ACK 第 \(lightAckCount) 次 · 往返 \(ms) 毫秒 · 自动续期中"
                    scheduleRenew(after: 0.32)
                }
            } else {
                lightStatus = "已停止续期（约 1.2 秒后固件应自动熄灭）"
            }
        case .lightOff:
            lightAckCount += 1
            if needsOff {
                startLightIfIdle()
            } else if isLit && renewing {
                needsRefresh = true
                startLightIfIdle()
            } else if echoRequested {
                echoRequested = false
                startEcho()
            } else {
                lightStatus = "已熄灭（ACK 第 \(lightAckCount) 次）"
            }
        }
    }

    private func handleRetry(_ op: Operation) {
        inFlight = false
        operation = nil
        expectedReply = nil
        cancelReplyTimer()
        switch op {
        case .echo:
            step(.ready, "固件返回 RETRY（USB 正在优先控制或序号未被接受），请断开 C3 的车机 USB 后重试。")
            resumeLighting()
        case .lightOn:
            isLit = false
            renewing = false
            needsOff = false
            needsRefresh = false
            echoRequested = false
            cancelRenew()
            lightStatus = "RETRY：固件刚在 0.3 秒内收到 USB 指令，BLE 暂让行。请断开车机 USB 数据或关闭车机 SCAR 后重试。"
        case .lightOff:
            isLit = false
            renewing = false
            needsOff = false
            needsRefresh = false
            echoRequested = false
            cancelRenew()
            lightStatus = "熄灭请求返回 RETRY；若仍亮，约 1.2 秒后固件会自动熄灭。"
        }
    }

    private func handleMismatch(_ op: Operation, value: Data) {
        inFlight = false
        operation = nil
        expectedReply = nil
        cancelReplyTimer()
        switch op {
        case .echo:
            step(.ready, "未收到匹配回执，请确认板子已刷入 SC3V3.1。")
            resumeLighting()
        case .lightOn, .lightOff:
            isLit = false
            renewing = false
            needsOff = false
            needsRefresh = false
            echoRequested = false
            cancelRenew()
            let text = String(data: value, encoding: .utf8) ?? "非文本"
            lightStatus = "回执不匹配（收到「\(text)」），已停止续期。"
        }
    }

    func turnOn(_ config: C3LightConfig) {
        guard board != nil, control != nil, paired else { return }
        currentConfig = config
        isLit = true
        renewing = true
        needsOff = false
        needsRefresh = true
        cancelRenew()
        lightStatus = "正在点亮…"
        startLightIfIdle()
    }

    func updateLight(_ config: C3LightConfig) {
        currentConfig = config
        guard isLit && renewing else { return }
        needsRefresh = true
        if !inFlight && phase == .ready { lightStatus = "正在更新灯效…" }
        startLightIfIdle()
    }

    func turnOff() {
        guard board != nil, control != nil, paired else { return }
        isLit = false
        renewing = false
        needsRefresh = false
        needsOff = true
        cancelRenew()
        lightStatus = "正在熄灭…"
        startLightIfIdle()
    }

    func leaseTest() {
        guard isLit || renewing else { return }
        isLit = false
        renewing = false
        needsOff = false
        needsRefresh = false
        cancelRenew()
        lightStatus = "已停止续期：约 1.2 秒后固件应自动熄灭。"
    }

    private func startLightIfIdle() {
        guard phase == .ready, !inFlight, board != nil, control != nil else { return }
        if needsOff {
            needsOff = false
            needsRefresh = false
            lightStatus = "正在熄灭…"
            sendLight(on: false)
        } else if needsRefresh && isLit && renewing {
            needsRefresh = false
            sendLight(on: true)
        }
    }

    private func sendLight(on: Bool) {
        guard phase == .ready, !inFlight, let device = board, let channel = control else { return }
        let frame = makeFrame(on: on)
        var ack = [UInt8](frame)
        ack[0] = 0x2B
        expectedReply = Data(ack)
        operation = on ? .lightOn : .lightOff
        inFlight = true
        sentAt = ProcessInfo.processInfo.systemUptime
        cancelReplyTimer()
        let token = replyGeneration
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.replyGeneration == token, self.inFlight else { return }
            self.replyTimer = nil
            self.inFlight = false
            self.operation = nil
            self.expectedReply = nil
            self.isLit = false
            self.renewing = false
            self.needsOff = false
            self.needsRefresh = false
            self.cancelRenew()
            self.finish("蓝牙响应超时，请检查控制器供电后重试。")
        }
        replyTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: item)
        device.writeValue(frame, for: channel, type: .withResponse)
    }

    private func cancelReplyTimer() {
        replyGeneration += 1
        replyTimer?.cancel()
        replyTimer = nil
    }

    private func scheduleRenew(after delay: TimeInterval) {
        cancelRenew()
        guard isLit && renewing else { return }
        let token = renewGeneration
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.renewGeneration == token else { return }
            self.renewTimer = nil
            self.renewTick()
        }
        renewTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func cancelRenew() {
        renewGeneration += 1
        renewTimer?.cancel()
        renewTimer = nil
    }

    private func renewTick() {
        guard isLit && renewing else { return }
        if phase == .ready && !inFlight {
            needsRefresh = true
            startLightIfIdle()
        } else {
            scheduleRenew(after: 0.1)
        }
    }

    private func resumeLighting() {
        guard phase == .ready else { return }
        if echoRequested {
            echoRequested = false
            startEcho()
            return
        }
        if needsOff || (needsRefresh && isLit && renewing) {
            startLightIfIdle()
            return
        }
        if isLit && renewing { scheduleRenew(after: 0.32) }
    }

    private func makeFrame(on: Bool) -> Data {
        nextSequence = nextSequence &+ 1
        let seq = nextSequence
        var bytes = [UInt8](repeating: 0, count: 16)
        bytes[0] = 0x40
        bytes[1] = 0x32
        bytes[2] = UInt8(seq >> 8)
        bytes[3] = UInt8(seq & 0xFF)
        let level = max(0, min(100, currentConfig.level))
        if on && level > 0 {
            var flags: UInt8 = 0
            let held = currentConfig.turnMask & 0x03
            let lit: UInt8 = currentConfig.turnSync ? (currentConfig.turnLit ? held : 0) : held
            flags |= held
            flags |= (lit & 0x03) << 2
            if currentConfig.turnSync { flags |= 0x10 }
            if currentConfig.effect == .breathe { flags |= 0x20 }
            bytes[4] = flags
            bytes[5] = UInt8(level)
            var from = currentConfig.primary & 0xFFFFFF
            var to = currentConfig.secondary & 0xFFFFFF
            if currentConfig.effect == .solid { to = from }
            if currentConfig.effect == .breathe {
                let a = currentConfig.primary & 0xFFFFFF
                let b = currentConfig.secondary & 0xFFFFFF
                from = endpoint(a, other: b)
                to = endpoint(b, other: a)
            }
            bytes[6] = UInt8((from >> 16) & 0xFF)
            bytes[7] = UInt8((from >> 8) & 0xFF)
            bytes[8] = UInt8(from & 0xFF)
            bytes[9] = UInt8((to >> 16) & 0xFF)
            bytes[10] = UInt8((to >> 8) & 0xFF)
            bytes[11] = UInt8(to & 0xFF)
            let turn = currentConfig.turn & 0xFFFFFF
            bytes[12] = UInt8((turn >> 16) & 0xFF)
            bytes[13] = UInt8((turn >> 8) & 0xFF)
            bytes[14] = UInt8(turn & 0xFF)
        }
        bytes[15] = crc(Array(bytes[1..<15]))
        return Data(bytes)
    }

    private func crc(_ bytes: [UInt8]) -> UInt8 {
        var value: UInt8 = 0
        for byte in bytes {
            value ^= byte
            for _ in 0..<8 {
                value = (value << 1) ^ ((value & 0x80) != 0 ? 0x07 : 0)
            }
        }
        return value
    }

    private func endpoint(_ value: UInt32, other: UInt32) -> UInt32 {
        let color = value == 0 ? other : value
        if color == 0 { return 0x101010 }
        let r = (color >> 16) & 0xFF
        let g = (color >> 8) & 0xFF
        let b = color & 0xFF
        let peak = max(r, max(g, b))
        let total = r + g + b
        let scale: UInt32
        if value == 0 || peak < 16 {
            scale = 16
        } else if total > 283 {
            scale = 283
        } else {
            return value & 0xFFFFFF
        }
        let denominator = scale == 16 ? peak : total
        return ((r * scale / denominator) << 16) | ((g * scale / denominator) << 8) | (b * scale / denominator)
    }
}

struct C3TestView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var link = C3Client()
    @State private var effect: C3LightConfig.Effect = .solid
    @State private var brightness: Double = 35
    @State private var primary = Color(red: 0, green: 28.0 / 255.0, blue: 1)
    @State private var secondary = Color(red: 1, green: 28.0 / 255.0, blue: 0)
    @State private var turnColor = Color(red: 1, green: 102.0 / 255.0, blue: 0)
    @State private var turnMask: UInt8 = 0
    @State private var turnSync = false
    @State private var turnLit = true

    private var config: C3LightConfig {
        var value = C3LightConfig()
        value.effect = effect
        value.level = Int(brightness.rounded())
        value.primary = Self.colorHex(primary)
        value.secondary = Self.colorHex(secondary)
        value.turn = Self.colorHex(turnColor)
        value.turnMask = turnMask & 0x03
        value.turnSync = turnSync
        value.turnLit = turnLit
        return value
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: link.isLit ? "lightbulb.fill" : (link.successful ? "checkmark.circle.fill" : "antenna.radiowaves.left.and.right"))
                    .font(.system(size: 50, weight: .medium))
                    .foregroundColor(link.isLit ? .yellow : (link.successful ? .green : .accentColor))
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
                if link.paired { lightingCard }
                VStack(alignment: .leading, spacing: 12) {
                    Label("无需连接车机或输入 IP。附近只保留一块待测板。", systemImage: "iphone")
                    Label("六位码在电脑上运行「查看配对码.bat」获取。只在系统配对窗口输入。", systemImage: "lock")
                    Label("点灯后约每 0.3 秒自动续期；超过 1.2 秒无指令，固件会自行熄灭。离开本页即断开，车机需单独配对。", systemImage: "lightbulb")
                    Label("若提示 RETRY，表示固件刚收到 USB 指令、BLE 暂让行；断开车机 USB 数据后重试。", systemImage: "exclamationmark.triangle")
                }
                .font(.subheadline).foregroundColor(.secondary)
                .padding().background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
            }
            .controlSize(.large)
            .padding(.horizontal, 22)
        }
        .navigationTitle("灯带蓝牙测试")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: config) { value in link.updateLight(value) }
        .onChange(of: scenePhase) { phase in
            if phase == .background && link.phase != .idle { link.finish("已在后台断开，请重新连接。") }
        }
        .onDisappear { link.finish() }
    }

    private var lightingCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("灯带测试（BLE 直接控制）", systemImage: "lightbulb")
                .font(.headline)
            Text(link.lightStatus)
                .font(.subheadline)
                .foregroundColor(link.isLit ? .primary : .secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Picker("灯效", selection: $effect) {
                Text("纯色").tag(C3LightConfig.Effect.solid)
                Text("双色渐变").tag(C3LightConfig.Effect.gradient)
                Text("双色呼吸").tag(C3LightConfig.Effect.breathe)
            }
            .pickerStyle(.segmented)
            HStack {
                Text("亮度")
                Slider(value: $brightness, in: 0...100, step: 1)
                Text("\(Int(brightness.rounded()))%")
                    .monospacedDigit()
                    .frame(width: 44, alignment: .trailing)
            }
            HStack {
                Text(effect == .solid ? "颜色" : "起始色")
                Spacer()
                ColorPicker("主色", selection: $primary, supportsOpacity: false)
                    .labelsHidden()
            }
            if effect != .solid {
                HStack {
                    Text("结束色")
                    Spacer()
                    ColorPicker("结束色", selection: $secondary, supportsOpacity: false)
                        .labelsHidden()
                }
            }
            HStack(spacing: 10) {
                Button { link.turnOn(config) } label: {
                    Text(link.isLit ? "刷新灯效" : "点亮灯带").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Button { link.turnOff() } label: { Text("熄灭灯带").frame(maxWidth: .infinity) }
                    .buttonStyle(.bordered)
            }
            Divider()
            Text("转向联动").font(.subheadline.bold())
            Picker("转向区域", selection: $turnMask) {
                Text("无").tag(UInt8(0))
                Text("左转").tag(UInt8(1))
                Text("右转").tag(UInt8(2))
                Text("双闪").tag(UInt8(3))
            }
            .pickerStyle(.segmented)
            Picker("转向效果", selection: $turnSync) {
                Text("流水").tag(false)
                Text("同步闪烁").tag(true)
            }
            .pickerStyle(.segmented)
            if turnSync {
                Toggle("亮相位（关闭为暗相位）", isOn: $turnLit)
            }
            HStack {
                Text("转向颜色")
                Spacer()
                ColorPicker("转向颜色", selection: $turnColor, supportsOpacity: false)
                    .labelsHidden()
            }
            Button { link.leaseTest() } label: {
                Text("停止续期（测约 1.2 秒失联熄灭）").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(!link.isLit)
        }
        .padding(16)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
        .disabled(link.phase != .ready)
    }

    private static func colorHex(_ color: Color) -> UInt32 {
        let ui = UIColor(color)
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        if ui.getRed(&r, green: &g, blue: &b, alpha: &a) {
            return pack(r, g, b)
        }
        if let cg = ui.cgColor.converted(to: CGColorSpaceCreateDeviceRGB(), intent: .defaultIntent, options: nil),
           let components = cg.components, components.count >= 3 {
            return pack(components[0], components[1], components[2])
        }
        return 0xFFFFFF
    }

    private static func pack(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> UInt32 {
        func byte(_ value: CGFloat) -> UInt32 {
            UInt32(max(0, min(255, Int((value * 255).rounded()))))
        }
        return (byte(r) << 16) | (byte(g) << 8) | byte(b)
    }
}
