import Combine
import Foundation
import ImageIO
import UIKit

private struct MediaLibrarySnapshot {
    var photos: [CameraPhoto]
    var selected: Set<String>
    var thumbnails: [String: Data]
    var hasMorePhotos: Bool
    var libraryScanComplete: Bool
    var thumbnailAttempts: Set<String>
}

@MainActor
final class TransferModel: ObservableObject {
    @Published var photos: [CameraPhoto] = [] {
        didSet { cachedPreviewIndex = nil }
    }
    private var cachedPreviewIndex: PhotoPreviewIndex?
    private var previewIndex: PhotoPreviewIndex {
        if let cachedPreviewIndex { return cachedPreviewIndex }
        let index = PhotoPreviewIndex(photos)
        cachedPreviewIndex = index
        return index
    }
    @Published var selected: Set<String> = []
    @Published var thumbnails: [String: Data] = [:]
    @Published private(set) var activeMediaKind: CameraMediaKind = .photo
    @Published var isConnected = false
    @Published var isBusy = false {
        didSet { if !isBusy { routeQueue.resumeIfReady() } }
    }
    @Published var isDownloading = false {
        didSet { if !isDownloading { routeQueue.resumeIfReady() } }
    }
    @Published var isLoadingMore = false {
        didSet { if !isLoadingMore { routeQueue.resumeIfReady() } }
    }
    @Published var hasMorePhotos = false
    @Published private(set) var isScanningLibrary = false {
        didSet { if !isScanningLibrary { routeQueue.resumeIfReady() } }
    }
    @Published private(set) var libraryScanComplete = false
    @Published var thumbnailGeneration = 0
    @Published var status = "未连接"
    @Published var currentFilename = ""
    @Published var downloadFraction: Double = 0
    @Published var downloadMegabytesPerSecond: Double = 0
    @Published private(set) var lastTransferSummary: String?
    @Published private(set) var lastWirelessComparison: String?
    @Published private(set) var lastWirelessReport = WirelessReport.restore() {
        didSet { lastWirelessReport?.persist() }
    }
    private var lastWirelessReportID: UUID?
    private var savedBatchBytes: Int64 = 0
    @Published var completedCount = 0
    @Published var batchCount = 0
    @Published var backgroundStatus = ""
    @Published var cameraModel = "SONY 相机"
    @Published private(set) var cameraStorageInfo: CameraStorageInfo?
    @Published var errorMessage: String?
    // Protocol traffic is diagnostic data; publishing every command redraws the photo grid.
    private(set) var logs: [String] = []

    let bluetooth = CameraBluetooth()
    let recentImports = RecentImportStore()
    let importedAssets = ImportedAssetStore()
    @Published var isConnectingWirelessly = false
    @Published private(set) var hasWiredCamera = false
    @Published private(set) var usesWiredTransfer = false
    @Published private(set) var isPreparingImport = false
    @Published private(set) var importSessionID = UUID()
    @Published var pendingWiFiCredentials: CameraWiFiCredentials?
    @Published var needsManualWiFi = false
    private let wirelessTransport: any CameraTransport
    private let usbTransport: any WiredCameraTransport
    private var importRouteGeneration = 0
    private var wirelessConnectGeneration = 0
    private var wirelessAttempt: Task<Void, Never>?
    var transport: any CameraTransport { usesWiredTransfer ? usbTransport : wirelessTransport }
    private let continued = ContinuedDownload()
    private var activeDownloadID: UUID?
    private var thumbnailAttempts: Set<String> = []
    private var thumbnailTasks: [String: Task<Void, Never>] = [:]
    private var thumbnailTaskTokens: [String: UUID] = [:]
    private var repeatedCommand: String?
    private var repeatedCount = 0
    private var logSaveTask: Task<Void, Never>?
    private let diagnosticWrites = DispatchQueue(label: "ShotPort.diagnostics", qos: .utility)
    private var maintainConnection = false
    private var appIsActive = true
    private var lastEndpoint: CameraEndpoint?
    private var recoveryTask: Task<Void, Never>?
    private var routeBlocked: Bool { isBusy || isDownloading || isLoadingMore || isScanningLibrary }
    private lazy var routeQueue = CameraRouteQueue(
        blocked: { [weak self] in self?.routeBlocked ?? true },
        change: { [weak self] route in
            guard let self else { return }
            switch route {
            case .wired:
                guard self.hasWiredCamera, self.usbTransport.isAvailable,
                      !self.usesWiredTransfer || !self.usbTransport.isSessionOpen else { return }
                await self.switchToWiredImport()
            case .wireless:
                guard self.usesWiredTransfer else { return }
                self.log("有线相机已断开，自动回退到蓝牙和 Wi-Fi。")
                await self.switchBackToWirelessImport()
            }
        }
    )
    private var backgroundKeepingTask: UIBackgroundTaskIdentifier = .invalid
    private var thumbnailSuccessSamples = 0
    private var speedBatchStartedAt: ContinuousClock.Instant?
    private var speedTotalBytes: Int64 = 0
    private var speedFileID: String?
    private var speedFileBytes: Int64 = 0
    private var cameraLibraryActive = false
    private var mediaSnapshots: [CameraMediaKind: MediaLibrarySnapshot] = [:]
    private var loadedMediaKinds: Set<CameraMediaKind> = []

    init(transport: any CameraTransport = PTPIPTransport(),
         wiredTransport: (any WiredCameraTransport)? = nil) {
        self.wirelessTransport = transport
        self.usbTransport = wiredTransport ?? USBCameraTransport()
        recentImports.restoreLatestCameraImports(from: importedAssets)
        Self.removeStaleTransferStaging()
        do {
            let removed = try importedAssets.removeSavedRAWAssets()
            if removed > 0 {
                log("已清理 \(removed) 份已保存到相册的 RAW 本地副本")
            }
        } catch {
            log("清理已保存 RAW 本地副本失败：\(error.localizedDescription)")
        }
        log("应用启动，iOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        if let ptp = wirelessTransport as? PTPIPTransport {
            ptp.diagnosticHandler = { [weak self] message in self?.log(message) }
            ptp.sessionLostHandler = { [weak self] message in
                self?.handleSessionLost(message)
            }
        }
        if let usb = usbTransport as? USBCameraTransport {
            usb.catalogProgressHandler = { [weak self] percent in
                guard let self, self.usesWiredTransfer, !self.isConnected else { return }
                self.status = "正在读取有线相机目录 · \(percent)%"
            }
        }
        usbTransport.availabilityChanged = { [weak self] available in
            self?.handleWiredAvailabilityChanged(available)
        }
        usbTransport.sessionLostHandler = { [weak self] message in
            self?.handleWiredSessionLost(message)
        }
        usbTransport.diagnosticHandler = { [weak self] message in
            self?.log("USB：" + message)
        }
        bluetooth.diagnosticHandler = { [weak self] message in self?.log("蓝牙：" + message) }
        bluetooth.disconnectionHandler = { [weak self] in
            self?.handleBluetoothDisconnected()
        }
        log("实验性 Sony PTP/IP 传图；A7C II 实机兼容性待验证。")
        log("可由本 App 连接蓝牙并启动相机 Wi-Fi；首次配对需要系统确认。")
    }

    private static func removeStaleTransferStaging() {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(
            at: fileManager.temporaryDirectory,
            includingPropertiesForKeys: nil
        ) else { return }
        for url in entries where url.lastPathComponent.hasPrefix("CameraTransfer-")
            || url.lastPathComponent.hasPrefix("ShotPort-USB-") {
            try? fileManager.removeItem(at: url)
        }
    }

    var diagnosticText: String {
        "A7C 原图传输诊断\n版本：\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"))\n状态：\(status)\n\n" + logs.joined(separator: "\n")
    }

    func libraryPhotos(for mediaKind: CameraMediaKind) -> [CameraPhoto] {
        mediaKind == activeMediaKind ? photos : (mediaSnapshots[mediaKind]?.photos ?? [])
    }

    func libraryThumbnails(for mediaKind: CameraMediaKind) -> [String: Data] {
        mediaKind == activeMediaKind ? thumbnails : (mediaSnapshots[mediaKind]?.thumbnails ?? [:])
    }

    func librarySelection(for mediaKind: CameraMediaKind) -> Set<String> {
        mediaKind == activeMediaKind ? selected : (mediaSnapshots[mediaKind]?.selected ?? [])
    }

    func replaceLibrarySelection(_ updated: Set<String>, for mediaKind: CameraMediaKind) {
        if mediaKind == activeMediaKind {
            selected = updated
        } else {
            mediaSnapshots[mediaKind]?.selected = updated
        }
    }

    func libraryHasMorePhotos(_ mediaKind: CameraMediaKind) -> Bool {
        mediaKind == activeMediaKind ? hasMorePhotos : (mediaSnapshots[mediaKind]?.hasMorePhotos ?? false)
    }

    func isMediaLibraryLoaded(_ mediaKind: CameraMediaKind) -> Bool {
        loadedMediaKinds.contains(mediaKind)
    }

    func log(_ message: String) {
        let time = Date.now.formatted(date: .omitted, time: .standard)
        let command = ["PTP 0x1008 ", "PTP 0x100A "].first { message.hasPrefix($0) }
        if let command, repeatedCommand == command, !logs.isEmpty {
            repeatedCount += 1
            logs[logs.count - 1] = "[\(time)] \(message)（连续 \(repeatedCount) 次）"
        } else {
            repeatedCommand = command
            repeatedCount = 1
            logs.append("[\(time)] \(message)")
        }
        if logs.count > 500 { logs.removeFirst(logs.count - 500) }
        if logSaveTask == nil {
            logSaveTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self else { return }
                let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                let snapshot = self.diagnosticText
                let destination = folder.appendingPathComponent("diagnostic.txt")
                self.logSaveTask = nil
                self.diagnosticWrites.async {
                    try? snapshot.write(to: destination, atomically: true, encoding: .utf8)
                }
            }
        }
    }

    /// Transfer milestones are flushed synchronously so a process termination still leaves
    /// the last successful phase on disk.
    private func flushDiagnosticNow() {
        if let latest = logs.last { NSLog("[A7CTransfer] %@", latest) }
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let destination = folder.appendingPathComponent("diagnostic.txt")
        // Serialize scheduled and milestone writes so an older async snapshot can
        // never replace a newer completion record.
        let snapshot = diagnosticText
        diagnosticWrites.sync {
            try? snapshot.write(to: destination, atomically: true, encoding: .utf8)
        }
    }

    func connectWirelessly(id: UUID, host: String, port: String) async {
        await connectWirelessly(id: id, host: host, port: port, automatic: false)
    }

    private func connectWirelessly(id: UUID, host: String, port: String, automatic: Bool) async {
        guard !usesWiredTransfer, !isConnectingWirelessly, !isBusy, !isLoadingMore, !isDownloading else { return }
        wirelessConnectGeneration += 1
        let connectGeneration = wirelessConnectGeneration
        let routeGeneration = importRouteGeneration
        maintainConnection = true
        rememberEndpoint(host: host, port: port)
        isConnectingWirelessly = true
        needsManualWiFi = false
        pendingWiFiCredentials = nil
        defer {
            if connectGeneration == wirelessConnectGeneration, routeGeneration == importRouteGeneration {
                isConnectingWirelessly = false
                wirelessAttempt = nil
            }
        }
        let attempt = Task { @MainActor in
            await self.performWirelessConnection(id: id, host: host, port: port, automatic: automatic,
                                                 connectGeneration: connectGeneration, routeGeneration: routeGeneration)
        }
        wirelessAttempt = attempt
        await withTaskCancellationHandler {
            await attempt.value
        } onCancel: { attempt.cancel() }
    }

    private func performWirelessConnection(id: UUID, host: String, port: String, automatic: Bool,
                                           connectGeneration: Int, routeGeneration: Int) async {
        guard !Task.isCancelled, isCurrentWirelessAttempt(routeGeneration) else { return }
        do {
            status = automatic ? "正在自动连接相机蓝牙" : "正在连接相机蓝牙"
            try await bluetooth.connect(id: id)
            guard isCurrentWirelessAttempt(routeGeneration) else { return }
            status = "正在通过蓝牙启动相机 Wi-Fi"
            let credentials = try await bluetooth.prepareWiFi()
            guard isCurrentWirelessAttempt(routeGeneration) else { return }
            Task { await bluetooth.refreshBatteryLevel() }
            if CameraWiFiJoiner.isSupportedByBuild {
                status = "等待系统加入相机 Wi-Fi"
                log("申请加入相机 Wi-Fi（凭证不写入诊断）；保留网络连接。")
                try await CameraWiFiJoiner.join(credentials)
            } else {
                pendingWiFiCredentials = credentials
                log("相机 Wi-Fi 已通过蓝牙启动；当前签名不能发起系统加入，尝试使用已保存的网络连接。")
            }
            guard isCurrentWirelessAttempt(routeGeneration) else { return }
            try Task.checkCancellation()
            status = "相机 Wi-Fi 启动确认中"
            log("等待 iPhone 实际出现相机网段，CC09 状态单独不作为连接成功")
            let routeReady = await CameraNetworkRoute.waitForIPv4Route(
                to: host,
                timeout: .seconds(45)
            )
            guard !Task.isCancelled, isCurrentWirelessAttempt(routeGeneration) else { return }
            guard routeReady else {
                if CameraWiFiJoiner.isSupportedByBuild {
                    throw CameraBluetoothError.operation(
                        "相机 Wi-Fi 已启动，但手机未加入相机网络。请确认相机热点密码后重试。"
                    )
                }
                errorMessage = nil
                needsManualWiFi = true
                status = "未检测到相机 Wi-Fi · 请在手机加入网络"
                log("等待 45 秒后仍未检测到相机网段；相机热点可能尚未就绪，需确认手机 Wi-Fi。")
                return
            }
            status = "相机 Wi-Fi 已就绪"
            log("iPhone 已进入相机所在 Wi-Fi 网段，确认热点可用")
            status = "正在连接相机"
            let connected = await establishPTPConnectionWithRetry(
                host: host,
                port: port,
                preserveDisplayedPhotos: automatic,
                presentFailure: !automatic,
                routeGeneration: routeGeneration
            )
            guard isCurrentWirelessAttempt(routeGeneration) else { return }
            if !connected, !CameraWiFiJoiner.isSupportedByBuild {
                errorMessage = nil
                needsManualWiFi = true
                status = "相机 Wi-Fi 已加入 · PTP 连接未完成"
                log("已进入相机网段，但 PTP 连接未完成；请检查相机访问认证或稍后重试。")
            }
        } catch is CancellationError {
            // A wired camera can intentionally interrupt the wireless route.
            return
        } catch {
            guard connectGeneration == wirelessConnectGeneration,
                  isCurrentWirelessAttempt(routeGeneration) else { return }
            status = automatic ? "自动连接暂未完成" : "自动连接未完成"
            fail(error, present: !automatic)
        }
    }

    /// A camera Wi-Fi hotspot can take well over a second to appear after the BLE command.
    /// Retry the same remembered camera endpoint before asking the user to repeat connection.
    private func establishPTPConnectionWithRetry(host: String, port: String,
                                                 preserveDisplayedPhotos: Bool,
                                                 presentFailure: Bool,
                                                 routeGeneration: Int,
                                                 attempts: Int = 2) async -> Bool {
        let retryDelays: [Duration] = [.seconds(1), .seconds(2)]
        for attempt in 1...max(1, attempts) {
            if Task.isCancelled || !isCurrentWirelessAttempt(routeGeneration) { return false }
            if await establishPTPConnection(host: host, port: port,
                                            preserveDisplayedPhotos: preserveDisplayedPhotos,
                                            presentFailure: presentFailure && attempt == attempts,
                                            routeGeneration: routeGeneration) {
                return true
            }
            guard attempt < attempts, !Task.isCancelled,
                  isCurrentWirelessAttempt(routeGeneration) else { return false }
            let delay = retryDelays[min(attempt - 1, retryDelays.count - 1)]
            status = "等待相机 Wi-Fi 就绪 · 自动重试 \(attempt + 1)/\(attempts)"
            log("相机网络首次连接失败，\(delay) 后自动重试（\(attempt + 1)/\(attempts)），无需再次点击。")
            try? await Task.sleep(for: delay)
        }
        return false
    }

    func connect(host: String, port: String) async {
        guard !usesWiredTransfer else { return }
        maintainConnection = true
        rememberEndpoint(host: host, port: port)
        _ = await establishPTPConnection(host: host, port: port,
                                         preserveDisplayedPhotos: false,
                                         presentFailure: true,
                                         routeGeneration: importRouteGeneration)
    }

    /// The non-blocking Sony contents API does not require changing the camera's UI mode.
    func enterCameraLibrary() async {
        guard !isDownloading else { return }
        cameraLibraryActive = true
        let usbAvailable = await usbTransport.detectForImport()
        hasWiredCamera = usbAvailable
        if usbAvailable {
            isPreparingImport = true
            defer { isPreparingImport = false }
            if !usesWiredTransfer || !usbTransport.isSessionOpen {
                // The route reset below clears the prior tab's media cache as well.
                activeMediaKind = .photo
                await switchToWiredImport()
            } else {
                if activeMediaKind != .photo {
                    await activateMediaKind(.photo)
                }
                isConnected = true
                if loadedMediaKinds.contains(activeMediaKind), !photos.isEmpty {
                    status = "已显示 \(activeMediaKind.countText(photos.count)) · USB正在检查更新"
                    Task { [weak self] in await self?.refresh() }
                    return
                }
                await refresh()
            }
            return
        }
        if activeMediaKind != .photo {
            await activateMediaKind(.photo)
        }
        if usesWiredTransfer {
            isPreparingImport = true
            defer { isPreparingImport = false }
            await switchBackToWirelessImport()
        }
        guard isConnected, !isDownloading else { return }
        if loadedMediaKinds.contains(activeMediaKind), !photos.isEmpty {
            status = "已显示 \(activeMediaKind.countText(photos.count)) · 正在后台检查更新"
            log("导入页先显示缓存内容，后台刷新相机索引")
            Task { [weak self] in
                guard let self else { return }
                await self.refresh()
            }
            return
        }
        await refresh()
    }

    func leaveCameraLibrary() async {
        cameraLibraryActive = false
        guard isConnected, !usesWiredTransfer,
              let ptp = wirelessTransport as? PTPIPTransport else { return }
        let generation = importRouteGeneration
        await ptp.refreshStorageInfo()
        guard generation == importRouteGeneration, !usesWiredTransfer else { return }
        cameraStorageInfo = ptp.storageInfo
    }

    private func isCurrentWirelessAttempt(_ generation: Int) -> Bool {
        generation == importRouteGeneration && !usesWiredTransfer
    }

    private func handleWiredAvailabilityChanged(_ available: Bool) {
        hasWiredCamera = available
        routeQueue.cancel()
        if available {
            guard !usesWiredTransfer || !usbTransport.isSessionOpen else { return }
            if !routeBlocked { status = "检测到有线相机 · 正在建立会话" }
            routeQueue.request(.wired, after: .milliseconds(180))
        } else if usesWiredTransfer {
            scheduleWiredFallback()
        } else if !isConnected && !routeBlocked && !isConnectingWirelessly {
            status = "未连接"
        }
    }

    private func switchToWiredImport() async {
        guard !routeBlocked else {
            if hasWiredCamera && !usesWiredTransfer { routeQueue.request(.wired, after: .zero) }
            return
        }
        routeQueue.cancel()
        importRouteGeneration &+= 1
        let generation = importRouteGeneration
        wirelessConnectGeneration &+= 1
        wirelessAttempt?.cancel()
        wirelessAttempt = nil
        isConnectingWirelessly = false
        // Select USB before awaiting old work so BLE/PTP callbacks cannot claim the UI.
        let routeChanged = !usesWiredTransfer
        let startsNewUSBSession = !usbTransport.isSessionOpen
        usesWiredTransfer = true
        isBusy = true
        defer {
            if generation == importRouteGeneration, usesWiredTransfer { isBusy = false }
        }
        bluetooth.disconnect()
        pendingWiFiCredentials = nil
        needsManualWiFi = false
        cameraStorageInfo = nil
        status = "正在连接有线相机"
        isConnected = false
        if routeChanged || startsNewUSBSession {
            importSessionID = UUID()
            thumbnailGeneration += 1
        }
        cancelPendingThumbnails()
        while !thumbnailTasks.isEmpty {
            if Task.isCancelled || generation != importRouteGeneration { return }
            try? await Task.sleep(for: .milliseconds(40))
        }
        guard generation == importRouteGeneration, usesWiredTransfer else { return }
        await wirelessTransport.disconnect()
        guard generation == importRouteGeneration, usesWiredTransfer else { return }
        resetMediaLibrary(activeMediaKind: activeMediaKind)
        isScanningLibrary = false
        isLoadingMore = false
        do {
            let endpoint = lastEndpoint ?? CameraEndpoint(host: "192.168.122.1", port: nil)
            try await usbTransport.connect(to: endpoint)
            guard generation == importRouteGeneration, usesWiredTransfer else {
                await usbTransport.disconnect()
                return
            }
            isConnected = true
            cameraModel = usbTransport.cameraName.isEmpty ? "SONY 相机" : usbTransport.cameraName
            cameraStorageInfo = nil
            status = "正在读取首批\(activeMediaKind.noun)"
            try await loadMediaPage(for: activeMediaKind, refresh: true)
        } catch {
            guard generation == importRouteGeneration, usesWiredTransfer else { return }
            await usbTransport.disconnect()
            isConnected = false
            cameraStorageInfo = nil
            status = "有线相机连接未完成"
            fail(error)
        }
    }

    private func switchBackToWirelessImport() async {
        guard !routeBlocked else {
            if usesWiredTransfer { routeQueue.request(.wireless, after: .zero) }
            return
        }
        routeQueue.cancel()
        importRouteGeneration &+= 1
        let generation = importRouteGeneration
        wirelessConnectGeneration &+= 1
        wirelessAttempt?.cancel()
        wirelessAttempt = nil
        isConnectingWirelessly = false
        usesWiredTransfer = false
        isBusy = true
        isConnected = false
        cameraStorageInfo = nil
        importSessionID = UUID()
        cancelPendingThumbnails()
        while !thumbnailTasks.isEmpty {
            guard generation == importRouteGeneration else { return }
            if Task.isCancelled { isBusy = false; return }
            try? await Task.sleep(for: .milliseconds(40))
        }
        await usbTransport.disconnect()
        guard generation == importRouteGeneration, !usesWiredTransfer else { return }
        resetMediaLibrary(activeMediaKind: activeMediaKind)
        isScanningLibrary = false
        isLoadingMore = false
        isBusy = false
        let endpoint = lastEndpoint ?? CameraEndpoint(host: "192.168.122.1", port: nil)
        let host = endpoint.host
        let port = endpoint.port.map(String.init) ?? ""
        if let id = bluetooth.rememberedCameraID {
            await connectWirelessly(id: id, host: host, port: port, automatic: true)
        } else {
            _ = await establishPTPConnection(host: host, port: port,
                                             preserveDisplayedPhotos: false,
                                             presentFailure: false,
                                             routeGeneration: generation)
        }
    }

    private func handleWiredSessionLost(_ message: String) {
        guard usesWiredTransfer else { return }
        isConnected = false
        cameraStorageInfo = nil
        status = "有线连接中断 · 正在恢复蓝牙"
        log(message)
        scheduleWiredFallback()
    }

    private func scheduleWiredFallback() {
        guard usesWiredTransfer else { return }
        status = "有线连接中断 · 正在恢复蓝牙"
        routeQueue.request(.wireless, after: .milliseconds(600))
    }

    /// Photos and videos keep separate month, selection and thumbnail state. A tab switch is
    /// deferred until the one shared PTP command channel is idle, then the cached side is restored.
    func activateMediaKind(_ mediaKind: CameraMediaKind) async {
        guard mediaKind != activeMediaKind, !isDownloading else { return }
        while isBusy || isLoadingMore || isScanningLibrary || !thumbnailTasks.isEmpty {
            if Task.isCancelled || isDownloading { return }
            try? await Task.sleep(for: .milliseconds(80))
        }
        guard mediaKind != activeMediaKind, !isDownloading else { return }
        saveActiveMediaSnapshot()
        let target = mediaSnapshots[mediaKind] ?? MediaLibrarySnapshot(
            photos: [],
            selected: [],
            thumbnails: [:],
            hasMorePhotos: false,
            libraryScanComplete: false,
            thumbnailAttempts: []
        )
        activeMediaKind = mediaKind
        photos = target.photos
        selected = target.selected
        thumbnails = target.thumbnails
        hasMorePhotos = target.hasMorePhotos
        libraryScanComplete = target.libraryScanComplete
        thumbnailAttempts = target.thumbnailAttempts
        thumbnailGeneration += 1
        log("切换到\(mediaKind.pageTitle)；当前 \(photos.count) 个月份封面")
        if isConnected, !loadedMediaKinds.contains(mediaKind), !isBusy, !isDownloading {
            let requestGeneration = importRouteGeneration
            isBusy = true
            defer { if requestGeneration == importRouteGeneration { isBusy = false } }
            do {
                try await loadMediaPage(for: mediaKind, refresh: false)
            } catch {
                guard requestGeneration == importRouteGeneration else { return }
                status = "读取\(mediaKind.noun)失败"
                fail(error)
            }
        }
    }

    private func saveActiveMediaSnapshot() {
        mediaSnapshots[activeMediaKind] = MediaLibrarySnapshot(
            photos: photos,
            selected: selected,
            thumbnails: thumbnails,
            hasMorePhotos: hasMorePhotos,
            libraryScanComplete: libraryScanComplete,
            thumbnailAttempts: thumbnailAttempts
        )
    }

    private func resetMediaLibrary(activeMediaKind selectedKind: CameraMediaKind = .photo) {
        activeMediaKind = selectedKind
        photos = []
        selected = []
        thumbnails = [:]
        hasMorePhotos = false
        libraryScanComplete = false
        thumbnailAttempts = []
        mediaSnapshots = [:]
        loadedMediaKinds = []
        thumbnailGeneration += 1
    }

    private func invalidateInactiveMedia(keeping mediaKind: CameraMediaKind) {
        for other in CameraMediaKind.allCases where other != mediaKind {
            mediaSnapshots[other] = nil
            loadedMediaKinds.remove(other)
        }
    }

    /// Called once when the main screen appears. The remembered camera is sufficient; the user
    /// should not have to open settings or press a button after the first successful pairing.
    func attemptAutomaticConnection(host: String, port: String) async {
        guard !usesWiredTransfer else { return }
        maintainConnection = true
        appIsActive = true
        rememberEndpoint(host: host, port: port)
        if await usbTransport.detectForAutomaticConnection() {
            if !usesWiredTransfer { handleWiredAvailabilityChanged(true) }
            log("启动时检测到 USB 相机，跳过蓝牙和 Wi-Fi 自动连接。")
            return
        }
        guard !usesWiredTransfer else { return }
        guard !isConnectingWirelessly, !isBusy, !isLoadingMore, !isDownloading else { return }
        if isConnected, bluetooth.isConnected, await verifyCurrentSession() {
            guard !usesWiredTransfer else { return }
            return
        }
        guard !usesWiredTransfer else { return }
        if isConnected { isConnected = false }
        guard let id = bluetooth.rememberedCameraID else {
            if !bluetooth.isScanning {
                bluetooth.startScanning()
                if !isConnected { status = "查找上次配对的相机" }
            }
            return
        }
        log("应用打开，自动连接上次相机")
        await connectWirelessly(id: id, host: host, port: port, automatic: true)
    }

    func refreshCameraConnection(host: String, port: String) async {
        guard !isBusy, !isDownloading, !isLoadingMore, !isConnectingWirelessly else { return }
        maintainConnection = true
        appIsActive = true
        rememberEndpoint(host: host, port: port)
        errorMessage = nil
        recoveryTask?.cancel()
        status = "正在刷新相机连接"
        log("用户手动刷新相机连接")

        if await usbTransport.detectForAutomaticConnection() {
            hasWiredCamera = true
            await switchToWiredImport()
            return
        }

        if usesWiredTransfer {
            log("刷新时未发现有线相机，切换到无线连接")
            await switchBackToWirelessImport()
            return
        }

        if isConnected, await verifyCurrentSession() {
            status = "已连接"
            Task { await bluetooth.refreshBatteryLevel() }
            return
        }

        wirelessConnectGeneration &+= 1
        isConnected = false
        cameraStorageInfo = nil
        await wirelessTransport.disconnect()
        bluetooth.disconnect()

        guard let id = bluetooth.rememberedCameraID else {
            status = "正在搜索相机"
            bluetooth.startScanning()
            return
        }
        await connectWirelessly(id: id, host: host, port: port, automatic: true)
    }

    func applicationDidBecomeActive(host: String, port: String) async {
        appIsActive = true
        endConnectionBackgroundTask()
        rememberEndpoint(host: host, port: port)
        let attached = await usbTransport.detectForAutomaticConnection()
        if attached {
            if !usesWiredTransfer || (!usbTransport.isSessionOpen && !isBusy) {
                handleWiredAvailabilityChanged(true)
            }
            return
        }
        if usesWiredTransfer {
            if !usbTransport.isAvailable { handleWiredAvailabilityChanged(false) }
            return
        }
        guard maintainConnection, !isConnectingWirelessly, !isBusy, !isDownloading else { return }
        if isConnected, bluetooth.isConnected, await verifyCurrentSession() {
            guard !usesWiredTransfer else { return }
            status = "已连接"
            return
        }
        guard !usesWiredTransfer else { return }
        isConnected = false
        if !bluetooth.isConnected, let id = bluetooth.rememberedCameraID {
            status = "正在恢复相机蓝牙"
            log("蓝牙未连接，优先重连蓝牙，跳过无效的 PTP 尝试")
            await connectWirelessly(id: id, host: host, port: port, automatic: true)
            return
        }
        status = "正在恢复相机连接"
        log("回到应用，检查到连接不可用，开始自动恢复")
        if await establishPTPConnection(host: host, port: port,
                                        preserveDisplayedPhotos: true,
                                        presentFailure: false,
                                        routeGeneration: importRouteGeneration) {
            return
        }
        guard !usesWiredTransfer else { return }
        if let id = bluetooth.rememberedCameraID {
            await connectWirelessly(id: id, host: host, port: port, automatic: true)
        }
    }

    func applicationDidEnterBackground() {
        appIsActive = false
        guard maintainConnection, isConnected else { return }
        beginConnectionBackgroundTask()
    }

    @discardableResult
    private func establishPTPConnection(host: String, port: String,
                                        preserveDisplayedPhotos: Bool,
                                        presentFailure: Bool,
                                        routeGeneration: Int) async -> Bool {
        guard isCurrentWirelessAttempt(routeGeneration) else { return false }
        guard !isBusy, !isDownloading, !isLoadingMore else { return false }
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty,
              trimmedPort.isEmpty || (UInt16(trimmedPort).map { $0 > 0 } ?? false) else {
            fail(CameraError.invalidEndpoint, present: presentFailure)
            return false
        }
        isBusy = true
        defer { if routeGeneration == importRouteGeneration { isBusy = false } }
        status = "正在连接"
        log("尝试连接 \(trimmedHost)\(trimmedPort.isEmpty ? "" : ":" + trimmedPort)")
        do {
            await wirelessTransport.disconnect()
            guard isCurrentWirelessAttempt(routeGeneration) else { return false }
            isConnected = false
            if !preserveDisplayedPhotos { resetMediaLibrary() }
            try await wirelessTransport.connect(to: CameraEndpoint(host: trimmedHost, port: UInt16(trimmedPort)))
            guard isCurrentWirelessAttempt(routeGeneration) else {
                await wirelessTransport.disconnect()
                return false
            }
            resetMediaLibrary(activeMediaKind: activeMediaKind)
            isConnected = true
            pendingWiFiCredentials = nil
            needsManualWiFi = false
            if !cameraLibraryActive {
                status = "已连接 · 相机可继续拍摄"
            } else {
                do { try await loadMediaPage(for: activeMediaKind, refresh: true) } catch {
                    status = "已连接 · \(activeMediaKind.noun)读取暂未完成"
                    fail(error, present: presentFailure)
                }
            }
            if let ptp = wirelessTransport as? PTPIPTransport {
                cameraModel = ptp.deviceModel.isEmpty ? "SONY 相机" : ptp.deviceModel
                cameraStorageInfo = ptp.storageInfo
            }
            return true
        } catch {
            await wirelessTransport.disconnect()
            guard isCurrentWirelessAttempt(routeGeneration) else { return false }
            isConnected = false
            cameraStorageInfo = nil
            status = presentFailure ? "未连接" : "连接暂未恢复"
            fail(error, present: presentFailure)
            return false
        }
    }

    func refresh() async {
        guard isConnected, !isBusy, !isDownloading, !isLoadingMore else { return }
        let requestGeneration = importRouteGeneration
        isBusy = true
        defer { if requestGeneration == importRouteGeneration { isBusy = false } }
        do { try await loadMediaPage(for: activeMediaKind, refresh: true) } catch {
            guard requestGeneration == importRouteGeneration else { return }
            status = "读取\(activeMediaKind.noun)失败"
            fail(error)
        }
    }

    private func loadMediaPage(for mediaKind: CameraMediaKind, refresh: Bool) async throws {
        guard mediaKind == activeMediaKind else { return }
        let requestGeneration = importRouteGeneration
        let requestTransport = transport
        if refresh { invalidateInactiveMedia(keeping: mediaKind) }
        status = "正在读取首批\(mediaKind.noun)"
        let selectedPhotos = photos.filter { selected.contains($0.id) }
        let first: [CameraPhoto]
        if let monthly = requestTransport as? any CameraMonthBrowsingTransport {
            let page = try await monthly.listMediaPage(for: mediaKind, refresh: refresh)
            guard requestGeneration == importRouteGeneration else { return }
            first = page.photos
            hasMorePhotos = page.hasMore
            libraryScanComplete = !page.hasMore
        } else if mediaKind == .photo, let paging = requestTransport as? any CameraPhotoPagingTransport {
            let page = try await paging.listPhotoPage()
            guard requestGeneration == importRouteGeneration else { return }
            first = page.photos
            hasMorePhotos = page.hasMore
            libraryScanComplete = !page.hasMore
        } else {
            guard mediaKind == .photo else { throw CameraError.protocolUnavailable }
            first = try await requestTransport.listPhotos()
            guard requestGeneration == importRouteGeneration else { return }
            hasMorePhotos = false
            libraryScanComplete = true
        }
        let firstIDs = Set(first.map(\.id))
        photos = (first + selectedPhotos.filter { !firstIDs.contains($0.id) })
            .sorted(by: Self.photoDateOrder)
        selected.formIntersection(photos.map(\.id))
        let visibleIDs = Set(photos.map(\.id))
        thumbnails = thumbnails.filter { visibleIDs.contains($0.key) }
        thumbnailAttempts = Set(thumbnails.keys)
        thumbnailGeneration += 1
        loadedMediaKinds.insert(mediaKind)
        status = "已显示 \(mediaKind.countText(photos.count))" + (hasMorePhotos ? " · 可加载更早月份" : "")
        log("首批\(mediaKind.noun)读取完成：\(first.count) \(mediaKind.measureWord)；后续按需读取，保留已选项目。")
        if hasMorePhotos, !(requestTransport is any CameraMonthBrowsingTransport) {
            Task { await discoverInitialMonths() }
        }
    }

    func loadMore(for mediaKind: CameraMediaKind) async {
        guard mediaKind == activeMediaKind else { return }
        if let monthly = transport as? any CameraMonthBrowsingTransport {
            guard isConnected, !isBusy, !isLoadingMore, !isDownloading else { return }
            let requestGeneration = importRouteGeneration
            isLoadingMore = true
            defer { if requestGeneration == importRouteGeneration { isLoadingMore = false } }
            do {
                let covers = try await monthly.loadEarlierMonthCovers(limit: 8, mediaKind: mediaKind)
                guard isConnected, requestGeneration == importRouteGeneration else { return }
                let added = appendPhotos(covers)
                hasMorePhotos = monthly.hasMoreMonthCovers(for: mediaKind)
                status = "已显示 \(mediaKind.countText(photos.count))" + (hasMorePhotos ? " · 可加载更早月份" : "")
                log("加载更早月份：\(added) \(mediaKind.measureWord)\(mediaKind.noun)月度封面")
            } catch {
                guard requestGeneration == importRouteGeneration else { return }
                status = "已保留 \(mediaKind.countText(photos.count)) · 月份读取未完成"
                fail(error)
            }
            return
        }
        if mediaKind == .photo {
            _ = await loadNextPage(showStatus: true, markBusy: true)
        }
    }

    /// Pulls a bounded number of metadata pages so the home screen has several month cards.
    /// It stops at the target month count instead of walking the whole memory card.
    private func discoverInitialMonths() async {
        let requestGeneration = importRouteGeneration
        guard isConnected, !isScanningLibrary, !isDownloading,
              let paging = transport as? any CameraPhotoPagingTransport else { return }
        while isBusy && isConnected && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard isConnected, hasMorePhotos, !Task.isCancelled else { return }
        isScanningLibrary = true
        defer { if requestGeneration == importRouteGeneration { isScanningLibrary = false } }
        log("首屏月份发现开始：当前 \(photos.count) 张")
        let calendar = Calendar.current
        var merged = photos
        var pagesRead = 0
        let targetMonths = 8
        let pageLimit = 20
        do {
            while requestGeneration == importRouteGeneration,
                  isConnected, hasMorePhotos, !Task.isCancelled, !isDownloading,
                  pagesRead < pageLimit {
                let page = try await paging.loadMorePhotos()
                guard requestGeneration == importRouteGeneration else { return }
                pagesRead += 1
                var ids = Set(merged.map(\.id))
                merged.append(contentsOf: page.photos.filter { ids.insert($0.id).inserted })
                merged.sort(by: Self.photoDateOrder)
                hasMorePhotos = page.hasMore
                let monthKeys = Set(merged.compactMap { photo -> String? in
                    guard let date = photo.capturedAt else { return nil }
                    let parts = calendar.dateComponents([.year, .month], from: date)
                    return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
                })
                if monthKeys.count >= targetMonths || !page.hasMore { break }
                await Task.yield()
            }
        } catch {
            guard requestGeneration == importRouteGeneration else { return }
            log("首屏月份发现停止：\(error.localizedDescription)")
        }
        guard requestGeneration == importRouteGeneration else { return }
        photos = merged
        let visibleIDs = Set(photos.map(\.id))
        thumbnails = thumbnails.filter { visibleIDs.contains($0.key) }
        thumbnailGeneration += 1
        status = "已发现多个拍摄月份 · \(photos.count) 张"
        log("首屏月份发现完成：读取 \(pagesRead) 批，当前 \(photos.count) 张，\(hasMorePhotos ? "可继续加载更早月份" : "已读取完成")")
    }

    /// Loads only far enough to finish the selected month. Camera handles are requested in
    /// descending order, so once an older month becomes visible the selected month has ended.
    func loadMediaForMonth(_ monthID: String, anchorDate: Date?,
                           mediaKind: CameraMediaKind) async {
        while isScanningLibrary && isConnected && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard mediaKind == activeMediaKind,
              isConnected, !isDownloading, !Task.isCancelled else { return }
        let requestGeneration = importRouteGeneration
        let requestTransport = transport
        if let monthly = requestTransport as? any CameraMonthBrowsingTransport {
            isScanningLibrary = true
            defer { if requestGeneration == importRouteGeneration { isScanningLibrary = false } }
            do {
                log("按需读取\(mediaKind.noun)月份 \(monthID)，当前 \(mediaKind.countText(photos.count))")
                var receivedFirstBatch = false
                let monthPhotos = try await monthly.loadMedia(
                    inMonth: monthID,
                    mediaKind: mediaKind
                ) { [weak self] batch in
                    guard let self, self.isConnected,
                          self.importRouteGeneration == requestGeneration,
                          !Task.isCancelled else { return }
                    _ = self.appendPhotos(batch)
                    let loaded = self.photos.filter {
                        guard let anchorDate else { return $0.capturedAt == nil }
                        return $0.capturedAt.map {
                            Calendar.current.isDate($0, equalTo: anchorDate, toGranularity: .month)
                        } ?? false
                    }.count
                    self.status = "正在读取 \(monthID) · 已加载\(mediaKind.countText(loaded))"
                    // Show actual previews before continuing a large month's metadata scan.
                    if !receivedFirstBatch {
                        receivedFirstBatch = true
                        let previewCandidates = Array(batch.lazy.filter { !$0.isRAW }.prefix(3))
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            for photo in previewCandidates {
                                guard !Task.isCancelled, self.isConnected else { break }
                                await self.loadThumbnail(photo)
                            }
                        }
                    }
                }
                guard isConnected, importRouteGeneration == requestGeneration, !Task.isCancelled else { return }
                _ = appendPhotos(monthPhotos)
                hasMorePhotos = monthly.hasMoreMonthCovers(for: mediaKind)
                libraryScanComplete = !hasMorePhotos
                status = "已加载 \(monthID) · \(mediaKind.countText(monthPhotos.count))"
            } catch is CancellationError {
                return
            } catch {
                guard importRouteGeneration == requestGeneration else { return }
                if Task.isCancelled { return }
                status = "月份 \(monthID) 读取未完成"
                fail(error)
            }
            return
        }
        guard mediaKind == .photo, let anchorDate else { return }
        let calendar = Calendar.current
        guard let interval = calendar.dateInterval(of: .month, for: anchorDate) else { return }
        let currentMonthPhotos = photos.filter { photo in
            guard let captured = photo.capturedAt else { return false }
            return captured >= interval.start && captured < interval.end
        }
        guard !currentMonthPhotos.isEmpty else { return }
        // If the already-loaded page has crossed into an older month, this month is complete
        // within the deterministic handle order and needs no additional network work.
        guard !photos.contains(where: {
            guard let captured = $0.capturedAt else { return false }
            return captured < interval.start
        }) else {
            log("月份 \(monthID) 已在当前批次加载完成，不继续读取其他月份")
            return
        }
        isScanningLibrary = true
        defer { if requestGeneration == importRouteGeneration { isScanningLibrary = false } }
        log("按需读取月份 \(monthID)，当前 \(photos.count) 张")
        while isConnected, hasMorePhotos, !Task.isCancelled, !isDownloading {
            if isBusy || isLoadingMore {
                try? await Task.sleep(for: .milliseconds(100))
                continue
            }
            let before = Set(photos.map(\.id))
            guard await loadNextPage(showStatus: false, markBusy: false) else { break }
            let newlyLoaded = photos.filter { !before.contains($0.id) }
            let reachedOlderMonth = newlyLoaded.contains {
                guard let captured = $0.capturedAt else { return false }
                return captured < interval.start
            }
            if reachedOlderMonth {
                log("月份 \(monthID) 已读到下个月边界，停止继续加载")
                break
            }
            await Task.yield()
        }
        libraryScanComplete = !hasMorePhotos
    }

    @discardableResult
    private func appendPhotos(_ incoming: [CameraPhoto]) -> Int {
        var ids = Set(photos.map(\.id))
        let added = incoming.filter { ids.insert($0.id).inserted }
        guard !added.isEmpty else { return 0 }
        photos = (photos + added).sorted(by: Self.photoDateOrder)
        return added.count
    }

    @discardableResult
    private func loadNextPage(showStatus: Bool, markBusy: Bool) async -> Bool {
        guard isConnected, hasMorePhotos, !isBusy, !isDownloading, !isLoadingMore,
              let paging = transport as? any CameraPhotoPagingTransport else { return false }
        let requestGeneration = importRouteGeneration
        if markBusy { isLoadingMore = true }
        defer {
            if markBusy, requestGeneration == importRouteGeneration { isLoadingMore = false }
        }
        do {
            let page = try await paging.loadMorePhotos()
            guard requestGeneration == importRouteGeneration else { return false }
            var ids = Set(photos.map(\.id))
            photos.append(contentsOf: page.photos.filter { ids.insert($0.id).inserted })
            photos.sort(by: Self.photoDateOrder)
            hasMorePhotos = page.hasMore
            libraryScanComplete = !page.hasMore
            if showStatus {
                status = "已显示 \(photos.count) 张" + (hasMorePhotos ? " · 可加载更早月份" : "")
            }
            log("追加照片 \(page.photos.count) 张，当前 \(photos.count) 张。")
            return true
        } catch {
            guard requestGeneration == importRouteGeneration else { return false }
            if showStatus {
                status = "已保留 \(photos.count) 张 · 追加读取未完成"
                fail(error)
            } else {
                log("日期索引读取停止：\(error.localizedDescription)")
            }
            return false
        }
    }

    func loadThumbnail(_ photo: CameraPhoto) async {
        guard isConnected, !isDownloading, !Task.isCancelled,
              photo.mediaKind == activeMediaKind, previewIndex.ids.contains(photo.id) else { return }
        let requestGeneration = importRouteGeneration
        let requestTransport = transport
        if let active = thumbnailTasks[photo.id] {
            let token = thumbnailTaskTokens[photo.id] ?? UUID()
            await awaitThumbnailTask(active, photoID: photo.id, token: token)
            return
        }
        if photo.isRAW, let partner = previewIndex.partner(for: photo) {
            if let data = thumbnails[partner.id] {
                storeThumbnail(data, for: photo)
                return
            }
            let token = UUID()
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.loadThumbnail(partner)
                guard self.importRouteGeneration == requestGeneration else { return }
                if let data = self.thumbnails[partner.id] {
                    self.storeThumbnail(data, for: photo)
                }
            }
            thumbnailTasks[photo.id] = task
            thumbnailTaskTokens[photo.id] = token
            await awaitThumbnailTask(task, photoID: photo.id, token: token)
            if thumbnailTaskTokens[photo.id] == token {
                thumbnailTasks.removeValue(forKey: photo.id)
                thumbnailTaskTokens.removeValue(forKey: photo.id)
            }
            return
        }
        guard !thumbnailAttempts.contains(photo.id) else { return }
        thumbnailAttempts.insert(photo.id)
        // Off-screen cells cancel only while queued. The one transaction already using the
        // PTP command channel finishes normally so scrolling cannot destroy the session.
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if let data = try await requestTransport.thumbnail(for: photo),
                   self.importRouteGeneration == requestGeneration,
                   self.previewIndex.ids.contains(photo.id) {
                    let renderable = await Task.detached(priority: .utility) {
                        Self.renderThumbnail(data)
                    }.value
                    guard self.isConnected, self.importRouteGeneration == requestGeneration,
                          self.previewIndex.ids.contains(photo.id) else { return }
                    if let renderable {
                        self.storeThumbnail(renderable, for: photo)
                    } else {
                        self.thumbnailAttempts.remove(photo.id)
                        let magic = data.prefix(12).map { String(format: "%02X", $0) }.joined(separator: " ")
                        self.log("缩略图无法解码：\(photo.filename)，\(data.count) 字节，magic=[\(magic)]")
                    }
                } else {
                    self.thumbnailAttempts.remove(photo.id)
                }
            } catch {
                self.thumbnailAttempts.remove(photo.id)
                self.log("缩略图 \(photo.filename)：\(error.localizedDescription)")
            }
        }
        thumbnailTasks[photo.id] = task
        thumbnailTaskTokens[photo.id] = token
        await awaitThumbnailTask(task, photoID: photo.id, token: token)
        if thumbnailTaskTokens[photo.id] == token {
            thumbnailTasks.removeValue(forKey: photo.id)
            thumbnailTaskTokens.removeValue(forKey: photo.id)
        }
    }

    private func awaitThumbnailTask(
        _ task: Task<Void, Never>,
        photoID: String,
        token: UUID
    ) async {
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.thumbnailTaskTokens[photoID] == token else { return }
                let activeID = (self.wirelessTransport as? PTPIPTransport)?.activeThumbnailID
                guard activeID != photoID else { return }
                self.thumbnailTasks.removeValue(forKey: photoID)?.cancel()
                self.thumbnailTaskTokens.removeValue(forKey: photoID)
                self.thumbnailAttempts.remove(photoID)
            }
        }
    }

    func cancelPendingThumbnails() {
        // Cancelling a PTP transaction closes its socket. Keep the one thumbnail that already
        // owns the command channel and cancel only work still waiting in the queue.
        let activeID = (wirelessTransport as? PTPIPTransport)?.activeThumbnailID
        let queuedIDs = thumbnailTasks.keys.filter { $0 != activeID }
        for id in queuedIDs {
            thumbnailTasks.removeValue(forKey: id)?.cancel()
            thumbnailTaskTokens.removeValue(forKey: id)
            thumbnailAttempts.remove(id)
        }
    }

    private func storeThumbnail(_ data: Data, for photo: CameraPhoto) {
        var updated = thumbnails
        updated[photo.id] = data
        for id in previewIndex.pairedRAWIDs(for: photo) {
            updated[id] = data
            thumbnailAttempts.insert(id)
        }
        thumbnails = updated
        if thumbnailSuccessSamples < 5 {
            thumbnailSuccessSamples += 1
            log("缩略图可用：\(photo.filename)，\(data.count) 字节")
        }
    }

    nonisolated private static func renderThumbnail(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 512
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.84] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    func toggle(_ photo: CameraPhoto) {
        guard !isDownloading else { return }
        if selected.contains(photo.id) { selected.remove(photo.id) } else { selected.insert(photo.id) }
    }

    func beginDownload(for mediaKind: CameraMediaKind) async {
        guard mediaKind == activeMediaKind else { return }
        guard isConnected, !isBusy, !isDownloading, !isLoadingMore else { return }
        let batch = libraryPhotos(for: mediaKind).filter { selected.contains($0.id) }
        guard !batch.isEmpty else { return }
        isDownloading = true
        let downloadID = UUID()
        activeDownloadID = downloadID
        batchCount = batch.count
        completedCount = 0
        downloadFraction = 0
        downloadMegabytesPerSecond = 0
        speedBatchStartedAt = nil
        savedBatchBytes = 0
        lastTransferSummary = nil
        lastWirelessComparison = nil
        speedTotalBytes = 0
        speedFileID = nil
        speedFileBytes = 0
        currentFilename = "正在准备导入"
        cancelPendingThumbnails()
        // The one in-flight PTP thumbnail must drain. Don't add a polling interval
        // to the time between the final thumbnail and the first original.
        for active in Array(thumbnailTasks.values) { await active.value }
        guard activeDownloadID == downloadID, isConnected, !Task.isCancelled else {
            if activeDownloadID == downloadID { cancelDownload() }
            return
        }
        currentFilename = "准备保存权限"
        backgroundStatus = "正在申请后台持续处理"
        do { try await PhotoLibrarySaver.requestAccess() } catch {
            guard activeDownloadID == downloadID else { return }
            activeDownloadID = nil
            isDownloading = false
            fail(error)
            return
        }
        // The user can cancel while the system permission prompt is visible.
        guard activeDownloadID == downloadID, isDownloading else { return }
        guard isConnected, !Task.isCancelled else { cancelDownload(); return }
        log("开始串行下载 \(mediaKind.countText(batch.count))")
        flushDiagnosticNow()
        await continued.start(total: batch.count, log: { [weak self] message in
            self?.log(message)
            self?.backgroundStatus = message
        }, expired: { [weak self] in
            self?.status = "系统已停止后台传输"
        }, work: { [weak self] in
            guard let self else { return false }
            return await self.download(batch)
        })
    }

    func cancelDownload() {
        guard isDownloading else { return }
        log("用户取消下载；已保存的照片保留，无断点续传。")
        status = "正在取消"
        if !continued.cancel() {
            activeDownloadID = nil
            isDownloading = false
            currentFilename = ""
            status = "已取消"
        }
    }

    private func download(_ batch: [CameraPhoto]) async -> Bool {
        var directory: URL?
        var pendingSave: Task<Void, Error>?
        let batchStartedAt = ContinuousClock.now
        var saveWait = Duration.zero
        var receiveTime = Duration.zero
        speedBatchStartedAt = batchStartedAt
        let wireless = transport as? PTPIPTransport
        let reportID = UUID()
        wireless?.beginWirelessBatch()
        defer {
            wireless?.finishWirelessBatch { [weak self] link in
                guard let self else { return }
                self.log(link)
                if self.lastWirelessReportID == reportID { self.lastWirelessReport?.link = link }
                self.flushDiagnosticNow()
            }
            if let directory { try? FileManager.default.removeItem(at: directory) }
            activeDownloadID = nil
            isDownloading = false
            currentFilename = ""
            thumbnailGeneration += 1
            speedBatchStartedAt = nil
        }
        do {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CameraTransfer-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            directory = folder
            for (index, photo) in batch.enumerated() {
                try Task.checkCancellation()
                currentFilename = photo.filename
                status = pendingSave == nil
                    ? "下载 \(index + 1)/\(batch.count)"
                    : "下载 \(index + 1)/\(batch.count) · 同步保存上一张"
                if let expectedBytes = photo.byteCount, expectedBytes > 0 {
                    try Self.ensureAvailableSpace(for: expectedBytes, at: folder)
                }
                // Use an independent filename to prevent remote path traversal; retain the original extension.
                let ext = URL(fileURLWithPath: photo.filename).pathExtension
                let file = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
                log("开始接收 \(photo.filename)，预计 \(photo.byteCount ?? 0) 字节")
                flushDiagnosticNow()
                let receiveStart = ContinuousClock.now
                try await transport.downloadOriginal(photo, to: file) { [weak self] bytes, total in
                    guard let self else { return }
                    self.updateDownloadSpeed(photoID: photo.id, bytes: bytes)
                    let expected = total ?? photo.byteCount
                    let fraction = expected.map { $0 > 0 ? Double(bytes) / Double($0) : 0 } ?? 0
                    self.downloadFraction = (Double(index) + min(max(fraction, 0), 1)) / Double(batch.count)
                    self.continued.update(completedPhotos: index, fraction: fraction, filename: photo.filename)
                }
                receiveTime += receiveStart.duration(to: .now)
                downloadFraction = Double(index + 1) / Double(batch.count)
                try Task.checkCancellation()
                if let previousSave = pendingSave {
                    let waitStart = ContinuousClock.now
                    try await previousSave.value
                    saveWait += waitStart.duration(to: .now)
                    pendingSave = nil
                }
                pendingSave = Task { @MainActor [weak self] in
                    guard let self else { return }
                    try await self.finalizeDownloadedItem(
                        photo,
                        file: file,
                        completedIndex: index
                    )
                }
            }
            if let saveTask = pendingSave {
                let waitStart = ContinuousClock.now
                try await saveTask.value
                saveWait += waitStart.duration(to: .now)
                pendingSave = nil
            }
            let completedKind = batch.first?.mediaKind ?? .photo
            status = "已保存 \(completedKind.countText(completedCount))到相册"
            log(status)
            let duration = batchStartedAt.duration(to: .now)
            let elapsed = max(duration.millisecondsValue / 1000, 0.000001)
            let speed = Double(savedBatchBytes) / 1_000_000 / elapsed
            downloadMegabytesPerSecond = speed
            let source = usesWiredTransfer ? "USB" : "无线"
            let summary = String(format: "%@ · 已保存 %d 个文件 · %.1f MB · %.2f 秒 · %.2f MB/s",
                                 source, batch.count, Double(savedBatchBytes) / 1e6, elapsed, speed)
            lastTransferSummary = summary
            if let stats = wireless?.wirelessBatch, stats.files == batch.count,
               stats.elapsed > .zero, stats.bytes == UInt64(savedBatchBytes) {
                lastWirelessComparison = stats.mode == .compare ? stats.comparison.summary : nil
                lastWirelessReportID = reportID
                lastWirelessReport = WirelessReport(date: .now, batch: stats, total: duration, saveWait: saveWait)
                if let lastWirelessComparison { log("整批" + lastWirelessComparison) }
            }
            log(String(
                format: "批次下载与保存完成：%@，%d 个，实收 %lld 字节，%.2f 秒，整体 %.2f MB/s，接收 %.2f 秒，等待保存 %.2f 秒",
                source, batch.count, savedBatchBytes, elapsed, speed,
                receiveTime.millisecondsValue / 1000, saveWait.millisecondsValue / 1000
            ))
            continued.update(completedPhotos: batch.count, fraction: 1, filename: "")
            flushDiagnosticNow()
            return true
        } catch {
            if let pendingSave {
                _ = try? await pendingSave.value
            }
            if Task.isCancelled || error is CancellationError {
                status = "已取消 · 已保存 \(completedCount) 个素材"
                log(status)
                flushDiagnosticNow()
                return false
            }
            status = "下载停止 · 已保存 \(completedCount) 个素材"
            fail(error)
            flushDiagnosticNow()
            return false
        }
    }

    private func finalizeDownloadedItem(
        _ photo: CameraPhoto,
        file: URL,
        completedIndex: Int
    ) async throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard let size = attributes[.size] as? NSNumber, size.int64Value > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if photo.mediaKind == .video {
            log("视频网络接收完成：\(photo.filename)，\(size.int64Value) 字节；准备提交系统相册")
            flushDiagnosticNow()
            status = "正在保存到相册"
            do {
                try await PhotoLibrarySaver.saveOriginal(
                    at: file,
                    filename: photo.filename,
                    mediaKind: .video
                )
                log("系统相册已完成视频保存事务：\(photo.filename)")
                flushDiagnosticNow()
            } catch {
                throw NSError(
                    domain: "A7CTransfer.VideoSave",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey:
                        "\(photo.filename) 已完整下载，但系统相册没有接受此视频编码：\(error.localizedDescription)"]
                )
            }
            recentImports.record(
                filename: photo.filename,
                capturedAt: photo.capturedAt,
                preview: thumbnails[photo.id]
            )
            savedBatchBytes += size.int64Value
            completedCount = completedIndex + 1
            selected.remove(photo.id)
            log("视频已保存到相册：\(photo.filename)（\(size.int64Value) 字节）")
            flushDiagnosticNow()
            return
        }
        let preview: Data?
        if let cached = thumbnails[photo.id] {
            preview = cached
        } else {
            preview = await Task.detached(priority: .utility) {
                Self.makePreviewData(at: file)
            }.value
        }
        let asset = try importedAssets.commitDownloadedFile(
            at: file,
            filename: photo.filename,
            capturedAt: photo.capturedAt,
            preview: preview
        )
        status = "正在保存到相册"
        do {
            if asset.isRAW {
                let warning = try await importedAssets.saveRAW(asset.id) { url, name in
                    try await PhotoLibrarySaver.saveOriginal(at: url, filename: name)
                }
                if let warning { log(warning) }
            } else {
                let source = try importedAssets.originalURL(for: asset)
                try await PhotoLibrarySaver.saveOriginal(at: source, filename: photo.filename)
                do {
                    try importedAssets.markPhotosSaved(asset.id)
                } catch {
                    log("相册已保存，本地保存状态记录失败：\(error.localizedDescription)")
                }
            }
        } catch {
            // Avoid silently downloading a second copy when resuming the rest of a batch.
            if asset.isRAW { selected.remove(photo.id) }
            let recovery = asset.isRAW
                ? "RAW 原图已保留。请在「编辑照片」的「待保存的 RAW」中重试。"
                : "原图已保留在 App 的编辑素材中。"
            throw NSError(
                domain: "A7CTransfer.PhotoSave",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey:
                    "\(photo.filename) 未能保存到相册。\(recovery)\n\(error.localizedDescription)"]
            )
        }
        recentImports.record(
            filename: photo.filename,
            capturedAt: photo.capturedAt,
            preview: preview
        )
        savedBatchBytes += size.int64Value
        completedCount = completedIndex + 1
        selected.remove(photo.id)
        log("已保存到相册：\(photo.filename)（\(size.int64Value) 字节）")
    }

    func retrySavingRAW(_ asset: ImportedAsset) async throws -> String {
        let preview = importedAssets.preview(for: asset)
        let warning = try await importedAssets.saveRAW(asset.id) { url, name in
            try await PhotoLibrarySaver.requestAccess()
            try await PhotoLibrarySaver.saveOriginal(at: url, filename: name)
        }
        recentImports.record(filename: asset.filename, capturedAt: asset.capturedAt, preview: preview)
        let result = warning ?? "\(asset.filename) 已保存到相册"
        log(result)
        return result
    }

    private func rememberEndpoint(host: String, port: String) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            lastEndpoint = nil
            return
        }
        if trimmedPort.isEmpty {
            lastEndpoint = CameraEndpoint(host: trimmedHost, port: nil)
        } else if let value = UInt16(trimmedPort), value > 0 {
            lastEndpoint = CameraEndpoint(host: trimmedHost, port: value)
        }
    }

    private func updateDownloadSpeed(photoID: String, bytes: Int64) {
        let now = ContinuousClock.now
        if speedFileID != photoID {
            speedFileID = photoID
            speedFileBytes = 0
        }
        let delta = max(0, bytes - speedFileBytes)
        speedFileBytes = max(speedFileBytes, bytes)
        speedTotalBytes += delta
        guard let speedBatchStartedAt else { return }
        let elapsed = speedBatchStartedAt.duration(to: now).millisecondsValue / 1000
        guard elapsed >= 0.35 else { return }
        downloadMegabytesPerSecond = Double(speedTotalBytes) / 1_000_000 / elapsed
    }

    private func verifyCurrentSession() async -> Bool {
        guard isConnected else { return false }
        if usesWiredTransfer { return usbTransport.isSessionOpen }
        guard let ptp = wirelessTransport as? PTPIPTransport else { return true }
        do {
            try await ptp.verifyConnection()
            return true
        } catch {
            log("前台连接校验失败：\(error.localizedDescription)")
            isConnected = false
            return false
        }
    }

    private func handleSessionLost(_ message: String) {
        guard !usesWiredTransfer, maintainConnection, appIsActive else { return }
        isConnected = false
        status = "连接中断 · 正在自动恢复"
        log(message)
        recoveryTask?.cancel()
        recoveryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            guard let self, self.maintainConnection, self.appIsActive,
                  !self.isConnectingWirelessly, !self.isBusy, !self.isDownloading,
                  let endpoint = self.lastEndpoint else { return }
            await self.applicationDidBecomeActive(host: endpoint.host,
                                                  port: endpoint.port.map(String.init) ?? "")
        }
    }

    private func handleBluetoothDisconnected() {
        guard !usesWiredTransfer, maintainConnection, appIsActive, !isConnectingWirelessly else { return }
        isConnected = false
        status = "相机蓝牙已断开 · 等待重新连接"
        recoveryTask?.cancel()
        recoveryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard let self, self.maintainConnection, self.appIsActive,
                  !self.isConnectingWirelessly, !self.isBusy,
                  !self.isDownloading, let endpoint = self.lastEndpoint,
                  let id = self.bluetooth.rememberedCameraID else { return }
            self.log("蓝牙断开后优先重新扫描相机，不再先等待 PTP 超时")
            guard !self.usesWiredTransfer else { return }
            await self.wirelessTransport.disconnect()
            guard !self.usesWiredTransfer else { return }
            await self.connectWirelessly(
                id: id,
                host: endpoint.host,
                port: endpoint.port.map(String.init) ?? "",
                automatic: true
            )
        }
    }

    private func beginConnectionBackgroundTask() {
        guard backgroundKeepingTask == .invalid else { return }
        backgroundKeepingTask = UIApplication.shared.beginBackgroundTask(withName: "保持相机连接") { [weak self] in
            Task { @MainActor [weak self] in
                self?.log("系统结束短暂后台保活；回到应用后将自动检查并恢复连接。")
                self?.endConnectionBackgroundTask()
            }
        }
        if backgroundKeepingTask != .invalid {
            log("进入后台，申请短暂保持相机连接")
        }
    }

    private func endConnectionBackgroundTask() {
        guard backgroundKeepingTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundKeepingTask)
        backgroundKeepingTask = .invalid
    }

    private func fail(_ error: Error, present: Bool = true) {
        if present { errorMessage = error.localizedDescription }
        log("错误：\(error.localizedDescription)")
    }

    nonisolated private static func makePreviewData(at url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 720
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: image).jpegData(compressionQuality: 0.84)
    }

    private static func photoDateOrder(_ lhs: CameraPhoto, _ rhs: CameraPhoto) -> Bool {
        switch (lhs.capturedAt, rhs.capturedAt) {
        case let (left?, right?):
            if left != right { return left > right }
        case (.some, .none):
            return true
        case (.none, .some):
            return false
        case (.none, .none):
            break
        }
        return lhs.filename.localizedStandardCompare(rhs.filename) == .orderedDescending
    }

    private static func ensureAvailableSpace(for requiredBytes: Int64, at directory: URL) throws {
        let values = try directory.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        )
        guard let available = values.volumeAvailableCapacityForImportantUsage else { return }
        let safetyMargin: Int64 = 256 * 1024 * 1024
        guard available >= requiredBytes + safetyMargin else {
            let required = ByteCountFormatter.string(
                fromByteCount: requiredBytes,
                countStyle: .file
            )
            let free = ByteCountFormatter.string(
                fromByteCount: available,
                countStyle: .file
            )
            throw NSError(
                domain: "A7CTransfer.DiskSpace",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey:
                    "存储空间不足：当前文件 \(required)，可用空间 \(free)。"]
            )
        }
    }
}
