import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import UniformTypeIdentifiers

struct PhotoPreset: Identifiable, Sendable, Hashable {
    let id: String
    let name: String
    let family: String
    let resourceName: String?
    let sourceName: String
    let inputColorSpace: String
    let defaultIntensity: Double
    let sourceURL: String?

    var requiresSonyST: Bool { false }

    static let builtIn: [PhotoPreset] = [
        .init(id: "original", name: "基础还原", family: "基础", resourceName: nil,
              sourceName: "输入模式对应的基础还原", inputColorSpace: "linear sRGB", defaultIntensity: 1, sourceURL: nil),
        look("log_fuji_chrome", "C.CHROME", "富士", "fuji-chrome"),
        look("log_fuji_neg", "C.NEG.", "富士", "fuji-neg"),
        look("log_fl2", "FL2", "Sony", "fl2"),
        look("log_fl3", "FL3", "Sony", "fl3"),
        look("log_resolve_cine_plus_709", "Sony Cine+709", "Sony", "resolve-cine-plus-709"),
        look("log_resolve_kodak_2383", "Resolve Kodak 2383", "印片", "resolve-kodak-2383"),
        look("log_resolve_fuji_3513di", "Resolve Fujifilm 3513DI", "印片", "resolve-fuji-3513di")
    ]

    private static func look(_ id: String, _ name: String, _ family: String,
                             _ resource: String) -> PhotoPreset {
        let sourceName: String
        let sourceURL: String
        if resource.hasPrefix("fuji-") {
            sourceName = "富士官方 · F-Log2 适配"
            sourceURL = "https://www.fujifilm-x.com/en-us/support/download/lut/"
        } else if resource.hasPrefix("resolve-") {
            sourceName = "DaVinci Resolve 自带 · 个人测试"
            sourceURL = "https://www.blackmagicdesign.com/products/davinciresolve/"
        } else if resource == "fl2" || resource == "fl3" {
            sourceName = "A7C2 六场景 ST→FL 显示域拟合"
            sourceURL = "https://github.com/QAQLeonard/a7c2-fl23-research"
        } else if resource.hasPrefix("kodak-") {
            sourceName = "Juan Melara · Cineon 印片模拟"
            sourceURL = "https://juanmelara.com.au/blog/print-film-emulation-luts-for-download"
        } else if resource.hasPrefix("sony-fl") || resource.hasPrefix("ricoh-") {
            sourceName = "A7C2 第三方 DCP · LookTable 近似"
            sourceURL = "https://github.com/QAQLeonard/a7c2-fl23-research"
        } else {
            sourceName = "Sony 官方" + (resource == "s709" ? " · 轻微去绿" : "")
            sourceURL = "https://pro.sony/en_ME/technology/professional-video-lut-look-up-table"
        }
        return .init(id: id, name: name, family: family, resourceName: resource,
              sourceName: sourceName,
              inputColorSpace: "linear sRGB", defaultIntensity: 1,
              sourceURL: sourceURL)
    }
}

enum PhotoInputEncoding: String, Codable, CaseIterable, Identifiable, Sendable {
    case slog3
    case standard

    var id: String { rawValue }
    var name: String {
        switch self {
        case .slog3: return "S-Log3 / S-Gamut3.Cine"
        case .standard: return "普通 JPG / HIF"
        }
    }
}

struct PhotoRenderResult: Sendable {
    let data: Data
    let width: Int
    let height: Int
}

enum PhotoRenderEncoding: Sendable {
    case previewJPEG
    case exportHEIF
}

enum PhotoEditingError: LocalizedError {
    case unreadableImage
    case rawEditingUnsupported
    case renderingFailed
    case invalidTarget
    case missingLUT(String)
    case unsupportedLUTInput(String)

    var errorDescription: String? {
        switch self {
        case .unreadableImage: return "无法解码这张原图，请确认文件完整且格式受系统支持。"
        case .rawEditingUnsupported: return "App 内调色只处理 S-Log3 HIF/JPG。RAW 原图仍可传输和保存，请在你常用的 RAW 软件中自行调色。"
        case .renderingFailed: return "照片处理失败，请重试或选择另一张原图。"
        case .invalidTarget: return "照片预览尺寸无效。"
        case .missingLUT(let name): return "预设资源缺失：\(name)，请重新安装完整版本。"
        case .unsupportedLUTInput(let space): return "此 LUT 输入尚未支持：\(space)。"
        }
    }
}

/// The base rendition and LUT stage have independent, bounded caches.
/// All UI previews, comparison images, thumbnails and exports use this same pipeline.
actor PhotoEditingEngine {
    static let sourceEncodingVersion = "log-v1"
    private let workingSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private let outputSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let context: CIContext
    private let resourceDirectory: URL?
    private var luts: [String: PhotoCubeLUT] = [:]
    private var mainPreview: (key: DecodeKey, image: CIImage)?
    private var smallPreview: (key: DecodeKey, image: CIImage)?
    private var decodeCount = 0
    private var cacheHits = 0

    private struct DecodeKey: Equatable {
        let url: URL
        let target: Int
        let modificationDate: Date?
        let size: Int?
        let inputEncoding: PhotoInputEncoding

        func canServe(_ other: DecodeKey) -> Bool {
            url == other.url && modificationDate == other.modificationDate && size == other.size &&
            inputEncoding == other.inputEncoding &&
            target >= other.target
        }
    }

    init(resourceDirectory: URL? = nil) {
        self.resourceDirectory = resourceDirectory
        context = CIContext(options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
            .workingFormat: CIFormat.RGBAh,
            .cacheIntermediates: false
        ])
    }

    func diagnosticSummary() -> [String: Int] {
        [
            "baseDecodeCount": decodeCount,
            "baseCacheHits": cacheHits,
            "loadedLUTCount": luts.count,
            "normalizerCount": 0
        ]
    }

    func render(source: URL, preset: PhotoPreset, intensity: Double,
                exposure: Double, maxPixel: Int?, temperature: Double = 0,
                tint: Double = 0, saturation: Double = 1,
                encoding: PhotoRenderEncoding = .previewJPEG,
                inputEncoding: PhotoInputEncoding = .standard) async throws -> PhotoRenderResult {
        try Task.checkCancellation()
        if let maxPixel, maxPixel < 1 { throw PhotoEditingError.invalidTarget }
        let ev = finite(exposure, fallback: 0, range: -2...2)
        let kelvin = finite(temperature, fallback: 0, range: -1500...1500)
        let tint = finite(tint, fallback: 0, range: -30...30)
        let amount = finite(intensity, fallback: 0, range: 0...1)
        let saturation = finite(saturation, fallback: 1, range: 0...2)
        let baseLUT = inputEncoding == .slog3 ? try await loadLUT("log-base") : nil
        let styleLUT: PhotoCubeLUT?
        if let resource = preset.resourceName, amount > 0 {
            let prefix = inputEncoding == .slog3 ? "log-" : "standard-"
            styleLUT = try await loadLUT(prefix + resource)
        } else {
            styleLUT = nil
        }
        return try autoreleasepool {
            let input = try baseline(source: source, maxPixel: maxPixel, inputEncoding: inputEncoding)
            try Task.checkCancellation()
            // Untagged Log code values enter CI unchanged. Both cube families emit
            // linear sRGB, so interpolation and all controls share one working space.
            let base = try baseLUT?.applyRaw(to: input) ?? input
            var result = base
            if let styleLUT {
                let styled = try styleLUT.applyRaw(to: input)
                result = amount == 1 ? styled : base.applyingFilter("CIDissolveTransition", parameters: [
                    kCIInputTargetImageKey: styled, kCIInputTimeKey: amount
                ])
            }
            if ev != 0 {
                result = result.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: ev])
            }
            if kelvin != 0 || tint != 0 {
                result = result.applyingFilter("CITemperatureAndTint", parameters: [
                    "inputNeutral": CIVector(x: 6500, y: 0),
                    "inputTargetNeutral": CIVector(x: 6500 + kelvin, y: tint)
                ])
            }
            if saturation != 1 {
                result = result.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: saturation])
            }
            result = result.cropped(to: base.extent)
            try Task.checkCancellation()
            let data: Data?
            switch encoding {
            case .previewJPEG:
                data = context.jpegRepresentation(of: result, colorSpace: outputSpace, options: [
                    kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.94
                ])
            case .exportHEIF:
                data = try HEIF422Encoder.encode(image: result, context: context,
                                                 colorSpace: outputSpace, quality: 0.85)
            }
            guard let data else { throw PhotoEditingError.renderingFailed }
            try Task.checkCancellation()
            return PhotoRenderResult(data: data, width: Int(result.extent.width), height: Int(result.extent.height))
        }
    }

    private func loadLUT(_ name: String) async throws -> PhotoCubeLUT {
        if let cached = luts[name] { return cached }
        let lut: PhotoCubeLUT
        if let resourceDirectory {
            let url = resourceDirectory.appendingPathComponent(name).appendingPathExtension("cube")
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw PhotoEditingError.missingLUT(name)
            }
            lut = try PhotoCubeLUT(contentsOf: url)
        } else {
            lut = try await PhotoLUTCache.shared.lut(named: name)
        }
        luts[name] = lut // The built-in resource catalog bounds this cache.
        return lut
    }

    private func baseline(source: URL, maxPixel: Int?, inputEncoding: PhotoInputEncoding) throws -> CIImage {
        let info = try? source.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let key = DecodeKey(url: source.standardizedFileURL, target: maxPixel ?? 0,
                            modificationDate: info?.contentModificationDate, size: info?.fileSize,
                            inputEncoding: inputEncoding)
        if let maxPixel {
            if let cached = mainPreview, cached.key.canServe(key) {
                cacheHits += 1
                return resized(cached.image, maxPixel: maxPixel)
            }
            if let cached = smallPreview, cached.key.canServe(key) {
                cacheHits += 1
                return resized(cached.image, maxPixel: maxPixel)
            }
            if mainPreview?.key.url != key.url { mainPreview = nil; smallPreview = nil }
        } else {
            // Full-size output is never retained between exports.
            mainPreview = nil
            smallPreview = nil
        }
        try Task.checkCancellation()
        let imageSource = CGImageSourceCreateWithURL(source as CFURL, nil)
        let typeID = imageSource.flatMap { CGImageSourceGetType($0) } as String?
        let isRAW = typeID.flatMap(UTType.init)?.conforms(to: .rawImage) == true ||
            ["arw", "dng", "cr2", "cr3", "nef", "raf", "rw2", "orf", "pef", "srw"].contains(source.pathExtension.lowercased())
        guard !isRAW else { throw PhotoEditingError.rawEditingUnsupported }
        decodeCount += 1
        let decoded: CIImage
        if inputEncoding == .slog3 {
            // ImageIO decodes the container without applying its ICC profile. CI
            // receives code values with color management explicitly disabled.
            guard let imageSource,
                  let bitmap = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else {
                throw PhotoEditingError.unreadableImage
            }
            let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as NSDictionary?
            let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.int32Value ?? 1
            decoded = CIImage(cgImage: bitmap, options: [.colorSpace: NSNull()])
                .oriented(forExifOrientation: orientation)
        } else {
            guard let output = CIImage(contentsOf: source, options: [
                .applyOrientationProperty: true, .toneMapHDRtoSDR: true, .expandToHDR: false
            ]) else { throw PhotoEditingError.unreadableImage }
            decoded = output
        }
        let extent = decoded.extent
        guard !extent.isEmpty, !extent.isInfinite, extent.width.isFinite, extent.height.isFinite else {
            throw PhotoEditingError.unreadableImage
        }
        var scaled = decoded.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        if let maxPixel { scaled = resized(scaled, maxPixel: maxPixel) }
        let bounds = CGRect(x: 0, y: 0, width: max(1, floor(scaled.extent.width)), height: max(1, floor(scaled.extent.height)))
        scaled = scaled.cropped(to: bounds)
        if let maxPixel {
            try Task.checkCancellation()
            guard let bitmap = context.createCGImage(scaled, from: bounds, format: .RGBAh, colorSpace: workingSpace) else {
                throw PhotoEditingError.renderingFailed
            }
            try Task.checkCancellation()
            // Linear-space storage is a numeric container for Log code values;
            // suppress its profile on re-entry so no transfer function is applied.
            let materialized = inputEncoding == .slog3
                ? CIImage(cgImage: bitmap, options: [.colorSpace: NSNull()])
                : CIImage(cgImage: bitmap)
            if maxPixel >= 360 { mainPreview = (key, materialized) }
            else { smallPreview = (key, materialized) }
            return materialized
        }
        return scaled
    }

    private func resized(_ image: CIImage, maxPixel: Int) -> CIImage {
        let factor = min(1, CGFloat(maxPixel) / max(image.extent.width, image.extent.height))
        let scaled = factor < 1 ? image.applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: factor, kCIInputAspectRatioKey: 1
        ]) : image
        return scaled.cropped(to: CGRect(x: 0, y: 0, width: max(1, floor(scaled.extent.width)),
                                         height: max(1, floor(scaled.extent.height))))
    }

    private func finite(_ value: Double, fallback: Double, range: ClosedRange<Double>) -> Double {
        value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
    }
}
