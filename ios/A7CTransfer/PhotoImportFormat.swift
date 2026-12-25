import Foundation

enum PhotoImportFormat: String, CaseIterable, Identifiable {
    case all
    case hif
    case jpg
    case raw

    var id: Self { self }

    var title: String {
        switch self {
        case .all: return "全部格式"
        case .hif: return "仅 HIF"
        case .jpg: return "仅 JPG"
        case .raw: return "仅 RAW"
        }
    }

    func includes(_ photo: CameraPhoto) -> Bool {
        let fileExtension = (photo.filename as NSString).pathExtension.lowercased()
        switch self {
        case .all: return true
        case .hif: return ["hif", "heif", "heic"].contains(fileExtension)
        case .jpg: return ["jpg", "jpeg"].contains(fileExtension)
        case .raw: return ["arw", "dng", "cr2", "cr3", "nef", "raf"].contains(fileExtension)
        }
    }

    func files(in photos: [CameraPhoto]) -> [CameraPhoto] {
        photos.filter(includes)
    }
}
