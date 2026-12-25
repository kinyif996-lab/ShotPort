import Foundation

/// State-only regression tests. Test files stay under a unique temporary directory.
@main
struct StateCheck {
    enum TestError: Error { case photoLibraryRejected }
    @MainActor final class Routes {
        var blocked = true
        var changes: [CameraRouteQueue.Route] = []
        private(set) var queue: CameraRouteQueue!

        init() {
            queue = CameraRouteQueue(
                blocked: { [weak self] in self?.blocked ?? true },
                change: { [weak self] route in
                    guard let self else { return }
                    self.queue.cancel()
                    await Task.yield()
                    precondition(!Task.isCancelled, "a route must not cancel its own handoff")
                    self.changes.append(route)
                }
            )
        }

        func expect(_ changes: [CameraRouteQueue.Route]) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(1))
            while self.changes.count < changes.count, .now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            precondition(self.changes == changes)
        }
    }

    @MainActor static func checkRoutes() async throws {
        let routes = Routes()
        routes.queue.request(.wired, after: .milliseconds(5))
        try await Task.sleep(for: .milliseconds(50))
        routes.queue.resumeIfReady()
        precondition(routes.changes.isEmpty)
        routes.blocked = false
        routes.queue.resumeIfReady()
        routes.queue.resumeIfReady()
        try await routes.expect([.wired])
        routes.blocked = true
        routes.queue.request(.wireless, after: .zero)
        try await Task.sleep(for: .milliseconds(20))
        routes.queue.request(.wired, after: .milliseconds(10))
        routes.blocked = false
        routes.queue.resumeIfReady()
        try await routes.expect([.wired, .wired])
        routes.queue.request(.wireless, after: .milliseconds(10))
        routes.queue.cancel()
        try await Task.sleep(for: .milliseconds(30))
        try await routes.expect([.wired, .wired])
        routes.queue.request(.wireless, after: .zero)
        try await routes.expect([.wired, .wired, .wireless])
        print("OK cable events, blocked handoff, replug, cancellation")
    }

    static func checkCatalog() {
        var stalled = USBCatalogDeadline()
        precondition(!stalled.expired(elapsed: .seconds(29), percent: 0, items: 0, sessionOpen: false))
        precondition(stalled.expired(elapsed: .seconds(30), percent: 0, items: 0, sessionOpen: false))
        var live = USBCatalogDeadline()
        precondition(!live.expired(elapsed: .seconds(25), percent: 0, items: 0, sessionOpen: true))
        precondition(!live.expired(elapsed: .seconds(52), percent: 1, items: 0, sessionOpen: true))
        precondition(!live.expired(elapsed: .seconds(78), percent: 1, items: 2000, sessionOpen: true))
        precondition(!live.expired(elapsed: .seconds(107), percent: 1, items: 2000, sessionOpen: true))
        precondition(live.expired(elapsed: .seconds(108), percent: 1, items: 2000, sessionOpen: true))
        var hard = USBCatalogDeadline()
        for second in stride(from: 10, through: 150, by: 10) {
            let expired = hard.expired(elapsed: .seconds(second), percent: 35, items: second, sessionOpen: true)
            precondition(expired == (second == 150))
        }

        let calendar = Calendar.current
        let latest = calendar.date(from: DateComponents(year: 2026, month: 11, day: 15))!
        let dates = (0..<12).map { calendar.date(byAdding: .month, value: -$0, to: latest)! }
        func item(_ name: String, _ date: Date?, _ kind: CameraMediaKind = .photo) -> CameraPhoto {
            CameraPhoto(id: name, filename: name, byteCount: 100, capturedAt: date, mediaKind: kind)
        }
        var items = (0..<7500).map { item("DSC\($0).ARW", dates[$0 % 12]) }
        items += [item("first.JPG", latest), item("paired.HIF", latest),
                  item("misc.JPG", nil), item("clip.MP4", latest, .video), item("no-date.MP4", nil, .video)]
        let start = ContinuousClock.now
        let indexes = USBMonthIndex.build(items)
        let elapsed = start.duration(to: .now)
        let photos = indexes[.photo]!
        let videos = indexes[.video]!
        precondition(photos.order.count == 13 && photos.order.first == "2026-11" && photos.order.last == "unknown")
        precondition(photos.covers["2026-11"]?.filename == "paired.HIF")
        precondition(photos.files.values.reduce(0) { $0 + $1.count } == 7503)
        precondition(photos.files["unknown"]?.first?.id == "misc.JPG")
        precondition(videos.order == ["2026-11", "unknown"] && videos.files.count == 2)
        precondition(USBMonthIndex.build([])[.photo]?.order.isEmpty == true)
        print("OK idle and hard deadlines, 7505 items, month covers, unknown dates, index \(elapsed)")
        let raw = item("DSC00123.ARW", latest)
        let jpeg = item("DSC00123.JPG", latest)
        let hif = item("dsc00123.HIF", latest)
        let older = CameraPhoto(id: "old", filename: raw.filename, byteCount: 100, capturedAt: dates[1])
        let undated = item("OTHER.ARW", nil)
        let partner = item("other.jpeg", nil)
        let grouped = PhotoPreviewIndex(items + [raw, jpeg, hif, older, undated, partner])
        precondition(grouped.ids.count == items.count + 6)
        precondition(grouped.partner(for: raw) == hif && grouped.partner(for: older) == nil)
        precondition(grouped.partner(for: undated) == partner)
        precondition(grouped.pairedRAWIDs(for: jpeg) == [raw.id])
        precondition(grouped.pairedRAWIDs(for: hif) == [raw.id])
        print("OK preview pairs, HEIF priority, reused filenames on different dates")
    }

    static func checkComparison() {
        var a = WirelessComparison()
        for _ in 0..<2 {
            for fast in [true, false, false, true] {
                precondition(a.useContinuous == fast)
                a.record(bytes: 8_000_000, elapsed: .milliseconds(fast ? 500 : 1000))
            }
        }
        precondition(a.summary.contains("2 组") && a.summary.contains("连续 16.00") && a.summary.contains("标准 8.00"))
        var b = WirelessComparison()
        b.record(bytes: 8, elapsed: .seconds(1))
        b.record(bytes: 4, elapsed: .seconds(1))
        precondition(!b.isComplete && b.useContinuous)
        b.record(bytes: 4, elapsed: .seconds(1))
        b.discardPartialGroup()
        precondition(!b.isComplete && b.useContinuous)
        b.addCompletedGroups(from: a)
        b.addCompletedGroups(from: a)
        precondition(b.summary.contains("4 组") && b.summary.contains("+100.0%"))
        print("OK ABBA segment order, excluded ranges and multi-file aggregation")
    }

    @MainActor static func checkRAW() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ShotPortStoreCheck-" + UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let store = ImportedAssetStore(directory: root)
        let original = Data((0..<1024).map { UInt8($0 % 251) })
        func commit(_ name: String) throws -> ImportedAsset {
            let staging = root.appendingPathComponent(name)
            try original.write(to: staging)
            return try store.commitDownloadedFile(at: staging, filename: name, capturedAt: nil, preview: Data([1, 2]))
        }
        let raw = try commit("test.ARW")
        let other = try commit("keep.HIF")
        let rawURL = try store.originalURL(for: raw)
        let otherURL = try store.originalURL(for: other)
        do {
            _ = try await store.saveRAW(raw.id) { _, _ in throw TestError.photoLibraryRejected }
            preconditionFailure("failed Photos transaction should propagate")
        } catch TestError.photoLibraryRejected {}
        precondition(store.pendingRAWs == [raw] && store.savingRAWIDs.isEmpty)
        let restarted = ImportedAssetStore(directory: root)
        precondition(restarted.pendingRAWs == [raw])
        precondition(restarted.preview(for: raw) == Data([1, 2]))
        var calls = 0
        let warning = try await restarted.saveRAW(raw.id) { url, name in
            calls += 1
            let bytes = try Data(contentsOf: url)
            precondition(name == raw.filename && bytes == original)
            precondition(restarted.pendingRAWs.isEmpty && restarted.savingRAWIDs == [raw.id])
            do {
                _ = try await restarted.saveRAW(raw.id) { _, _ in calls += 1 }
                preconditionFailure("duplicate save accepted")
            } catch ImportedAssetStore.StoreError.alreadySaving {}
        }
        precondition(calls == 1 && warning == nil && !fm.fileExists(atPath: rawURL.path))
        precondition(restarted.savingRAWIDs.isEmpty && restarted.pendingRAWs.isEmpty)
        let final = ImportedAssetStore(directory: root)
        precondition(final.items == [other] && fm.fileExists(atPath: otherURL.path))
        for invalid in [raw.id, other.id] {
            do {
                _ = try await final.saveRAW(invalid) { _, _ in calls += 1 }
                preconditionFailure("non-pending save accepted")
            } catch ImportedAssetStore.StoreError.missingAsset {}
        }
        let staged = root.appendingPathComponent("temporary.ARW")
        try original.write(to: staged)
        let damaged = try final.commitDownloadedFile(at: staged, filename: "check.arw", capturedAt: nil, preview: nil)
        try Data([0]).write(to: final.originalURL(for: damaged))
        do {
            _ = try await final.saveRAW(damaged.id) { _, _ in calls += 1 }
            preconditionFailure("truncated original passed validation")
        } catch ImportedAssetStore.StoreError.invalidSource {}
        precondition(calls == 1 && final.pendingRAWs == [damaged])
        print("OK failed RAW, relaunch, double tap, cleanup, other assets preserved, truncated source")
    }

    @MainActor static func main() async throws {
        try await checkRoutes()
        checkCatalog()
        checkComparison()
        try await checkRAW()
    }
}
