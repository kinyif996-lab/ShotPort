import Combine
import Foundation

struct ImportedAsset: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let filename: String
    let importedAt: Date
    let capturedAt: Date?
    let byteCount: Int64
    let originalFilename: String
    let previewFilename: String?
    var photosSaved: Bool

    var isRAW: Bool {
        ["arw", "dng", "cr2", "cr3", "nef", "raf", "rw2", "orf"].contains(
            URL(fileURLWithPath: filename).pathExtension.lowercased())
    }
}

/// Owns editable originals independently of any copy saved to Photos.
@MainActor
final class ImportedAssetStore: ObservableObject {
    @Published private(set) var items: [ImportedAsset] = []
    @Published private(set) var initializationError: String?
    @Published private(set) var savingRAWIDs: Set<UUID> = []

    var pendingRAWs: [ImportedAsset] {
        items.filter { $0.isRAW && !$0.photosSaved && !savingRAWIDs.contains($0.id) }
    }

    private let directory: URL
    private let originalsDirectory: URL
    private let previewsDirectory: URL
    private let manifestURL: URL
    private let files = FileManager.default
    private var loadFailure: Error?

    enum StoreError: LocalizedError {
        case invalidPath(String)
        case invalidSource
        case missingAsset
        case alreadySaving
        case rollbackFailed(original: String, recovery: String, retainedAt: String)

        var errorDescription: String? {
            switch self {
            case .invalidPath(let name): return "素材路径无效：\(name)"
            case .invalidSource: return "原图文件不存在、为空或不是普通文件。"
            case .missingAsset: return "本地素材不存在。"
            case .alreadySaving: return "这份 RAW 正在保存，请稍候。"
            case .rollbackFailed(let original, let recovery, let path):
                return "素材提交失败（\(original)），恢复失败（\(recovery)）。原图仍保留在：\(path)"
            }
        }
    }

    /// An explicit directory is useful for isolated checks; normal use needs no arguments.
    init(directory: URL? = nil) {
        let base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory,
                                                         in: .userDomainMask)[0]
            .appendingPathComponent("ImportedAssets", isDirectory: true)
        self.directory = base
        originalsDirectory = base.appendingPathComponent("Originals", isDirectory: true)
        if directory != nil {
            previewsDirectory = base.appendingPathComponent("Previews", isDirectory: true)
        } else {
            previewsDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("ImportedAssetPreviews", isDirectory: true)
        }
        manifestURL = base.appendingPathComponent("manifest.json")
        do {
            try files.createDirectory(at: originalsDirectory, withIntermediateDirectories: true)
            try files.createDirectory(at: previewsDirectory, withIntermediateDirectories: true)
            if files.fileExists(atPath: manifestURL.path) {
                let loaded = try JSONDecoder().decode([ImportedAsset].self,
                                                       from: Data(contentsOf: manifestURL))
                var ids = Set<UUID>()
                for asset in loaded {
                    guard ids.insert(asset.id).inserted, asset.byteCount > 0 else {
                        throw StoreError.invalidSource
                    }
                    _ = try safeURL(asset.originalFilename, in: originalsDirectory)
                    if let preview = asset.previewFilename {
                        _ = try safeURL(preview, in: previewsDirectory)
                    }
                }
                items = sorted(loaded)
            }
        } catch {
            loadFailure = error
            initializationError = error.localizedDescription
        }
    }

    var totalBytes: Int64 {
        items.reduce(0) { total, item in
            let (sum, overflow) = total.addingReportingOverflow(item.byteCount)
            return overflow ? Int64.max : sum
        }
    }

    func commitDownloadedFile(at source: URL, filename: String, capturedAt: Date?,
                              preview: Data?) throws -> ImportedAsset {
        try ensureLoaded()
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size > 0 else {
            throw StoreError.invalidSource
        }
        let id = UUID()
        let ext = URL(fileURLWithPath: filename).pathExtension
        let safeExtension = ext.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) }
            ? String(ext.prefix(16)) : ""
        let originalName = id.uuidString + (safeExtension.isEmpty ? "" : "." + safeExtension)
        let destination = try safeURL(originalName, in: originalsDirectory)
        let previewData = preview.flatMap { $0.isEmpty ? nil : $0 }
        let previewName = previewData == nil ? nil : id.uuidString + ".preview"
        let asset = ImportedAsset(id: id, filename: filename, importedAt: .now,
                                  capturedAt: capturedAt, byteCount: Int64(size),
                                  originalFilename: originalName, previewFilename: previewName,
                                  photosSaved: false)
        // Camera download staging and Application Support normally share a volume.
        // Moving avoids reading a full original into memory or creating a second copy.
        try files.moveItem(at: source, to: destination)
        do {
            if let previewData, let previewName {
                try files.createDirectory(at: previewsDirectory, withIntermediateDirectories: true)
                try previewData.write(to: safeURL(previewName, in: previewsDirectory), options: .atomic)
            }
            let updated = sorted(items + [asset])
            try persist(updated)
            items = updated
        } catch {
            let originalError = error
            do {
                try files.moveItem(at: destination, to: source)
            } catch {
                throw StoreError.rollbackFailed(original: originalError.localizedDescription,
                                                recovery: error.localizedDescription,
                                                retainedAt: destination.path)
            }
            if let previewName {
                let url = try safeURL(previewName, in: previewsDirectory)
                if files.fileExists(atPath: url.path) { try files.removeItem(at: url) }
            }
            throw originalError
        }
        return asset
    }

    func originalURL(for asset: ImportedAsset) throws -> URL {
        try ensureLoaded()
        guard let stored = items.first(where: { $0.id == asset.id }) else { throw StoreError.missingAsset }
        let url = try safeURL(stored.originalFilename, in: originalsDirectory)
        guard files.fileExists(atPath: url.path) else { throw StoreError.missingAsset }
        return url
    }

    /// Previews are expendable caches and are loaded only for the requested row.
    func preview(for asset: ImportedAsset) -> Data? {
        guard let stored = items.first(where: { $0.id == asset.id }),
              let name = stored.previewFilename,
              let url = try? safeURL(name, in: previewsDirectory) else { return nil }
        return try? Data(contentsOf: url)
    }

    func markPhotosSaved(_ id: UUID) throws {
        try ensureLoaded()
        guard let index = items.firstIndex(where: { $0.id == id }) else { throw StoreError.missingAsset }
        var updated = items
        updated[index].photosSaved = true
        try persist(updated)
        items = updated
    }

    /// Both the original import and a manual retry hold the same per-asset lock.
    /// A Photos failure leaves the local original and its manifest entry intact.
    /// A cleanup failure after Photos commits is a warning, never a reason to save twice.
    func saveRAW(_ id: UUID, using save: @MainActor (URL, String) async throws -> Void) async throws -> String? {
        try ensureLoaded()
        guard let asset = items.first(where: { $0.id == id && $0.isRAW && !$0.photosSaved }) else {
            throw StoreError.missingAsset
        }
        guard savingRAWIDs.insert(id).inserted else { throw StoreError.alreadySaving }
        defer { savingRAWIDs.remove(id) }
        let url = try originalURL(for: asset)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, Int64(size) == asset.byteCount else {
            throw StoreError.invalidSource
        }
        try await save(url, asset.filename)
        do {
            try markPhotosSaved(id)
        } catch {
            // Even if an atomic manifest update failed, keep the success in memory.
            // remove() below makes a second independent attempt to commit the manifest.
            if let index = items.firstIndex(where: { $0.id == id }) { items[index].photosSaved = true }
        }
        do {
            try remove(id)
            return nil
        } catch {
            return "RAW 已保存到相册，本地副本清理未完成：\(error.localizedDescription)"
        }
    }

    /// RAW is never editable inside the app. Once its system Photos transaction succeeds,
    /// keeping another full-size RAW copy only duplicates user storage.
    @discardableResult
    func removeSavedRAWAssets() throws -> Int {
        try ensureLoaded()
        let ids = Set(items.filter { $0.isRAW && $0.photosSaved }.map(\.id))
        guard !ids.isEmpty else { return 0 }
        try remove(ids)
        return ids.count
    }

    /// Removing an App asset never changes the system photo library.
    func remove(_ id: UUID) throws {
        try remove(Set([id]))
    }

    /// Removes several App assets with one manifest commit. System Photos are untouched.
    func remove(_ ids: Set<UUID>) throws {
        guard !ids.isEmpty else { return }
        try ensureLoaded()
        let removed = items.filter { ids.contains($0.id) }
        guard removed.count == ids.count else { throw StoreError.missingAsset }
        let fileURLs = try removed.map { asset -> [URL] in
            var urls = [try safeURL(asset.originalFilename, in: originalsDirectory)]
            if let preview = asset.previewFilename {
                urls.append(try safeURL(preview, in: previewsDirectory))
            }
            return urls
        }
        let updated = items.filter { !ids.contains($0.id) }
        // Commit the manifest first: a failed write must not delete an owned original.
        try persist(updated)
        items = updated
        for url in fileURLs.joined() where files.fileExists(atPath: url.path) {
            try files.removeItem(at: url)
        }
    }

    func importExternalFile(_ source: URL) throws -> ImportedAsset {
        try ensureLoaded()
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let staging = files.temporaryDirectory.appendingPathComponent("AssetImport-" + UUID().uuidString,
                                                                       isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        let copy = staging.appendingPathComponent("original")
        do {
            try files.copyItem(at: source, to: copy)
            let asset = try commitDownloadedFile(at: copy, filename: source.lastPathComponent,
                                                capturedAt: nil, preview: nil)
            try files.removeItem(at: staging)
            return asset
        } catch {
            // This copy is disposable; the external source remains untouched.
            if files.fileExists(atPath: staging.path) { try files.removeItem(at: staging) }
            throw error
        }
    }

    private func ensureLoaded() throws {
        if let loadFailure { throw loadFailure }
    }

    private func persist(_ updated: [ImportedAsset]) throws {
        let data = try JSONEncoder().encode(updated)
        try data.write(to: manifestURL, options: .atomic)
    }

    private func sorted(_ assets: [ImportedAsset]) -> [ImportedAsset] {
        assets.sorted {
            $0.importedAt == $1.importedAt ? $0.id.uuidString < $1.id.uuidString : $0.importedAt > $1.importedAt
        }
    }

    private func safeURL(_ name: String, in parent: URL) throws -> URL {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              !name.contains("\\"), !name.contains("\0") else { throw StoreError.invalidPath(name) }
        let root = parent.resolvingSymlinksInPath().standardizedFileURL
        let candidate = parent.appendingPathComponent(name).resolvingSymlinksInPath().standardizedFileURL
        guard candidate.deletingLastPathComponent() == root else { throw StoreError.invalidPath(name) }
        return candidate
    }
}
