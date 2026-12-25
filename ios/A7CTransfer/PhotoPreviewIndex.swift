import Foundation

extension CameraPhoto {
    var fileExtension: String { (filename as NSString).pathExtension.lowercased() }

    /// The browser and thumbnail cache must agree on which files belong to a capture.
    /// Camera counters wrap, so a stem alone can refer to photos taken months apart.
    var captureKey: String {
        let leaf = (filename as NSString).lastPathComponent
        let stem = (leaf as NSString).deletingPathExtension.lowercased()
        let timestamp = capturedAt.map { Int($0.timeIntervalSince1970) } ?? -1
        return "\(stem)#\(timestamp)"
    }

    var isRAW: Bool { PhotoImportFormat.raw.includes(self) }
    var previewRank: Int {
        switch fileExtension {
        case "hif": 0
        case "heic": 1
        case "heif": 2
        case "jpg": 3
        case "jpeg": 4
        case "arw": 5
        case "dng": 6
        case "cr2": 7
        case "cr3": 8
        case "nef": 9
        case "raf": 10
        default: 11
        }
    }
}

/// Built lazily once per displayed list. The index retains only metadata, never image bytes.
struct PhotoPreviewIndex {
    private var previews: [String: CameraPhoto] = [:]
    private var rawIDs: [String: [String]] = [:]
    private(set) var ids: Set<String> = []

    init(_ photos: [CameraPhoto]) {
        ids.reserveCapacity(photos.count)
        for photo in photos {
            ids.insert(photo.id)
            guard photo.mediaKind == .photo else { continue }
            let key = photo.captureKey
            if photo.isRAW {
                rawIDs[key, default: []].append(photo.id)
            } else if PhotoImportFormat.hif.includes(photo) || PhotoImportFormat.jpg.includes(photo) {
                if let existing = previews[key], existing.previewRank <= photo.previewRank { continue }
                previews[key] = photo
            }
        }
    }

    func partner(for raw: CameraPhoto) -> CameraPhoto? { previews[raw.captureKey] }
    func pairedRAWIDs(for photo: CameraPhoto) -> [String] { rawIDs[photo.captureKey] ?? [] }
}
