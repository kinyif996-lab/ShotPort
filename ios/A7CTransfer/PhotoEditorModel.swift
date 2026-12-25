import Combine
import Foundation
import UniformTypeIdentifiers
import UIKit

@MainActor
final class PhotoEditorModel: ObservableObject {
    @Published private(set) var selectedAsset: ImportedAsset?
    @Published private(set) var selectedPreset = PhotoPreset.builtIn[0]
    @Published private(set) var inputEncoding: PhotoInputEncoding = .standard
    @Published private(set) var intensity = 0.8
    @Published private(set) var exposure = 0.0
    @Published private(set) var temperature = 0.0
    @Published private(set) var tint = 0.0
    @Published private(set) var saturation = 1.0
    @Published private(set) var preview: UIImage?
    @Published private(set) var originalPreview: UIImage?
    @Published private(set) var presetThumbnails: [String: UIImage] = [:]
    @Published private(set) var isProcessing = false
    @Published private(set) var isExporting = false
    @Published private(set) var isImporting = false
    @Published var status = ""
    @Published var errorMessage: String?

    let store: ImportedAssetStore
    private let engine = PhotoEditingEngine()
    private let recipes = PhotoEditRecipeStore()
    private var persistenceTask: Task<Void, Never>?
    private struct Snapshot {
        let preset: PhotoPreset
        let inputEncoding: PhotoInputEncoding
        let intensity: Double
        let exposure: Double
        let temperature: Double
        let tint: Double
        let saturation: Double
    }
    private struct BaselineKey: Equatable {
        let assetID: UUID
        let inputEncoding: PhotoInputEncoding
        let exposure: Double
        let temperature: Double
        let tint: Double
    }
    private var baselineKey: BaselineKey?
    private var snapshot: Snapshot {
        Snapshot(preset: selectedPreset, inputEncoding: inputEncoding, intensity: intensity, exposure: exposure,
                 temperature: temperature, tint: tint, saturation: saturation)
    }
    private var previewTask: Task<Void, Never>?
    private var thumbnailTask: Task<Void, Never>?
    private var revision = UUID()
    private var assetRevision = UUID()

    init(store: ImportedAssetStore) { self.store = store }

    func select(_ asset: ImportedAsset) {
        guard !isExporting else { return }
        guard !asset.isRAW else {
            report(PhotoEditingError.rawEditingUnsupported)
            return
        }
        flushRecipe()
        thumbnailTask?.cancel()
        thumbnailTask = nil
        assetRevision = UUID()
        selectedAsset = asset
        let defaultInputEncoding: PhotoInputEncoding = URL(fileURLWithPath: asset.filename).pathExtension.lowercased() == "hif" ? .slog3 : .standard
        let recipe = recipes.recipe(for: asset.id, availablePresetIDs: Set(PhotoPreset.builtIn.map(\.id)),
                                    defaultInputEncoding: defaultInputEncoding)
        inputEncoding = recipe.inputEncoding
        selectedPreset = PhotoPreset.builtIn.first { $0.id == recipe.presetID } ?? PhotoPreset.builtIn[0]
        let preference = recipes.preference(for: selectedPreset.id, defaultIntensity: selectedPreset.defaultIntensity)
        intensity = preference.intensity
        saturation = preference.saturation
        exposure = recipe.exposure
        temperature = recipe.temperature
        tint = recipe.tint
        baselineKey = nil
        preview = store.preview(for: asset).flatMap(UIImage.init(data:))
        originalPreview = nil
        presetThumbnails = [:]
        schedulePreview()
    }

    func selectPreset(_ preset: PhotoPreset) {
        guard !isExporting, selectedPreset != preset else { return }
        rememberRecipe()
        selectedPreset = preset
        let preference = recipes.preference(for: preset.id, defaultIntensity: preset.defaultIntensity)
        intensity = preference.intensity
        saturation = preference.saturation
        schedulePreview()
    }

    func setInputEncoding(_ value: PhotoInputEncoding) {
        guard !isExporting, inputEncoding != value else { return }
        inputEncoding = value
        assetRevision = UUID()
        thumbnailTask?.cancel()
        thumbnailTask = nil
        presetThumbnails = [:]
        baselineKey = nil
        originalPreview = nil
        preview = nil
        schedulePreview()
    }

    func setIntensity(_ value: Double) {
        guard !isExporting else { return }
        intensity = value
        schedulePreview()
    }

    func setExposure(_ value: Double) {
        guard !isExporting else { return }
        exposure = value
        schedulePreview()
    }

    func setTemperature(_ value: Double) {
        guard !isExporting else { return }
        temperature = value
        schedulePreview()
    }

    func setTint(_ value: Double) {
        guard !isExporting else { return }
        tint = value
        schedulePreview()
    }

    func setSaturation(_ value: Double) {
        guard !isExporting else { return }
        saturation = value
        schedulePreview()
    }

    private func rememberRecipe() {
        guard let asset = selectedAsset else { return }
        recipes.update(assetID: asset.id,
                       recipe: .init(presetID: selectedPreset.id, exposure: exposure, temperature: temperature, tint: tint, inputEncoding: inputEncoding),
                       preference: .init(intensity: intensity, saturation: saturation))
    }

    private func flushRecipe() {
        persistenceTask?.cancel()
        rememberRecipe()
        do { try recipes.save() } catch { report(error) }
    }

    private func schedulePreview() {
        rememberRecipe()
        persistenceTask?.cancel()
        persistenceTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard let self else { return }
            do { try self.recipes.save() } catch { self.report(error) }
        }
        previewTask?.cancel()
        let request = UUID()
        revision = request
        guard let asset = selectedAsset else { return }
        let source: URL
        do { source = try store.originalURL(for: asset) } catch { report(error); return }
        let edit = snapshot
        let assetRequest = assetRevision
        let baseKey = BaselineKey(assetID: asset.id, inputEncoding: edit.inputEncoding, exposure: edit.exposure, temperature: edit.temperature, tint: edit.tint)
        if baselineKey != baseKey { originalPreview = nil }
        isProcessing = true
        status = "正在生成预览"
        previewTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(for: .milliseconds(80))
                let result = try await self.engine.render(source: source, preset: edit.preset,
                                                          intensity: edit.intensity, exposure: edit.exposure, maxPixel: 1200,
                                                          temperature: edit.temperature, tint: edit.tint, saturation: edit.saturation,
                                                          inputEncoding: edit.inputEncoding)
                try Task.checkCancellation()
                guard self.revision == request, self.assetRevision == assetRequest else { return }
                guard let image = UIImage(data: result.data) else { throw PhotoEditingError.renderingFailed }
                self.preview = image
                if self.thumbnailTask == nil {
                    self.startPresetThumbnails(
                        source: source,
                        assetRequest: assetRequest,
                        inputEncoding: edit.inputEncoding
                    )
                }
                if edit.preset.id == "original" || edit.intensity == 0 {
                    self.originalPreview = image
                    self.baselineKey = baseKey
                }
                if self.baselineKey != baseKey || self.originalPreview == nil {
                    let baseline = try await self.engine.render(source: source, preset: PhotoPreset.builtIn[0],
                                                               intensity: 0, exposure: edit.exposure, maxPixel: 1200,
                                                               temperature: edit.temperature, tint: edit.tint, saturation: 1,
                                                               inputEncoding: edit.inputEncoding)
                    try Task.checkCancellation()
                    guard self.revision == request, self.assetRevision == assetRequest else { return }
                    self.originalPreview = UIImage(data: baseline.data)
                    self.baselineKey = baseKey
                }
                self.status = "\(asset.filename) · \(edit.preset.name)"
                self.isProcessing = false
            } catch is CancellationError {
                return
            } catch {
                guard self.revision == request, self.assetRevision == assetRequest else { return }
                self.isProcessing = false
                self.status = "预览生成失败"
                self.preview = nil
                self.originalPreview = nil
                self.report(error)
            }
        }
    }

    private func startPresetThumbnails(source: URL, assetRequest: UUID, inputEncoding: PhotoInputEncoding) {
        thumbnailTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            for preset in PhotoPreset.builtIn {
                if self.presetThumbnails[preset.id] != nil { continue }
                do {
                    try Task.checkCancellation()
                    let result = try await self.engine.render(source: source, preset: preset,
                                                              intensity: preset.defaultIntensity, exposure: 0, maxPixel: 180,
                                                              inputEncoding: inputEncoding)
                    try Task.checkCancellation()
                    guard self.assetRevision == assetRequest else { return }
                    if let image = UIImage(data: result.data) { self.presetThumbnails[preset.id] = image }
                    await Task.yield()
                } catch { return }
            }
        }
    }

    func importFile(_ source: URL) async {
        guard !isImporting, !isExporting else { return }
        if Self.isRAW(source) {
            report(PhotoEditingError.rawEditingUnsupported)
            return
        }
        isImporting = true
        status = "正在添加原图"
        defer { isImporting = false }
        do {
            // External files may be large or on iCloud; copy without blocking the interface.
            let staged = try await Task.detached(priority: .userInitiated) {
                let access = source.startAccessingSecurityScopedResource()
                defer { if access { source.stopAccessingSecurityScopedResource() } }
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("EditorImport-" + UUID().uuidString)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let url = folder.appendingPathComponent(source.lastPathComponent)
                do { try FileManager.default.copyItem(at: source, to: url) }
                catch { try? FileManager.default.removeItem(at: folder); throw error }
                return url
            }.value
            defer { try? FileManager.default.removeItem(at: staged.deletingLastPathComponent()) }
            let asset = try store.commitDownloadedFile(at: staged, filename: source.lastPathComponent,
                                                       capturedAt: nil, preview: nil)
            select(asset)
        } catch { report(error) }
    }

    func exportHEIF() async {
        guard !isExporting, !isImporting, let asset = selectedAsset else { return }
        flushRecipe()
        isExporting = true
        previewTask?.cancel()
        thumbnailTask?.cancel()
        thumbnailTask = nil
        isProcessing = false
        status = "正在导出全尺寸照片"
        let edit = snapshot
        defer {
            isExporting = false
            if let source = try? store.originalURL(for: asset) {
                startPresetThumbnails(source: source, assetRequest: assetRevision, inputEncoding: edit.inputEncoding)
            }
        }
        do {
            let source = try store.originalURL(for: asset)
            try await PhotoLibrarySaver.requestAccess()
            let result = try await engine.render(source: source, preset: edit.preset, intensity: edit.intensity,
                                                 exposure: edit.exposure, maxPixel: nil,
                                                 temperature: edit.temperature, tint: edit.tint,
                                                 saturation: edit.saturation, encoding: .exportHEIF,
                                                 inputEncoding: edit.inputEncoding)
            let stem = URL(fileURLWithPath: asset.filename).deletingPathExtension().lastPathComponent
            let filename = "\(stem)_\(edit.preset.id)_\(UUID().uuidString.prefix(6)).heic"
            try await PhotoLibrarySaver.saveHEIF(result.data, filename: filename)
            status = "已保存 HEIF · \(result.width) × \(result.height) · \(edit.preset.name)"
        } catch { status = "导出未完成"; report(error) }
    }

    func remove(_ asset: ImportedAsset) {
        guard !isExporting else { return }
        do {
            if selectedAsset?.id == asset.id { clearSelection() }
            try store.remove(asset.id)
            recipes.remove(asset.id)
            try recipes.save()
            status = "已移除 App 素材，系统相册不受影响"
        } catch { report(error) }
    }

    func clearSelection() {
        stop()
        selectedAsset = nil
        preview = nil
        originalPreview = nil
        presetThumbnails = [:]
    }

    func saveAdjustments() { flushRecipe() }

    func stop() {
        flushRecipe()
        revision = UUID()
        assetRevision = UUID()
        previewTask?.cancel()
        thumbnailTask?.cancel()
        thumbnailTask = nil
        isProcessing = false
    }

    func report(_ error: Error) { errorMessage = error.localizedDescription }

    private static func isRAW(_ url: URL) -> Bool {
        if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .rawImage) {
            return true
        }
        return ["arw", "dng", "cr2", "cr3", "nef", "raf", "rw2", "orf", "pef", "srw"]
            .contains(url.pathExtension.lowercased())
    }
}
