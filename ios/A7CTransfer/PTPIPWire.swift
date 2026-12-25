import Foundation

enum PTPIPError: LocalizedError, Sendable {
    case malformed(String)
    case response(UInt16, UInt16)
    case timeout
    case disconnected
    case stalePhoto
    case photoIdentityMismatch(String)
    case photoUnavailable(String)
    case noCard

    var errorDescription: String? {
        switch self {
        case .malformed(let detail): return "相机数据不完整或格式异常：\(detail)"
        case .response(let operation, let code):
            let hint = code == 0x2013 ? "；请使用智能手机连接模式，不能使用电脑遥控" : ""
            return String(format: "相机命令 0x%04X 返回 0x%04X%@", operation, code, hint)
        case .timeout: return "相机响应超时；请检查相机 Wi-Fi 和访问认证设置，然后重新连接。"
        case .disconnected: return "相机连接已断开，请重新连接。"
        case .stalePhoto: return "这张照片不属于当前连接，请重新连接后选择。"
        case .photoIdentityMismatch(let detail): return "这张照片的身份信息不一致，已停止下载以免取错照片。\(detail)"
        case .photoUnavailable(let detail): return "相机暂时无法读取这张照片，请重试；照片列表已保留。\(detail)"
        case .noCard: return "相机尚未开放存储卡；请使用智能手机连接，并在相机关闭访问认证后重试。"
        }
    }
}

struct PTPReader {
    let data: Data
    private(set) var offset = 0
    var remaining: Int { data.count - offset }
    var currentOffset: Int { offset }

    mutating func integer(_ count: Int) throws -> UInt64 {
        guard count > 0, count <= 8, remaining >= count else { throw PTPIPError.malformed("字段越界") }
        var result: UInt64 = 0
        for index in 0..<count { result |= UInt64(data[data.startIndex + offset + index]) << (index * 8) }
        offset += count
        return result
    }
    mutating func u16() throws -> UInt16 { UInt16(try integer(2)) }
    mutating func u32() throws -> UInt32 { UInt32(try integer(4)) }
    mutating func u64() throws -> UInt64 { try integer(8) }
    mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, remaining >= count else { throw PTPIPError.malformed("数据字段越界") }
        defer { offset += count }
        return data.subdata(in: offset..<(offset + count))
    }
    mutating func skip(_ count: Int) throws {
        guard count >= 0, remaining >= count else { throw PTPIPError.malformed("字段越界") }
        offset += count
    }
    mutating func seek(to newOffset: Int) throws {
        guard newOffset >= 0, newOffset <= data.count else { throw PTPIPError.malformed("字段位置") }
        offset = newOffset
    }
    mutating func ptpString() throws -> String {
        let count = Int(try integer(1))
        if count == 0 { return "" }
        guard remaining >= count * 2 else { throw PTPIPError.malformed("字符串长度") }
        var units: [UInt16] = []
        for index in 0..<count {
            let value = try u16()
            if index == count - 1 {
                guard value == 0 else { throw PTPIPError.malformed("字符串缺少结束符") }
            } else {
                guard value != 0 else { throw PTPIPError.malformed("字符串提前结束") }
                units.append(value)
            }
        }
        return String(decoding: units, as: UTF16.self)
    }
}

enum PTPWire {
    // PTP/IP length includes its eight-byte header. Data packets are streamed in small reads.
    static let maxPacketBytes = 512 * 1024 * 1024
    static let maxMetadataBytes = 32 * 1024 * 1024
    static let maxThumbnailBytes = 8 * 1024 * 1024

    static func littleEndian(_ value: UInt64, bytes: Int) -> Data {
        Data((0..<bytes).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }
    static func packet(_ type: UInt32, _ payload: Data = Data()) -> Data {
        littleEndian(UInt64(payload.count + 8), bytes: 4) + littleEndian(UInt64(type), bytes: 4) + payload
    }
    static func header(_ bytes: Data) throws -> (length: Int, type: UInt32) {
        guard bytes.count == 8 else { throw PTPIPError.malformed("包头长度") }
        var reader = PTPReader(data: bytes)
        let length = Int(try reader.u32())
        let type = try reader.u32()
        guard length >= 8, length <= maxPacketBytes, (1...14).contains(type) else {
            throw PTPIPError.malformed("包长或包类型无效")
        }
        return (length, type)
    }
    static func initCommand(guid: [UInt8], name: String) -> Data {
        var payload = Data(guid.prefix(16))
        for unit in name.prefix(38).utf16 { payload += littleEndian(UInt64(unit), bytes: 2) }
        payload += Data([0, 0])
        payload += littleEndian(0x00010000, bytes: 4)
        return packet(1, payload)
    }
    static func operation(_ code: UInt16, transaction: UInt32, parameters: [UInt32]) -> Data {
        var payload = littleEndian(1, bytes: 4) // No outgoing data phase; includes incoming-data operations.
        payload += littleEndian(UInt64(code), bytes: 2)
        payload += littleEndian(UInt64(transaction), bytes: 4)
        for parameter in parameters { payload += littleEndian(UInt64(parameter), bytes: 4) }
        return packet(6, payload)
    }
    static func uint32Array(_ bytes: Data) throws -> [UInt32] {
        var reader = PTPReader(data: bytes)
        let count = Int(try reader.u32())
        guard count <= 200_000, count <= reader.remaining / 4, reader.remaining == count * 4 else {
            throw PTPIPError.malformed("对象列表长度")
        }
        return try (0..<count).map { _ in try reader.u32() }
    }
    static func deviceInfo(_ bytes: Data) throws -> (model: String, operations: Set<UInt16>) {
        var reader = PTPReader(data: bytes)
        try reader.skip(8)
        _ = try reader.ptpString()
        try reader.skip(2)
        var operations = Set<UInt16>()
        for arrayIndex in 0..<5 {
            let count = Int(try reader.u32())
            guard count <= 8192, count <= reader.remaining / 2 else { throw PTPIPError.malformed("设备能力列表") }
            for _ in 0..<count {
                let code = try reader.u16()
                if arrayIndex == 0 { operations.insert(code) }
            }
        }
        _ = try reader.ptpString()
        let model = try reader.ptpString()
        _ = try reader.ptpString()
        _ = try reader.ptpString()
        return (model, operations)
    }
    static func objectInfo(_ bytes: Data) throws -> PTPObjectInfo {
        var reader = PTPReader(data: bytes)
        let storage = try reader.u32()
        let format = try reader.u16()
        try reader.skip(2)
        let size = try reader.u32()
        let thumbFormat = try reader.u16()
        let thumbSize = try reader.u32()
        try reader.skip(8)
        let width = try reader.u32()
        let height = try reader.u32()
        try reader.skip(18)
        let filename = try reader.ptpString()
        let captured = try reader.ptpString()
        _ = try reader.ptpString()
        _ = try reader.ptpString()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        var date: Date?
        for format in ["yyyyMMdd'T'HHmmss.SSSZ", "yyyyMMdd'T'HHmmssZ", "yyyyMMdd'T'HHmmss.SSS", "yyyyMMdd'T'HHmmss"] {
            formatter.dateFormat = format
            if let parsed = formatter.date(from: captured) { date = parsed; break }
        }
        return PTPObjectInfo(storage: storage, format: format, size: Int64(size), thumbFormat: thumbFormat,
                             thumbSize: thumbSize, width: width, height: height, filename: filename, capturedAt: date, captureIdentifier: captured)
    }
}

struct PTPObjectInfo: Sendable {
    let storage: UInt32
    let format: UInt16
    let size: Int64
    let thumbFormat: UInt16
    let thumbSize: UInt32
    let width: UInt32
    let height: UInt32
    let filename: String
    let capturedAt: Date?
    let captureIdentifier: String
    var isPhoto: Bool {
        guard format != 0x3001 else { return false }
        return [0x3801, 0x3802, 0xB101, 0xB110].contains(format)
            || ["jpg", "jpeg", "arw", "hif", "heif", "heic"].contains((filename as NSString).pathExtension.lowercased())
    }
}

struct PTPStorageInfo: Sendable {
    let storageType: UInt16
    let filesystemType: UInt16
    let accessCapability: UInt16
    let maxCapacity: UInt64
    let freeSpaceInBytes: UInt64
    let freeSpaceInImages: UInt32
    let storageDescription: String
    let volumeLabel: String
}

/// One file from Sony's non-blocking contents API (0x923C).
struct PTPContentFile: Sendable {
    let slotNumber: UInt32
    let contentID: UInt32
    let fileID: UInt16
    let filePath: String
    let fileFormat: UInt32
    let fileSize: UInt64
    let capturedAt: Date?
    let pixelWidth: UInt32
    let pixelHeight: UInt32

    var filename: String { (filePath as NSString).lastPathComponent }
    var uniqueIDLow: UInt32 { contentID }
    var uniqueIDHigh: UInt32 { (slotNumber << 24) | UInt32(fileID) }
    var mediaKind: CameraMediaKind? {
        let ext = (filename as NSString).pathExtension.lowercased()
        if ["mp4", "mov", "m4v", "mts", "m2ts", "avi", "mpg", "mpeg"].contains(ext)
            || [0x3004, 0xB981, 0xB982].contains(fileFormat) {
            return .video
        }
        if isPhoto { return .photo }
        return nil
    }
    var isMedia: Bool { mediaKind != nil }
    var isPhoto: Bool {
        [0x3801, 0xB101, 0xB110].contains(fileFormat)
            || ["jpg", "jpeg", "arw", "hif", "heif", "heic"].contains(
                (filename as NSString).pathExtension.lowercased())
    }
}

extension PTPWire {
    static func storageInfo(_ bytes: Data) throws -> PTPStorageInfo {
        var reader = PTPReader(data: bytes)
        let storageType = try reader.u16()
        let filesystemType = try reader.u16()
        let accessCapability = try reader.u16()
        let maxCapacity = try reader.u64()
        let freeSpaceInBytes = try reader.u64()
        let freeSpaceInImages = try reader.u32()
        let storageDescription = try reader.ptpString()
        let volumeLabel = try reader.ptpString()
        return PTPStorageInfo(
            storageType: storageType,
            filesystemType: filesystemType,
            accessCapability: accessCapability,
            maxCapacity: maxCapacity,
            freeSpaceInBytes: freeSpaceInBytes,
            freeSpaceInImages: freeSpaceInImages,
            storageDescription: storageDescription,
            volumeLabel: volumeLabel
        )
    }

    /// Find one scalar property in Sony's SDIO_GetAllExtDevicePropInfo dataset.
    /// The full record sequence is version-dependent; code-search is how open-source
    /// Sony clients avoid losing alignment on unknown descriptors.
    static func sonyScalarProperty(_ bytes: Data, code: UInt16) -> Int64? {
        let values = [UInt8](bytes)
        guard values.count >= 8 else { return nil }
        let needle = [UInt8(code & 0xFF), UInt8(code >> 8)]
        let widths: [UInt16: Int] = [
            0x0001: 1, 0x0002: 1,
            0x0003: 2, 0x0004: 2,
            0x0005: 4, 0x0006: 4,
            0x0007: 8, 0x0008: 8
        ]
        var start = 0
        while start + needle.count <= values.count {
            guard let index = values[start...].indices.first(where: {
                $0 + 1 < values.count && values[$0] == needle[0] && values[$0 + 1] == needle[1]
            }) else { return nil }
            guard index + 6 <= values.count else { return nil }
            let dataType = UInt16(values[index + 2]) | UInt16(values[index + 3]) << 8
            if let width = widths[dataType] {
                let getSet = values[index + 4]
                let enabled = values[index + 5]
                let currentOffset = index + 6 + width
                guard getSet <= 2, enabled <= 3, currentOffset + width <= values.count else {
                    start = index + 2
                    continue
                }
                var value: UInt64 = 0
                for offset in 0..<width {
                    value |= UInt64(values[currentOffset + offset]) << UInt64(offset * 8)
                }
                return Int64(clamping: value)
            }
            start = index + 2
        }
        return nil
    }

    /// Hardware-verified Sony content-list layout used by Imaging Edge's 0x923C path.
    static func sonyContentList(_ data: Data) throws -> [PTPContentFile] {
        var reader = PTPReader(data: data)
        _ = try reader.u16()
        try reader.skip(2)
        _ = try reader.u64()
        try reader.skip(64)
        try reader.skip(64)
        let slotNumber = try reader.u32()
        let count = Int(try reader.u32())
        guard count <= 20_000 else { throw PTPIPError.malformed("内容列表数量异常") }
        var result: [PTPContentFile] = []
        result.reserveCapacity(count)

        for _ in 0..<count {
            let contentType = try reader.u32()
            if contentType == 0 { break }
            let contentID = try reader.u32()
            _ = try reader.u32()
            _ = try reader.u32()
            _ = try reader.u32()
            _ = try reader.u32()
            _ = try reader.u32()
            let creation = try reader.u64()
            _ = try reader.u64()
            _ = try reader.u64()
            _ = try reader.u64()
            _ = try reader.u32()
            _ = try reader.u32()
            _ = try reader.u32()
            let shotMarkCount = Int(try reader.u32())
            guard shotMarkCount <= 4096 else { throw PTPIPError.malformed("Shot mark 数量异常") }
            try reader.skip(shotMarkCount)
            let fileCount = Int(try reader.u32())
            guard fileCount <= 256 else { throw PTPIPError.malformed("内容文件数量异常") }

            for _ in 0..<fileCount {
                let fileID = try reader.u16()
                try reader.skip(2)
                let pathLength = Int(try reader.u32())
                guard pathLength <= 16_384 else { throw PTPIPError.malformed("文件路径过长") }
                let pathData = try reader.bytes(pathLength)
                let path = String(data: pathData, encoding: .utf8)?
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\0")) ?? ""
                let fileFormat = try reader.u32()
                let fileSize = try reader.u64()
                try reader.skip(32)

                var width: UInt32 = 0
                var height: UInt32 = 0
                if try reader.u32() != 0 {
                    width = try reader.u32()
                    height = try reader.u32()
                }
                if try reader.u32() != 0 {
                    try reader.skip(19 * 4)
                }
                if try reader.u32() != 0 {
                    try reader.skip(4 * 4)
                }
                result.append(PTPContentFile(
                    slotNumber: slotNumber,
                    contentID: contentID,
                    fileID: fileID,
                    filePath: path,
                    fileFormat: fileFormat,
                    fileSize: fileSize,
                    capturedAt: creation > 0
                        ? Date(timeIntervalSince1970: TimeInterval(creation) / 1000)
                        : nil,
                    pixelWidth: width,
                    pixelHeight: height
                ))
            }
        }
        return result
    }
}

extension PTPObjectInfo {
    /// Capture text is retained even when a camera date string cannot be parsed as Date.
    var hasStrongIdentity: Bool { !filename.isEmpty && size > 0 && !captureIdentifier.isEmpty }

    var identityDiagnostic: String {
        "filename=\(String(reflecting: filename)) size=\(size) storage=\(String(format: "0x%08X", storage)) format=\(String(format: "0x%04X", format)) capture=\(String(reflecting: captureIdentifier)) dimensions=\(width)x\(height)"
    }

    func identityDifferences(from current: PTPObjectInfo) -> [String] {
        var differences: [String] = []
        if filename.isEmpty || current.filename.isEmpty || filename != current.filename { differences.append("文件名") }
        if size <= 0 || current.size <= 0 || size != current.size { differences.append("原图大小") }
        if format != 0, current.format != 0, format != current.format { differences.append("文件格式") }
        // Equivalent parsed timestamps may use different timezone spelling. A missing timestamp
        // must not erase an available identity field; two unavailable timestamps add no evidence.
        if captureIdentifier != current.captureIdentifier,
           capturedAt == nil || current.capturedAt == nil || capturedAt != current.capturedAt {
            differences.append("拍摄标识")
        }
        if width != 0, current.width != 0, width != current.width { differences.append("图像尺寸") }
        if height != 0, current.height != 0, height != current.height { differences.append("图像尺寸") }
        return differences
    }
}

/// One row from MTP GetObjectPropList (0x9805), reduced to fields used by the photo grid.
struct PTPListedObjectInfo: Sendable {
    let handle: UInt32
    let storage: UInt32?
    let format: UInt16?
    let size: Int64?
    let filename: String?
    let captureIdentifier: String?
    let width: UInt32?
    let height: UInt32?
}

extension PTPWire {
    static func objectInfo(from listed: PTPListedObjectInfo,
                           fallbackStorage: UInt32) -> PTPObjectInfo? {
        guard let filename = listed.filename, !filename.isEmpty else { return nil }
        return PTPObjectInfo(
            storage: listed.storage ?? fallbackStorage,
            format: listed.format ?? 0,
            size: listed.size ?? 0,
            thumbFormat: 0,
            thumbSize: 0,
            width: listed.width ?? 0,
            height: listed.height ?? 0,
            filename: filename,
            capturedAt: captureDate(from: listed.captureIdentifier ?? ""),
            captureIdentifier: listed.captureIdentifier ?? ""
        )
    }

    /// Parses the MTP Object Property List:
    /// count(u32), then repeated handle(u32), property(u16), type(u16), value.
    static func objectPropertyList(_ bytes: Data) throws -> [PTPListedObjectInfo] {
        var reader = PTPReader(data: bytes)
        let count = Int(try reader.u32())
        guard count <= 200_000 else { throw PTPIPError.malformed("对象属性记录数") }

        struct MutableRow {
            var storage: UInt32?
            var format: UInt16?
            var size: Int64?
            var filename: String?
            var capture: String?
            var width: UInt32?
            var height: UInt32?
        }
        var grouped: [UInt32: MutableRow] = [:]
        var order: [UInt32] = []
        for _ in 0..<count {
            let handle = try reader.u32()
            let property = try reader.u16()
            let type = try reader.u16()
            let value = try readPropertyValue(type, reader: &reader)
            if grouped[handle] == nil {
                grouped[handle] = MutableRow()
                order.append(handle)
            }
            switch property {
            case 0xDC01:
                if case .unsigned(let raw) = value { grouped[handle]?.storage = UInt32(clamping: raw) }
            case 0xDC02:
                if case .unsigned(let raw) = value { grouped[handle]?.format = UInt16(clamping: raw) }
            case 0xDC04:
                if case .unsigned(let raw) = value { grouped[handle]?.size = Int64(clamping: raw) }
            case 0xDC07:
                if case .string(let text) = value { grouped[handle]?.filename = text }
            case 0xDC08, 0xDC09:
                if case .string(let text) = value, !text.isEmpty { grouped[handle]?.capture = text }
            case 0xDC87:
                if case .unsigned(let raw) = value { grouped[handle]?.width = UInt32(clamping: raw) }
            case 0xDC88:
                if case .unsigned(let raw) = value { grouped[handle]?.height = UInt32(clamping: raw) }
            default:
                break
            }
        }
        guard reader.remaining == 0 else { throw PTPIPError.malformed("批量对象属性尾部长度") }
        return order.compactMap { handle in
            guard let row = grouped[handle] else { return nil }
            return PTPListedObjectInfo(handle: handle, storage: row.storage, format: row.format,
                                       size: row.size, filename: row.filename,
                                       captureIdentifier: row.capture, width: row.width, height: row.height)
        }
    }

    private enum ParsedPropertyValue {
        case unsigned(UInt64)
        case string(String)
        case other
    }

    private static func readPropertyValue(_ type: UInt16,
                                          reader: inout PTPReader) throws -> ParsedPropertyValue {
        switch type {
        case 0x0001, 0x0002:
            return .unsigned(try reader.integer(1))
        case 0x0003, 0x0004:
            return .unsigned(try reader.integer(2))
        case 0x0005, 0x0006:
            return .unsigned(try reader.integer(4))
        case 0x0007, 0x0008:
            return .unsigned(try reader.integer(8))
        case 0x0009, 0x000A:
            try reader.skip(16)
            return .other
        case 0xFFFF:
            return .string(try reader.ptpString())
        default:
            guard (type & 0x4000) != 0 else {
                throw PTPIPError.malformed("不支持的批量属性类型")
            }
            let elementType = type & ~UInt16(0x4000)
            let count = Int(try reader.u32())
            guard count <= 100_000 else { throw PTPIPError.malformed("批量属性数组长度") }
            for _ in 0..<count {
                _ = try readPropertyValue(elementType, reader: &reader)
            }
            return .other
        }
    }

    private static func captureDate(from value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyyMMdd'T'HHmmss.SSSZ", "yyyyMMdd'T'HHmmssZ",
                       "yyyyMMdd'T'HHmmss.SSS", "yyyyMMdd'T'HHmmss"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: value) { return date }
        }
        return nil
    }
}
