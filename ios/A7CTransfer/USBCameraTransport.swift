import Foundation
@preconcurrency import ImageCaptureCore

private final class ICDeviceSendableBox: @unchecked Sendable {
    let value: ICDevice
    init(_ value: ICDevice) { self.value = value }
}

/// Imports original media from a locally attached USB camera through ImageCaptureCore.
/// Camera objects and ICCameraFile instances stay on the main actor; framework callbacks
/// are forwarded without moving camera items between actors.
@MainActor
final class USBCameraTransport: NSObject, WiredCameraTransport,
                                ICDeviceBrowserDelegate, ICCameraDeviceDelegate {
    private enum TransportError: LocalizedError {
        case noCamera
        case permissionDenied
        case sessionUnavailable
        case catalogTimeout
        case staleItem
        case downloadFailed(String)
        case sizeMismatch(expected: Int64, actual: Int64)

        var errorDescription: String? {
            switch self {
            case .noCamera: return "没有检测到通过 USB 连接的相机。"
            case .permissionDenied: return "未获准访问外接相机的媒体内容。"
            case .sessionUnavailable: return "USB 相机会话已关闭。"
            case .catalogTimeout:
                return "相机目录读取超时。请将相机的 USB 连接模式设为“影像传输（MTP）”，拔插数据线后重试。"
            case .staleItem: return "所选原文件已不在当前 USB 相机会话中。"
            case .downloadFailed(let reason): return "USB 原文件下载失败：\(reason)"
            case .sizeMismatch(let expected, let actual):
                return "USB 原文件大小不符（应为 \(expected) 字节，实际 \(actual) 字节）。"
            }
        }
    }

    private final class FileRecord {
        let id: String
        let file: ICCameraFile
        let photo: CameraPhoto

        init(id: String, file: ICCameraFile, photo: CameraPhoto) {
            self.id = id
            self.file = file
            self.photo = photo
        }
    }

    private final class PendingDownload {
        let id: UUID
        let temporaryDirectory: URL
        let destination: URL
        let expectedBytes: Int64?
        let filename: String
        let progressHandler: @MainActor (Int64, Int64?) -> Void
        var continuation: CheckedContinuation<Void, Error>?
        var progress: Progress?
        var progressTask: Task<Void, Never>?

        init(id: UUID, temporaryDirectory: URL, destination: URL,
             expectedBytes: Int64?, filename: String,
             progressHandler: @escaping @MainActor (Int64, Int64?) -> Void,
             continuation: CheckedContinuation<Void, Error>) {
            self.id = id
            self.temporaryDirectory = temporaryDirectory
            self.destination = destination
            self.expectedBytes = expectedBytes
            self.filename = filename
            self.progressHandler = progressHandler
            self.continuation = continuation
        }
    }

    private let browser = ICDeviceBrowser()
    private var usbCameras: [ObjectIdentifier: ICCameraDevice] = [:]
    private var selectedCamera: ICCameraDevice?
    private var currentSessionID = UUID()
    private var nextRecordNumber = 0
    private var recordsByID: [String: FileRecord] = [:]
    private var recordIDByObject: [ObjectIdentifier: String] = [:]
    private var monthIndexes: [CameraMediaKind: USBMonthIndex] = [:]
    private var catalogChanged = false
    private var enumeratedItems = 0
    private var snapshotCount = 0
    private var catalogRevision = UUID()
    var catalogProgressHandler: ((Int) -> Void)?
    private var catalogReady = false
    private var monitoringSince: ContinuousClock.Instant?
    private var lastCatalogProgressBucket = -1

    private var connectID: UUID?
    private var connectContinuation: CheckedContinuation<Void, Error>?
    private var catalogPollTask: Task<Void, Never>?
    private var detectedWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var detectionTimeouts: [UUID: Task<Void, Never>] = [:]
    private var thumbnailWaiters: [UUID: CheckedContinuation<Data?, Error>] = [:]
    private var thumbnailTimeouts: [UUID: Task<Void, Never>] = [:]
    private var pendingDownloads: [UUID: PendingDownload] = [:]

    var availabilityChanged: ((Bool) -> Void)?
    var sessionLostHandler: ((String) -> Void)?
    var diagnosticHandler: ((String) -> Void)?

    var isAvailable: Bool {
        guard browser.contentsAuthorizationStatus != .denied,
              browser.contentsAuthorizationStatus != .restricted else { return false }
        return !usbCameras.isEmpty
    }

    private(set) var isSessionOpen = false
    var cameraName: String { selectedCamera?.name ?? preferredCamera?.name ?? "" }

    private var preferredCamera: ICCameraDevice? {
        usbCameras.values.sorted {
            let leftSony = $0.usbVendorID == 0x054C
            let rightSony = $1.usbVendorID == 0x054C
            if leftSony != rightSony { return leftSony }
            return ($0.name ?? "") < ($1.name ?? "")
        }.first
    }

    override init() {
        super.init()
        browser.delegate = self
        browser.browsedDeviceTypeMask = .camera
    }

    /// Start background USB discovery. This does not prompt for content permission.
    func startMonitoring() {
        guard browser.contentsAuthorizationStatus == .authorized else { return }
        guard monitoringSince == nil else { return }
        monitoringSince = .now
        browser.start()
    }

    /// Startup prefers an attached cable. The one-time external-camera permission may
    /// be requested here so a subsequently connected cable can be detected automatically.
    func detectForAutomaticConnection() async -> Bool {
        let authorized: Bool
        switch browser.contentsAuthorizationStatus {
        case .authorized:
            authorized = true
        case .denied, .restricted:
            authorized = false
        default:
            authorized = await withCheckedContinuation { continuation in
                browser.requestContentsAuthorization { @Sendable [weak self] status in
                    let granted = status == .authorized
                    Task { @MainActor [weak self] in
                        self?.diagnosticHandler?(granted
                            ? "已获准读取外接相机内容。"
                            : "外接相机内容访问未获准。")
                        continuation.resume(returning: granted)
                    }
                }
            }
        }
        guard authorized else { return false }
        startMonitoring()
        if preferredCamera != nil { return true }

        let id = UUID()
        return await withCheckedContinuation { continuation in
            detectedWaiters[id] = continuation
            detectionTimeouts[id] = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled else { return }
                self?.finishDetection(id, found: self?.preferredCamera != nil)
            }
        }
    }

    /// Requests media-content access only when the user starts an import.
    func detectForImport() async -> Bool {
        // An already running browser continuously reports cable changes. Don't
        // delay every wireless library visit by another full USB discovery window.
        if let monitoringSince, monitoringSince.duration(to: .now) >= .milliseconds(750),
           browser.contentsAuthorizationStatus == .authorized {
            return isAvailable
        }
        startMonitoring()
        let authorized: Bool
        switch browser.contentsAuthorizationStatus {
        case .authorized:
            authorized = true
        case .denied, .restricted:
            authorized = false
        default:
            authorized = await withCheckedContinuation { continuation in
                browser.requestContentsAuthorization { @Sendable [weak self] status in
                    let granted = status == .authorized
                    Task { @MainActor [weak self] in
                        self?.diagnosticHandler?(granted ? "已获准读取外接相机内容。" : "外接相机内容访问未获准。")
                        continuation.resume(returning: granted)
                    }
                }
            }
        }
        guard authorized else { return false }
        startMonitoring()
        if preferredCamera != nil { return true }

        let id = UUID()
        let found = await withCheckedContinuation { continuation in
            detectedWaiters[id] = continuation
            detectionTimeouts[id] = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 750_000_000)
                guard !Task.isCancelled else { return }
                self?.finishDetection(id, found: self?.preferredCamera != nil)
            }
        }
        if !found {
            diagnosticHandler?("短线检测未发现 USB 相机。")
        }
        return found
    }

    func connect(to endpoint: CameraEndpoint) async throws {
        try Task.checkCancellation()
        guard await detectForImport(), let camera = preferredCamera else {
            if browser.contentsAuthorizationStatus == .denied
                || browser.contentsAuthorizationStatus == .restricted {
                throw TransportError.permissionDenied
            }
            throw TransportError.noCamera
        }
        if selectedCamera === camera, isSessionOpen, catalogReady { return }
        await disconnect()

        let id = UUID()
        currentSessionID = UUID()
        nextRecordNumber = 0
        enumeratedItems = 0
        catalogChanged = false
        selectedCamera = camera
        recordsByID.removeAll(keepingCapacity: true)
        recordIDByObject.removeAll(keepingCapacity: true)
        monthIndexes.removeAll(keepingCapacity: true)
        catalogReady = false
        lastCatalogProgressBucket = -1
        camera.delegate = self
        camera.mediaPresentation = .originalAssets

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                connectID = id
                connectContinuation = continuation
                catalogPollTask?.cancel()
                catalogPollTask = Task { @MainActor [weak self, weak camera] in
                    let start = ContinuousClock.now
                    var deadline = USBCatalogDeadline()
                    while let self, let camera, !Task.isCancelled, self.connectID == id {
                        let percent = min(Int(camera.contentCatalogPercentCompleted), 100)
                        let bucket = percent / 10
                        if bucket != self.lastCatalogProgressBucket {
                            self.lastCatalogProgressBucket = bucket
                            self.catalogProgressHandler?(percent)
                            self.diagnosticHandler?("USB 相机目录读取进度：\(percent)%")
                        }
                        if self.isSessionOpen && (percent >= 100 || self.catalogReady) {
                            self.completeCatalog(id: id, camera: camera)
                            return
                        }
                        if deadline.expired(elapsed: start.duration(to: .now), percent: percent,
                                            items: self.enumeratedItems, sessionOpen: self.isSessionOpen) {
                            self.diagnosticHandler?("目录读取超时，进度 \(percent)%，已通知 \(self.enumeratedItems) 项。")
                            self.finishConnect(id, error: TransportError.catalogTimeout)
                            return
                        }
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                }
                camera.requestOpenSession(
                    options: [.enumerationChronologicalOrder: true]
                ) { @Sendable [weak self] error in
                    let reason = error?.localizedDescription
                    Task { @MainActor [weak self] in
                        self?.didOpenSession(id: id, error: reason)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelConnect(id) }
        }
    }

    func disconnect() async {
        failOutstanding(with: TransportError.sessionUnavailable)
        let camera = selectedCamera
        if let camera, isSessionOpen { try? await camera.requestCloseSession(options: nil) }
        camera?.delegate = nil
        selectedCamera = nil
        isSessionOpen = false
        catalogReady = false
        lastCatalogProgressBucket = -1
        catalogPollTask?.cancel()
        catalogPollTask = nil
        connectID = nil
        connectContinuation = nil
        recordsByID.removeAll(keepingCapacity: false)
        recordIDByObject.removeAll(keepingCapacity: false)
        monthIndexes.removeAll(keepingCapacity: false)
    }

    func listPhotos() async throws -> [CameraPhoto] {
        try requireCatalog()
        return allRecordsSorted().map(\.photo)
    }

    func listPhotoPage() async throws -> CameraPhotoPage {
        try await listMediaPage(for: .photo, refresh: false)
    }

    func loadMorePhotos() async throws -> CameraPhotoPage {
        CameraPhotoPage(photos: [], hasMore: false)
    }

    func listMediaPage(for mediaKind: CameraMediaKind,
                       refresh: Bool) async throws -> CameraPhotoPage {
        try requireCatalog()
        if refresh, let camera = selectedCamera,
           catalogChanged || (camera.mediaFiles?.count ?? 0) != snapshotCount {
            rebuildRecords(from: camera)
        }
        try await prepareMonthIndexes()
        guard var index = monthIndexes[mediaKind] else {
            return CameraPhotoPage(photos: [], hasMore: false)
        }
        if refresh {
            index.exposed.removeAll()
        }
        let newMonths = index.order.filter { !index.exposed.contains($0) }.prefix(8)
        index.exposed.formUnion(newMonths)
        monthIndexes[mediaKind] = index
        let covers = index.order.filter(index.exposed.contains).compactMap { index.covers[$0] }
        return CameraPhotoPage(photos: covers, hasMore: index.exposed.count < index.order.count)
    }

    func hasMoreMonthCovers(for mediaKind: CameraMediaKind) -> Bool {
        guard let index = monthIndexes[mediaKind] else { return false }
        return index.exposed.count < index.order.count
    }

    func loadEarlierMonthCovers(limit: Int,
                                mediaKind: CameraMediaKind) async throws -> [CameraPhoto] {
        try requireCatalog()
        guard limit > 0 else { return [] }
        try await prepareMonthIndexes()
        guard var index = monthIndexes[mediaKind] else { return [] }
        let months = index.order.filter { !index.exposed.contains($0) }.prefix(limit)
        index.exposed.formUnion(months)
        let covers = Array(months.compactMap { index.covers[$0] })
        monthIndexes[mediaKind] = index
        return covers
    }

    func loadMedia(inMonth monthID: String,
                   mediaKind: CameraMediaKind,
                   onBatch: (@MainActor ([CameraPhoto]) async -> Void)? = nil) async throws -> [CameraPhoto] {
        try requireCatalog()
        try await prepareMonthIndexes()
        try Task.checkCancellation()
        let result = monthIndexes[mediaKind]?.files[monthID] ?? []
        // The full month is in memory already. Publishing it 40 rows at a time
        // repeatedly sorted and regrouped every previously appended row.
        if !result.isEmpty { await onBatch?(result) }
        return result
    }

    func thumbnail(for photo: CameraPhoto) async throws -> Data? {
        try Task.checkCancellation()
        guard isSessionOpen, let record = recordsByID[photo.id] else { throw TransportError.staleItem }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                thumbnailWaiters[id] = continuation
                thumbnailTimeouts[id] = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    guard !Task.isCancelled else { return }
                    self?.finishThumbnail(id, data: nil, error: TransportError.downloadFailed("缩略图请求超时。"))
                }
                record.file.requestThumbnailData(options: nil) { @Sendable [weak self] data, error in
                    let reason = error?.localizedDescription
                    Task { @MainActor [weak self] in
                        self?.finishThumbnail(id, data: data,
                                              error: reason.map { TransportError.downloadFailed($0) })
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finishThumbnail(id, data: nil, error: CancellationError())
            }
        }
    }

    func downloadOriginal(_ photo: CameraPhoto, to destination: URL,
                          progress: @escaping @MainActor (Int64, Int64?) -> Void) async throws {
        try Task.checkCancellation()
        guard isSessionOpen, let record = recordsByID[photo.id] else { throw TransportError.staleItem }
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw CocoaError(.fileWriteFileExists)
        }
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShotPort-USB-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory,
                                                withIntermediateDirectories: true)
        let safeName = Self.safeFilename(photo.filename)
        let operationID = UUID()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let operation = PendingDownload(
                    id: operationID,
                    temporaryDirectory: temporaryDirectory,
                    destination: destination,
                    expectedBytes: photo.byteCount,
                    filename: safeName,
                    progressHandler: progress,
                    continuation: continuation
                )
                pendingDownloads[operationID] = operation
                let options: [ICDownloadOption: Any] = [
                    .downloadsDirectoryURL: temporaryDirectory,
                    .saveAsFilename: safeName,
                    .overwrite: false
                ]
                let requestedProgress = record.file.requestDownload(options: options) { @Sendable [weak self] filename, error in
                    let resultName = filename
                    let reason = error?.localizedDescription
                    Task { @MainActor [weak self] in
                        self?.finishDownload(operationID, temporaryDirectory: temporaryDirectory,
                                             filename: resultName, error: reason)
                    }
                }
                guard let requestedProgress else {
                    finishDownload(operationID, temporaryDirectory: temporaryDirectory,
                                   filename: nil, error: "系统未能启动原文件下载。")
                    return
                }
                operation.progress = requestedProgress
                operation.progressTask = Task { @MainActor [weak self, weak operation] in
                    while let self, let operation, self.pendingDownloads[operationID] === operation,
                          !Task.isCancelled {
                        let completed = max(Int64(operation.progress?.completedUnitCount ?? 0), 0)
                        let expected = operation.expectedBytes
                            ?? (operation.progress?.totalUnitCount ?? 0 > 0
                                ? Int64(operation.progress?.totalUnitCount ?? 0) : nil)
                        operation.progressHandler(completed, expected)
                        try? await Task.sleep(nanoseconds: 250_000_000)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelDownload(operationID) }
        }
    }

    // MARK: Device browser callbacks

    nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice,
                                   moreComing: Bool) {
        let box = ICDeviceSendableBox(device)
        Task { @MainActor [weak self] in
            self?.handleAddedDevice(box.value)
        }
    }

    nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice,
                                   moreGoing: Bool) {
        let box = ICDeviceSendableBox(device)
        Task { @MainActor [weak self] in
            self?.handleRemovedDevice(box.value)
        }
    }

    // MARK: Camera callbacks

    nonisolated func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        let reason = error?.localizedDescription
        let objectID = ObjectIdentifier(device)
        Task { @MainActor [weak self] in
            guard let self, let camera = self.selectedCamera,
                  ObjectIdentifier(camera) == objectID, let id = self.connectID else { return }
            self.didOpenSession(id: id, error: reason)
        }
    }

    nonisolated func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {
        let reason = error?.localizedDescription
        let objectID = ObjectIdentifier(device)
        Task { @MainActor [weak self] in
            guard let self, let camera = self.selectedCamera,
                  ObjectIdentifier(camera) == objectID else { return }
            self.isSessionOpen = false
            if let reason { self.sessionLost("USB 相机会话关闭：\(reason)") }
        }
    }

    nonisolated func didRemove(_ device: ICDevice) {
        let objectID = ObjectIdentifier(device)
        Task { @MainActor [weak self] in
            self?.removeCamera(objectID: objectID)
        }
    }

    nonisolated func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        let box = ICDeviceSendableBox(device)
        Task { @MainActor [weak self] in
            guard let self, let camera = box.value as? ICCameraDevice,
                  let selectedCamera = self.selectedCamera,
                  ObjectIdentifier(selectedCamera) == ObjectIdentifier(camera) else { return }
            guard let id = self.connectID else { return }
            self.catalogReady = true
            if self.isSessionOpen { self.completeCatalog(id: id, camera: camera) }
        }
    }

    nonisolated private func noteCatalogChange(_ camera: ICCameraDevice, added: Int = 0) {
        let deviceID = ObjectIdentifier(camera)
        Task { @MainActor [weak self] in
            guard let self, let selected = self.selectedCamera, ObjectIdentifier(selected) == deviceID else { return }
            if self.connectID != nil { self.enumeratedItems += added }
            else { self.catalogChanged = true }
        }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        noteCatalogChange(camera, added: items.count)
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {
        noteCatalogChange(camera)
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {
        noteCatalogChange(camera)
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice,
                                  didReceiveThumbnail thumbnail: CGImage?,
                                  for item: ICCameraItem,
                                  error: Error?) {}

    nonisolated func cameraDevice(_ camera: ICCameraDevice,
                                  didReceiveMetadata metadata: [AnyHashable: Any]?,
                                  for item: ICCameraItem,
                                  error: Error?) {}

    nonisolated func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}

    nonisolated func cameraDevice(_ camera: ICCameraDevice,
                                  didReceivePTPEvent eventData: Data) {}

    nonisolated func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {}

    nonisolated func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {}

    private func handleAddedDevice(_ device: ICDevice) {
        guard let camera = device as? ICCameraDevice,
              camera.transportType == ICDeviceTransport.transportTypeUSB.rawValue else { return }
        usbCameras[ObjectIdentifier(camera)] = camera
        diagnosticHandler?("检测到 USB 相机：\(camera.name ?? "未命名设备")，Sony VID=\(camera.usbVendorID == 0x054C ? "是" : "否")")
        availabilityChanged?(isAvailable)
        resolveDetectedWaiters()
    }

    private func handleRemovedDevice(_ device: ICDevice) {
        guard let camera = device as? ICCameraDevice else { return }
        removeCamera(objectID: ObjectIdentifier(camera))
    }

    private func removeCamera(objectID: ObjectIdentifier) {
        guard let camera = usbCameras.removeValue(forKey: objectID) else { return }
        availabilityChanged?(isAvailable)
        if selectedCamera === camera { sessionLost("USB 相机已断开。") }
        resolveDetectedWaiters()
    }

    // MARK: Session and request completion

    private func didOpenSession(id: UUID, error: String?) {
        guard connectID == id else { return }
        if let error {
            finishConnect(id, error: TransportError.downloadFailed(error))
            return
        }
        isSessionOpen = true
        diagnosticHandler?("USB 相机会话已打开，正在读取媒体目录。")
        if let camera = selectedCamera {
            diagnosticHandler?(
                "USB 相机目录初始状态：contents=\(camera.contents?.count ?? -1) "
                + "mediaFiles=\(camera.mediaFiles?.count ?? -1) "
                + "percent=\(camera.contentCatalogPercentCompleted)"
            )
        }
        if let camera = selectedCamera, catalogReady || camera.contentCatalogPercentCompleted >= 100 {
            completeCatalog(id: id, camera: camera)
        }
    }

    private func completeCatalog(id: UUID, camera: ICCameraDevice) {
        guard connectID == id, isSessionOpen, selectedCamera === camera else { return }
        catalogReady = true
        rebuildRecords(from: camera)
        finishConnect(id, error: nil)
    }

    private func finishConnect(_ id: UUID, error: Error?) {
        guard connectID == id, let continuation = connectContinuation else { return }
        connectID = nil
        connectContinuation = nil
        catalogPollTask?.cancel()
        catalogPollTask = nil
        if error != nil {
            if let camera = selectedCamera {
                Task { @MainActor in try? await camera.requestCloseSession(options: nil) }
            }
            selectedCamera?.delegate = nil
            selectedCamera = nil
            isSessionOpen = false
            catalogReady = false
            lastCatalogProgressBucket = -1
        }
        if let error { continuation.resume(throwing: error) }
        else { continuation.resume() }
    }

    private func cancelConnect(_ id: UUID) {
        guard connectID == id else { return }
        finishConnect(id, error: CancellationError())
    }

    private func finishDetection(_ id: UUID, found: Bool) {
        guard let continuation = detectedWaiters.removeValue(forKey: id) else { return }
        detectionTimeouts.removeValue(forKey: id)?.cancel()
        continuation.resume(returning: found)
    }

    private func resolveDetectedWaiters() {
        guard preferredCamera != nil else { return }
        for id in Array(detectedWaiters.keys) { finishDetection(id, found: true) }
    }

    private func finishThumbnail(_ id: UUID, data: Data?, error: Error?) {
        guard let continuation = thumbnailWaiters.removeValue(forKey: id) else { return }
        thumbnailTimeouts.removeValue(forKey: id)?.cancel()
        if let error { continuation.resume(throwing: error) }
        else { continuation.resume(returning: data) }
    }

    private func finishDownload(_ id: UUID, temporaryDirectory: URL,
                                filename: String?, error: String?) {
        guard let operation = pendingDownloads.removeValue(forKey: id) else {
            try? FileManager.default.removeItem(at: temporaryDirectory)
            return
        }
        operation.progressTask?.cancel()
        operation.progressTask = nil
        defer { try? FileManager.default.removeItem(at: operation.temporaryDirectory) }
        guard let continuation = operation.continuation else { return }
        operation.continuation = nil
        if let error {
            continuation.resume(throwing: TransportError.downloadFailed(error))
            return
        }
        let downloadedURL: URL
        if let filename, !filename.isEmpty {
            let proposed = URL(fileURLWithPath: filename)
            downloadedURL = filename.hasPrefix("/")
                ? proposed
                : operation.temporaryDirectory.appendingPathComponent(proposed.lastPathComponent)
        } else {
            downloadedURL = operation.temporaryDirectory.appendingPathComponent(operation.filename)
        }
        do {
            let values = try downloadedURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true, let actual = values.fileSize, actual > 0 else {
                throw TransportError.downloadFailed("相机没有生成有效原文件。")
            }
            let actualBytes = Int64(actual)
            if let expected = operation.expectedBytes, expected > 0, expected != actualBytes {
                throw TransportError.sizeMismatch(expected: expected, actual: actualBytes)
            }
            try FileManager.default.moveItem(at: downloadedURL, to: operation.destination)
            operation.progressHandler(actualBytes, operation.expectedBytes ?? actualBytes)
            continuation.resume()
        } catch {
            continuation.resume(throwing: error)
        }
    }

    private func cancelDownload(_ id: UUID) {
        guard let operation = pendingDownloads[id] else { return }
        operation.progress?.cancel()
        operation.progressTask?.cancel()
        operation.progressTask = nil
        if let continuation = operation.continuation {
            operation.continuation = nil
            continuation.resume(throwing: CancellationError())
        }
        pendingDownloads.removeValue(forKey: id)
        // ImageCaptureCore has no iOS cancelDownload API. The completion captures the
        // temporary directory and removes it again if a callback arrives after this return.
        try? FileManager.default.removeItem(at: operation.temporaryDirectory)
    }

    private func sessionLost(_ reason: String) {
        failOutstanding(with: TransportError.sessionUnavailable)
        selectedCamera?.delegate = nil
        selectedCamera = nil
        isSessionOpen = false
        catalogReady = false
        lastCatalogProgressBucket = -1
        connectID = nil
        catalogPollTask?.cancel()
        catalogPollTask = nil
        connectContinuation = nil
        recordsByID.removeAll(keepingCapacity: false)
        recordIDByObject.removeAll(keepingCapacity: false)
        monthIndexes.removeAll(keepingCapacity: false)
        diagnosticHandler?(reason)
        sessionLostHandler?(reason)
    }

    private func failOutstanding(with error: Error) {
        if let id = connectID { finishConnect(id, error: error) }
        for id in Array(thumbnailWaiters.keys) { finishThumbnail(id, data: nil, error: error) }
        for (id, operation) in Array(pendingDownloads) {
            operation.progress?.cancel()
            operation.progressTask?.cancel()
            operation.progressTask = nil
            if let continuation = operation.continuation {
                operation.continuation = nil
                continuation.resume(throwing: error)
            }
            try? FileManager.default.removeItem(at: operation.temporaryDirectory)
            pendingDownloads.removeValue(forKey: id)
        }
    }

    // MARK: Camera catalog

    private func rebuildRecords(from camera: ICCameraDevice) {
        let previous = recordIDByObject
        let items = camera.mediaFiles ?? []
        snapshotCount = items.count
        catalogChanged = false
        catalogRevision = UUID()
        monthIndexes.removeAll()
        recordsByID.removeAll(keepingCapacity: true)
        recordIDByObject.removeAll(keepingCapacity: true)
        for item in items {
            guard let file = item as? ICCameraFile else { continue }
            let filename = file.originalFilename ?? file.name ?? "IMG_\(nextRecordNumber)"
            let ext = URL(fileURLWithPath: filename).pathExtension.lowercased()
            let mediaKind: CameraMediaKind
            if Self.videoExtensions.contains(ext) {
                mediaKind = .video
            } else if Self.photoExtensions.contains(ext) {
                mediaKind = .photo
            } else {
                continue
            }
            let objectID = ObjectIdentifier(file)
            if recordIDByObject[objectID] != nil { continue }
            let id: String
            if let previousID = previous[objectID] {
                id = previousID
            } else {
                nextRecordNumber += 1
                id = "usb:\(currentSessionID.uuidString.lowercased()):\(nextRecordNumber)"
            }
            let byteCount = file.fileSize > 0 ? Int64(clamping: file.fileSize) : nil
            let capturedAt = file.creationDate
            let photo = CameraPhoto(id: id, filename: filename, byteCount: byteCount,
                                    capturedAt: capturedAt, mediaKind: mediaKind)
            recordsByID[id] = FileRecord(id: id, file: file, photo: photo)
            recordIDByObject[objectID] = id
        }
        diagnosticHandler?("USB 相机目录已读取：\(recordsByID.count) 个可导入媒体文件。")
    }

    private func prepareMonthIndexes() async throws {
        guard monthIndexes.isEmpty else { return }
        let revision = catalogRevision
        let items = recordsByID.values.map(\.photo)
        let indexes = await Task.detached(priority: .userInitiated) {
            USBMonthIndex.build(items)
        }.value
        try Task.checkCancellation()
        try requireCatalog()
        guard catalogRevision == revision else { throw TransportError.staleItem }
        if monthIndexes.isEmpty { monthIndexes = indexes }
    }

    private func allRecordsSorted() -> [FileRecord] {
        recordsByID.values.sorted {
            let left = $0.photo.capturedAt ?? .distantPast
            let right = $1.photo.capturedAt ?? .distantPast
            if left != right { return left > right }
            return $0.photo.filename.localizedStandardCompare($1.photo.filename) == .orderedAscending
        }
    }

    private func requireCatalog() throws {
        guard isSessionOpen, catalogReady else { throw TransportError.sessionUnavailable }
    }

    private static let photoExtensions: Set<String> = ["jpg", "jpeg", "hif", "heif", "heic", "arw"]
    private static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "mts", "m2ts", "avi"]
    private static func safeFilename(_ filename: String) -> String {
        let leaf = URL(fileURLWithPath: filename).lastPathComponent
        let sanitized = leaf.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        return sanitized.isEmpty ? "IMG_\(UUID().uuidString)" : sanitized
    }
}
