import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreGraphics

/// A bounded, red-fastest 3D .cube table. The caller selects raw or sRGB semantics.
struct PhotoCubeLUT: Sendable {
    let dimension: Int
    let cubeData: Data
    let domainMin: SIMD3<Float>
    let domainMax: SIMD3<Float>
    private let hasCustomDomain: Bool
    private let renderingData: Data
    private let outputMinimum: SIMD3<Float>
    private let outputSpan: SIMD3<Float>

    enum LUTError: LocalizedError {
        case invalid(String)
        var errorDescription: String? {
            switch self { case .invalid(let reason): return "无法使用此 LUT：\(reason)" }
        }
    }

    // 65³ RGBA floats = 4.2 MiB. Bound text too, before decoding or tokenizing.
    private static let maximumTextBytes = 32 * 1024 * 1024

    init(contentsOf url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.maximumTextBytes + 1) ?? Data()
        guard data.count <= Self.maximumTextBytes,
              let text = String(data: data, encoding: .utf8) else {
            throw LUTError.invalid("文件过大或不是 UTF-8 文本")
        }
        try self.init(text: text)
    }

    init(text: String) throws {
        guard text.utf8.count <= Self.maximumTextBytes else {
            throw LUTError.invalid("文件超过 32 MiB 限制")
        }
        var size: Int?
        var minimum = SIMD3<Float>(repeating: 0)
        var maximum = SIMD3<Float>(repeating: 1)
        var seen = Set<String>()
        var samples: [Float] = []
        var rowCount = 0
        for (offset, raw) in text.split(whereSeparator: \.isNewline).enumerated() {
            // A quoted TITLE may contain '#'; only unquoted hashes start comments.
            var inQuotes = false
            var comment = raw.endIndex
            for index in raw.indices {
                if raw[index] == "\"" { inQuotes.toggle() }
                if raw[index] == "#", !inQuotes { comment = index; break }
            }
            let line = raw[..<comment]
            let tokens = line.split(whereSeparator: \.isWhitespace)
            guard let first = tokens.first else { continue }
            func fail(_ reason: String) -> LUTError { .invalid("第 \(offset + 1) 行：\(reason)") }
            func triple() throws -> SIMD3<Float> {
                guard tokens.count == 3,
                      let r = Float(tokens[0]), let g = Float(tokens[1]), let b = Float(tokens[2]),
                      r.isFinite, g.isFinite, b.isFinite else { throw fail("需要三个有限浮点数") }
                return SIMD3(r, g, b)
            }
            let directive = String(first)
            switch directive {
            case "LUT_1D_SIZE": throw fail("仅支持 3D LUT")
            case "TITLE", "LUT_3D_SIZE", "DOMAIN_MIN", "DOMAIN_MAX":
                guard rowCount == 0, seen.insert(directive).inserted else {
                    throw fail("重复或位置错误的 \(directive)")
                }
                switch directive {
                case "TITLE":
                    let title = line.trimmingCharacters(in: .whitespaces).dropFirst(first.count).trimmingCharacters(in: .whitespaces)
                    guard title.count >= 2, title.first == "\"", title.last == "\"" else {
                        throw fail("TITLE 必须用双引号包围")
                    }
                case "LUT_3D_SIZE":
                    guard tokens.count == 2, let n = Int(tokens[1]), (2...65).contains(n) else {
                        throw fail("LUT_3D_SIZE 必须为 2 至 65")
                    }
                    size = n
                    samples.reserveCapacity(n * n * n * 4)
                default:
                    guard tokens.count == 4,
                          let r = Float(tokens[1]), let g = Float(tokens[2]), let b = Float(tokens[3]),
                          r.isFinite, g.isFinite, b.isFinite else { throw fail("DOMAIN 需要三个有限浮点数") }
                    if directive == "DOMAIN_MIN" { minimum = SIMD3(r, g, b) }
                    else { maximum = SIMD3(r, g, b) }
                }
            default:
                guard let n = size else { throw fail("缺少 LUT_3D_SIZE 或未知指令") }
                guard rowCount < n * n * n else { throw fail("颜色行数过多") }
                let value = try triple()
                samples.append(contentsOf: [value.x, value.y, value.z, 1])
                rowCount += 1
            }
        }
        guard let size, rowCount == size * size * size else {
            throw LUTError.invalid("颜色行数与 LUT_3D_SIZE 不符")
        }
        let span = maximum - minimum
        guard span.x > 0, span.y > 0, span.z > 0,
              span.x.isFinite, span.y.isFinite, span.z.isFinite else {
            throw LUTError.invalid("DOMAIN_MAX 必须逐通道大于 DOMAIN_MIN")
        }
        dimension = size
        domainMin = minimum
        domainMax = maximum
        cubeData = samples.withUnsafeBytes { Data($0) }
        hasCustomDomain = minimum != SIMD3<Float>(repeating: 0) || maximum != SIMD3<Float>(repeating: 1)
        let scale = SIMD3<Float>(repeating: 1) / span
        let bias = -minimum * scale
        guard scale.x.isFinite, scale.y.isFinite, scale.z.isFinite,
              bias.x.isFinite, bias.y.isFinite, bias.z.isFinite else {
            throw LUTError.invalid("DOMAIN 范围无法有限归一化")
        }
        var low = SIMD3<Float>(repeating: 0)
        var high = SIMD3<Float>(repeating: 1)
        for index in stride(from: 0, to: samples.count, by: 4) {
            for channel in 0..<3 {
                low[channel] = min(low[channel], samples[index + channel])
                high[channel] = max(high[channel], samples[index + channel])
            }
        }
        outputMinimum = low
        outputSpan = high - low
        guard outputSpan.x.isFinite, outputSpan.y.isFinite, outputSpan.z.isFinite else {
            throw LUTError.invalid("输出范围过大")
        }
        // Core Image clamps table entries to 0...1. Store a reversible affine
        // encoding for rendering, retaining the original values in cubeData.
        if low == SIMD3<Float>(repeating: 0), high == SIMD3<Float>(repeating: 1) {
            renderingData = cubeData
        } else {
            for index in stride(from: 0, to: samples.count, by: 4) {
                for channel in 0..<3 {
                    samples[index + channel] = (samples[index + channel] - low[channel]) / outputSpan[channel]
                }
            }
            renderingData = samples.withUnsafeBytes { Data($0) }
        }
    }

    /// Apply numeric coordinates directly in CI's linear working space. The
    /// precomposed Log/standard resources already include all transfer functions.
    func applyRaw(to image: CIImage) throws -> CIImage {
        var input = image
        if hasCustomDomain {
            let scale = SIMD3<Float>(repeating: 1) / (domainMax - domainMin)
            input = try affine(input, scale: scale, bias: -domainMin * scale)
        }
        let filter = CIFilter.colorCube()
        filter.inputImage = input
        filter.cubeDimension = Float(dimension)
        filter.cubeData = renderingData
        filter.extrapolate = false
        guard var output = filter.outputImage else { throw LUTError.invalid("无法应用颜色立方体") }
        if outputMinimum != SIMD3<Float>(repeating: 0) || outputSpan != SIMD3<Float>(repeating: 1) {
            output = try affine(output, scale: outputSpan, bias: outputMinimum)
        }
        return output
    }

    private func affine(_ image: CIImage, scale: SIMD3<Float>, bias: SIMD3<Float>) throws -> CIImage {
        let matrix = CIFilter.colorMatrix()
        matrix.inputImage = image
        matrix.rVector = CIVector(x: CGFloat(scale.x), y: 0, z: 0, w: 0)
        matrix.gVector = CIVector(x: 0, y: CGFloat(scale.y), z: 0, w: 0)
        matrix.bVector = CIVector(x: 0, y: 0, z: CGFloat(scale.z), w: 0)
        matrix.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        matrix.biasVector = CIVector(x: CGFloat(bias.x), y: CGFloat(bias.y), z: CGFloat(bias.z), w: 0)
        guard let output = matrix.outputImage else { throw LUTError.invalid("无法执行颜色归一化") }
        return output
    }

    func apply(to image: CIImage, in colorSpace: CGColorSpace) throws -> CIImage {
        guard colorSpace.name == CGColorSpace.sRGB else {
            throw LUTError.invalid("此 LUT 仅接受明确的 sRGB 色彩空间")
        }
        guard let extendedSRGB = CGColorSpace(name: CGColorSpace.extendedSRGB) else {
            throw LUTError.invalid("无法建立扩展 sRGB")
        }
        var input = image
        if hasCustomDomain {
            // Explicitly convert before the matrix: default CI working values
            // are linear light, whereas .cube DOMAIN coordinates are encoded sRGB.
            guard let encoded = image.matchedFromWorkingSpace(to: extendedSRGB) else {
                throw LUTError.invalid("无法转换到 sRGB")
            }
            let scale = SIMD3<Float>(repeating: 1) / (domainMax - domainMin)
            let normalized = try affine(encoded, scale: scale, bias: -domainMin * scale)
            guard let working = normalized.matchedToWorkingSpace(from: extendedSRGB) else {
                throw LUTError.invalid("无法转换归一化颜色")
            }
            input = working
        }
        let filter = CIFilter.colorCubeWithColorSpace()
        filter.inputImage = input
        filter.cubeDimension = Float(dimension)
        filter.cubeData = renderingData
        filter.colorSpace = colorSpace
        filter.extrapolate = false
        guard var output = filter.outputImage else { throw LUTError.invalid("无法应用颜色立方体") }
        if outputMinimum != SIMD3<Float>(repeating: 0) || outputSpan != SIMD3<Float>(repeating: 1) {
            guard let encoded = output.matchedFromWorkingSpace(to: extendedSRGB) else {
                throw LUTError.invalid("无法转换 LUT 输出")
            }
            let restored = try affine(encoded, scale: outputSpan, bias: outputMinimum)
            guard let working = restored.matchedToWorkingSpace(from: extendedSRGB) else {
                throw LUTError.invalid("无法恢复 LUT 输出范围")
            }
            output = working
        }
        return output
    }
}

/// Parsed LUT tables are expensive and immutable. Share them across editor instances and
/// coalesce concurrent requests so the text resources are parsed at most once per launch.
actor PhotoLUTCache {
    static let shared = PhotoLUTCache()
    static let slogPreloadNames = [
        "log-base",
        "log-fuji-chrome",
        "log-fuji-neg",
        "log-fl2",
        "log-fl3",
        "log-resolve-cine-plus-709",
        "log-resolve-kodak-2383",
        "log-resolve-fuji-3513di"
    ]

    private var values: [String: PhotoCubeLUT] = [:]
    private var inFlight: [String: Task<PhotoCubeLUT, Error>] = [:]

    func lut(named name: String) async throws -> PhotoCubeLUT {
        if let cached = values[name] { return cached }
        if let existing = inFlight[name] { return try await existing.value }
        guard let url = Bundle.main.url(forResource: name, withExtension: "cube", subdirectory: "LUTs")
            ?? Bundle.main.url(forResource: name, withExtension: "cube") else {
            throw PhotoEditingError.missingLUT(name)
        }
        let task = Task.detached(priority: .userInitiated) {
            try PhotoCubeLUT(contentsOf: url)
        }
        inFlight[name] = task
        do {
            let value = try await task.value
            values[name] = value
            inFlight[name] = nil
            return value
        } catch {
            inFlight[name] = nil
            throw error
        }
    }

    /// Parse a small number of LUTs in parallel without blocking app navigation.
    func preload(_ names: [String]) async {
        let missing = names.filter { values[$0] == nil }
        guard !missing.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            var iterator = missing.makeIterator()
            var active = 0
            for _ in 0..<min(3, missing.count) {
                guard let name = iterator.next() else { break }
                group.addTask {
                    _ = try? await self.lut(named: name)
                }
                active += 1
            }
            while active > 0 {
                await group.next()
                active -= 1
                if let name = iterator.next() {
                    group.addTask {
                        _ = try? await self.lut(named: name)
                    }
                    active += 1
                }
            }
        }
    }
}
