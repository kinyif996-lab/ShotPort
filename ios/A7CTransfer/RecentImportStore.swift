import Combine
import Foundation

struct RecentImportRecord: Identifiable, Codable, Equatable {
    let id: UUID
    let filename: String
    let importedAt: Date
    let capturedAt: Date?
    let isRAW: Bool
    let previewFilename: String?

    var displayDate: Date { capturedAt ?? importedAt }
}

@MainActor
final class RecentImportStore: ObservableObject {
    @Published private(set) var items: [RecentImportRecord] = []
    @Published private(set) var previews: [UUID: Data] = [:]

    private let directory: URL
    private let manifestURL: URL
    private let maximumItems = 12

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        directory = base.appendingPathComponent("RecentImports", isDirectory: true)
        manifestURL = directory.appendingPathComponent("manifest.json")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        load()
    }

    func record(filename: String, capturedAt: Date?, preview: Data?) {
        let id = UUID()
        let ext = URL(fileURLWithPath: filename).pathExtension.lowercased()
        let raw = ["arw", "dng", "cr2", "cr3", "nef", "raf"].contains(ext)
        var previewFilename: String?
        if let preview, !preview.isEmpty {
            let name = id.uuidString + "." + Self.previewExtension(for: preview)
            let url = directory.appendingPathComponent(name)
            if (try? preview.write(to: url, options: .atomic)) != nil {
                previewFilename = name
                previews[id] = preview
            }
        }
        items.insert(RecentImportRecord(id: id, filename: filename, importedAt: .now,
                                        capturedAt: capturedAt,
                                        isRAW: raw, previewFilename: previewFilename), at: 0)
        items.sort(by: Self.newestImportFirst)
        trim()
        persist()
    }

    func preview(for item: RecentImportRecord) -> Data? {
        previews[item.id]
    }

    /// Older builds trimmed by capture date. Recover newer camera imports from the
    /// durable library so the correction also applies to already-imported photos.
    func restoreLatestCameraImports(from store: ImportedAssetStore) {
        let assets = store.items.filter(\.photosSaved).prefix(maximumItems)
        var restored: [RecentImportRecord] = []
        for asset in assets {
            guard let preview = store.preview(for: asset), !preview.isEmpty else { continue }
            let name = asset.id.uuidString + "." + Self.previewExtension(for: preview)
            do { try preview.write(to: directory.appendingPathComponent(name), options: .atomic) }
            catch { continue }
            previews[asset.id] = preview
            restored.append(RecentImportRecord(id: asset.id, filename: asset.filename,
                                              importedAt: asset.importedAt, capturedAt: asset.capturedAt,
                                              isRAW: asset.isRAW, previewFilename: name))
        }
        guard !restored.isEmpty else { return }
        let existing = items.filter { old in
            !restored.contains { new in
                old.id == new.id || (old.filename == new.filename && old.capturedAt == new.capturedAt &&
                    abs(old.importedAt.timeIntervalSince(new.importedAt)) < 60)
            }
        }
        items = (restored + existing).sorted(by: Self.newestImportFirst)
        trim()
        persist()
    }

    private static func newestImportFirst(_ left: RecentImportRecord, _ right: RecentImportRecord) -> Bool {
        if left.importedAt != right.importedAt { return left.importedAt > right.importedAt }
        return left.id.uuidString < right.id.uuidString
    }

    private func load() {
        guard let data = try? Data(contentsOf: manifestURL),
              let decoded = try? JSONDecoder().decode([RecentImportRecord].self, from: data) else {
            return
        }
        items = decoded.sorted(by: Self.newestImportFirst)
        for item in items {
            guard let name = item.previewFilename else { continue }
            if let data = try? Data(contentsOf: directory.appendingPathComponent(name)) {
                previews[item.id] = data
            }
        }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: manifestURL, options: .atomic)
    }

    private func trim() {
        guard items.count > maximumItems else { return }
        for item in items.suffix(items.count - maximumItems) {
            previews[item.id] = nil
            if let name = item.previewFilename {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            }
        }
        items = Array(items.prefix(maximumItems))
    }

    private static func previewExtension(for data: Data) -> String {
        if data.starts(with: [0xFF, 0xD8]) { return "jpg" }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        return "heic"
    }
}
