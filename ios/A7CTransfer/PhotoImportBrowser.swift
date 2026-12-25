import SwiftUI
import UIKit

struct PhotoImportBrowser: View {
    @ObservedObject var model: TransferModel
    @State private var selectedKind: CameraMediaKind = .photo

    var body: some View {
        TabView(selection: $selectedKind) {
            MediaMonthBrowser(model: model, mediaKind: .photo)
                .tag(CameraMediaKind.photo)
            MediaMonthBrowser(model: model, mediaKind: .video)
                .tag(CameraMediaKind.video)
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .background(Color(.systemBackground))
        .onChange(of: selectedKind) { _, mediaKind in
            if model.isDownloading {
                selectedKind = model.activeMediaKind
                return
            }
            Task { await model.activateMediaKind(mediaKind) }
        }
    }
}

private struct MediaMonthBrowser: View {
    @ObservedObject var model: TransferModel
    let mediaKind: CameraMediaKind
    @StateObject private var grouping: PhotoGroupingCache
    @State private var selectedMonth: SelectedPhotoMonth?
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var completedMonthIDs: Set<String> = []

    private var columns: [GridItem] {
        let count = verticalSizeClass == .compact ? 4 : 2
        return Array(repeating: GridItem(.flexible(), spacing: 10), count: count)
    }

    init(model: TransferModel, mediaKind: CameraMediaKind) {
        self.model = model
        self.mediaKind = mediaKind
        _grouping = StateObject(wrappedValue: PhotoGroupingCache())
    }

    private var months: [PhotoMonthGroup] {
        grouping.months.filter { $0.cover.mediaKind == mediaKind }
    }
    private var items: [CameraPhoto] { model.libraryPhotos(for: mediaKind) }

    private var captureCount: Int {
        months.reduce(0) { $0 + $1.groups.count }
    }

    private var isLoadingMonthIndex: Bool {
        if model.isPreparingImport || (model.usesWiredTransfer && model.isBusy) { return true }
        if items.isEmpty {
            return model.isConnected
                && (!model.isMediaLibraryLoaded(mediaKind) || model.isBusy || grouping.isUpdating)
        }
        return grouping.isUpdating && months.isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if items.isEmpty && !isLoadingMonthIndex {
                    emptyState
                } else if months.isEmpty {
                    monthSkeletonGrid
                } else {
                    monthGrid
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            let visibleBottom = geometry.contentOffset.y + geometry.containerSize.height
            return geometry.contentSize.height > geometry.containerSize.height
                && visibleBottom >= geometry.contentSize.height - 160
        } action: { _, isNearBottom in
            guard isNearBottom, model.hasMorePhotos,
                  model.activeMediaKind == mediaKind,
                  !model.isLoadingMore, !model.isScanningLibrary else { return }
            Task { await model.loadMore(for: mediaKind) }
        }
        .background(Color(.systemBackground))
        .task(id: items) {
            await grouping.update(items, mediaKind: mediaKind)
        }
        .fullScreenCover(item: $selectedMonth) { target in
            PhotoMonthSelectionView(
                model: model,
                grouping: grouping,
                monthID: target.monthID,
                mediaKind: target.mediaKind
            )
        }
    }

    private var monthGrid: some View {
        LazyVGrid(columns: columns, spacing: 12) {
            ForEach(Array(months.enumerated()), id: \.element.id) { index, month in
                let isComplete = Binding(
                    get: { completedMonthIDs.contains(month.id) },
                    set: { complete in
                        if complete {
                            completedMonthIDs.insert(month.id)
                        }
                    }
                )
                MonthRevealCard(
                    month: month,
                    model: model,
                    mediaKind: mediaKind,
                    compactHeight: verticalSizeClass == .compact,
                    rowIndex: index / max(1, columns.count),
                    isComplete: isComplete,
                    onSelect: {
                        model.log("点击月份卡片 \(month.title) id=\(month.id)")
                        selectedMonth = SelectedPhotoMonth(id: month.id, mediaKind: mediaKind)
                    }
                )
            }
            if model.isLoadingMore {
                ForEach(0..<2, id: \.self) { _ in
                    MonthSkeletonCard(
                        compactHeight: verticalSizeClass == .compact
                    )
                }
            }
            if model.hasMorePhotos && !model.isScanningLibrary && !model.isLoadingMore {
                Text("继续下滑加载更早月份")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .gridCellColumns(columns.count)
            }
        }
        .coordinateSpace(name: "monthGrid")
    }

    private var monthSkeletonGrid: some View {
        let count = max(8, months.count)
        return LazyVGrid(columns: columns, spacing: 12) {
            ForEach(0..<count, id: \.self) { _ in
                MonthSkeletonCard(
                    compactHeight: verticalSizeClass == .compact
                )
            }
        }
        .coordinateSpace(name: "monthGrid")
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text(mediaKind.pageTitle)
                    .font(.system(size: 32, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)
            }
            Spacer()
            if model.usesWiredTransfer && model.isBusy && !model.isConnected {
                Text(model.status).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            } else if isLoadingMonthIndex {
                Text("共 8 张照片")
                    .font(.subheadline.weight(.medium))
                    .hidden()
                    .overlay(alignment: .trailing) {
                        Capsule()
                            .fill(Color(.secondarySystemFill))
                            .frame(width: 72, height: 13)
                    }
            } else {
                Text((model.usesWiredTransfer ? "有线 · " : "") + "共 \(mediaKind.countText(captureCount))")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.top, 4)
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label(
                model.isConnected
                    ? (model.isMediaLibraryLoaded(mediaKind)
                        ? "相机中没有\(mediaKind.noun)"
                        : "正在读取相机\(mediaKind.noun)")
                    : "相机未连接",
                systemImage: mediaKind == .photo ? "camera" : "video"
            )
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
    }
}

private struct SelectedPhotoMonth: Identifiable {
    let monthID: String
    let mediaKind: CameraMediaKind

    init(id: String, mediaKind: CameraMediaKind) {
        self.monthID = id
        self.mediaKind = mediaKind
    }

    var id: String { "\(mediaKind.rawValue):\(monthID)" }
}

private struct MonthRevealCard: View {
    let month: PhotoMonthGroup
    @ObservedObject var model: TransferModel
    let mediaKind: CameraMediaKind
    let compactHeight: Bool
    let rowIndex: Int
    @Binding var isComplete: Bool
    let onSelect: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealed = false
    @State private var settled = false

    private var cachedThumbnail: Data? {
        model.libraryThumbnails(for: mediaKind)[month.cover.id]
    }

    var body: some View {
        ZStack {
            Button(action: onSelect) {
                PhotoMonthCard(month: month, model: model, compactHeight: compactHeight)
            }
            .buttonStyle(.plain)
            .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .blur(radius: revealed || isComplete ? 0 : 6)
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))

            if !settled {
                MonthSkeletonCard(compactHeight: compactHeight)
                    .opacity(revealed ? 0 : 1)
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeOut(duration: reduceMotion ? 0.12 : 0.5), value: revealed)
        .task(id: "\(month.cover.id):\(model.activeMediaKind == mediaKind)") {
            await revealWhenReady()
        }
    }

    @MainActor
    private func revealWhenReady() async {
        if isComplete {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                revealed = true
                settled = true
            }
            return
        }
        guard model.activeMediaKind == mediaKind else { return }

        let hadCachedThumbnail = cachedThumbnail != nil
        if !hadCachedThumbnail {
            await model.loadThumbnail(month.cover)
        }
        guard !Task.isCancelled else { return }

        // Uncached covers arrive serially from the camera. A short row offset makes
        // neighboring cards settle in order without adding visible delay to cache hits.
        if !hadCachedThumbnail, rowIndex > 0 {
            try? await Task.sleep(for: .milliseconds(min(140, rowIndex * 45)))
            guard !Task.isCancelled else { return }
        }

        revealed = true
        try? await Task.sleep(for: .milliseconds(reduceMotion ? 140 : 520))
        guard !Task.isCancelled else { return }
        isComplete = true
        settled = true
    }
}

private struct ShimmerShape<S: Shape>: View {
    @Environment(\.colorScheme) private var colorScheme
    let shape: S
    let phase: CGFloat
    let coordinateSpace: String
    let baseColor: Color?

    var body: some View {
        shape
            .fill(baseColor ?? (colorScheme == .dark
                ? Color(red: 0.17, green: 0.18, blue: 0.19)
                : Color(red: 0.91, green: 0.92, blue: 0.93)))
            .overlay {
                GeometryReader { proxy in
                    let frame = proxy.frame(in: .named(coordinateSpace))
                    let beamCenter = -180 + phase * 1_200
                    let localCenter = beamCenter - frame.minX - frame.minY * 0.3
                    let gradient = Gradient(stops: [
                        .init(color: .clear, location: 0),
                        .init(color: Color.white.opacity(colorScheme == .dark ? 0.035 : 0.09), location: 0.34),
                        .init(color: Color.white.opacity(colorScheme == .dark ? 0.12 : 0.32), location: 0.50),
                        .init(color: Color.white.opacity(colorScheme == .dark ? 0.035 : 0.09), location: 0.66),
                        .init(color: .clear, location: 1)
                    ])
                    let startProjection = (localCenter - 110) / 1.09
                    let endProjection = (localCenter + 110) / 1.09
                    Canvas { context, size in
                        context.fill(
                            Path(CGRect(origin: .zero, size: size)),
                            with: .linearGradient(
                                gradient,
                                startPoint: CGPoint(x: startProjection, y: startProjection * 0.3),
                                endPoint: CGPoint(x: endProjection, y: endProjection * 0.3)
                            )
                        )
                    }
                }
                .clipShape(shape)
            }
            .clipShape(shape)
            .accessibilityHidden(true)
    }
}

private struct MonthSkeletonCard: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let compactHeight: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion)) { context in
            let phase = CGFloat(context.date.timeIntervalSinceReferenceDate
                .truncatingRemainder(dividingBy: 1.8) / 1.8)
            ZStack(alignment: .bottomLeading) {
                Color.clear
                    .aspectRatio(compactHeight ? 1.12 : 0.74, contentMode: .fit)
                    .overlay {
                        ShimmerShape(
                            shape: RoundedRectangle(cornerRadius: 24, style: .continuous),
                            phase: phase,
                            coordinateSpace: "monthGrid",
                            baseColor: nil
                        )
                    }

                VStack(alignment: .leading, spacing: 7) {
                    Capsule()
                        .fill(colorScheme == .dark
                            ? Color.white.opacity(0.12)
                            : Color.black.opacity(0.075))
                        .frame(width: 82, height: 18)
                        .overlay {
                            ShimmerShape(shape: Capsule(), phase: phase, coordinateSpace: "monthGrid", baseColor: .clear)
                        }
                    Capsule()
                        .fill(colorScheme == .dark
                            ? Color.white.opacity(0.09)
                            : Color.black.opacity(0.055))
                        .frame(width: 58, height: 11)
                        .overlay {
                            ShimmerShape(shape: Capsule(), phase: phase, coordinateSpace: "monthGrid", baseColor: .clear)
                        }
                }
                .padding(14)
            }
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(.primary.opacity(0.08), lineWidth: 1)
            }
        }
    }
}

private struct PhotoMonthCard: View {
    let month: PhotoMonthGroup
    @ObservedObject var model: TransferModel
    let compactHeight: Bool
    private var mediaKind: CameraMediaKind { month.cover.mediaKind }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color.clear
                .aspectRatio(compactHeight ? 1.12 : 0.74, contentMode: .fit)
                .overlay {
                    CachedPhotoThumbnail(
                        data: model.libraryThumbnails(for: mediaKind)[month.cover.id]
                    ) {
                        Rectangle()
                            .fill(Color(.secondarySystemFill))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .allowsHitTesting(false)
                }

            LinearGradient(colors: [.clear, .black.opacity(0.72)],
                           startPoint: .center, endPoint: .bottom)
                .allowsHitTesting(false)

            VStack(alignment: .leading, spacing: 4) {
                Text(month.title)
                    .font(.system(size: 21, weight: .bold, design: .rounded))
                Text(month.groups.count == 1
                     ? "点开加载\(mediaKind.noun)"
                     : mediaKind.countText(month.groups.count))
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.78))
            }
            .foregroundStyle(.white)
            .padding(14)
            .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(.primary.opacity(0.08), lineWidth: 1)
        }
    }
}

private struct PhotoMonthSelectionView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var model: TransferModel
    @ObservedObject var grouping: PhotoGroupingCache
    let monthID: String
    let mediaKind: CameraMediaKind
    @State private var importFormat: PhotoImportFormat = .all
    @State private var revealedGroupIDs: Set<String> = []
    @State private var groupGridIsClear = false

    private let spacing: CGFloat = 5

    private var columnCount: Int {
        verticalSizeClass == .compact ? 5 : 3
    }

    private var month: PhotoMonthGroup? {
        grouping.months.first {
            $0.id == monthID && $0.cover.mediaKind == mediaKind
        }
    }

    private var groups: [PhotoCaptureGroup] {
        month?.groups ?? []
    }

    private var groupRevealKey: String {
        groups.map(\.id).joined(separator: "|")
    }

    var body: some View {
        let month = self.month
        let groups = month?.groups ?? []
        let selectedGroupIDs = Set(groups.filter(isSelected).map(\.id))
        let selectedCount = selectedGroupIDs.count
        let selectableGroups = groups.filter { $0.files.contains(where: importFormat.includes) }
        let allSelected = !selectableGroups.isEmpty && selectableGroups.allSatisfy(isSelected)

        NavigationStack {
            ScrollView {
                if groups.isEmpty {
                    groupSkeletonGrid
                } else {
                    groupGrid(selectedGroupIDs: selectedGroupIDs)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                bottomBar(selectedCount: selectedCount)
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                ZStack {
                    VStack(spacing: 2) {
                        Text(month?.title ?? mediaKind.noun).font(.headline)
                        if groups.isEmpty {
                            Text("108 张照片")
                                .font(.caption)
                                .hidden()
                                .overlay {
                                    Capsule()
                                        .fill(Color(.secondarySystemFill))
                                        .frame(width: 74, height: 10)
                                }
                        } else {
                            Text((model.usesWiredTransfer ? "有线 · " : "") + (model.isScanningLibrary
                                 ? "正在读取更多 · \(mediaKind.countText(groups.count))"
                                 : mediaKind.countText(groups.count)))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    HStack {
                        Button { dismiss() } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 17, weight: .semibold))
                                .frame(width: 44, height: 44)
                                .glassEffect(.regular.interactive(), in: .circle)
                        }
                        .accessibilityLabel("返回")
                        .buttonStyle(.plain)
                        Spacer()
                        Button(allSelected ? "取消全选" : "全选") { setAllSelected(!allSelected) }
                            .font(.body.weight(.semibold))
                            .padding(.horizontal, 4)
                            .foregroundStyle(AppPalette.accent)
                            .buttonStyle(.glass)
                            .buttonBorderShape(.capsule)
                            .disabled(model.isDownloading)
                    }
                }
                .frame(height: 56)
                .padding(.horizontal, 16)
                .background { ImportChromeBackground(edge: .top) }
            }
            .scrollEdgeEffectHidden(true, for: [.top, .bottom])
            .toolbar(.hidden, for: .navigationBar)
        }
        .onAppear {
            if let month {
                let monthIDs = Set(month.groups.flatMap { $0.files.map(\.id) })
                model.replaceLibrarySelection(
                    model.librarySelection(for: mediaKind).intersection(monthIDs),
                    for: mediaKind
                )
            }
        }
        .onDisappear {
            model.cancelPendingThumbnails()
        }
        .onChange(of: importFormat) { _, format in
            // Preserve the chosen captures, replacing their selected files with this format.
            var updated = model.librarySelection(for: mediaKind)
            for group in groups where group.files.contains(where: { updated.contains($0.id) }) {
                updated.subtract(group.files.map(\.id))
                updated.formUnion(group.files.filter(format.includes).map(\.id))
            }
            model.replaceLibrarySelection(updated, for: mediaKind)
        }
        .task(id: monthID) {
            if let month {
                await model.loadMediaForMonth(monthID, anchorDate: month.date, mediaKind: mediaKind)
            }
        }
        .task(id: groupRevealKey) {
            await revealGroups()
        }
    }

    private func groupGrid(selectedGroupIDs: Set<String>) -> some View {
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: spacing), count: columnCount),
            spacing: spacing
        ) {
            ForEach(groups) { group in
                let revealed = revealedGroupIDs.contains(group.id)
                ZStack {
                    PhotoSelectionCell(
                        formatLabel: group.formatLabel,
                        data: model.libraryThumbnails(for: mediaKind)[group.cover.id],
                        selected: selectedGroupIDs.contains(group.id),
                        mediaKind: mediaKind
                    )
                    .opacity(group.files.contains(where: importFormat.includes) ? 1 : 0.35)
                    .opacity(revealed ? 1 : 0)
                    .onTapGesture {
                        guard !model.isDownloading, group.files.contains(where: importFormat.includes) else { return }
                        setSelected(group, selected: !isSelected(group))
                    }
                    .task(id: model.thumbnailGeneration) {
                        await model.loadThumbnail(group.cover)
                    }

                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color(.secondarySystemFill))
                        .aspectRatio(1, contentMode: .fit)
                        .opacity(revealed ? 0 : 1)
                        .allowsHitTesting(false)
                }
            }
        }
        .padding(.horizontal, 2)
        .padding(.top, 6)
        .blur(radius: groupGridIsClear ? 0 : 10)
    }

    private var groupSkeletonGrid: some View {
        return LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: spacing), count: columnCount),
            spacing: spacing
        ) {
            ForEach(0..<18, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color(.secondarySystemFill))
                    .aspectRatio(1, contentMode: .fit)
            }
        }
        .padding(.horizontal, 2)
        .padding(.top, 6)
    }

    @MainActor
    private func revealGroups() async {
        let currentIDs = Set(groups.map(\.id))
        revealedGroupIDs.formIntersection(currentIDs)

        guard !currentIDs.isEmpty else { return }

        if !groupGridIsClear {
            withAnimation(.easeOut(duration: reduceMotion ? 0.18 : 0.52)) {
                groupGridIsClear = true
            }
        }

        let pending = groups.map(\.id).filter { !revealedGroupIDs.contains($0) }
        guard !pending.isEmpty else { return }

        if reduceMotion {
            withAnimation(.easeOut(duration: 0.18)) {
                revealedGroupIDs.formUnion(pending)
            }
            return
        }

        for (index, id) in pending.enumerated() {
            if index > 0, index <= 12 {
                try? await Task.sleep(for: .milliseconds(60))
            }
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.38)) {
                _ = revealedGroupIDs.insert(id)
            }
        }
    }

    private func bottomBar(selectedCount: Int) -> some View {
        VStack(spacing: 12) {
            if model.isDownloading {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(model.status == "正在保存到相册" ? "正在保存到相册" : "正在导入").font(.headline)
                        Spacer()
                        Text("\(model.completedCount) / \(model.batchCount) 个文件")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Text(model.currentFilename)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    HStack(spacing: 12) {
                        ProgressView(value: min(max(model.downloadFraction, 0), 1))
                            .tint(.primary)
                            .animation(.linear(duration: 0.15), value: model.downloadFraction)
                        Text(model.downloadFraction, format: .percent.precision(.fractionLength(0)))
                            .font(.caption.monospacedDigit())
                            .frame(minWidth: 35, alignment: .trailing)
                    }
                    Text(model.downloadMegabytesPerSecond > 0
                         ? "速度 \(model.downloadMegabytesPerSecond, format: .number.precision(.fractionLength(1))) MB/s"
                         : "速度计算中…")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("取消导入", role: .cancel) { model.cancelDownload() }
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .tint(.secondary)
                }
            } else {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("已选 \(mediaKind.countText(selectedCount))").font(.headline)
                        if mediaKind == .photo {
                            Menu {
                                Picker("导入格式", selection: $importFormat) {
                                    ForEach(PhotoImportFormat.allCases) { format in
                                        Text(format.title).tag(format)
                                    }
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Text(importFormat.title)
                                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold))
                                }
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            }
                            .accessibilityLabel("导入格式：\(importFormat.title)")
                        } else {
                            Text("传输原始视频 · 不转码")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button {
                        Task { await model.beginDownload(for: mediaKind) }
                    } label: {
                        Text("导入\(mediaKind.noun)")
                            .fontWeight(.semibold)
                            .padding(.horizontal, 20)
                            .frame(height: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppPalette.accent)
                    .disabled(selectedCount == 0 || model.isBusy || model.isScanningLibrary)
                }
                if model.batchCount > 0 {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.lastTransferSummary ?? model.status).monospacedDigit()
                        if let comparison = model.lastWirelessComparison {
                            Text(comparison).monospacedDigit()
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 20)
        .padding(.bottom, 10)
        .background { ImportChromeBackground(edge: .bottom) }
    }

    private func isSelected(_ group: PhotoCaptureGroup) -> Bool {
        let files = group.files.filter(importFormat.includes)
        let selection = model.librarySelection(for: mediaKind)
        return !files.isEmpty && files.allSatisfy { selection.contains($0.id) }
    }

    private func setSelected(_ group: PhotoCaptureGroup, selected: Bool) {
        var updated = model.librarySelection(for: mediaKind)
        if selected {
            updated.formUnion(group.files.filter(importFormat.includes).map(\.id))
        } else {
            updated.subtract(group.files.map(\.id))
        }
        model.replaceLibrarySelection(updated, for: mediaKind)
    }

    private func setAllSelected(_ selected: Bool) {
        let ids = Set(groups.flatMap { $0.files.filter(importFormat.includes).map(\.id) })
        var updated = model.librarySelection(for: mediaKind)
        if selected { updated.formUnion(ids) } else { updated.subtract(ids) }
        model.replaceLibrarySelection(updated, for: mediaKind)
    }

}

/// The whole material fades toward the photo area, rather than just feathering an opaque panel.
private struct ImportChromeBackground: View {
    let edge: VerticalEdge

    private var opacityStops: [Gradient.Stop] {
        if edge == .top {
            return [
                .init(color: .clear, location: 0),
                .init(color: .black.opacity(0.05), location: 0.18),
                .init(color: .black.opacity(0.22), location: 0.45),
                .init(color: .black.opacity(0.52), location: 0.72),
                .init(color: .black.opacity(0.88), location: 1)
            ]
        }
        return [
            .init(color: .clear, location: 0),
            .init(color: .black.opacity(0.688), location: 0.18),
            .init(color: .black.opacity(0.84), location: 0.45),
            .init(color: .black.opacity(0.912), location: 0.72),
            .init(color: .black.opacity(0.976), location: 1)
        ]
    }

    var body: some View {
        Rectangle()
            .fill(.ultraThinMaterial)
            .mask {
                LinearGradient(stops: opacityStops, startPoint: edge == .top ? .bottom : .top,
                   endPoint: edge == .top ? .top : .bottom)
            }
            .padding(edge == .top ? .bottom : .top, edge == .top ? -76 : -41)
            .ignoresSafeArea(edges: edge == .top ? .top : .bottom)
            .allowsHitTesting(false)
    }
}

private struct PhotoSelectionCell: View {
    let formatLabel: String
    let data: Data?
    let selected: Bool
    let mediaKind: CameraMediaKind

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                CachedPhotoThumbnail(data: data) {
                    Rectangle()
                        .fill(Color(.secondarySystemFill))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            }
            .overlay(alignment: .bottomLeading) {
                Text(formatLabel)
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.58), in: RoundedRectangle(cornerRadius: 4))
                    .padding(6)
                    .accessibilityLabel("\(mediaKind.noun)格式：\(formatLabel)")
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .topTrailing) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(selected ? AppPalette.accent : AppPalette.accent.opacity(0.82),
                                     Color.white.opacity(0.82))
                    .padding(6)
            }
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(selected ? AppPalette.accent : Color.clear, lineWidth: 3)
            }
            .contentShape(Rectangle())
    }
}

/// Keep each visible thumbnail's decoded image across selection/progress updates.
private struct CachedPhotoThumbnail<Placeholder: View>: View {
    let data: Data?
    @ViewBuilder let placeholder: () -> Placeholder
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            placeholder()
                .opacity(image == nil ? 1 : 0)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.22), value: image != nil)
        .onChange(of: data, initial: true) { _, newData in
            image = newData.flatMap { UIImage(data: $0) }
        }
    }
}

/// The browser and open month share one grouping pass per changed photo list.
@MainActor
private final class PhotoGroupingCache: ObservableObject {
    @Published private(set) var months: [PhotoMonthGroup] = []
    @Published private(set) var isUpdating = false
    private var revision = 0

    func update(_ photos: [CameraPhoto], mediaKind: CameraMediaKind) async {
        revision += 1
        let expectedRevision = revision
        isUpdating = true
        // Keep the current grid visible while the replacement grouping is prepared.
        let task = Task.detached(priority: .userInitiated) {
            PhotoGrouping.months(from: photos)
        }
        let grouped = await task.value
        guard !Task.isCancelled, revision == expectedRevision else { return }
        months = grouped.filter { $0.cover.mediaKind == mediaKind }
        isUpdating = false
    }
}

private struct PhotoCaptureGroup: Identifiable, Sendable {
    let id: String
    let files: [CameraPhoto]
    let cover: CameraPhoto
    let formatLabel: String
}

private struct PhotoMonthGroup: Identifiable, Sendable {
    let id: String
    let date: Date?
    let groups: [PhotoCaptureGroup]

    var title: String {
        guard let date else { return "日期未知" }
        let calendar = Calendar.current
        let components = calendar.dateComponents([.year, .month], from: date)
        let month = components.month ?? 0
        if components.year == calendar.component(.year, from: .now) {
            return "\(month)月"
        }
        return "\(components.year ?? 0)年\(month)月"
    }

    var cover: CameraPhoto { groups[0].cover }
}

private enum PhotoGrouping {
    static func months(from photos: [CameraPhoto]) -> [PhotoMonthGroup] {
        let calendar = Calendar.current
        let captures = captures(from: photos)
        let byMonth = Dictionary(grouping: captures) { group -> Date? in
            group.cover.capturedAt.flatMap {
                calendar.date(from: calendar.dateComponents([.year, .month], from: $0))
            }
        }
        return byMonth.map { month, groups in
            let components = month.map { calendar.dateComponents([.year, .month], from: $0) }
            let id = components.map { String(format: "%04d-%02d", $0.year ?? 0, $0.month ?? 0) } ?? "unknown"
            let sortedGroups = groups.sorted {
                ($0.cover.capturedAt ?? .distantPast) > ($1.cover.capturedAt ?? .distantPast)
            }
            return PhotoMonthGroup(id: id, date: month, groups: sortedGroups)
        }
        .sorted {
            switch ($0.date, $1.date) {
            case let (left?, right?): return left > right
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none): return $0.id < $1.id
            }
        }
    }

    private static func captures(from photos: [CameraPhoto]) -> [PhotoCaptureGroup] {
        Dictionary(grouping: photos, by: \.captureKey).compactMap { key, files -> PhotoCaptureGroup? in
            let sorted = files.sorted { $0.previewRank < $1.previewRank }
            guard let cover = sorted.first else { return nil }
            let formats = sorted.map { photo -> String in
                let ext = photo.fileExtension
                switch ext {
                case "arw", "dng", "cr2", "cr3", "nef", "raf": return "RAW"
                case "jpeg": return "JPG"
                case "": return "未知格式"
                default: return ext.uppercased()
                }
            }
            var seen: Set<String> = []
            let label = formats.filter { seen.insert($0).inserted }.joined(separator: " + ")
            return PhotoCaptureGroup(id: key, files: sorted, cover: cover, formatLabel: label)
        }
        .sorted {
            ($0.cover.capturedAt ?? .distantPast) > ($1.cover.capturedAt ?? .distantPast)
        }
    }
}
