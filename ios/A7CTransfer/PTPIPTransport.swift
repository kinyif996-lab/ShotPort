import Foundation
@preconcurrency import Network

// The wire operations are public-source implementations, not an A7C II hardware certification.
// See research/protocol/PROTOCOL-NOTES.md for immutable source revisions and scope.
@MainActor
final class PTPIPTransport: CameraMonthBrowsingTransport {
    enum ContentsTransferMode: UInt32, Sendable {
        case cameraPush = 1
        case phonePull = 2

        var title: String {
            switch self {
            case .cameraPush: return "相机持续拍摄"
            case .phonePull: return "手机选片"
            }
        }
    }

    private(set) var wirelessBatch = WirelessBatch()
    private var batchReport: NWConnection.PendingDataTransferReport?
    private var latestContentResponse: ContinuousClock.Instant?

    func beginWirelessBatch() {
        wirelessBatch = WirelessBatch()
        batchReport = command?.connection.startDataTransferReport()
    }

    /// Asking for TCP statistics must not pause the next range or a Photos transaction.
    func finishWirelessBatch(_ complete: @escaping @MainActor (String) -> Void) {
        guard let report = batchReport else { return }
        batchReport = nil
        report.collect(queue: .main) { result in
            MainActor.assumeIsolated { complete(WirelessTiming.linkSummary(result)) }
        }
    }

    var diagnosticHandler: (@MainActor (String) -> Void)?
    var sessionLostHandler: (@MainActor (String) -> Void)?
    private(set) var deviceModel = ""
    private var command: PTPIPSocket?
    private var event: PTPIPSocket?
    private var eventTask: Task<Void, Never>?
    private var keepAliveTask: Task<Void, Never>?
    private let mutex = PTPCommandMutex()
    private var transactionID: UInt32 = 0
    private var session = UUID()
    private struct ObjectReference: Hashable {
        let storage: UInt32 // Scope from GetObjectHandles, independent of ObjectInfo.StorageID.
        let handle: UInt32
    }
    private struct ListedPhoto {
        let reference: ObjectReference
        let info: PTPObjectInfo
    }
    private struct DateFolder {
        let name: String
        let date: Date
        let reference: ObjectReference
        let monthID: String
    }
    private var photos: [String: ListedPhoto] = [:]
    private var metadata: [ObjectReference: PTPObjectInfo] = [:]
    private var pendingObjects: [ObjectReference] = []
    private var nextObject = 0
    private let pageObjectLimit = 30
    private var supportsObjectPropertyList = false
    private var thumbnailSamplesLogged = 0
    private var dateFolders: [DateFolder] = []
    private var exposedMonthIDs: Set<String> = []
    private var monthPhotoIDs: [String: Set<String>] = [:]
    private(set) var activeThumbnailID: String?
    private(set) var contentsTransferMode: ContentsTransferMode?
    private var connectedFunctionMode: UInt32 = 1
    private var supportedOperations: Set<UInt16> = []
    private(set) var storageInfo: CameraStorageInfo?
    private var contentFiles: [String: PTPContentFile] = [:]
    private var contentMonthFiles: [CameraMediaKind: [String: [PTPContentFile]]] = [:]
    private var contentMonthOrder: [CameraMediaKind: [String]] = [:]
    private var exposedContentMonths: [CameraMediaKind: Set<String>] = [:]
    private var contentMonthCovers: [CameraMediaKind: [String: CameraPhoto]] = [:]
    private var contentIndexLoaded = false
    private static let contentChunkCandidates: [UInt64] = [
        8 * 1024 * 1024,
        6 * 1024 * 1024,
        4 * 1024 * 1024,
        3 * 1024 * 1024
    ]
    private var contentChunkCandidateIndex = 0

    func hasMoreMonthCovers(for mediaKind: CameraMediaKind) -> Bool {
        if connectedFunctionMode == 2 {
            let order = contentMonthOrder[mediaKind] ?? []
            let exposed = exposedContentMonths[mediaKind] ?? []
            return exposed.count < order.count
        }
        guard mediaKind == .photo else { return false }
        return Set(dateFolders.map(\.monthID)).count > exposedMonthIDs.count
    }
    var usesNonBlockingContentAPI: Bool { connectedFunctionMode == 2 }

    func connect(to endpoint: CameraEndpoint) async throws {
        try await mutex.lock()
        defer { mutex.unlock() }
        try Task.checkCancellation()
        reset()
        let retryDelays = [2, 3]
        var lastContentModeError: Error?
        for attempt in 0...(retryDelays.count) {
            do {
                try await openConnection(to: endpoint, functionMode: 2)
                log("相机会话已打开：遥控+传输模式（图库不占用拍摄界面）")
                return
            } catch {
                lastContentModeError = error
                reset()
                if Task.isCancelled { throw CancellationError() }
                guard Self.shouldRetryContentMode(error),
                      attempt < retryDelays.count else { break }
                let delay = retryDelays[attempt]
                log(
                    "遥控+传输模式尚未就绪（第 \(attempt + 1)/\(retryDelays.count + 1) 次）："
                        + "\(error.localizedDescription)；\(delay) 秒后重试"
                )
                try await Task.sleep(for: .seconds(delay))
            }
        }
        if let lastContentModeError, Self.shouldRetryContentMode(lastContentModeError) {
            log("遥控+传输模式多次仍未就绪；保持相机拍摄界面，不切换旧整卡模式："
                + lastContentModeError.localizedDescription)
            throw lastContentModeError
        }
        log("当前相机未提供遥控+传输内容接口，回退旧整卡模式："
            + (lastContentModeError?.localizedDescription ?? "未知原因"))
        reset()
        try await openConnection(to: endpoint, functionMode: 1)
    }

    private static func shouldRetryContentMode(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        guard let ptpError = error as? PTPIPError else {
            // NWConnection errors commonly occur while the camera's Wi-Fi/PTP service is
            // still starting. They are transient and should not force the blocking mode.
            return true
        }
        switch ptpError {
        case .timeout, .disconnected:
            return true
        case .response(_, let code):
            return code == 0x2019
        default:
            return false
        }
    }

    private func openConnection(to endpoint: CameraEndpoint, functionMode: UInt32) async throws {
        guard !endpoint.host.isEmpty, endpoint.port != 0 else { throw CameraError.invalidEndpoint }
        let port = endpoint.port ?? 15740
        let cmd = PTPIPSocket(host: endpoint.host, port: port)
        let evt = PTPIPSocket(host: endpoint.host, port: port)
        command = cmd
        event = evt
        do {
            log("连接 PTP/IP \(endpoint.host):\(port)；A7C II 实机适配待验证")
            try await cmd.start()
            try await evt.start()
            let guid = clientGUID()
            try await cmd.send(PTPWire.initCommand(guid: guid, name: "A7CTransfer"))
            let ack = try await cmd.packet(limit: 4096)
            guard ack.type == 2 else { throw PTPIPError.malformed("命令握手被拒绝（type=\(ack.type)）") }
            var ackReader = PTPReader(data: ack.payload)
            let connectionNumber = try ackReader.u32()
            guard ackReader.remaining >= 22 else { throw PTPIPError.malformed("命令握手响应过短") }
            try await evt.send(PTPWire.packet(3, PTPWire.littleEndian(UInt64(connectionNumber), bytes: 4)))
            let eventAck = try await evt.packet(limit: 4096)
            guard eventAck.type == 4, eventAck.payload.isEmpty else { throw PTPIPError.malformed("事件握手响应") }
            startEventLoop(evt)
            let device = try PTPWire.deviceInfo(try await transact(0x1001, transaction: 0).data)
            deviceModel = device.model
            supportedOperations = device.operations
            log("相机报告型号：\(device.model)")
            supportsObjectPropertyList = device.operations.contains(0x9805)
            log("GetObjectPropList 0x9805：\(supportsObjectPropertyList ? "相机声明支持" : "未声明，使用兼容分页路径")")
            guard functionMode != 2 || device.operations.contains(0x923C) else {
                throw PTPIPError.response(0x923C, 0x2005)
            }
            _ = try await transact(0x9210, [1, functionMode], transaction: 0)
            _ = try await transact(0x9201, [1, 0, 0])
            _ = try await transact(0x9201, [2, 0, 0])
            // Sony Camera Control PTP 3 requests version 300; unsupported bodies report their maximum.
            var extended = Data()
            for _ in 0..<3 {
                extended = try await transact(0x9202, [300]).data
                if !extended.isEmpty { break }
                try await Task.sleep(for: .milliseconds(200))
            }
            guard extended.count >= 2 else { throw PTPIPError.malformed("Sony 扩展能力未就绪") }
            var extendedReader = PTPReader(data: extended)
            log("Sony 扩展协议版本：\(try extendedReader.u16())")
            _ = try await transact(0x9201, [3, 0, 0])
            connectedFunctionMode = functionMode
            if functionMode == 1 {
                _ = try await setContentsTransferModeLocked(.phonePull, logStorageIDs: false)
                log("已请求由手机浏览存储卡（旧模式兼容路径）")
            } else {
                contentsTransferMode = nil
                log("使用非占用式内容接口 0x923C/D/E 浏览与下载")
            }
            await updateStorageInfoLocked()
            startKeepAlive()
        } catch {
            reset()
            throw error
        }
    }

    func refreshStorageInfo() async {
        do { try await mutex.lock() } catch { return }
        defer { mutex.unlock() }
        guard command != nil, event != nil else { storageInfo = nil; return }
        await updateStorageInfoLocked()
    }

    private func updateStorageInfoLocked() async {
        guard supportedOperations.contains(0x1005) else {
            storageInfo = nil
            log("存储容量：相机能力表未声明 GetStorageInfo 0x1005")
            await readSonyRemainingShotsLocked()
            return
        }
        do {
            let ids = try PTPWire.uint32Array(try await transact(0x1004).data)
            let cards = ids.filter { ($0 & 0x00FF0000) != 0x00F10000 }
            log("容量查询存储 ID：" + ids.map { String(format: "0x%08X", $0) }.joined(separator: ", "))
            guard !cards.isEmpty else {
                storageInfo = nil
                log("存储容量：当前模式没有实体卡存储 ID")
                return
            }
            var total: UInt64 = 0
            var free: UInt64 = 0
            var images: UInt64 = 0
            var labels: [String] = []
            var accepted = 0
            for storage in cards {
                do {
                    let info = try PTPWire.storageInfo(
                        try await transact(0x1005, [storage]).data
                    )
                    guard info.maxCapacity > 0 else {
                        log(String(format: "存储容量：0x%08X 返回总容量 0，忽略", storage))
                        continue
                    }
                    accepted += 1
                    total = total.addingReportingOverflow(info.maxCapacity).partialValue
                    free = free.addingReportingOverflow(info.freeSpaceInBytes).partialValue
                    images = images.addingReportingOverflow(UInt64(info.freeSpaceInImages)).partialValue
                    let label = info.volumeLabel.isEmpty ? info.storageDescription : info.volumeLabel
                    if !label.isEmpty { labels.append(label) }
                    log(String(
                        format: "存储容量：0x%08X 总 %.2f GB，可用 %.2f GB，剩余张数 %u，%@",
                        storage,
                        Double(info.maxCapacity) / 1_000_000_000,
                        Double(info.freeSpaceInBytes) / 1_000_000_000,
                        info.freeSpaceInImages,
                        label
                    ))
                } catch {
                    log(String(
                        format: "存储容量：0x%08X GetStorageInfo 失败：%@",
                        storage,
                        error.localizedDescription
                    ))
                }
            }
            let aggregate = CameraStorageInfo(
                totalBytes: total,
                freeBytes: free,
                freeImageCount: images,
                volumeLabels: labels
            )
            storageInfo = accepted > 0 && aggregate.hasUsableCapacity ? aggregate : nil
        } catch {
            storageInfo = nil
            log("存储容量查询失败：\(error.localizedDescription)")
            await readSonyRemainingShotsLocked()
        }
    }

    private func readSonyRemainingShotsLocked() async {
        guard supportedOperations.contains(0x9209) else {
            log("可拍张数：相机能力表未声明 Sony 属性读取 0x9209")
            return
        }
        do {
            let dataset = try await transact(0x9209, [0]).data
            let slot1Status = PTPWire.sonyScalarProperty(dataset, code: 0xD248)
            let slot1Shots = PTPWire.sonyScalarProperty(dataset, code: 0xD249)
            let slot2Status = PTPWire.sonyScalarProperty(dataset, code: 0xD256)
            let slot2Shots = PTPWire.sonyScalarProperty(dataset, code: 0xD257)
            log("Sony 媒体属性：slot1 status=\(slot1Status.map(String.init) ?? "missing") "
                + "shots=\(slot1Shots.map(String.init) ?? "missing") "
                + "slot2 status=\(slot2Status.map(String.init) ?? "missing") "
                + "shots=\(slot2Shots.map(String.init) ?? "missing")")
            let validShots = [slot1Shots, slot2Shots].compactMap { value -> UInt64? in
                guard let value, value >= 0 else { return nil }
                return UInt64(value)
            }
            let totalShots = validShots.reduce(UInt64(0)) {
                $0.addingReportingOverflow($1).partialValue
            }
            guard totalShots > 0 else {
                storageInfo = nil
                return
            }
            storageInfo = CameraStorageInfo(
                totalBytes: nil,
                freeBytes: nil,
                freeImageCount: totalShots,
                volumeLabels: []
            )
            log("存储容量回退：相机当前可拍 \(totalShots) 张")
        } catch {
            storageInfo = nil
            log("可拍张数读取失败：\(error.localizedDescription)")
        }
    }

    func listPhotos() async throws -> [CameraPhoto] {
        try await listMediaPage(for: .photo, refresh: false).photos
    }

    func listPhotoPage() async throws -> CameraPhotoPage {
        try await listMediaPage(for: .photo, refresh: false)
    }

    func listMediaPage(for mediaKind: CameraMediaKind,
                       refresh: Bool) async throws -> CameraPhotoPage {
        try await mutex.lock()
        defer { mutex.unlock() }
        try Task.checkCancellation()
        if connectedFunctionMode == 2 {
            if refresh || !contentIndexLoaded {
                return try await loadContentMediaPage(initialMediaKind: mediaKind)
            }
            return contentPage(for: mediaKind)
        }
        guard mediaKind == .photo else {
            return CameraPhotoPage(photos: [], hasMore: false)
        }
        if contentsTransferMode != .phonePull {
            _ = try await setContentsTransferModeLocked(.phonePull)
        }
        let storages = try PTPWire.uint32Array(try await transact(0x1004).data)
        log("存储 ID：" + storages.map { String(format: "0x%08X", $0) }.joined(separator: ", "))
        let cards = storages.filter { ($0 & 0x00FF0000) != 0x00F10000 }
        guard !cards.isEmpty else { throw PTPIPError.noCard }
        dateFolders = []
        exposedMonthIDs = []
        monthPhotoIDs = [:]
        if supportsObjectPropertyList,
           let monthPage = try? await loadMonthCoverPage(cards: cards),
           !monthPage.photos.isEmpty {
            return monthPage
        }
        return try await loadFullCardPage(cards: cards)
    }

    /// Non-blocking Sony path. It lists files through the content API instead of asking
    /// the camera to expose the card as PTP storage.
    private func loadContentMediaPage(initialMediaKind: CameraMediaKind) async throws -> CameraPhotoPage {
        var files: [PTPContentFile] = []
        var lastError: Error?
        for slot: UInt32 in [1, 2] {
            do {
                let result = try await transact(
                    0x923C,
                    [0, 0, 10_000, slot, 0],
                    limit: PTPWire.maxMetadataBytes
                )
                let payload = result.data
                let parsed = try await Task.detached(priority: .userInitiated) {
                    try PTPWire.sonyContentList(payload)
                }.value
                files.append(contentsOf: parsed)
                log("内容列表 slot \(slot)：\(parsed.count) 个文件")
            } catch PTPIPError.response(_, let code) where [0x2005, 0x2013, 0xA106].contains(code) {
                log(String(format: "内容列表 slot %u 不可用：0x%04X", slot, code))
            } catch {
                lastError = error
            }
        }
        if files.isEmpty, let lastError { throw lastError }

        let sessionID = session.uuidString
        let snapshot = files
        let built = await Task.detached(priority: .userInitiated) {
            var seen = Set<String>()
            let unique = snapshot.filter {
                seen.insert("\($0.slotNumber):\($0.contentID):\($0.fileID):\($0.filePath)").inserted
            }
            var index: [String: PTPContentFile] = [:]
            let media = unique.filter(\.isMedia).compactMap { file -> (PTPContentFile, CameraPhoto)? in
                guard let mediaKind = file.mediaKind else { return nil }
                let id = "\(sessionID):content:\(file.slotNumber):\(file.contentID):\(file.fileID):\(file.fileSize):\(file.filePath)"
                index[id] = file
                return (file, CameraPhoto(
                    id: id,
                    filename: file.filename,
                    byteCount: file.fileSize > 0 ? Int64(clamping: file.fileSize) : nil,
                    capturedAt: file.capturedAt,
                    mediaKind: mediaKind
                ))
            }.sorted { lhs, rhs in
                switch (lhs.1.capturedAt, rhs.1.capturedAt) {
                case let (left?, right?) where left != right:
                    return left > right
                case (.some, .none):
                    return true
                case (.none, .some):
                    return false
                default:
                    return lhs.1.filename.localizedStandardCompare(rhs.1.filename) == .orderedDescending
                }
            }
            let calendar = Calendar(identifier: .gregorian)
            func monthID(_ date: Date?) -> String {
                guard let date else { return "unknown" }
                let parts = calendar.dateComponents([.year, .month], from: date)
                return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
            }
            var monthFiles: [CameraMediaKind: [String: [PTPContentFile]]] = [:]
            var monthCovers: [CameraMediaKind: [String: CameraPhoto]] = [:]
            var coverFiles: [CameraMediaKind: [String: PTPContentFile]] = [:]
            var monthDates: [CameraMediaKind: [String: Date]] = [:]
            for (file, photo) in media {
                guard let mediaKind = file.mediaKind else { continue }
                let month = monthID(photo.capturedAt)
                monthFiles[mediaKind, default: [:]][month, default: []].append(file)
                if let date = photo.capturedAt,
                   date > (monthDates[mediaKind, default: [:]][month] ?? .distantPast) {
                    monthDates[mediaKind, default: [:]][month] = date
                }
                if let currentFile = coverFiles[mediaKind, default: [:]][month] {
                    if Self.contentCoverRank(file) < Self.contentCoverRank(currentFile) {
                        coverFiles[mediaKind, default: [:]][month] = file
                        monthCovers[mediaKind, default: [:]][month] = photo
                    }
                } else {
                    coverFiles[mediaKind, default: [:]][month] = file
                    monthCovers[mediaKind, default: [:]][month] = photo
                }
            }
            var order: [CameraMediaKind: [String]] = [:]
            for mediaKind in CameraMediaKind.allCases {
                let dates = monthDates[mediaKind] ?? [:]
                order[mediaKind] = (monthFiles[mediaKind] ?? [:]).keys.sorted {
                    if $0 == "unknown" { return false }
                    if $1 == "unknown" { return true }
                    return (dates[$0] ?? .distantPast) > (dates[$1] ?? .distantPast)
                }
            }
            return (monthFiles, order, monthCovers, index)
        }.value
        photos.removeAll()
        metadata.removeAll()
        contentFiles = built.3
        contentMonthFiles = built.0
        contentMonthOrder = built.1
        contentMonthCovers = built.2
        exposedContentMonths = Dictionary(uniqueKeysWithValues: CameraMediaKind.allCases.map {
            ($0, Set((contentMonthOrder[$0] ?? []).prefix(8)))
        })
        contentIndexLoaded = true
        let photoCount = contentFiles.values.filter { $0.mediaKind == .photo }.count
        let videoCount = contentFiles.values.filter { $0.mediaKind == .video }.count
        log("非占用式图库：\(photoCount) 个照片、\(videoCount) 个视频文件；" +
            "照片 \((contentMonthOrder[.photo] ?? []).count) 个月，视频 \((contentMonthOrder[.video] ?? []).count) 个月")
        let page = contentPage(for: initialMediaKind)
        log("\(initialMediaKind.pageTitle)首批 \(page.photos.count) 个月份封面")
        return page
    }

    private func contentPage(for mediaKind: CameraMediaKind) -> CameraPhotoPage {
        let order = contentMonthOrder[mediaKind] ?? []
        let exposed = exposedContentMonths[mediaKind] ?? []
        let coversByMonth = contentMonthCovers[mediaKind] ?? [:]
        let covers = order.filter(exposed.contains).compactMap { coversByMonth[$0] }
        return CameraPhotoPage(photos: covers, hasMore: exposed.count < order.count)
    }

    func loadEarlierMonthCovers(limit: Int,
                                mediaKind: CameraMediaKind) async throws -> [CameraPhoto] {
        try await mutex.lock()
        defer { mutex.unlock() }
        try Task.checkCancellation()
        if connectedFunctionMode == 2 {
            let order = contentMonthOrder[mediaKind] ?? []
            let exposed = exposedContentMonths[mediaKind] ?? []
            let remaining = order.filter {
                !exposed.contains($0)
            }.prefix(limit)
            let coversByMonth = contentMonthCovers[mediaKind] ?? [:]
            var covers: [CameraPhoto] = []
            var updated = exposed
            for monthID in remaining {
                updated.insert(monthID)
                if let cover = coversByMonth[monthID] { covers.append(cover) }
            }
            exposedContentMonths[mediaKind] = updated
            log("追加\(mediaKind.pageTitle)月份 \(covers.count) 个，剩余 \(order.count - updated.count) 个")
            return covers
        }
        guard mediaKind == .photo else { return [] }
        let remainingMonths = Dictionary(grouping: dateFolders, by: \.monthID)
            .keys
            .filter { !exposedMonthIDs.contains($0) }
            .sorted(by: >)
            .prefix(limit)
        var result: [CameraPhoto] = []
        for monthID in remainingMonths {
            if let cover = try await loadMonthCover(monthID: monthID, monthFolders: dateFolders) {
                result.append(cover)
            }
        }
        return result
    }

    func loadMedia(inMonth monthID: String,
                   mediaKind: CameraMediaKind,
                   onBatch: (@MainActor ([CameraPhoto]) async -> Void)? = nil) async throws -> [CameraPhoto] {
        try await mutex.lock()
        var holdsMutex = true
        defer { if holdsMutex { mutex.unlock() } }
        try Task.checkCancellation()
        if connectedFunctionMode == 2 {
            let files = contentMonthFiles[mediaKind]?[monthID] ?? []
            let sessionID = session.uuidString
            let result = files.map { file in
                CameraPhoto(
                    id: "\(sessionID):content:\(file.slotNumber):\(file.contentID):\(file.fileID):\(file.fileSize):\(file.filePath)",
                    filename: file.filename,
                    byteCount: file.fileSize > 0 ? Int64(clamping: file.fileSize) : nil,
                    capturedAt: file.capturedAt,
                    mediaKind: mediaKind
                )
            }
            mutex.unlock()
            holdsMutex = false
            // All metadata is already cached. Repeated 40-item callbacks forced the
            // browser to re-sort and recount the entire month after each callback.
            if !result.isEmpty { await onBatch?(result) }
            log("内容月份 \(monthID)：\(mediaKind.countText(result.count))")
            return result
        }
        guard mediaKind == .photo else { return [] }
        let monthSession = session
        if let cachedIDs = monthPhotoIDs[monthID], !cachedIDs.isEmpty {
            let cached = cachedIDs.compactMap { id -> CameraPhoto? in
                guard let entry = photos[id] else { return nil }
                return CameraPhoto(
                    id: id,
                    filename: entry.info.filename.isEmpty ? "IMG_\(entry.reference.handle)" : entry.info.filename,
                    byteCount: entry.info.size > 0 ? entry.info.size : nil,
                    capturedAt: entry.info.capturedAt
                )
            }
            if cached.count == cachedIDs.count {
                log("月份 \(monthID)：复用已加载的 \(cached.count) 张")
                return cached
            }
        }
        let folders = dateFolders.filter { $0.monthID == monthID }
        guard !folders.isEmpty else { throw PTPIPError.malformed("未找到所选月份的日期目录") }
        var result: [CameraPhoto] = []
        var batch: [CameraPhoto] = []
        var objectsInBatch = 0
        for folder in folders {
            try Task.checkCancellation()
            let handles = try PTPWire.uint32Array(
                try await transactForMonth(0x1007, [folder.reference.storage, 0, folder.reference.handle],
                                           session: monthSession).data
            )
            for handle in Set(handles).sorted(by: >) {
                try Task.checkCancellation()
                if let photo = try await loadPhoto(
                    reference: ObjectReference(storage: folder.reference.storage, handle: handle),
                    fallbackDate: folder.date, monthSession: monthSession
                ) {
                    result.append(photo)
                    batch.append(photo)
                }
                objectsInBatch += 1
                if objectsInBatch == pageObjectLimit {
                    // Publish outside the command lock: the UI may immediately request previews.
                    // A non-photo batch still yields the channel to previews and original downloads.
                    mutex.unlock()
                    holdsMutex = false
                    if !batch.isEmpty { await onBatch?(batch) }
                    batch.removeAll(keepingCapacity: true)
                    objectsInBatch = 0
                    await Task.yield()
                    try await mutex.lock()
                    holdsMutex = true
                    try Task.checkCancellation()
                    guard session == monthSession else { throw PTPIPError.disconnected }
                }
            }
            await Task.yield()
        }
        try Task.checkCancellation()
        guard session == monthSession else { throw PTPIPError.disconnected }
        monthPhotoIDs[monthID] = Set(result.map(\.id))
        exposedMonthIDs.insert(monthID)
        log("月份 \(monthID)：读取 \(folders.count) 个日期目录，共 \(result.count) 张")
        mutex.unlock()
        holdsMutex = false
        if !batch.isEmpty { await onBatch?(batch) }
        try Task.checkCancellation()
        guard session == monthSession else { throw PTPIPError.disconnected }
        return result
    }

    /// A disappearing month view may cancel its task while the camera is sending a response.
    /// Drain that one transaction before observing cancellation, so the shared stream stays aligned.
    /// This unstructured task does not inherit the view's cancellation; queued mutex waits still do.
    private func transactForMonth(_ operation: UInt16, _ parameters: [UInt32],
                                  session expectedSession: UUID) async throws -> PTPTransactionResult {
        try Task.checkCancellation()
        guard session == expectedSession else { throw PTPIPError.disconnected }
        let transaction = Task { @MainActor in
            guard self.session == expectedSession else { throw PTPIPError.disconnected }
            return try await self.transact(operation, parameters)
        }
        let result = try await transaction.value
        guard session == expectedSession else { throw PTPIPError.disconnected }
        try Task.checkCancellation()
        return result
    }

    private func loadMonthCoverPage(cards: [UInt32]) async throws -> CameraPhotoPage {
        guard let storage = cards.sorted().first else { throw PTPIPError.noCard }
        let started = Date()
        // Exact root-container query used by Creators' App's MtpRoot:
        // object 0, association format 0x3001, filename 0xDC07, depth 1.
        let result = try await transact(0x9805, [0, 0x3001, 0xDC07, 0, 1])
        let rows = try PTPWire.objectPropertyList(result.data)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let calendar = Calendar.current
        dateFolders = rows.compactMap { row in
            guard let name = row.filename, let date = formatter.date(from: name) else { return nil }
            let parts = calendar.dateComponents([.year, .month], from: date)
            return DateFolder(
                name: name,
                date: date,
                reference: ObjectReference(storage: storage, handle: row.handle),
                monthID: String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
            )
        }.sorted { $0.date > $1.date }
        guard !dateFolders.isEmpty else {
            return CameraPhotoPage(photos: [], hasMore: false)
        }
        let monthIDs = Array(Set(dateFolders.map(\.monthID))).sorted(by: >).prefix(8)
        var covers: [CameraPhoto] = []
        for monthID in monthIDs {
            if let cover = try await loadMonthCover(monthID: monthID, monthFolders: dateFolders) {
                covers.append(cover)
            }
        }
        log(String(format: "Creators 日期目录索引：%d 个日期、%d 个月，首页封面 %d 张，%.2f 秒",
                   dateFolders.count, Set(dateFolders.map(\.monthID)).count, covers.count,
                   Date().timeIntervalSince(started)))
        return CameraPhotoPage(photos: covers, hasMore: Set(dateFolders.map(\.monthID)).count > covers.count)
    }

    private func loadMonthCover(monthID: String,
                                monthFolders: [DateFolder]) async throws -> CameraPhoto? {
        guard let folder = monthFolders.first(where: { $0.monthID == monthID }) else { return nil }
        let handles = try PTPWire.uint32Array(
            try await transact(0x1007, [folder.reference.storage, 0, folder.reference.handle]).data
        )
        for handle in Set(handles).sorted(by: >) {
            if let photo = try await loadPhoto(
                reference: ObjectReference(storage: folder.reference.storage, handle: handle),
                fallbackDate: folder.date
            ) {
                exposedMonthIDs.insert(monthID)
                return photo
            }
        }
        return nil
    }

    private func loadPhoto(reference: ObjectReference, fallbackDate: Date,
                           monthSession: UUID? = nil) async throws -> CameraPhoto? {
        let info: PTPObjectInfo
        if let cached = metadata[reference] {
            info = cached
        } else {
            let result: PTPTransactionResult
            if let monthSession {
                result = try await transactForMonth(0x1008, [reference.handle], session: monthSession)
            } else {
                result = try await transact(0x1008, [reference.handle])
            }
            info = try PTPWire.objectInfo(result.data)
            metadata[reference] = info
        }
        guard info.isPhoto else { return nil }
        let id = "\(session.uuidString):\(reference.storage):\(reference.handle):\(info.size):\(info.filename):\(info.captureIdentifier)"
        photos[id] = ListedPhoto(reference: reference, info: info)
        return CameraPhoto(
            id: id,
            filename: info.filename.isEmpty ? "IMG_\(reference.handle)" : info.filename,
            byteCount: info.size > 0 ? info.size : nil,
            capturedAt: info.capturedAt ?? fallbackDate
        )
    }

    private func loadFullCardPage(cards: [UInt32]) async throws -> CameraPhotoPage {
        var objects: [ObjectReference] = []
        for storage in cards.sorted() {
            let started = Date()
            let handles = try PTPWire.uint32Array(
                try await transact(0x1007, [storage, 0, 0]).data
            )
            let elapsed = Date().timeIntervalSince(started)
            log(String(format: "存储 0x%08X：%d 个对象（标准全卡枚举，%.2f 秒）；分批读取，每批最多 %d 个",
                       storage, handles.count, elapsed, pageObjectLimit))
            // Handle magnitude is a useful deterministic browse order, not a documented date order.
            objects += Set(handles).sorted(by: >).map { ObjectReference(storage: storage, handle: $0) }
        }
        let valid = Set(objects)
        metadata = metadata.filter { valid.contains($0.key) }
        pendingObjects = objects
        nextObject = 0
        // Keep already-displayed references valid during a refresh. A download always verifies live info.
        return try await readNextPage()
    }

    func loadMorePhotos() async throws -> CameraPhotoPage {
        try await mutex.lock()
        defer { mutex.unlock() }
        try Task.checkCancellation()
        return try await readNextPage()
    }

    /// Experimental probe for camera-side concurrent shooting. The caller remains responsible for
    /// confirming that the physical camera has returned to its shooting UI.
    func switchCameraTransferMode(_ mode: ContentsTransferMode) async throws -> [UInt32] {
        try await mutex.lock()
        defer { mutex.unlock() }
        guard command != nil, event != nil else { throw PTPIPError.disconnected }
        return try await setContentsTransferModeLocked(mode)
    }

    private func readNextPage() async throws -> CameraPhotoPage {
        var result: [CameraPhoto] = []
        let pageSession = session
        var cursor = nextObject
        let end = min(cursor + pageObjectLimit, pendingObjects.count)
        // Bound work by objects, including folders: a card full of non-photo objects must not stall first paint.
        while cursor < end {
            try Task.checkCancellation()
            guard session == pageSession else { throw PTPIPError.disconnected }
            let reference = pendingObjects[cursor]
            let info: PTPObjectInfo
            if let cached = metadata[reference] { info = cached } else {
                do {
                    info = try PTPWire.objectInfo(try await transact(0x1008, [reference.handle]).data)
                    guard session == pageSession else { throw PTPIPError.disconnected }
                    metadata[reference] = info
                } catch PTPIPError.response(_, let code) where code == 0x2009 {
                    log("对象已不可用，跳过 handle=\(reference.handle)")
                    cursor += 1
                    continue
                }
            }
            cursor += 1
            guard info.isPhoto else { continue }
            let id = "\(session.uuidString):\(reference.storage):\(reference.handle):\(info.size):\(info.filename):\(info.captureIdentifier)"
            photos[id] = ListedPhoto(reference: reference, info: info)
            result.append(CameraPhoto(id: id, filename: info.filename.isEmpty ? "IMG_\(reference.handle)" : info.filename,
                                      byteCount: info.size > 0 ? info.size : nil, capturedAt: info.capturedAt))
        }
        nextObject = cursor
        log("本批返回 \(result.count) 张照片，已检查 \(nextObject)/\(pendingObjects.count) 个对象")
        return CameraPhotoPage(photos: result, hasMore: nextObject < pendingObjects.count)
    }

    func thumbnail(for photo: CameraPhoto) async throws -> Data? {
        try await mutex.lock(priority: .thumbnail)
        activeThumbnailID = photo.id
        defer {
            activeThumbnailID = nil
            mutex.unlock()
        }
        try Task.checkCancellation()
        if let file = contentFiles[photo.id] {
            do {
                let result = try await transact(
                    0x923E,
                    [file.uniqueIDLow, file.uniqueIDHigh, 0x01],
                    limit: PTPWire.maxThumbnailBytes
                )
                let normalized = Self.normalizedImageData(result.data)
                return normalized.isEmpty ? nil : normalized
            } catch PTPIPError.response(_, let code) where [0x2005, 0x2010].contains(code) {
                return nil
            }
        }
        guard let listed = photos[photo.id] else { throw PTPIPError.stalePhoto }
        let handle = listed.reference.handle
        let ext = (listed.info.filename as NSString).pathExtension.lowercased()
        guard ["jpg", "jpeg", "hif", "heif", "heic"].contains(ext) else { return nil }
        // ObjectInfo frequently reports ThumbSize=0 on Sony cards even when GetThumb works for
        // displayable images. Request the thumbnail and let the camera's response decide.
        do {
            let data = try await transact(0x100A, [handle], limit: PTPWire.maxThumbnailBytes).data
            if thumbnailSamplesLogged < 5 {
                thumbnailSamplesLogged += 1
                let magic = data.prefix(12).map { String(format: "%02X", $0) }.joined(separator: " ")
                log("缩略图样本 handle=\(handle) format=\(String(format: "0x%04X", listed.info.thumbFormat)) declared=\(listed.info.thumbSize) bytes=\(data.count) magic=[\(magic)]")
            }
            let normalized = Self.normalizedImageData(data)
            return normalized.isEmpty ? nil : normalized
        } catch PTPIPError.response(_, let code) where [0x2005, 0x2010].contains(code) {
            return nil
        }
    }

    func downloadOriginal(_ photo: CameraPhoto, to destination: URL,
                          progress: @escaping @MainActor (Int64, Int64?) -> Void) async throws {
        try await mutex.lock(priority: .download)
        defer { mutex.unlock() }
        try Task.checkCancellation()
        if let file = contentFiles[photo.id] {
            try await downloadContentFile(file, to: destination, progress: progress)
            return
        }
        guard let entry = photos[photo.id] else { throw PTPIPError.stalePhoto }
        let handle = entry.reference.handle
        let listed = entry.info
        let current: PTPObjectInfo
        do { current = try PTPWire.objectInfo(try await transact(0x1008, [handle]).data) }
        catch PTPIPError.response(_, let code) where code == 0x2009 {
            metadata[entry.reference] = nil
            log("下载对象失效：handle=\(handle) expected={\(listed.identityDiagnostic)} response=0x2009")
            throw PTPIPError.photoUnavailable("对象编号 \(handle) 已不可用。")
        }
        log("下载身份核验：handle=\(handle) scope=\(String(format: "0x%08X", entry.reference.storage)) expected={\(listed.identityDiagnostic)} current={\(current.identityDiagnostic)}")
        let differences = listed.identityDifferences(from: current)
        guard differences.isEmpty else {
            metadata[entry.reference] = nil
            throw PTPIPError.photoIdentityMismatch("对象 \(handle)：\(differences.joined(separator: "、"))；请重试或刷新这一批。")
        }
        if current.storage != listed.storage {
            // StorageID is a location/scope field, not a file identity. Accept a discrepancy only with
            // a positive filename/size/capture identity AND fresh membership in the original card scope.
            guard listed.hasStrongIdentity, current.hasStrongIdentity else {
                metadata[entry.reference] = nil
                throw PTPIPError.photoIdentityMismatch("对象 \(handle) 的存储标识变化，且缺少完整拍摄标识。")
            }
            let handles = try PTPWire.uint32Array(try await transact(0x1007, [entry.reference.storage, 0, 0]).data)
            guard handles.contains(handle) else {
                metadata[entry.reference] = nil
                throw PTPIPError.photoIdentityMismatch("对象 \(handle) 已不在原存储范围。")
            }
            log("存储字段变化，但文件身份和原存储范围成员关系已核实；继续下载 handle=\(handle)")
        }
        metadata[entry.reference] = current
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw CocoaError(.fileWriteFileExists) }
        let partial = destination.deletingLastPathComponent().appendingPathComponent(".ptp-" + UUID().uuidString)
        guard FileManager.default.createFile(atPath: partial.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        defer { try? FileManager.default.removeItem(at: partial) }
        let file = try FileHandle(forWritingTo: partial)
        let writer = PTPFileWriter(file)
        do {
            let result = try await transact(0x1009, [handle], file: writer) { count, total in
                progress(count, total ?? (current.size > 0 ? current.size : nil))
            }
            guard result.count > 0, current.size == 0 || result.count == current.size else {
                throw PTPIPError.malformed("原图字节数与目录信息不一致")
            }
            try await writer.synchronizeAndClose()
            try Task.checkCancellation()
            try FileManager.default.moveItem(at: partial, to: destination)
            log("原图接收完成：\(photo.filename)，\(result.count) 字节")
        } catch {
            await writer.close()
            throw error
        }
    }

    func disconnect() async { reset() }

    private func downloadContentFile(
        _ file: PTPContentFile,
        to destination: URL,
        progress: @escaping @MainActor (Int64, Int64?) -> Void
    ) async throws {
        guard file.fileSize > 0, file.fileSize <= UInt64(Int64.max) else {
            throw PTPIPError.malformed("内容文件长度无效")
        }
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw CocoaError(.fileWriteFileExists)
        }
        let partial = destination.deletingLastPathComponent()
            .appendingPathComponent(".content-" + UUID().uuidString)
        guard FileManager.default.createFile(atPath: partial.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? FileManager.default.removeItem(at: partial) }
        let handle = try FileHandle(forWritingTo: partial)
        defer { try? handle.close() }
        let writer = PTPFileWriter(handle)
        let total = file.fileSize
        guard let command else { throw PTPIPError.disconnected }
        let mode = WirelessReceiveMode.current
        let environment = WirelessTiming.environment(command.connection.currentPath)
        var timing = WirelessTiming()
        var comparison = WirelessComparison()
        let startedAt = ContinuousClock.now
        var offset: UInt64 = 0
        var candidateIndex = contentChunkCandidateIndex
        while offset < total {
            try Task.checkCancellation()
            let chunkLimit = Self.contentChunkCandidates[candidateIndex]
            let want = min(chunkLimit, total - offset)
            let baseOffset = offset
            if offset == 0 {
                log("内容下载分块候选：\(want) 字节")
            }
            let continuous = mode == .continuous || (mode == .compare && comparison.useContinuous)
            let requestStart = ContinuousClock.now
            let result: PTPTransactionResult
            do {
                result = try await transact(
                    0x923D,
                    [
                        file.uniqueIDLow,
                        file.uniqueIDHigh,
                        UInt32(offset & 0xFFFF_FFFF),
                        UInt32(offset >> 32),
                        UInt32(want)
                    ],
                    limit: Int(want), file: writer, continuous: continuous
                ) { received, _ in
                    progress(Int64(baseOffset + UInt64(received)), Int64(total))
                }
            } catch let error as PTPIPError {
                // Only complete parameter-rejection responses leave a reusable stream.
                // Smaller requests cannot repair a dropped session, file IO or corrupt data.
                guard case .response(0x923D, let code) = error,
                      [0x201D, 0x2006].contains(code),
                      let smaller = Self.contentChunkCandidates.firstIndex(where: { $0 < want }) else { throw error }
                comparison.discardPartialGroup()
                candidateIndex = smaller
                contentChunkCandidateIndex = candidateIndex
                let fallback = Self.contentChunkCandidates[candidateIndex]
                log("内容分块 \(want) 字节未获相机接受，回退到 \(fallback) 字节：\(error.localizedDescription)")
                continue
            }
            guard result.count > 0, UInt64(result.count) <= want else {
                throw PTPIPError.malformed("内容文件分块长度异常")
            }
            latestContentResponse = .now
            timing.add(result.timing)
            if mode == .compare {
                if UInt64(result.count) == chunkLimit, !result.retried {
                    comparison.record(bytes: chunkLimit, elapsed: requestStart.duration(to: .now))
                } else {
                    comparison.discardPartialGroup()
                }
            }
            offset += UInt64(result.count)
            if offset < total, UInt64(result.count) < want {
                let actual = UInt64(result.count)
                if let actualIndex = Self.contentChunkCandidates.firstIndex(where: { $0 <= actual }),
                   actualIndex > candidateIndex {
                    candidateIndex = actualIndex
                    contentChunkCandidateIndex = candidateIndex
                    log("相机将内容分块限制为 \(actual) 字节，后续使用 \(Self.contentChunkCandidates[candidateIndex]) 字节请求")
                }
            }
        }
        let syncStart = ContinuousClock.now
        try await writer.synchronizeAndClose()
        timing.writes += syncStart.duration(to: .now)
        guard offset == total else { throw PTPIPError.malformed("内容文件下载不完整") }
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: partial, to: destination)
        let duration = startedAt.duration(to: .now)
        log(timing.summary(elapsed: duration, mode: mode))
        log(environment)
        wirelessBatch.record(mode: mode, timing: timing, comparison: comparison,
                             bytes: offset, duration: duration, environment: environment)
        if mode == .compare { log(comparison.summary) }
        let elapsed = max(duration.millisecondsValue / 1000, 0.000001)
        let megabytesPerSecond = Double(offset) / 1_000_000 / elapsed
        log(String(format: "非占用式原图接收完成：%@，%llu 字节，%.2f 秒，%.2f MB/s",
                   file.filename, offset, elapsed, megabytesPerSecond))
    }

    /// Verifies that the command socket still owns a live PTP session. Called when the app
    /// returns to the foreground; it does not invalidate the displayed photo list.
    func verifyConnection() async throws {
        try await mutex.lock()
        defer { mutex.unlock() }
        guard command != nil, event != nil else { throw PTPIPError.disconnected }
        _ = try await transact(0x1001)
    }

    private func transact(_ operation: UInt16, _ parameters: [UInt32] = [], transaction: UInt32? = nil,
                          limit: Int = PTPWire.maxMetadataBytes, file: PTPFileWriter? = nil,
                          continuous: Bool = false,
                          progress: (@MainActor @Sendable (Int64, Int64?) -> Void)? = nil) async throws -> PTPTransactionResult {
        // DeviceBusy is a complete response and leaves the command stream aligned. Retry only
        // this response, never a timeout/partial stream or an unknown transport failure.
        let delays: [Duration] = [.milliseconds(150), .milliseconds(350), .milliseconds(700)]
        for attempt in 0...delays.count {
            do {
                var result = try await executeTransaction(operation, parameters, transaction: transaction,
                                                          limit: limit, file: file, continuous: continuous,
                                                          progress: progress)
                result.retried = attempt > 0
                return result
            } catch PTPIPError.response(_, let code) where code == 0x2019 && attempt < delays.count {
                log(String(format: "相机忙 0x%04X response=0x2019；退避重试 %d/%d", operation, attempt + 1, delays.count))
                try await Task.sleep(for: delays[attempt])
            }
        }
        throw PTPIPError.response(operation, 0x2019)
    }

    private func executeTransaction(_ operation: UInt16, _ parameters: [UInt32], transaction: UInt32?,
                                    limit: Int, file: PTPFileWriter?, continuous: Bool,
                                    progress: (@MainActor @Sendable (Int64, Int64?) -> Void)?) async throws -> PTPTransactionResult {
        try Task.checkCancellation()
        guard let command else { throw PTPIPError.disconnected }
        let transactionSession = session
        let id: UInt32
        if let transaction { id = transaction } else {
            guard transactionID < UInt32.max else { throw PTPIPError.disconnected }
            transactionID += 1
            id = transactionID
        }
        log(String(format: "PTP 0x%04X tx=%u params=%@", operation, id, parameters.map(String.init).joined(separator: ",")))
        do {
            let result = try await command.exchange(operation, parameters, id: id, limit: limit,
                                                    file: file, continuous: continuous, progress: progress)
            try Task.checkCancellation()
            guard session == transactionSession else { throw PTPIPError.disconnected }
            return result
        } catch {
            // A completed error response leaves the stream aligned. Any other error makes it unusable.
            if case PTPIPError.response(_, let code) = error {
                log(String(format: "PTP 失败 op=0x%04X tx=%u response=0x%04X", operation, id, code))
            } else if session == transactionSession {
                if !(error is CancellationError) {
                    sessionLostHandler?("PTP 命令通道已中断：\(error.localizedDescription)")
                }
                reset()
            }
            throw error
        }
    }

    private func startEventLoop(_ socket: PTPIPSocket) {
        let currentSession = session
        eventTask = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    // An event channel can remain quiet while a large file is downloading.
                    // It has no idle deadline; reset/cancellation closes the pending receive.
                    let packet = try await socket.packet(limit: 4096, timeout: nil)
                    if packet.type == 13 {
                        guard packet.payload.isEmpty else { throw PTPIPError.malformed("事件 Probe 长度") }
                        try await socket.send(PTPWire.packet(14))
                    } else if packet.type == 8 {
                        var reader = PTPReader(data: packet.payload)
                        let code = try reader.u16()
                        let eventTransaction = try reader.u32()
                        guard reader.remaining <= 12, reader.remaining % 4 == 0 else { throw PTPIPError.malformed("事件参数长度") }
                        var parameters: [UInt32] = []
                        while reader.remaining > 0 { parameters.append(try reader.u32()) }
                        self?.log(String(format: "相机事件 0x%04X tx=%u params=%@", code, eventTransaction,
                                         parameters.map { String(format: "0x%08X", $0) }.joined(separator: ",")))
                    } else if packet.type != 14 { throw PTPIPError.malformed("事件通道意外包") }
                }
            } catch {
                guard !Task.isCancelled, let self, self.session == currentSession else { return }
                // The command socket can remain usable after the event channel is dropped (for
                // example while iOS briefly suspends the app). Keep list/photo references and let
                // foreground verification or the next command decide whether a reconnect is needed.
                self.log("事件通道已结束，保留命令通道与照片列表：\(error.localizedDescription)")
            }
        }
    }

    private func startKeepAlive() {
        let currentSession = session
        keepAliveTask = Task { [weak self] in
            do {
                let interval = Duration.seconds(10)
                var delay = interval
                while !Task.isCancelled {
                    try await Task.sleep(for: delay)
                    guard let self else { return }
                    try await self.mutex.lock()
                    do {
                        try Task.checkCancellation()
                        guard self.session == currentSession else { self.mutex.unlock(); return }
                        // Receiving an original already proves the session is alive.
                        // Don't insert a queued GetDeviceInfo between two files.
                        if let last = self.latestContentResponse {
                            let idle = last.duration(to: .now)
                            if idle < interval {
                                delay = interval - idle
                                self.mutex.unlock()
                                continue
                            }
                        }
                        delay = interval
                        _ = try await self.transact(0x1001)
                        self.mutex.unlock()
                    } catch PTPIPError.response(_, let code) where code == 0x2019 {
                        self.mutex.unlock()
                        self.log("保活时相机仍忙，保持连接等待下一次保活")
                    } catch { self.mutex.unlock(); throw error }
                }
            } catch {
                guard !Task.isCancelled, let self, self.session == currentSession else { return }
                self.log("保活失败：\(error.localizedDescription)")
                self.sessionLostHandler?("相机连接已中断：\(error.localizedDescription)")
                self.reset()
            }
        }
    }

    private func setContentsTransferModeLocked(_ mode: ContentsTransferMode,
                                               logStorageIDs: Bool = true) async throws -> [UInt32] {
        if let current = contentsTransferMode, current != mode {
            _ = try await transact(0x9212, [current.rawValue, 0, 0])
            try await Task.sleep(for: .milliseconds(200))
        }
        _ = try await transact(0x9212, [mode.rawValue, 0, 0])
        try await Task.sleep(for: .milliseconds(200))
        _ = try await transact(0x9212, [mode.rawValue, 1, 0])
        try await Task.sleep(for: .milliseconds(1500))
        contentsTransferMode = mode
        let storages: [UInt32]
        do {
            storages = try PTPWire.uint32Array(try await transact(0x1004).data)
        } catch PTPIPError.response(let operation, let code)
                    where mode == .cameraPush && operation == 0x1004 && code == 0x2013 {
            // Push mode has no virtual storage until the camera has content waiting for transfer.
            storages = []
            log("相机推送模式已启用；当前没有待推送存储")
        }
        if logStorageIDs {
            let labels = storages.map { storage -> String in
                storage == 0x00F10001 ? "0x00F10001(相机推送)" : String(format: "0x%08X", storage)
            }
            log("切换传输模式为 \(mode.title)；存储 ID：" + (labels.isEmpty ? "无" : labels.joined(separator: ", ")))
        }
        return storages
    }

    private func reset() {
        session = UUID()
        eventTask?.cancel(); eventTask = nil
        keepAliveTask?.cancel(); keepAliveTask = nil
        latestContentResponse = nil
        command?.cancel(); event?.cancel()
        command = nil; event = nil
        transactionID = 0
        photos = [:]
        metadata = [:]
        pendingObjects = []
        nextObject = 0
        dateFolders = []
        exposedMonthIDs = []
        monthPhotoIDs = [:]
        contentsTransferMode = nil
        connectedFunctionMode = 1
        supportedOperations = []
        storageInfo = nil
        contentFiles = [:]
        contentMonthFiles = [:]
        contentMonthOrder = [:]
        exposedContentMonths = [:]
        contentMonthCovers = [:]
        contentIndexLoaded = false
        contentChunkCandidateIndex = 0
    }
    private func log(_ message: String) { diagnosticHandler?(message) }

    /// Some Sony JPEG/HEIF thumbnails have a small proprietary prefix before the normal
    /// container header. Locate a recognized image signature instead of asking UIImage to
    /// decode the wrapper bytes.
    private static func normalizedImageData(_ data: Data) -> Data {
        let bytes = [UInt8](data.prefix(32))
        for offset in 0..<min(20, bytes.count) {
            let remaining = bytes.count - offset
            let jpeg = remaining >= 3 && bytes[offset] == 0xFF && bytes[offset + 1] == 0xD8
                && bytes[offset + 2] == 0xFF
            let png = remaining >= 8 && Array(bytes[offset..<(offset + 8)])
                == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
            let ftyp = remaining >= 12 && Array(bytes[(offset + 4)..<(offset + 8)])
                == Array("ftyp".utf8)
            let tiff = remaining >= 4 &&
                ((bytes[offset] == 0x49 && bytes[offset + 1] == 0x49) ||
                 (bytes[offset] == 0x4D && bytes[offset + 1] == 0x4D))
            if jpeg || png || ftyp || tiff {
                return Data(data.dropFirst(offset))
            }
        }
        return data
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

    nonisolated private static func contentCoverRank(_ file: PTPContentFile) -> Int {
        switch file.fileFormat {
        case 0x3004, 0xB981, 0xB982: return 0 // video formats
        case 0xB110: return 0 // HEIF
        case 0x3801: return 1 // JPEG
        case 0xB101: return 2 // ARW
        default: return 3
        }
    }
    private func clientGUID() -> [UInt8] {
        let key = "PTPIPClientGUID"
        if let saved = UserDefaults.standard.data(forKey: key), saved.count == 16 { return Array(saved) }
        var value = UUID().uuid
        let data = withUnsafeBytes(of: &value) { Data($0) }
        UserDefaults.standard.set(data, forKey: key)
        return Array(data)
    }
}

@MainActor
private final class PTPCommandMutex {
    enum Priority: Int { case download = 0, normal = 1, thumbnail = 2 }
    private var held = false
    private var waiters: [(id: UUID, priority: Priority, continuation: CheckedContinuation<Void, Error>)] = []
    func lock(priority: Priority = .normal) async throws {
        try Task.checkCancellation()
        if !held { held = true; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters.append((id, priority, continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let index = self.waiters.firstIndex(where: { $0.id == id }) else { return }
                self.waiters.remove(at: index).continuation.resume(throwing: CancellationError())
            }
        }
        if Task.isCancelled { unlock(); throw CancellationError() }
    }
    func unlock() {
        guard !waiters.isEmpty else { held = false; return }
        // Only queued work is reordered. Never interrupt a PTP transaction or cancel its network receive.
        let index = waiters.indices.min { waiters[$0].priority.rawValue < waiters[$1].priority.rawValue }!
        waiters.remove(at: index).continuation.resume()
    }
}

private struct PTPTransactionResult {
    let data: Data
    let count: Int64
    let timing: WirelessTiming
    var retried = false
}

/// The command mutex supplies a single consumer per socket. Parse complete replies off
/// MainActor so slow photo saves, scrolling and UI layout can't stall each packet header.
private actor PTPIPSocket {
    let connection: NWConnection
    private var buffered = Data()
    private var receiveCalls = 0
    private let queue = DispatchQueue(label: "A7CTransfer.PTPIP.\(UUID().uuidString)", qos: .userInitiated)
    init(host: String, port: UInt16) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        connection = NWConnection(host: NWEndpoint.Host(host),
                                  port: NWEndpoint.Port(rawValue: port)!,
                                  using: parameters)
    }
    nonisolated func cancel() { connection.cancel() }
    func start() async throws {
        try await awaitIO(timeout: 12) { [self] completion in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: completion(.success(()))
                case .failed(let error): completion(.failure(error))
                case .cancelled: completion(.failure(PTPIPError.disconnected))
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }
    func send(_ data: Data) async throws {
        let _: Void = try await awaitIO(timeout: 20) { [self] completion in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { completion(.failure(error)) } else { completion(.success(())) }
            })
        }
    }
    func exchange(_ operation: UInt16, _ parameters: [UInt32], id: UInt32, limit: Int,
                  file: PTPFileWriter?, continuous: Bool,
                  progress: (@MainActor @Sendable (Int64, Int64?) -> Void)?) async throws -> PTPTransactionResult {
        let startedAt = ContinuousClock.now
        let callsAtStart = receiveCalls
        var timing = WirelessTiming()
        var staged = Data()
        var lastProgress = startedAt
        var lastReported: UInt64?
        let batchSize = 3 * 1024 * 1024
        try await send(PTPWire.operation(operation, transaction: id, parameters: parameters))
        var output = Data()
        var expected: UInt64?
        var received: UInt64 = 0
        var started = false
        var ended = false
        while true {
            let controlStart = ContinuousClock.now
            let header = try PTPWire.header(try await readExactly(8, continuous: continuous))
            if header.type == 13 {
                guard header.length == 8 else { throw PTPIPError.malformed("Probe 长度") }
                try await send(PTPWire.packet(14))
                if timing.requests > 0 { timing.control += controlStart.duration(to: .now) }
                continue
            }
            guard [7, 9, 10, 12].contains(header.type) else { throw PTPIPError.malformed("事务中收到意外包") }
            if header.type == 10 || header.type == 12 {
                guard header.length >= 12, started, !ended else { throw PTPIPError.malformed("数据包顺序") }
                var reader = PTPReader(data: try await readExactly(4, continuous: continuous))
                guard try reader.u32() == id else { throw PTPIPError.malformed("数据事务编号不符") }
                if timing.requests == 0 {
                    timing.timeToData = startedAt.duration(to: .now)
                    timing.requests = 1
                } else {
                    timing.control += controlStart.duration(to: .now)
                }
                timing.frames += 1
                var remaining = header.length - 12
                timing.largestFrame = max(timing.largestFrame, remaining)
                if header.type == 12 && remaining <= 64 * 1024 { timing.smallFinalFrames += 1 }
                guard received <= UInt64(Int64.max) - UInt64(remaining) else {
                    throw PTPIPError.malformed("数据总长溢出")
                }
                let end = received + UInt64(remaining)
                if let expected, end > expected { throw PTPIPError.malformed("数据超过声明长度") }
                if (file == nil || operation == 0x923D), end > UInt64(limit) {
                    throw PTPIPError.malformed("数据超过请求上限")
                }
                while remaining > 0 {
                    try Task.checkCancellation()
                    let readStart = ContinuousClock.now
                    let chunk = try await readExactly(min(remaining, batchSize - staged.count), continuous: continuous)
                    timing.reads += readStart.duration(to: .now)
                    timing.payloadReads += 1
                    remaining -= chunk.count
                    received += UInt64(chunk.count)
                    if let file {
                        let writeStart = ContinuousClock.now
                        if continuous && (!staged.isEmpty || chunk.count < 512 * 1024) {
                            // A camera may split one range into thousands of small PTP frames.
                            // Batch those writes without changing the bytes or command sequence.
                            staged.append(chunk)
                            if staged.count >= 512 * 1024 {
                                try await file.write(staged)
                                staged.removeAll(keepingCapacity: true)
                            }
                        } else {
                            try await file.write(chunk)
                        }
                        timing.writes += writeStart.duration(to: .now)
                    } else {
                        output.append(chunk)
                    }
                    if let progress, !continuous || lastProgress.duration(to: .now) >= .milliseconds(100) {
                        let progressStart = ContinuousClock.now
                        await progress(Int64(received), expected.map(Int64.init))
                        lastReported = received
                        lastProgress = .now
                        timing.progress += progressStart.duration(to: lastProgress)
                    }
                }
                if header.type == 12 {
                    guard expected == nil || received == expected else { throw PTPIPError.malformed("数据提前结束") }
                    ended = true
                }
                continue
            }
            guard header.length <= 64 else { throw PTPIPError.malformed("控制包过大") }
            var reader = PTPReader(data: try await readExactly(header.length - 8, continuous: continuous))
            if header.type == 9 {
                guard header.length == 20, !started, try reader.u32() == id else { throw PTPIPError.malformed("StartData 包") }
                let length = try reader.u64()
                guard length == UInt64.max || length <= UInt64(Int64.max) else { throw PTPIPError.malformed("文件长度溢出") }
                expected = length == UInt64.max ? nil : length
                if (file == nil || operation == 0x923D), let expected, expected > UInt64(limit) {
                    throw PTPIPError.malformed("声明长度超过请求上限")
                }
                started = true
            } else {
                if timing.requests > 0 { timing.response += controlStart.duration(to: .now) }
                let code = try reader.u16()
                guard try reader.u32() == id, reader.remaining <= 20, reader.remaining % 4 == 0 else {
                    throw PTPIPError.malformed("响应事务编号或参数不符")
                }
                guard code == 0x2001 else {
                    // A failed range is never replayed after bytes reached the file.
                    if file != nil, received > 0 {
                        throw PTPIPError.malformed(String(format: "相机在返回部分文件后报告 0x%04X，停止重试", code))
                    }
                    throw PTPIPError.response(operation, code)
                }
                guard !started || ended else { throw PTPIPError.malformed("响应前数据未结束") }
                if [0x1001, 0x1004, 0x1007, 0x1008, 0x1009, 0x100A, 0x9202].contains(operation), !started {
                    throw PTPIPError.malformed("相机未发送所需数据")
                }
                if !staged.isEmpty, let file {
                    let writeStart = ContinuousClock.now
                    try await file.write(staged)
                    timing.writes += writeStart.duration(to: .now)
                }
                if continuous, let progress, lastReported != received {
                    let progressStart = ContinuousClock.now
                    await progress(Int64(received), expected.map(Int64.init))
                    timing.progress += progressStart.duration(to: .now)
                }
                timing.receives = receiveCalls - callsAtStart
                return PTPTransactionResult(data: output, count: Int64(received), timing: timing)
            }
        }
    }

    func readExactly(_ count: Int, timeout: Double? = 20, continuous: Bool = false) async throws -> Data {
        guard count >= 0, count <= PTPWire.maxPacketBytes else { throw PTPIPError.malformed("读取长度") }
        try Task.checkCancellation()
        if count == 0 { return Data() }
        if buffered.count >= count {
            let bytes = buffered.prefix(count)
            buffered = buffered.dropFirst(count)
            return bytes
        }
        var result = buffered
        buffered = Data()
        let deadline = timeout.map { ContinuousClock.now.advanced(by: .seconds($0)) }
        while result.count < count {
            let remaining = count - result.count
            let seconds = deadline.map { ContinuousClock.now.duration(to: $0).millisecondsValue / 1000 }
            if let seconds, seconds <= 0 { cancel(); throw PTPIPError.timeout }
            // Read past short headers into a bounded look-ahead buffer. For known payloads
            // allow TCP to collect a run of bytes without waking Swift for every fragment.
            let maximum = continuous ? max(remaining, 256 * 1024) : remaining
            let minimum = continuous ? min(remaining, 512 * 1024) : 1
            receiveCalls += 1
            let chunk: Data = try await awaitIO(timeout: seconds) { [self] completion in
                connection.receive(minimumIncompleteLength: minimum, maximumLength: maximum) { data, _, complete, error in
                    if let error { completion(.failure(error)) }
                    else if let data, !data.isEmpty { completion(.success(data)) }
                    else if complete { completion(.failure(PTPIPError.disconnected)) }
                    else { completion(.failure(PTPIPError.malformed("空网络读取"))) }
                }
            }
            if chunk.count > remaining { buffered = chunk.dropFirst(remaining) }
            if result.isEmpty && chunk.count >= remaining { return chunk.prefix(remaining) }
            if result.isEmpty { result.reserveCapacity(count) }
            result.append(chunk.prefix(remaining))
        }
        return result
    }
    func packet(limit: Int, timeout: Double? = 20) async throws -> (type: UInt32, payload: Data) {
        let header = try PTPWire.header(try await readExactly(8, timeout: timeout))
        guard header.length - 8 <= limit else { throw PTPIPError.malformed("控制包过大") }
        return (header.type, try await readExactly(header.length - 8, timeout: timeout))
    }
    private func awaitIO<T: Sendable>(timeout: Double?,
        _ begin: @escaping @Sendable (@escaping @Sendable (Result<T, Error>) -> Void) -> Void) async throws -> T {
        let gate = PTPIOSingleResult<T>()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                guard gate.install(continuation) else { return }
                if let timeout {
                    let timeoutItem = DispatchWorkItem { [weak gate, weak connection] in
                        if gate?.finish(.failure(PTPIPError.timeout)) == true { connection?.cancel() }
                    }
                    gate.setTimeout(timeoutItem)
                    queue.asyncAfter(deadline: .now() + timeout, execute: timeoutItem)
                }
                begin { gate.finish($0) }
            }
        } onCancel: { [self] in
            gate.finish(.failure(CancellationError()))
            connection.cancel()
        }
    }
}

/// File writes happen away from MainActor so a UI frame or background transition does not stall
/// the receive loop between network chunks.
private actor PTPFileWriter {
    private var file: FileHandle?

    init(_ file: FileHandle) {
        self.file = file
    }

    func write(_ data: Data) throws {
        guard let file else { throw CocoaError(.fileWriteUnknown) }
        try file.write(contentsOf: data)
    }

    func synchronizeAndClose() throws {
        guard let file else { return }
        try file.synchronize()
        try file.close()
        self.file = nil
    }

    func close() {
        try? file?.close()
        file = nil
    }
}

private final class PTPIOSingleResult<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var finished = false
    private var earlyResult: Result<T, Error>?
    private var timeout: DispatchWorkItem?

    func install(_ continuation: CheckedContinuation<T, Error>) -> Bool {
        lock.lock()
        if let earlyResult {
            self.earlyResult = nil
            lock.unlock()
            continuation.resume(with: earlyResult)
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    func setTimeout(_ timeout: DispatchWorkItem) {
        lock.lock()
        if finished { timeout.cancel() } else { self.timeout = timeout }
        lock.unlock()
    }

    @discardableResult
    func finish(_ value: Result<T, Error>) -> Bool {
        lock.lock()
        guard !finished else { lock.unlock(); return false }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        // Only cancellation can beat install(). Never retain a delivered Data
        // buffer in the gate until its cancelled asyncAfter block leaves the queue.
        if continuation == nil { earlyResult = value }
        timeout?.cancel()
        timeout = nil
        lock.unlock()
        continuation?.resume(with: value)
        return true
    }
}
