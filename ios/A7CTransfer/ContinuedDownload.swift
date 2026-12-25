import BackgroundTasks
import Foundation

/// A user-started request may continue in the background while the system allows it.
/// Expiration cancels the current transfer; there is intentionally no resume mechanism.
@MainActor
final class ContinuedDownload {
    private var identifier: String?
    private var backgroundTask: BGContinuedProcessingTask?
    private var worker: Task<Void, Never>?
    private var isCancelled = false
    private var total: Int64 = 1
    private var completed: Int64 = 0
    private var subtitle = "准备下载"
    private var lastUpdatedSubtitle = ""

    func start(total: Int, log: @escaping @MainActor (String) -> Void,
               expired: @escaping @MainActor () -> Void,
               work: @escaping @MainActor () async -> Bool) async {
        isCancelled = false
        self.total = Int64(max(total, 1)) * 1000
        completed = 0
        subtitle = "共 \(total) 张"
        lastUpdatedSubtitle = ""
        let id = (Bundle.main.bundleIdentifier ?? "com.example.A7CTransfer") + ".download." + UUID().uuidString
        identifier = id
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { [weak self] task in
            MainActor.assumeIsolated {
                guard let self, let continued = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                guard self.identifier == id, !self.isCancelled else {
                    continued.setTaskCompleted(success: false)
                    return
                }
                self.backgroundTask = continued
                continued.progress.totalUnitCount = self.total
                continued.progress.completedUnitCount = self.completed
                continued.expirationHandler = { [weak self] in
                    Task { @MainActor in
                        guard let self else { return }
                        log("系统停止后台任务；已取消当前下载。")
                        expired()
                        self.cancel()
                    }
                }
                log("系统已接收持续处理任务；后台是否继续取决于系统状态。")
                self.run(work)
            }
        }
        guard registered else {
            log("后台任务注册失败，本次仅在前台下载。")
            run(work)
            return
        }
        let request = BGContinuedProcessingTaskRequest(identifier: id, title: "下载相机原图", subtitle: subtitle)
        // Queue lets iOS grant the continued-processing task under transient load instead of
        // abandoning the transfer when an immediate grant is temporarily unavailable.
        request.strategy = .queue
        do {
            try await Self.submit(request)
            if backgroundTask == nil { log("已申请后台持续处理，等待系统启动。") }
            guard identifier == id, !isCancelled else { return }
            run(work)
        } catch {
            guard identifier == id, !isCancelled else { return }
            log("后台申请未获批准，本次仅在前台下载：\(error.localizedDescription)")
            run(work)
        }
    }

    func update(completedPhotos: Int, fraction: Double, filename: String) {
        completed = min(total, Int64(completedPhotos) * 1000 + Int64(min(max(fraction, 0), 1) * 1000))
        subtitle = filename
        backgroundTask?.progress.completedUnitCount = completed
        if filename != lastUpdatedSubtitle {
            lastUpdatedSubtitle = filename
            backgroundTask?.updateTitle("下载相机原图", subtitle: filename)
        }
    }

    @discardableResult
    func cancel() -> Bool {
        isCancelled = true
        if let identifier { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier) }
        worker?.cancel()
        // Completion is reported after work has acknowledged cancellation and cleaned up.
        if worker == nil {
            backgroundTask?.setTaskCompleted(success: false)
            backgroundTask = nil
        }
        return worker != nil
    }

    private func run(_ work: @escaping @MainActor () async -> Bool) {
        guard worker == nil, !isCancelled else { return }
        worker = Task { @MainActor [weak self] in
            let success = await work()
            guard let self else { return }
            if success { self.backgroundTask?.progress.completedUnitCount = self.total }
            self.backgroundTask?.setTaskCompleted(success: success)
            self.backgroundTask = nil
            self.identifier = nil
            self.worker = nil
        }
    }

    // The iOS 27 SDK explicitly advises against submission from the main thread.
    nonisolated private static func submit(_ request: BGContinuedProcessingTaskRequest) async throws {
        if #available(iOS 27.0, *) {
            try await BGTaskScheduler.shared.submitTaskRequest(request)
        } else {
            try BGTaskScheduler.shared.submit(request)
        }
    }
}
