import Foundation
import Network

enum WirelessReceiveMode: String, CaseIterable, Identifiable, Codable {
    static let preferenceKey = "wirelessReceiveMode"
    case continuous, classic, compare
    var id: Self { self }

    var title: String {
        switch self {
        case .continuous: "连续接收"
        case .classic: "标准接收"
        case .compare: "同文件对比"
        }
    }

    static var current: Self {
        UserDefaults.standard.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .continuous
    }
}

/// One aggregate per file. Time spent waiting for the camera and the network is inseparable
/// here. Use the TCP report as context, never as a physical Wi-Fi speed measurement.
struct WirelessTiming: Codable {
    var timeToData: Duration = .zero
    var reads: Duration = .zero
    var control: Duration = .zero
    var response: Duration = .zero
    var progress: Duration = .zero
    var writes: Duration = .zero
    var frames = 0
    var payloadReads = 0
    var largestFrame = 0
    var smallFinalFrames = 0
    var receives = 0
    var requests = 0

    mutating func add(_ other: Self) {
        timeToData += other.timeToData
        reads += other.reads
        control += other.control
        response += other.response
        payloadReads += other.payloadReads
        largestFrame = max(largestFrame, other.largestFrame)
        smallFinalFrames += other.smallFinalFrames
        progress += other.progress
        frames += other.frames
        writes += other.writes
        receives += other.receives
        requests += other.requests
    }

    func summary(elapsed: Duration, mode: WirelessReceiveMode) -> String {
        let other = max(.zero, elapsed - timeToData - reads - control - response - progress - writes)
        return String(format: "无线分段 %@ | %d 次有效请求，%d 个数据包，最大载荷 %d B，短尾包 %d 个，%d 次载荷读取，%d 次网络读取，首包头 %.0f ms，载荷 %.0f ms，后续包头 %.0f ms，末尾响应 %.0f ms，写入与同步 %.0f ms，进度 %.0f ms，其余 %.0f ms",
                      mode.title, requests, frames, largestFrame, smallFinalFrames, payloadReads, receives,
                      timeToData.millisecondsValue, reads.millisecondsValue, control.millisecondsValue,
                      response.millisecondsValue, writes.millisecondsValue,
                      progress.millisecondsValue, other.millisecondsValue)
    }

    static func environment(_ path: NWPath?) -> String {
        let system = ProcessInfo.processInfo
        let power = system.isLowPowerModeEnabled ? "开启" : "关闭"
        let quality: String
        if #available(iOS 26.0, macOS 26.0, *), let path {
            switch path.linkQuality {
            case .minimal: quality = "较差"
            case .moderate: quality = "一般"
            case .good: quality = "良好"
            default: quality = "未知"
            }
        } else { quality = "未知" }
        let heat: String
        switch system.thermalState {
        case .nominal: heat = "正常"
        case .fair: heat = "略热"
        case .serious: heat = "过热"
        case .critical: heat = "严重过热"
        @unknown default: heat = "未知"
        }
        return "系统链路质量 \(quality)，低电量模式\(power)，设备温度\(heat)"
    }

    static func linkSummary(_ report: NWConnection.DataTransferReport) -> String {
        guard let path = report.pathReports.max(by: { $0.receivedApplicationByteCount < $1.receivedApplicationByteCount }) else {
            return "无线链路 | 系统未提供路径报告"
        }
        let radio: String
        if case .wifi(let standard) = path.radioType {
            radio = "802.11\(standard)"
        } else {
            radio = String(describing: path.interface.type)
        }
        return String(format: "无线链路 | %@，TCP 平滑往返 %.1f ms，最小 %.1f ms，重复 %llu B，乱序 %llu B，接收 %llu B",
                      radio, path.transportSmoothedRTT * 1000, path.transportMinimumRTT * 1000,
                      path.receivedTransportDuplicateByteCount, path.receivedTransportOutOfOrderByteCount,
                      path.receivedApplicationByteCount)
    }
}

extension Duration {
    var millisecondsValue: Double {
        Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
    }
}

/// Compare only complete, same-size ranges in ABBA groups. No extra camera reads
/// or duplicate saves. An interrupted group or short final range never biases the ratio.
struct WirelessComparison: Codable {
    private var count = 0
    private var width: UInt64 = 0
    private var pendingClassic: Duration = .zero
    private var pendingContinuous: Duration = .zero
    private var classic: Duration = .zero
    private var continuous: Duration = .zero
    private(set) var bytesPerMode: UInt64 = 0
    private(set) var groups = 0

    var isComplete: Bool { groups > 0 && classic > .zero && continuous > .zero }
    var continuousSpeed: Double { isComplete ? Double(bytesPerMode) / 1000 / continuous.millisecondsValue : 0 }
    var classicSpeed: Double { isComplete ? Double(bytesPerMode) / 1000 / classic.millisecondsValue : 0 }
    var useContinuous: Bool { count == 0 || count == 3 }

    mutating func discardPartialGroup() {
        count = 0
        pendingClassic = .zero
        pendingContinuous = .zero
    }

    mutating func record(bytes: UInt64, elapsed: Duration) {
        guard count == 0 || bytes == width else { discardPartialGroup(); return }
        width = bytes
        if useContinuous { pendingContinuous += elapsed } else { pendingClassic += elapsed }
        count += 1
        if count == 4 {
            classic += pendingClassic
            continuous += pendingContinuous
            bytesPerMode += 2 * width
            groups += 1
            discardPartialGroup()
        }
    }

    mutating func addCompletedGroups(from file: Self) {
        classic += file.classic
        continuous += file.continuous
        bytesPerMode += file.bytesPerMode
        groups += file.groups
    }

    var summary: String {
        guard isComplete else {
            return "无线对比 | 未凑齐 4 个等长分块，建议选一张大于 32 MiB 的 RAW"
        }
        let fast = continuousSpeed
        let baseline = classicSpeed
        return String(format: "无线对比 | %d 组，每种各 %.1f MB，连续 %.2f MB/s，标准 %.2f MB/s，差异 %+.1f%%（含命令，不含相册）",
                      groups, Double(bytesPerMode) / 1e6, fast, baseline, (fast / baseline - 1) * 100)
    }
}

/// An anonymous summary of the last successful wireless batch. A failed or USB
/// transfer must not replace it. Group boundaries never carry over between files.
struct WirelessBatch: Codable {
    var files = 0
    var timing = WirelessTiming()
    var comparison = WirelessComparison()
    var mode: WirelessReceiveMode?
    var environment: String?
    var bytes: UInt64 = 0
    var elapsed: Duration = .zero

    mutating func record(mode: WirelessReceiveMode, timing: WirelessTiming,
                         comparison: WirelessComparison, bytes: UInt64, duration: Duration,
                         environment: String) {
        files += 1
        self.mode = mode
        self.environment = environment
        self.timing.add(timing)
        self.comparison.addCompletedGroups(from: comparison)
        self.bytes += bytes
        elapsed += duration
    }
}

/// Only the latest completed batch is persisted. No camera IDs, addresses,
/// photo names, media, or Wi-Fi credentials are stored in this report.
struct WirelessReport: Codable {
    private static let preferenceKey = "lastWirelessBatch"
    private(set) var appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    let date: Date
    let batch: WirelessBatch
    let total: Duration
    let saveWait: Duration
    var link: String?

    var receiveSpeed: Double { Double(batch.bytes) / 1000 / max(0.001, batch.elapsed.millisecondsValue) }
    var overallSpeed: Double { Double(batch.bytes) / 1000 / max(0.001, total.millisecondsValue) }

    var copyText: String {
        var lines = ["ShotPort \(appVersion) · \(date.formatted(date: .numeric, time: .standard))"]
        lines.append(String(format: "%d 个文件 · %llu B · %.2f 秒 · 整体 %.2f MB/s",
                            batch.files, batch.bytes, total.millisecondsValue / 1000, overallSpeed))
        lines.append(String(format: "接收 %.2f MB/s · 额外等待保存 %.2f 秒",
                            receiveSpeed, saveWait.millisecondsValue / 1000))
        if batch.mode == .compare { lines.append(batch.comparison.summary) }
        if let mode = batch.mode { lines.append(batch.timing.summary(elapsed: batch.elapsed, mode: mode)) }
        if let environment = batch.environment { lines.append(environment) }
        if let link { lines.append(link) }
        return lines.joined(separator: "\n")
    }

    static func restore() -> Self? {
        guard let data = UserDefaults.standard.data(forKey: Self.preferenceKey) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func persist() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.preferenceKey)
        }
    }
}
