import Foundation
import CoreImage
import CoreMedia
import CoreVideo
import VideoToolbox

/// Explicit 10-bit 4:2:2 encoding. No silent 4:2:0 fallback is permitted.
enum HEIF422Encoder {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
    private final class Output: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Result<(Data, Data), Error>?
        func set(_ result: Result<(Data, Data), Error>) {
            lock.lock(); defer { lock.unlock() }; stored = result
        }
        func get() -> Result<(Data, Data), Error>? {
            lock.lock(); defer { lock.unlock() }; return stored
        }
    }
    private static func check(_ status: OSStatus, _ action: String) throws {
        guard status == noErr else { throw Failure(message: "10位4:2:2导出失败：\(action)（\(status)）。此设备或照片尺寸可能不支持该编码。") }
    }
    private static func cancellationCheck() throws {
        if Task<Never, Never>.isCancelled { throw CancellationError() }
    }
    static func encode(image: CIImage, context: CIContext, colorSpace: CGColorSpace, quality: Double) throws -> Data {
        try cancellationCheck()
        let bounds = image.extent.integral
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0,
              bounds.width <= Double(Int32.max), bounds.height <= Double(Int32.max), quality.isFinite else {
            throw Failure(message: "照片尺寸或导出质量无效。")
        }
        let width = Int(bounds.width), height = Int(bounds.height)
        guard width % 2 == 0 else { throw Failure(message: "10位4:2:2导出需要偶数像素宽度。") }
        let isP3 = colorSpace.name == CGColorSpace.displayP3
        guard isP3 || colorSpace.name == CGColorSpace.sRGB else {
            throw Failure(message: "10位4:2:2导出目前支持sRGB或Display P3色彩空间。")
        }
        let primaries = isP3 ? kCVImageBufferColorPrimaries_P3_D65 : kCVImageBufferColorPrimaries_ITU_R_709_2
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let output = Output()
        var session: VTCompressionSession?
        let callback: VTCompressionOutputCallback = { refcon, _, status, _, sample in
            guard let refcon else { return }
            let output = Unmanaged<Output>.fromOpaque(refcon).takeUnretainedValue()
            do {
                try HEIF422Encoder.check(status, "编码回调")
                guard let sample, let desc = CMSampleBufferGetFormatDescription(sample),
                      let block = CMSampleBufferGetDataBuffer(sample),
                      let atoms = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
                      let config = atoms["hvcC"] as? Data else {
                    throw Failure(message: "编码器没有返回HEVC图像及配置。")
                }
                let bytes = [UInt8](config)
                guard bytes.count >= 23, bytes[16] & 3 == 2, bytes[17] & 7 == 2, bytes[18] & 7 == 2 else {
                    throw Failure(message: "编码结果不是真正的10位4:2:2，已停止导出。")
                }
                var data = Data(count: CMBlockBufferGetDataLength(block))
                let length = data.count
                try data.withUnsafeMutableBytes { raw in
                    try HEIF422Encoder.check(CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!), "读取编码结果")
                }
                output.set(.success((config, data)))
            } catch { output.set(.failure(error)) }
        }
        try check(VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC, encoderSpecification: nil, imageBufferAttributes: attrs as CFDictionary, compressedDataAllocator: nil, outputCallback: callback, refcon: Unmanaged.passUnretained(output).toOpaque(), compressionSessionOut: &session), "建立编码器")
        guard let session else { throw Failure(message: "无法建立10位4:2:2编码器。") }
        defer { VTCompressionSessionInvalidate(session); withExtendedLifetime(output) {} }
        try check(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main42210_AutoLevel), "设置Main42210")
        try check(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse), "设置单帧编码")
        try check(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: NSNumber(value: min(1, max(0, quality)))), "设置导出质量")
        try check(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ColorPrimaries, value: primaries), "设置色彩原色")
        try check(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_sRGB), "设置色调曲线")
        try check(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2), "设置色彩矩阵")
        try check(VTCompressionSessionPrepareToEncodeFrames(session), "准备编码")
        try cancellationCheck()
        var pixel: CVPixelBuffer?
        try check(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, attrs as CFDictionary, &pixel), "分配10位4:2:2图像")
        guard let pixel else { throw Failure(message: "无法分配10位4:2:2图像内存。") }
        CVBufferSetAttachment(pixel, kCVImageBufferColorPrimariesKey, primaries, .shouldPropagate)
        CVBufferSetAttachment(pixel, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        CVBufferSetAttachment(pixel, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        let translated = image.transformed(by: CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
        context.render(translated, to: pixel, bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: colorSpace)
        try cancellationCheck()
        try check(VTCompressionSessionEncodeFrame(session, imageBuffer: pixel, presentationTimeStamp: .zero, duration: CMTime(value: 1, timescale: 1), frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary, sourceFrameRefcon: nil, infoFlagsOut: nil), "编码照片")
        try check(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid), "完成编码")
        try cancellationCheck()
        guard let result = output.get() else { throw Failure(message: "编码器未返回照片。") }
        let (config, sample) = try result.get()
        return try container(config: config, sample: sample, width: width, height: height, p3: isP3)
    }
    private static func u16(_ n: Int) -> Data { var v = UInt16(n).bigEndian; return Data(bytes: &v, count: 2) }
    private static func u32(_ n: Int) -> Data { var v = UInt32(n).bigEndian; return Data(bytes: &v, count: 4) }
    private static func box(_ type: String, _ data: Data) -> Data { u32(data.count + 8) + Data(type.utf8) + data }
    private static func full(_ type: String, _ version: UInt8, _ data: Data) -> Data { box(type, Data([version, 0, 0, 0]) + data) }
    private static func full(_ type: String, _ data: Data) -> Data { full(type, 0, data) }
    private static func container(config: Data, sample: Data, width: Int, height: Int, p3: Bool) throws -> Data {
        guard sample.count < Int(UInt32.max) - 4096 else { throw Failure(message: "编码照片超过HEIF文件大小限制。") }
        let ftyp = box("ftyp", Data("heix".utf8) + u32(0) + Data("mif1heix".utf8))
        let hdlr = full("hdlr", u32(0) + Data("pict".utf8) + Data(repeating: 0, count: 13))
        let pitm = full("pitm", u16(1))
        let infe = full("infe", 2, u16(1) + u16(0) + Data("hvc1Image\0".utf8))
        let iinf = full("iinf", u16(1) + infe)
        let ispe = full("ispe", u32(width) + u32(height))
        let pixi = full("pixi", Data([3, 10, 10, 10]))
        let colr = box("colr", Data("nclx".utf8) + u16(p3 ? 12 : 1) + u16(13) + u16(1) + Data([0]))
        let ipco = box("ipco", box("hvcC", config) + ispe + pixi + colr)
        let ipma = full("ipma", u32(1) + u16(1) + Data([4, 0x81, 0x82, 0x83, 0x84]))
        let iprp = box("iprp", ipco + ipma)
        func meta(_ offset: Int) -> Data {
            let iloc = full("iloc", Data([0x44, 0]) + u16(1) + u16(1) + u16(0) + u16(1) + u32(offset) + u32(sample.count))
            return full("meta", hdlr + pitm + iloc + iinf + iprp)
        }
        let metadata = meta(ftyp.count + meta(0).count + 8)
        return ftyp + metadata + box("mdat", sample)
    }
}
