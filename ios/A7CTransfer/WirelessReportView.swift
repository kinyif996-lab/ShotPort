import SwiftUI
import UIKit

struct WirelessReportView: View {
    let report: WirelessReport
    @State private var copied = false
    private var batch: WirelessBatch { report.batch }
    private var comparison: WirelessComparison { batch.comparison }

    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    speed("原图接收", report.receiveSpeed)
                    Divider()
                    speed("含相册保存", report.overallSpeed)
                }
                .padding(.vertical, 6)
                Text(String(format: "%d 个文件 · %.1f MB · 共 %.2f 秒",
                            batch.files, Double(batch.bytes) / 1e6, report.total.millisecondsValue / 1000))
                    .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            } header: {
                Text(report.date.formatted(date: .abbreviated, time: .standard))
            }

            if batch.mode == .compare {
                Section {
                    if comparison.isComplete {
                        speedRow("连续接收", comparison.continuousSpeed)
                        speedRow("标准接收", comparison.classicSpeed)
                    } else {
                        Text("没有凑齐 4 个等长分块。可选择一张大于 32 MiB 的 RAW 导入。")
                    }
                } header: { Text("同文件对比") } footer: {
                    if comparison.isComplete {
                        Text(String(format: "共 %d 组，每种方式各 %.1f MB。交替读取同一文件的不同分块，不重复导入。单组结果可能受无线波动影响。",
                                    comparison.groups, Double(comparison.bytesPerMode) / 1e6))
                    }
                }
            }

            Section {
                timeRow("首个数据包", batch.timing.timeToData)
                timeRow("原图数据读取", batch.timing.reads)
                timeRow("后续包头与相机响应", batch.timing.control + batch.timing.response)
                timeRow("写入与同步", batch.timing.writes)
                timeRow("额外等待保存", report.saveWait)
                timeRow("进度更新及其他", remaining)
            } header: { Text("时间分布") } footer: {
                Text("读取耗时包含相机准备、网络传输和手机调度。保存只计未能与下载同时完成的等待时间。")
            }

            Section("连接与设备") {
                if let mode = batch.mode { LabeledContent("原图接收方式", value: mode.title) }
                if let environment = batch.environment { Text(environment).font(.subheadline) }
                if let link = report.link { Text(link).font(.subheadline).monospacedDigit() }
            }
            Section {
                Button(copied ? "测速摘要已复制" : "复制测速摘要", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    UIPasteboard.general.string = report.copyText
                    copied = true
                }
            } footer: {
                Text("仅保留最近一次成功的无线导入。摘要不包含照片、文件名和网络名称。")
            }
        }
        .navigationTitle("上次无线导入").navigationBarTitleDisplayMode(.inline)
    }

    private var remaining: Duration {
        let t = batch.timing
        return max(.zero, report.total - report.saveWait - t.timeToData - t.reads - t.control - t.response - t.writes)
    }

    private func speed(_ label: String, _ value: Double) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.subheadline).foregroundStyle(.secondary)
            Text(String(format: "%.2f", value)).font(.title.bold()).monospacedDigit()
            Text("MB/s").font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func speedRow(_ label: String, _ value: Double) -> some View {
        LabeledContent(label, value: String(format: "%.2f MB/s", value)).monospacedDigit()
    }

    private func timeRow(_ label: String, _ elapsed: Duration) -> some View {
        let ms = elapsed.millisecondsValue
        return LabeledContent(label, value: ms < 100 ? String(format: "%.0f ms", ms) : String(format: "%.2f 秒", ms / 1000))
            .monospacedDigit()
    }
}
