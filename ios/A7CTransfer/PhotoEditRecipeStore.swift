import Foundation

/// Small durable edit records. Preview pixels and imported originals remain in their own stores.
final class PhotoEditRecipeStore {
    static let sourceEncodingVersion = "explicit-input-encoding-v2"

    struct Recipe: Codable, Equatable {
        var presetID: String
        var exposure: Double
        var temperature: Double
        var tint: Double
        var inputEncoding: PhotoInputEncoding
        var sourceEncodingVersion: String

        init(presetID: String = "original", exposure: Double = 0, temperature: Double = 0,
             tint: Double = 0, inputEncoding: PhotoInputEncoding = .standard,
             sourceEncodingVersion: String = PhotoEditRecipeStore.sourceEncodingVersion) {
            self.presetID = presetID
            self.exposure = exposure
            self.temperature = temperature
            self.tint = tint
            self.inputEncoding = inputEncoding
            self.sourceEncodingVersion = sourceEncodingVersion
        }

        private enum CodingKeys: String, CodingKey {
            case presetID, exposure, temperature, tint, inputEncoding, sourceEncodingVersion
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            presetID = try values.decodeIfPresent(String.self, forKey: .presetID) ?? "original"
            exposure = try values.decodeIfPresent(Double.self, forKey: .exposure) ?? 0
            temperature = try values.decodeIfPresent(Double.self, forKey: .temperature) ?? 0
            tint = try values.decodeIfPresent(Double.self, forKey: .tint) ?? 0
            // Records from before explicit input selection always retain their ordinary-photo interpretation.
            inputEncoding = try values.decodeIfPresent(PhotoInputEncoding.self, forKey: .inputEncoding) ?? .standard
            sourceEncodingVersion = try values.decodeIfPresent(String.self, forKey: .sourceEncodingVersion) ?? "apple-sdr-srgb-v1"
        }
    }

    struct Preference: Codable, Equatable {
        var intensity: Double
        var saturation: Double
    }

    private struct Records: Codable {
        var recipes: [String: Recipe] = [:]
        var preferences: [String: Preference] = [:]
    }

    private let fileURL: URL
    private var records = Records()
    private(set) var loadError: Error?
    private var dirty = false

    init(directory: URL? = nil) {
        let directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PhotoEdits", isDirectory: true)
        fileURL = directory.appendingPathComponent("recipes-v1.json")
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do { records = try JSONDecoder().decode(Records.self, from: Data(contentsOf: fileURL)) }
        catch { loadError = error }
    }

    func recipe(for assetID: UUID, availablePresetIDs: Set<String>,
                defaultInputEncoding: PhotoInputEncoding = .standard) -> Recipe {
        guard var recipe = records.recipes[assetID.uuidString] else {
            return Recipe(inputEncoding: defaultInputEncoding)
        }
        let previous = recipe
        recipe.sourceEncodingVersion = Self.sourceEncodingVersion
        if !availablePresetIDs.contains(recipe.presetID) { recipe.presetID = "original" }
        recipe.exposure = Self.clamped(recipe.exposure, -2...2, fallback: 0)
        recipe.temperature = Self.clamped(recipe.temperature, -1500...1500, fallback: 0)
        recipe.tint = Self.clamped(recipe.tint, -30...30, fallback: 0)
        if recipe != previous {
            records.recipes[assetID.uuidString] = recipe
            dirty = true
        }
        return recipe
    }

    func preference(for presetID: String, defaultIntensity: Double) -> Preference {
        let value = records.preferences[presetID] ?? Preference(intensity: defaultIntensity, saturation: 1)
        return Preference(intensity: Self.clamped(value.intensity, 0...1, fallback: defaultIntensity),
                          saturation: Self.clamped(value.saturation, 0...2, fallback: 1))
    }

    func update(assetID: UUID, recipe: Recipe, preference: Preference) {
        guard records.recipes[assetID.uuidString] != recipe || records.preferences[recipe.presetID] != preference else { return }
        records.recipes[assetID.uuidString] = recipe
        records.preferences[recipe.presetID] = preference
        dirty = true
    }

    func remove(_ assetID: UUID) { if records.recipes.removeValue(forKey: assetID.uuidString) != nil { dirty = true } }

    func save() throws {
        guard dirty else { return }
        // Retain a malformed file for recovery instead of silently overwriting it.
        if loadError != nil, FileManager.default.fileExists(atPath: fileURL.path) {
            let backup = fileURL.deletingPathExtension().appendingPathExtension("corrupt-\(UUID().uuidString).json")
            try FileManager.default.moveItem(at: fileURL, to: backup)
            loadError = nil
        }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(records).write(to: fileURL, options: .atomic)
        dirty = false
    }

    private static func clamped(_ value: Double, _ bounds: ClosedRange<Double>, fallback: Double) -> Double {
        value.isFinite ? min(bounds.upperBound, max(bounds.lowerBound, value)) : fallback
    }
}
