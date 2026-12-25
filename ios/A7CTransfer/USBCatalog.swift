import Foundation

/// Only value types leave the ImageCaptureCore actor. Build both media indexes once
/// and sort only the month keys. The browser sorts captures when the user opens a month.
struct USBMonthIndex: Sendable {
    var files: [String: [CameraPhoto]] = [:]
    var covers: [String: CameraPhoto] = [:]
    var order: [String] = []
    var exposed: Set<String> = []

    static func build(_ items: [CameraPhoto]) -> [CameraMediaKind: Self] {
        var indexes: [CameraMediaKind: Self] = [.photo: Self(), .video: Self()]
        let calendar = Calendar.current
        for photo in items {
            let key: String
            if let date = photo.capturedAt {
                let parts = calendar.dateComponents([.year, .month], from: date)
                key = String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
            } else {
                key = "unknown"
            }
            indexes[photo.mediaKind, default: Self()].files[key, default: []].append(photo)
            if let cover = indexes[photo.mediaKind]?.covers[key] {
                let current = cover.capturedAt ?? .distantPast
                let candidate = photo.capturedAt ?? .distantPast
                if candidate < current { continue }
                if candidate == current && !prefer(photo, over: cover) { continue }
            }
            indexes[photo.mediaKind, default: Self()].covers[key] = photo
        }
        for kind in CameraMediaKind.allCases {
            let keys = indexes[kind]?.files.keys.sorted {
                if $0 == "unknown" { return false }
                if $1 == "unknown" { return true }
                return $0 > $1
            }
            indexes[kind]?.order = keys ?? []
        }
        return indexes
    }

    private static func prefer(_ photo: CameraPhoto, over other: CameraPhoto) -> Bool {
        func rank(_ file: CameraPhoto) -> Int {
            switch (file.filename as NSString).pathExtension.lowercased() {
            case "hif", "heic", "heif": 0
            case "jpg", "jpeg": 1
            default: 2
            }
        }
        let left = rank(photo), right = rank(other)
        if left != right { return left < right }
        return photo.filename < other.filename
    }
}

/// Give a progressing card more time, without hanging indefinitely on a stalled camera.
struct USBCatalogDeadline {
    private var lastProgress = Duration.zero
    private var bestPercent = 0
    private var mostItems = 0
    private var opened = false

    mutating func expired(elapsed: Duration, percent: Int, items: Int, sessionOpen: Bool) -> Bool {
        if percent > bestPercent || items > mostItems || (sessionOpen && !opened) {
            bestPercent = max(percent, bestPercent)
            mostItems = max(items, mostItems)
            opened = opened || sessionOpen
            lastProgress = elapsed
        }
        return elapsed >= .seconds(150) || elapsed - lastProgress >= .seconds(30)
    }
}
