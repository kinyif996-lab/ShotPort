import Darwin
import Foundation
import Network

/// Local protocol check. The endpoint cannot be changed to a physical camera.
@main
struct TransferCheck {
    @MainActor static func main() async throws {
        let args = CommandLine.arguments
        let output = URL(fileURLWithPath: args[2])
        let scenario = args[3]
        let mode = args[4]
        UserDefaults.standard.setVolatileDomain(["wirelessReceiveMode": mode], forName: UserDefaults.argumentDomain)
        let transport = PTPIPTransport()
        var messages: [String] = []
        transport.diagnosticHandler = { text in
            messages.append(text)
            if text.hasPrefix("无线") { print(text) }
        }
        try await transport.connect(to: .init(host: "127.0.0.1", port: UInt16(args[1])!))
        let page = try await transport.listPhotoPage()
        precondition(page.photos.count == 1)
        let photo = page.photos[0]
        #if !BASELINE
        transport.beginWirelessBatch()
        #endif
        let start = ContinuousClock.now
        var latest: Int64 = 0
        let transfer = Task { @MainActor in
            try await transport.downloadOriginal(photo, to: output) { bytes, total in
                precondition(bytes >= latest && total == photo.byteCount && bytes <= total!)
                latest = bytes
            }
        }
        if scenario == "cancel" {
            try await Task.sleep(for: .milliseconds(120))
            transfer.cancel()
        }
        do {
            try await transfer.value
            let dt = start.duration(to: .now).components
            precondition(["normal", "small", "shortRange", "busy", "fallback", "paced", "probe", "framed",
                          "tail", "parameter", "model", "split", "unknown"].contains(scenario))
            #if !BASELINE
            let stats = transport.wirelessBatch
            precondition(stats.bytes == UInt64(photo.byteCount!) && stats.mode?.rawValue == mode)
            let timing = stats.timing
            let measured = timing.timeToData + timing.control + timing.response + timing.writes + timing.progress + timing.reads
            precondition(measured <= stats.elapsed && timing.requests > 0 && timing.receives > 0)
            let report = WirelessReport(date: .now, batch: stats, total: stats.elapsed, saveWait: .zero)
            let decoded = try JSONDecoder().decode(WirelessReport.self, from: JSONEncoder().encode(report))
            precondition(decoded.copyText == report.copyText && !report.copyText.contains(photo.filename))
            precondition(stats.files == 1 && timing.payloadReads > 0)
            #endif
            precondition(latest == photo.byteCount)
            let seconds = Double(dt.seconds) + Double(dt.attoseconds) / 1e18
            print(String(format: "OK %@ %@ %lld %.6f %.2f MB/s", scenario, mode, latest, seconds, Double(latest)/seconds/1e6))
        } catch {
            let expected: Bool
            switch (scenario, error) {
            case ("cancel", is CancellationError), ("timeout", PTPIPError.timeout),
                 ("eof", is NWError), ("eof", PTPIPError.disconnected),
                 ("alwaysBusy", PTPIPError.response(0x923D, 0x2019)),
                 ("reject", PTPIPError.response(0x923D, 0x2009)):
                expected = true
            case (_, PTPIPError.malformed(let detail)):
                let reasons = ["badTx": "数据事务编号", "short": "提前结束", "badEnd": "响应前数据未结束",
                               "busyPartial": "部分文件", "overrun": "声明长度超过请求上限",
                               "unknownOverrun": "数据超过请求上限", "badResponse": "响应事务编号",
                               "invalidFrame": "数据包顺序", "tooMuchData": "超过声明长度", "noData": "分块长度异常"]
                expected = reasons[scenario].map { detail.contains($0) } ?? false
            default: expected = false
            }
            if !expected { print(messages.suffix(10)); throw error }
            precondition(!FileManager.default.fileExists(atPath: output.path))
            print("REJECT", scenario, error.localizedDescription)
        }
        #if !BASELINE
        let report: String = await withCheckedContinuation { continuation in
            transport.finishWirelessBatch { continuation.resume(returning: $0) }
        }
        precondition(report.hasPrefix("无线链路"))
        print(report)
        if latest == photo.byteCount && FileManager.default.fileExists(atPath: output.path)
            || ["alwaysBusy", "reject", "noData"].contains(scenario) {
            // A complete response must leave the next command perfectly aligned.
            try await transport.verifyConnection()
        } else {
            do {
                try await transport.verifyConnection()
                preconditionFailure("a broken session was reused")
            } catch PTPIPError.disconnected {}
        }
        #endif
        await transport.disconnect()
        var usage = rusage()
        if getrusage(RUSAGE_SELF, &usage) == 0 {
            print("MAX_RSS", usage.ru_maxrss)
        }
    }
}
