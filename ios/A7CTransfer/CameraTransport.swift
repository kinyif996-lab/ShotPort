import Foundation

struct CameraEndpoint: Sendable {
    let host: String
    let port: UInt16?
}

enum CameraMediaKind: String, Sendable, Hashable, CaseIterable {
    case photo
    case video

    var pageTitle: String {
        switch self {
        case .photo: return "导入照片"
        case .video: return "导入视频"
        }
    }

    var noun: String {
        switch self {
        case .photo: return "照片"
        case .video: return "视频"
        }
    }

    var measureWord: String {
        switch self {
        case .photo: return "张"
        case .video: return "个"
        }
    }

    func countText(_ count: Int) -> String {
        "\(count) \(measureWord)\(noun)"
    }
}

struct CameraPhoto: Identifiable, Hashable, Sendable {
    let id: String
    let filename: String
    let byteCount: Int64?
    let capturedAt: Date?
    let mediaKind: CameraMediaKind

    init(id: String, filename: String, byteCount: Int64?, capturedAt: Date?,
         mediaKind: CameraMediaKind = .photo) {
        self.id = id
        self.filename = filename
        self.byteCount = byteCount
        self.capturedAt = capturedAt
        self.mediaKind = mediaKind
    }
}

struct CameraStorageInfo: Equatable, Sendable {
    let totalBytes: UInt64?
    let freeBytes: UInt64?
    let freeImageCount: UInt64?
    let volumeLabels: [String]

    var hasUsableCapacity: Bool {
        if let totalBytes, let freeBytes,
           totalBytes > 0, freeBytes > 0, freeBytes <= totalBytes {
            return true
        }
        return (freeImageCount ?? 0) > 0
    }
}

/// Implement this interface only with a verified camera protocol.
/// downloadOriginal must write the unmodified original to destination and throw on failure/cancellation.
@MainActor
protocol CameraTransport: AnyObject {
    func connect(to endpoint: CameraEndpoint) async throws
    func listPhotos() async throws -> [CameraPhoto]
    func thumbnail(for photo: CameraPhoto) async throws -> Data?
    func downloadOriginal(_ photo: CameraPhoto, to destination: URL,
                          progress: @escaping @MainActor (Int64, Int64?) -> Void) async throws
    func disconnect() async
}

/// One bounded batch in camera-handle order, not a global capture-time sort.
struct CameraPhotoPage: Sendable {
    let photos: [CameraPhoto]
    let hasMore: Bool
}

@MainActor
protocol CameraPhotoPagingTransport: CameraTransport {
    /// Refresh handle lists, reuse metadata within this connection, and return the first batch.
    func listPhotoPage() async throws -> CameraPhotoPage
    /// Return the next batch; photos are additional items, not the accumulated list.
    func loadMorePhotos() async throws -> CameraPhotoPage
}

/// Camera implementations that expose date containers can load only the selected month.
@MainActor
protocol CameraMonthBrowsingTransport: CameraPhotoPagingTransport {
    func listMediaPage(for mediaKind: CameraMediaKind,
                       refresh: Bool) async throws -> CameraPhotoPage
    func hasMoreMonthCovers(for mediaKind: CameraMediaKind) -> Bool
    func loadEarlierMonthCovers(limit: Int,
                                mediaKind: CameraMediaKind) async throws -> [CameraPhoto]
    func loadMedia(inMonth monthID: String,
                   mediaKind: CameraMediaKind,
                   onBatch: (@MainActor ([CameraPhoto]) async -> Void)?) async throws -> [CameraPhoto]
}

enum CameraError: LocalizedError {
    case protocolUnavailable
    case invalidEndpoint
    case photoPermission
    var errorDescription: String? {
        switch self {
        case .protocolUnavailable: return "相机协议尚未接入，当前版本不能连接或读取相机。"
        case .invalidEndpoint: return "请填写相机地址；端口如填写，需为 1–65535。"
        case .photoPermission: return "未获得添加照片或视频权限，请在系统设置中允许保存到相册。"
        }
    }
}

@MainActor
final class UnconfiguredCameraTransport: CameraTransport {
    func connect(to endpoint: CameraEndpoint) async throws { throw CameraError.protocolUnavailable }
    func listPhotos() async throws -> [CameraPhoto] { throw CameraError.protocolUnavailable }
    func thumbnail(for photo: CameraPhoto) async throws -> Data? { throw CameraError.protocolUnavailable }
    func downloadOriginal(_ photo: CameraPhoto, to destination: URL,
                          progress: @escaping @MainActor (Int64, Int64?) -> Void) async throws {
        throw CameraError.protocolUnavailable
    }
    func disconnect() async {}
}

/// A physically attached camera source. Discovery is separate from opening a session,
/// so importing can prefer USB without changing the existing Wi-Fi transport.
@MainActor
protocol WiredCameraTransport: CameraMonthBrowsingTransport {
    var isAvailable: Bool { get }
    var isSessionOpen: Bool { get }
    var cameraName: String { get }
    var availabilityChanged: ((Bool) -> Void)? { get set }
    var sessionLostHandler: ((String) -> Void)? { get set }
    var diagnosticHandler: ((String) -> Void)? { get set }
    func startMonitoring()
    func detectForAutomaticConnection() async -> Bool
    func detectForImport() async -> Bool
}
