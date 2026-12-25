import Foundation
import Photos
import UniformTypeIdentifiers

enum PhotoLibrarySaver {
    static func requestAccess() async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw CameraError.photoPermission }
    }

    static func saveOriginal(at url: URL, filename: String,
                             mediaKind: CameraMediaKind = .photo) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = filename
            options.shouldMoveFile = false
            if let type = UTType(filenameExtension: URL(fileURLWithPath: filename).pathExtension) {
                options.uniformTypeIdentifier = type.identifier
            }
            request.addResource(with: mediaKind == .video ? .video : .photo,
                                fileURL: url, options: options)
        }
    }

    static func saveHEIF(_ data: Data, filename: String) async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("heic")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url, options: .atomic)
        try await saveOriginal(at: url, filename: filename)
    }
}
