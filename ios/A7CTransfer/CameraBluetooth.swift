import Combine
import CoreBluetooth
import Foundation

struct BluetoothCamera: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let rssi: Int?
    let isRemembered: Bool
}

struct CameraWiFiCredentials: Sendable {
    let ssid: String
    let password: String
}

enum CameraWiFiState: Int, Sendable {
    // A7C II wire values. Creators' App maps these to a differently ordered Java enum.
    case terminated = 0
    case launching = 1
    case launched = 2
    case terminating = 3
}

enum CameraBluetoothError: LocalizedError {
    case unavailable(String)
    case busy
    case timeout(String)
    case disconnected
    case missingCharacteristic(String)
    case malformedCredentials
    case operation(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason): return reason
        case .busy: return "蓝牙正在处理上一项操作，请稍候。"
        case .timeout(let operation): return "\(operation)超时，请确认相机已开机且未被其他应用占用。"
        case .disconnected: return "相机蓝牙已断开。"
        case .missingCharacteristic(let uuid): return "相机未提供所需蓝牙接口（\(uuid)）。请导出诊断。"
        case .malformedCredentials: return "未能从相机读取有效的 Wi-Fi 名称和密码，请导出诊断。"
        case .operation(let message): return message
        }
    }
}

/// BLE orchestration only. The caller must join the returned network and verify PTP/IP separately.
/// Protocol provenance and limitations: research/ble/BLE-IMPLEMENTATION-NOTES.md.
@MainActor
final class CameraBluetooth: NSObject, ObservableObject {
    @Published private(set) var cameras: [BluetoothCamera] = []
    @Published private(set) var status = "蓝牙尚未启动"
    @Published private(set) var isScanning = false
    @Published private(set) var isConnected = false
    @Published private(set) var isWorking = false
    @Published private(set) var connectedCameraID: UUID?
    @Published private(set) var batteryLevel: Int?
    @Published private(set) var cameraWiFiState: CameraWiFiState?
    @Published private(set) var logs: [String] = []

    var diagnosticHandler: (@MainActor (String) -> Void)?
    var disconnectionHandler: (@MainActor () -> Void)?
    var diagnosticText: String {
        "A7C 蓝牙诊断（不含相机名称、蓝牙标识、SSID、密码或原始特征值）\n" + logs.joined(separator: "\n")
    }
    var isBusy: Bool { isWorking }
    var rememberedCameraID: UUID? {
        UserDefaults.standard.string(forKey: Self.rememberedKey).flatMap(UUID.init(uuidString:))
    }

    private static let rememberedKey = "sonyBluetoothCameraIdentifier"
    private static let controlService = CBUUID(string: "8000CC00-CC00-FFFF-FFFF-FFFFFFFFFFFF")
    private static let pairingService = CBUUID(string: "8000EE00-EE00-FFFF-FFFF-FFFFFFFFFFFF")
    private static let locationService = CBUUID(string: "8000DD00-DD00-FFFF-FFFF-FFFFFFFFFFFF")
    private static let remoteService = CBUUID(string: "8000FF00-FF00-FFFF-FFFF-FFFFFFFFFFFF")
    private static func characteristic(_ short: String) -> CBUUID {
        CBUUID(string: "0000\(short)-0000-1000-8000-00805F9B34FB")
    }

    private var central: CBCentralManager!
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var peripheral: CBPeripheral?
    private var characteristics: [CBUUID: CBCharacteristic] = [:]
    private var discoveryRemaining: Set<CBUUID> = []
    private var scanWhenReady = false
    private var scanTimeout: Task<Void, Never>?
    private var operationTimeout: Task<Void, Never>?
    private var pending: CheckedContinuation<Data, Error>?
    private var pendingKind: PendingKind?
    private var pendingID: UUID?
    private var pairingInitialized = false
    private enum PendingKind: Equatable { case discovery, read(CBUUID), write(CBUUID), notify(CBUUID) }

    override init() {
        super.init()
        // Delegate callbacks use the main queue. @preconcurrency conformances preserve this
        // CoreBluetooth contract while checking MainActor isolation at runtime.
        central = CBCentralManager(delegate: self, queue: .main,
                                  options: [CBCentralManagerOptionShowPowerAlertKey: true])
    }

    func startScanning(continuous: Bool = false) {
        guard !isWorking else { return }
        scanWhenReady = true
        guard central.state == .poweredOn else {
            status = availabilityMessage
            return
        }
        scanWhenReady = false
        stopScanning()
        if let id = rememberedCameraID,
           let saved = central.retrievePeripherals(withIdentifiers: [id]).first {
            rememberDiscovered(saved, rssi: nil, name: saved.name)
        }
        for connected in central.retrieveConnectedPeripherals(withServices: [Self.controlService, Self.pairingService]) {
            rememberDiscovered(connected, rssi: nil, name: connected.name)
        }
        // Some Sony firmware advertises only manufacturer data; filtering by service misses it.
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        isScanning = true
        status = continuous ? "等待相机开启蓝牙" : "正在搜索附近的 SONY 相机"
        log("开始前台扫描（SONY 相机制造商标识/服务/名称筛选）")
        if !continuous {
            scanTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled else { return }
                self?.stopScanning()
                if self?.isConnected == false { self?.status = "搜索结束，选择相机连接" }
            }
        }
    }

    func stopScanning() {
        scanWhenReady = false
        scanTimeout?.cancel()
        scanTimeout = nil
        central.stopScan()
        isScanning = false
    }

    /// Discovers GATT without sending pairing, Wi-Fi, shutter, or configuration commands.
    func connect(id: UUID) async throws {
        guard !isWorking else { throw CameraBluetoothError.busy }
        if isConnected, connectedCameraID == id { return }
        try await waitUntilReady(seconds: 8)
        // A known identifier can be returned even while the camera is powered off. Connecting that
        // stale peripheral makes CoreBluetooth wait on a link that cannot form. Keep scanning until
        // the camera actually advertises, which is what happens when the user powers it on later.
        var candidate = central.retrieveConnectedPeripherals(
            withServices: [Self.controlService, Self.pairingService]
        ).first { $0.identifier == id }
        startScanning(continuous: true)
        defer { stopScanning() }
        if candidate == nil {
            status = "等待相机开启蓝牙"
            log("等待目标相机出现在蓝牙广播中")
            let deadline = Date().addingTimeInterval(120)
            while Date() < deadline {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(200))
                if let found = peripherals[id] {
                    candidate = found
                    break
                }
            }
        }
        guard let candidate else {
            status = "未发现相机蓝牙"
            throw CameraBluetoothError.unavailable(
                "仍未发现相机，请确认相机已开机、蓝牙遥控已开启，并靠近手机。"
            )
        }
        isWorking = true
        defer { isWorking = false }
        stopScanning()
        disconnectCurrent()
        peripheral = candidate
        peripherals[id] = candidate
        candidate.delegate = self
        characteristics.removeAll()
        status = "正在连接相机蓝牙"
        log("开始连接；连接成功后枚举 GATT，不等同于 Wi-Fi 就绪")
        do {
            _ = try await operation(.discovery, label: "连接和发现相机蓝牙服务", seconds: 15) {
                if candidate.state == .connected { candidate.discoverServices(nil) }
                else { central.connect(candidate, options: nil) }
            }
            UserDefaults.standard.set(id.uuidString, forKey: Self.rememberedKey)
            connectedCameraID = id
            isConnected = true
            status = "蓝牙已连接，可以启动相机 Wi-Fi"
            await monitorCameraStatusIfAvailable()
        } catch {
            disconnectCurrent()
            status = "蓝牙连接失败"
            throw error
        }
    }

    /// Performs only source-documented Sony writes: EE01 pairing init and CC08 Wi-Fi ON.
    /// Credentials are kept in memory and never written to diagnostics or UserDefaults.
    func prepareWiFi() async throws -> CameraWiFiCredentials {
        guard !isWorking else { throw CameraBluetoothError.busy }
        guard isConnected, peripheral?.state == .connected else { throw CameraBluetoothError.disconnected }
        isWorking = true
        defer { isWorking = false }
        do {
            // Validate handover support before modifying any state.
            let wifi = try require("CC08", property: .write)
            _ = try require("CC06", property: .read)
            _ = try require("CC07", property: .read)
            status = "正在确认相机蓝牙配对"
            if !pairingInitialized,
               let pairing = characteristics[Self.characteristic("EE01")], pairing.properties.contains(.write),
               pairing.service?.uuid == Self.pairingService {
                // iOS has no explicit createBond API. A protected read lets the system establish
                // encryption first, matching CameraSync Android's bond-then-EE01 ordering.
                // Some firmware requires EE01 before credentials are readable; the documented init
                // remains the next step if that first protected read is denied.
                do { _ = try await read(try require("CC06", property: .read), seconds: 30) }
                catch {
                    if error is CancellationError { throw error }
                    guard peripheral?.state == .connected else { throw error }
                    log("配对前凭证读取未获准，继续公开源码中的 EE01 初始化")
                }
                log("执行公开源码中的 Sony EE01 配对初始化；如系统提示，请确认配对")
                try await write(Data([0x06, 0x08, 0x01, 0, 0, 0, 0]), to: pairing, seconds: 30)
                pairingInitialized = true
            } else {
                log("使用当前蓝牙配对访问 Wi-Fi 接口")
            }
            let statusCharacteristic = characteristics[Self.characteristic("CC09")]
            if let statusCharacteristic {
                try await waitForWiFiLaunched(
                    statusCharacteristic: statusCharacteristic,
                    wifiCharacteristic: wifi
                )
            } else {
                // Older camera/firmware combinations may not expose CC09. Keep the bounded
                // credential retry as a compatibility fallback.
                log("相机未提供 CC09 Wi-Fi 状态，使用凭证读取作为兼容判断")
                status = "正在通过蓝牙启动相机 Wi-Fi"
                try await write(Data([0x01]), to: wifi, seconds: 20)
                try await Task.sleep(for: .seconds(2))
            }
            var lastError: Error = CameraBluetoothError.malformedCredentials
            for attempt in 1...3 {
                try Task.checkCancellation()
                do {
                    let ssidData = try await read(try require("CC06", property: .read))
                    let passwordData = try await read(try require("CC07", property: .read))
                    let ssid = try Self.decodeCredential(ssidData, isSSID: true)
                    let password = try Self.decodeCredential(passwordData, isSSID: false)
                    status = "已取得相机 Wi-Fi 信息，等待系统加入网络"
                    log("已取得有效 Wi-Fi 凭证（内容已隐藏）；交由系统加入网络")
                    return CameraWiFiCredentials(ssid: ssid, password: password)
                } catch {
                    if error is CancellationError { throw error }
                    guard isConnected, peripheral?.state == .connected else { throw error }
                    lastError = error
                    log("读取 Wi-Fi 信息第 \(attempt) 次未完成")
                    if attempt < 3 { try await Task.sleep(for: .seconds(2)) }
                }
            }
            throw lastError
        } catch {
            if error is CancellationError { disconnectCurrent() }
            status = "相机 Wi-Fi 启动未完成"
            log("Wi-Fi 准备失败：\(safeError(error))")
            throw error
        }
    }

    private func monitorCameraStatusIfAvailable() async {
        guard let statusCharacteristic = characteristics[Self.characteristic("CC09")],
              statusCharacteristic.service?.uuid == Self.controlService else {
            log("相机未提供 CC09 Wi-Fi 状态通知")
            return
        }
        if statusCharacteristic.properties.contains(.notify), !statusCharacteristic.isNotifying {
            do {
                try await setNotifications(true, for: statusCharacteristic, seconds: 4)
            } catch {
                if error is CancellationError { return }
                log("订阅 CC09 Wi-Fi 状态未完成：\(safeError(error))")
            }
        }
        do {
            _ = try await readCameraWiFiState()
        } catch {
            if error is CancellationError { return }
            log("读取 CC09 Wi-Fi 状态未完成：\(safeError(error))")
        }
    }

    private func readCameraWiFiState() async throws -> CameraWiFiState? {
        guard let statusCharacteristic = characteristics[Self.characteristic("CC09")],
              statusCharacteristic.properties.contains(.read) else {
            throw CameraBluetoothError.missingCharacteristic("CC09")
        }
        let data = try await read(statusCharacteristic, seconds: 4, disconnectOnTimeout: false)
        if let parsed = Self.decodeWiFiState(data) {
            cameraWiFiState = parsed
        }
        return cameraWiFiState
    }

    private func waitForWiFiLaunched(
        statusCharacteristic: CBCharacteristic,
        wifiCharacteristic: CBCharacteristic
    ) async throws {
        let startedAt = Date()
        var lastRead = Date.distantPast
        var lastCommandAt: Date?
        var commandCount = 0
        while Date().timeIntervalSince(startedAt) < 30 {
            try Task.checkCancellation()
            if cameraWiFiState == .launched {
                // CC09 describes the camera state machine. The hotspot may not yet be
                // discoverable or joined by the phone, so the caller still waits for a
                // local camera-subnet route before reporting the connection as ready.
                status = "相机已响应 Wi-Fi 启动，等待手机网络就绪"
                log("CC09 报告 Wi-Fi 已启动，继续等待手机实际进入相机网络")
                return
            }

            let canSendCommand = cameraWiFiState == nil || cameraWiFiState == .terminated
            let commandAge = lastCommandAt.map { Date().timeIntervalSince($0) } ?? .greatestFiniteMagnitude
            if canSendCommand, commandCount < 2, commandAge >= 5 {
                commandCount += 1
                status = commandCount == 1 ? "正在通过蓝牙启动相机 Wi-Fi" : "正在重试启动相机 Wi-Fi"
                log("CC09 允许启动，写入 CC08（第 \(commandCount) 次）")
                try await write(Data([0x01]), to: wifiCharacteristic, seconds: 10)
                lastCommandAt = .now
            }
            if Date().timeIntervalSince(lastRead) >= 1 {
                do {
                    _ = try await readCameraWiFiState()
                } catch {
                    if error is CancellationError { throw error }
                    log("等待 Wi-Fi 启动时读取 CC09 未完成：\(safeError(error))")
                }
                lastRead = .now
            }
            try await Task.sleep(for: .milliseconds(300))
        }
        status = "相机 Wi-Fi 未启动"
        throw CameraBluetoothError.timeout("启动相机 Wi-Fi")
    }

    func disconnect() {
        stopScanning()
        disconnectCurrent()
        status = "蓝牙已断开"
    }

    func refreshBatteryLevel() async {
        guard isConnected, !isWorking,
              let characteristic = characteristics[Self.characteristic("CC10")],
              characteristic.properties.contains(.read),
              characteristic.service?.uuid == Self.controlService else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            let data = try await read(characteristic, seconds: 5, disconnectOnTimeout: false)
            if let value = Self.decodeBatteryLevel(data) { batteryLevel = value }
            if characteristic.properties.contains(.notify), !characteristic.isNotifying {
                try? await setNotifications(true, for: characteristic, seconds: 4)
            }
        } catch {
            log("读取相机电量未完成：\(safeError(error))")
        }
    }

    private func disconnectCurrent() {
        finish(.failure(CameraBluetoothError.disconnected))
        if let peripheral {
            central.cancelPeripheralConnection(peripheral)
            peripheral.delegate = nil
        }
        peripheral = nil
        characteristics.removeAll()
        discoveryRemaining.removeAll()
        isConnected = false
        connectedCameraID = nil
        batteryLevel = nil
        cameraWiFiState = nil
        pairingInitialized = false
    }

    private var availabilityMessage: String {
        switch central.state {
        case .poweredOn: return "蓝牙已就绪"
        case .poweredOff: return "请在 iPhone 设置中打开蓝牙。"
        case .unauthorized: return "请在 iPhone 设置中允许本应用使用蓝牙。"
        case .unsupported: return "此设备不支持蓝牙连接。"
        case .resetting: return "系统蓝牙正在重置，请稍后重试。"
        default: return "正在等待系统蓝牙就绪"
        }
    }

    private func waitUntilReady(seconds: Double) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while central.state != .poweredOn {
            switch central.state {
            case .unauthorized, .unsupported, .poweredOff:
                throw CameraBluetoothError.unavailable(availabilityMessage)
            default:
                break
            }
            guard Date() < deadline else {
                throw CameraBluetoothError.unavailable(availabilityMessage)
            }
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    private func operation(_ kind: PendingKind, label: String, seconds: Double = 15,
                           disconnectOnTimeout: Bool = true,
                           begin: () -> Void) async throws -> Data {
        try Task.checkCancellation()
        guard pending == nil else { throw CameraBluetoothError.busy }
        let operationID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                pendingID = operationID
                pendingKind = kind
                operationTimeout = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(seconds))
                    guard !Task.isCancelled else { return }
                    // A timed-out GATT response cannot safely be correlated with a later request.
                    self?.finish(.failure(CameraBluetoothError.timeout(label)))
                    if disconnectOnTimeout { self?.disconnectCurrent() }
                }
                begin()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.pendingID == operationID else { return }
                self.finish(.failure(CancellationError()))
                self.disconnectCurrent()
            }
        }
    }

    private func finish(_ result: Result<Data, Error>) {
        operationTimeout?.cancel()
        operationTimeout = nil
        let continuation = pending
        pending = nil
        pendingKind = nil
        pendingID = nil
        continuation?.resume(with: result)
    }

    private func require(_ short: String, property: CBCharacteristicProperties) throws -> CBCharacteristic {
        let uuid = Self.characteristic(short)
        guard let value = characteristics[uuid], value.properties.contains(property),
              value.service?.uuid == (short == "EE01" ? Self.pairingService : Self.controlService) else {
            throw CameraBluetoothError.missingCharacteristic(short)
        }
        return value
    }

    private func read(_ characteristic: CBCharacteristic, seconds: Double = 15,
                      disconnectOnTimeout: Bool = true) async throws -> Data {
        guard let peripheral, peripheral.state == .connected else { throw CameraBluetoothError.disconnected }
        return try await operation(.read(characteristic.uuid), label: "读取相机蓝牙信息",
                                   seconds: seconds,
                                   disconnectOnTimeout: disconnectOnTimeout) {
            peripheral.readValue(for: characteristic)
        }
    }

    private func setNotifications(_ enabled: Bool, for characteristic: CBCharacteristic,
                                  seconds: Double) async throws {
        guard let peripheral, peripheral.state == .connected else { throw CameraBluetoothError.disconnected }
        _ = try await operation(.notify(characteristic.uuid), label: "订阅相机状态",
                                seconds: seconds, disconnectOnTimeout: false) {
            peripheral.setNotifyValue(enabled, for: characteristic)
        }
    }

    private func write(_ data: Data, to characteristic: CBCharacteristic, seconds: Double) async throws {
        guard let peripheral, peripheral.state == .connected else { throw CameraBluetoothError.disconnected }
        _ = try await operation(.write(characteristic.uuid), label: "发送相机蓝牙指令", seconds: seconds) {
            peripheral.writeValue(data, for: characteristic, type: .withResponse)
        }
    }

    static func decodeCredential(_ data: Data, isSSID: Bool) throws -> String {
        guard data.count > 3 else { throw CameraBluetoothError.malformedCredentials }
        // Creators protocol uses a three-byte header. Accept a NUL terminator, never trim legitimate spaces.
        let payload = data.dropFirst(3).prefix(while: { $0 != 0 })
        guard !payload.isEmpty, payload.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }),
              let string = String(data: Data(payload), encoding: .ascii),
              isSSID ? payload.count <= 32 : (8...63).contains(payload.count) else {
            throw CameraBluetoothError.malformedCredentials
        }
        return string
    }

    /// CC09 carries a sequence of length-prefixed status records:
    /// `value length (1 byte) + tag (2 bytes, big-endian) + value`.
    /// On A7C II, `04 00 01 02 00` means tag 1 / Launched. Wire values are
    /// 0=Terminated, 1=Launching, 2=Launched, 3=Terminating. The second value byte
    /// is a separate Wi-Fi error code, not part of the state integer.
    static func decodeWiFiState(_ data: Data) -> CameraWiFiState? {
        let bytes = [UInt8](data)
        guard bytes.count >= 5 else { return nil }

        func knownValue(_ payload: ArraySlice<UInt8>) -> CameraWiFiState? {
            guard let raw = payload.first else { return nil }
            return CameraWiFiState(rawValue: Int(raw))
        }

        var offset = 0
        while offset + 4 <= bytes.count {
            let recordLength = Int(bytes[offset])
            let recordEnd = offset + 1 + recordLength
            guard recordLength >= 3, recordEnd <= bytes.count else { break }
            let tag = UInt16(bytes[offset + 1]) << 8 | UInt16(bytes[offset + 2])
            if tag == 1,
               let state = knownValue(bytes[(offset + 3)..<recordEnd]) {
                return state
            }
            offset = recordEnd
        }

        // A few public traces isolate the five-byte Wi-Fi record without the rest of
        // the status bundle. Accept that exact shape as a compatibility fallback.
        for index in 0...(bytes.count - 5) where bytes[index] == 0x04 &&
            bytes[index + 1] == 0x00 && bytes[index + 2] == 0x01 {
            if let state = knownValue(bytes[(index + 3)..<(index + 5)]) {
                    return state
            }
        }
        return nil
    }

    static func decodeBatteryLevel(_ data: Data) -> Int? {
        guard data.count >= 8 else { return nil }
        let bytes = [UInt8](data)
        let count = Int(bytes[3])
        guard count > 0 else { return nil }
        var offset = 4
        var values: [(position: UInt8, status: UInt8, percentage: Int)] = []
        for _ in 0..<count {
            guard offset + 7 <= bytes.count else { break }
            let flags = bytes[offset]
            let position = bytes[offset + 1]
            let status = bytes[offset + 2]
            let bigEndian = Int(bytes[offset + 3]) << 24
                | Int(bytes[offset + 4]) << 16
                | Int(bytes[offset + 5]) << 8
                | Int(bytes[offset + 6])
            let littleEndian = Int(bytes[offset + 6]) << 24
                | Int(bytes[offset + 5]) << 16
                | Int(bytes[offset + 4]) << 8
                | Int(bytes[offset + 3])
            let percentage = (0...100).contains(bigEndian) ? bigEndian
                : ((0...100).contains(littleEndian) ? littleEndian : -1)
            if flags & 0x01 != 0, percentage >= 0 {
                values.append((position, status, percentage))
            }
            offset += 7
        }
        if let body = values.first(where: { $0.position == 0x01 }) { return body.percentage }
        if let first = values.first { return first.percentage }

        // A7C II firmware uses a longer body-status prefix than the generic Sony layout.
        // The percentage is still stored as a four-byte integer, so scan aligned payload
        // windows and retain the strongest valid 1...100 value.
        var scannedPercentage = 0
        guard bytes.count >= 8 else { return nil }
        for index in 4...(bytes.count - 4) {
            let big = Int(bytes[index]) << 24
                | Int(bytes[index + 1]) << 16
                | Int(bytes[index + 2]) << 8
                | Int(bytes[index + 3])
            let little = Int(bytes[index + 3]) << 24
                | Int(bytes[index + 2]) << 16
                | Int(bytes[index + 1]) << 8
                | Int(bytes[index])
            if (1...100).contains(big) { scannedPercentage = max(scannedPercentage, big) }
            if (1...100).contains(little) { scannedPercentage = max(scannedPercentage, little) }
        }
        if scannedPercentage > 0 { return scannedPercentage }

        // Some body/firmware builds return only the level status rather than a percentage.
        offset = 4
        for _ in 0..<count {
            guard offset + 7 <= bytes.count else { break }
            let flags = bytes[offset]
            let level = bytes[offset + 2]
            if flags & 0x01 != 0 {
                switch level {
                case 0x05: return 100
                case 0x04: return 75
                case 0x03: return 50
                case 0x02: return 25
                default: break
                }
            }
            offset += 7
        }
        return nil
    }

    private func rememberDiscovered(_ value: CBPeripheral, rssi: Int?, name: String?) {
        peripherals[value.identifier] = value
        let camera = BluetoothCamera(id: value.identifier, name: name ?? "SONY 相机", rssi: rssi,
                                     isRemembered: value.identifier == rememberedCameraID)
        if let index = cameras.firstIndex(where: { $0.id == camera.id }) { cameras[index] = camera }
        else { cameras.append(camera); log("发现 SONY 相机（名称与设备标识已隐藏）") }
    }

    private func log(_ message: String) {
        let line = "[\(Date.now.formatted(date: .omitted, time: .standard))] \(message)"
        logs.append(line)
        if logs.count > 250 { logs.removeFirst(logs.count - 250) }
        diagnosticHandler?(line)
    }

    private func safeError(_ error: Error) -> String {
        // System error userInfo may carry identifying values. Export only domain/code.
        let ns = error as NSError
        if error is CancellationError { return "操作取消" }
        if let known = error as? CameraBluetoothError { return known.localizedDescription }
        return "\(ns.domain) code=\(ns.code)"
    }
}

extension CameraBluetooth: @preconcurrency CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            log("系统蓝牙状态：\(central.state.rawValue)")
            if central.state == .poweredOn {
                status = "蓝牙已就绪"
                if scanWhenReady { startScanning() }
            } else {
                stopScanning()
                disconnectCurrent()
                status = availabilityMessage
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover value: CBPeripheral,
                                   advertisementData: [String: Any], rssi RSSI: NSNumber) {
        MainActor.assumeIsolated {
            let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
            let manufacturer = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
            let sonyCamera = manufacturer.map { Array($0.prefix(4)) == [0x2D, 0x01, 0x03, 0x00] } ?? false
            let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? value.name
            let knownService = services.contains { [Self.controlService, Self.pairingService, Self.locationService, Self.remoteService].contains($0) }
            let knownName = name.map { name in ["ILCE-", "ZV-", "DSC-", "ILME-"].contains { name.uppercased().hasPrefix($0) } } ?? false
            guard sonyCamera || knownService || knownName || value.identifier == rememberedCameraID else { return }
            rememberDiscovered(value, rssi: RSSI.intValue == 127 ? nil : RSSI.intValue, name: name)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect value: CBPeripheral) {
        MainActor.assumeIsolated {
            guard value === peripheral else { return }
            log("蓝牙链路已建立，正在枚举服务")
            value.discoverServices(nil)
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect value: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            guard value === peripheral else { return }
            log("蓝牙连接失败：\(error.map(safeError) ?? "无错误代码")")
            finish(.failure(error ?? CameraBluetoothError.disconnected))
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral value: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            guard value === peripheral else { return }
            log("蓝牙链路断开：\(error.map(safeError) ?? "正常断开")")
            finish(.failure(error ?? CameraBluetoothError.disconnected))
            isConnected = false
            connectedCameraID = nil
            batteryLevel = nil
            pairingInitialized = false
            characteristics.removeAll()
            status = "相机蓝牙已断开"
            disconnectionHandler?()
        }
    }
}

extension CameraBluetooth: @preconcurrency CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            guard peripheral === self.peripheral, pendingKind == .discovery else { return }
            if let error { finish(.failure(error)); return }
            let services = peripheral.services ?? []
            log("GATT 服务数：\(services.count)")
            discoveryRemaining = Set(services.map(\.uuid))
            if services.isEmpty { finish(.failure(CameraBluetoothError.operation("相机没有返回蓝牙服务。"))); return }
            for service in services {
                log("GATT service \(service.uuid.uuidString)")
                peripheral.discoverCharacteristics(nil, for: service)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        MainActor.assumeIsolated {
            guard peripheral === self.peripheral, pendingKind == .discovery else { return }
            if let error { finish(.failure(error)); return }
            for characteristic in service.characteristics ?? [] {
                characteristics[characteristic.uuid] = characteristic
                log("GATT characteristic \(characteristic.uuid.uuidString) properties=0x\(String(characteristic.properties.rawValue, radix: 16))")
            }
            discoveryRemaining.remove(service.uuid)
            if discoveryRemaining.isEmpty { finish(.success(Data())) }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            if characteristic.uuid == Self.characteristic("CC10"), error == nil,
               let value = characteristic.value {
                let level = Self.decodeBatteryLevel(value)
                let hex = value.map { String(format: "%02X", $0) }.joined(separator: " ")
                log("CC10 电量包 bytes=\(value.count) level=\(level.map(String.init) ?? "unknown") raw=[\(hex)]")
                if let level { batteryLevel = level }
            }
            if characteristic.uuid == Self.characteristic("CC09"), error == nil,
               let value = characteristic.value {
                let state = Self.decodeWiFiState(value)
                let hex = value.map { String(format: "%02X", $0) }.joined(separator: " ")
                log("CC09 状态包 bytes=\(value.count) Wi-Fi=\(state.map { "\($0.rawValue)" } ?? "unknown") raw=[\(hex)]")
                if let state { cameraWiFiState = state }
            }
            guard peripheral === self.peripheral, pendingKind == .read(characteristic.uuid) else { return }
            log("GATT read \(characteristic.uuid.uuidString) bytes=\(characteristic.value?.count ?? 0) error=\(error.map(safeError) ?? "none")；值已隐藏")
            if let error { finish(.failure(error)) }
            else { finish(.success(characteristic.value ?? Data())) }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            guard peripheral === self.peripheral, pendingKind == .write(characteristic.uuid) else { return }
            log("GATT write \(characteristic.uuid.uuidString) error=\(error.map(safeError) ?? "none")")
            if let error { finish(.failure(error)) }
            else { finish(.success(Data())) }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        MainActor.assumeIsolated {
            guard peripheral === self.peripheral, pendingKind == .notify(characteristic.uuid) else { return }
            if let error { finish(.failure(error)) }
            else { finish(.success(Data())) }
        }
    }
}
