import CoreTransferable
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct PhotoEditorView: View {
    let close: () -> Void
    private let retryRAW: @MainActor (ImportedAsset) async throws -> String
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var store: ImportedAssetStore
    @StateObject private var model: PhotoEditorModel
    @State private var showFilePicker = false
    @State private var showPhotosPicker = false
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var comparing = false
    @State private var showFineAdjustments = false
    @State private var showPresetInfo = false
    @State private var pendingRemoval: ImportedAsset?
    @State private var isSelectingAssets = false
    @State private var selectedAssetIDs: Set<UUID> = []
    @State private var showDeleteSelectionConfirmation = false
    @State private var isLoadingSelection = false
    @State private var previewIsZoomed = false
    @State private var retryingRAW: UUID?
    @State private var rawSaveMessage: String?

    init(store: ImportedAssetStore,
         retryRAW: @escaping @MainActor (ImportedAsset) async throws -> String,
         close: @escaping () -> Void) {
        self.store = store
        self.retryRAW = retryRAW
        self.close = close
        _model = StateObject(wrappedValue: PhotoEditorModel(store: store))
    }

    var body: some View {
        NavigationStack {
            Group {
                if model.selectedAsset != nil { editingWorkspace }
                else { library }
            }
            .background(Color(red: 0.055, green: 0.06, blue: 0.065).ignoresSafeArea())
            .navigationTitle(model.selectedAsset == nil ? "影像调色" : model.selectedPreset.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        if isSelectingAssets {
                            exitAssetSelection()
                        } else if model.selectedAsset == nil {
                            close()
                        } else {
                            model.clearSelection()
                        }
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .accessibilityLabel(isSelectingAssets ? "退出选择" : "返回")
                    .disabled(model.isExporting || model.isImporting || isLoadingSelection)
                }
                if model.selectedAsset != nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { Task { await model.exportHEIF() } } label: {
                            if model.isExporting { ProgressView() } else { Text("导出").fontWeight(.semibold) }
                        }
                        .disabled(model.isProcessing || model.isExporting || model.preview == nil)
                    }
                } else {
                    ToolbarItem(placement: .topBarTrailing) {
                        if isSelectingAssets {
                            Button("完成") { exitAssetSelection() }
                        } else {
                            Button("选择") { isSelectingAssets = true }
                                .disabled(editableAssets.isEmpty || model.isImporting || isLoadingSelection)
                        }
                    }
                    if !isSelectingAssets {
                        ToolbarSpacer(.fixed)
                        ToolbarItem(placement: .topBarTrailing) {
                            Menu {
                                Button("从系统相册添加", systemImage: "photo.on.rectangle") { showPhotosPicker = true }
                                Button("从文件添加", systemImage: "folder") { showFilePicker = true }
                            } label: { Image(systemName: "plus") }
                            .disabled(model.isImporting || isLoadingSelection)
                        }
                    }
                }
            }
            .overlay {
                if model.isImporting || isLoadingSelection {
                    ZStack {
                        Color.black.opacity(0.5).ignoresSafeArea()
                        ProgressView("正在添加原图").padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
                    }
                }
            }
            .fileImporter(isPresented: $showFilePicker,
                          allowedContentTypes: [.jpeg, .heic, .heif, .tiff, .png] +
                            ["hif"].compactMap { UTType(filenameExtension: $0) }) { result in
                switch result {
                case .success(let url): Task { await model.importFile(url) }
                case .failure(let error): model.report(error)
                }
            }
            .photosPicker(isPresented: $showPhotosPicker, selection: $pickedPhoto, matching: .images,
                          preferredItemEncoding: .current)
            .onChange(of: pickedPhoto) { _, item in
                guard let item else { return }
                Task {
                    isLoadingSelection = true
                    defer { isLoadingSelection = false }
                    do {
                        guard let picked = try await item.loadTransferable(type: EditorPickedFile.self) else {
                            throw PhotoEditingError.unreadableImage
                        }
                        defer { try? FileManager.default.removeItem(at: picked.url.deletingLastPathComponent()) }
                        await model.importFile(picked.url)
                    } catch { model.report(error) }
                    pickedPhoto = nil
                }
            }
            .alert("处理未完成", isPresented: Binding(get: { model.errorMessage != nil },
                set: { if !$0 { model.errorMessage = nil } })) {
                Button("知道了", role: .cancel) { model.errorMessage = nil }
            } message: { Text(model.errorMessage ?? "") }
            .confirmationDialog("移除 App 中的原图和编辑素材？系统相册中的照片会保留。",
                                isPresented: Binding(get: { pendingRemoval != nil },
                                                     set: { if !$0 { pendingRemoval = nil } }), titleVisibility: .visible) {
                Button("移除本地素材", role: .destructive) {
                    if let asset = pendingRemoval { model.remove(asset) }
                    pendingRemoval = nil
                }
            }
            .onAppear {
                if let error = store.initializationError { model.errorMessage = error }
            }
            .onChange(of: store.items) { _, items in
                let available = Set(items.filter { !$0.isRAW }.map(\.id))
                selectedAssetIDs.formIntersection(available)
                if !items.contains(where: { !$0.isRAW }) { isSelectingAssets = false }
            }
            .sheet(isPresented: $showPresetInfo) { presetInfo }
            .sheet(isPresented: $showDeleteSelectionConfirmation) {
                deleteSelectionConfirmation
                    .presentationDetents([.height(190)])
                    .presentationDragIndicator(.visible)
                    .presentationCornerRadius(28)
                    .presentationBackground(Color(red: 0.10, green: 0.11, blue: 0.12))
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { model.saveAdjustments() }
            }
            .onDisappear { model.stop() }
        }
        .preferredColorScheme(.dark)
        .tint(AppPalette.accent)
        .interactiveDismissDisabled(model.isExporting || model.isImporting || isLoadingSelection)
    }

    private var pendingRAWList: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("待保存的 RAW", systemImage: "camera.raw").font(.headline)
            Text("原图已在本机，无需重连相机。保存到系统相册后会移除 App 内的副本。")
                .font(.caption).foregroundStyle(.secondary)
            if retryingRAW != nil { ProgressView("正在保存到相册") }
            ForEach(store.pendingRAWs) { asset in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(asset.filename).font(.subheadline).lineLimit(1).truncationMode(.middle)
                        Text(ByteCountFormatter.string(fromByteCount: asset.byteCount, countStyle: .file))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("重试保存") {
                        guard retryingRAW == nil else { return }
                        retryingRAW = asset.id
                        rawSaveMessage = nil
                        Task { @MainActor in
                            defer { retryingRAW = nil }
                            do { rawSaveMessage = try await retryRAW(asset) }
                            catch { model.report(error) }
                        }
                    }
                    .buttonStyle(.bordered).disabled(retryingRAW != nil || isSelectingAssets ||
                                                    isLoadingSelection || model.isImporting || model.isExporting)
                }
            }
        }
        .padding(14)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var library: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("你的照片").font(.largeTitle.bold())
                        Text("\(editableAssets.count) 个可调色原图 · App 占用 \(ByteCountFormatter.string(fromByteCount: store.totalBytes, countStyle: .file))")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    if let rawSaveMessage {
                        Label(rawSaveMessage, systemImage: "checkmark.circle")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if !store.pendingRAWs.isEmpty || retryingRAW != nil { pendingRAWList }
                    if editableAssets.isEmpty {
                        Spacer(minLength: 0)
                        VStack(spacing: 14) {
                            Image(systemName: "camera.filters")
                                .font(.system(size: 42, weight: .medium))
                                .foregroundStyle(.secondary)
                            Text("添加 S-Log3 HIF 开始调色")
                                .font(.title3.bold())
                        }
                        .frame(maxWidth: .infinity)
                        .multilineTextAlignment(.center)
                        Spacer(minLength: 0)
                    } else {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 14) {
                            ForEach(editableAssets) { asset in
                                Button {
                                    if isSelectingAssets {
                                        toggleAssetSelection(asset.id)
                                    } else {
                                        model.select(asset)
                                    }
                                } label: {
                                    EditorAssetCell(
                                        asset: asset,
                                        store: store,
                                        isSelecting: isSelectingAssets,
                                        isSelected: selectedAssetIDs.contains(asset.id)
                                    )
                                }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        Button("移除 App 素材", systemImage: "trash", role: .destructive) { pendingRemoval = asset }
                                    }
                            }
                        }
                        Text(isSelectingAssets
                             ? "点按素材选择，可一次删除多个 App 本地副本。"
                             : "这里只显示可调色的素材。RAW 成功保存到相册后会移除 App 内的副本。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !model.status.isEmpty { Text(model.status).font(.caption).foregroundStyle(.secondary) }
                }
                .frame(minHeight: max(0, geometry.size.height - 32), alignment: .top)
                .padding(16)
            }
            .scrollIndicators(.hidden)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isSelectingAssets {
                HStack(spacing: 12) {
                    Button(areAllAssetsSelected ? "取消全选" : "全选") {
                        toggleSelectAllAssets()
                    }
                    .buttonStyle(.bordered)
                    .font(.subheadline.weight(.medium))
                    Text(selectedAssetIDs.isEmpty ? "请选择素材" : "已选择 \(selectedAssetIDs.count) 项")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Button {
                        showDeleteSelectionConfirmation = true
                    } label: {
                        Label("删除所选", systemImage: "trash")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(selectedAssetIDs.isEmpty)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(.ultraThinMaterial)
            }
        }
    }

    private var editingWorkspace: some View {
        GeometryReader { geometry in
            VStack(spacing: 12) {
                ZStack {
                    Color.black.opacity(0.28)
                    if let image = comparing ? model.originalPreview : model.preview {
                        ZoomableEditorPreview(image: image, isZoomed: $previewIsZoomed)
                    } else {
                        ProgressView("正在读取原图")
                    }
                    if model.isProcessing {
                        VStack { HStack { Spacer(); ProgressView().padding(12).background(.ultraThinMaterial, in: Capsule()) }; Spacer() }
                            .padding(8)
                    }
                    if comparing {
                        VStack { HStack { Text("基础原图").font(.caption).padding(8).background(.regularMaterial, in: Capsule()); Spacer() }; Spacer() }.padding(10)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 30).onEnded { value in
                    guard !previewIsZoomed, !model.isExporting,
                          abs(value.translation.width) > abs(value.translation.height),
                          let index = PhotoPreset.builtIn.firstIndex(of: model.selectedPreset) else { return }
                    let next = min(PhotoPreset.builtIn.count - 1, max(0, index + (value.translation.width < 0 ? 1 : -1)))
                    model.selectPreset(PhotoPreset.builtIn[next])
                })

                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.selectedAsset?.filename ?? "").font(.caption).lineLimit(1)
                        Text(model.status).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer()
                    Button { showPresetInfo = true } label: { Image(systemName: "info.circle").font(.subheadline) }
                        .accessibilityLabel("预设来源")
                    Text("按住对比 · 双指缩放").font(.caption.weight(.medium)).padding(.horizontal, 12).padding(.vertical, 8)
                        .background(.white.opacity(0.08), in: Capsule())
                        .onLongPressGesture(minimumDuration: .infinity, pressing: { comparing = $0 }, perform: {})
                        .opacity(model.originalPreview == nil ? 0.3 : 1)
                        .allowsHitTesting(model.originalPreview != nil)
                }

                presetStrip
                Text(model.inputEncoding == .slog3
                     ? "S-Log3 · S-Gamut3.Cine"
                     : "普通 JPG / HIF · 风格近似")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                VStack(spacing: 8) {
                    HStack {
                        Text("强度").font(.caption)
                        Slider(value: Binding(get: { model.intensity }, set: model.setIntensity), in: 0...1)
                            .disabled(model.selectedPreset.id == "original")
                        Text("\(Int(model.intensity * 100))").font(.caption.monospacedDigit()).frame(width: 28, alignment: .trailing)
                    }
                    HStack {
                        Text("曝光").font(.caption)
                        Slider(value: Binding(get: { model.exposure }, set: model.setExposure), in: -2...2, step: 0.1)
                        Text(model.exposure, format: .number.precision(.fractionLength(1)))
                            .font(.caption.monospacedDigit()).frame(width: 28, alignment: .trailing)
                    }
                }
                .disabled(model.isExporting)
                .padding(.horizontal, 4)
                DisclosureGroup("精细调整", isExpanded: $showFineAdjustments) {
                    VStack(spacing: 8) {
                        Picker("照片输入", selection: Binding(get: { model.inputEncoding }, set: model.setInputEncoding)) {
                            ForEach(PhotoInputEncoding.allCases) { encoding in
                                Text(encoding.name).tag(encoding)
                            }
                        }
                        fineSlider("色温", value: model.temperature, range: -1500...1500, step: 50,
                                   display: String(format: "%+.0fK", model.temperature), set: model.setTemperature)
                        fineSlider("色调", value: model.tint, range: -30...30, step: 1,
                                   display: String(format: "%+.0f", model.tint), set: model.setTint)
                        fineSlider("饱和度", value: model.saturation, range: 0...2, step: 0.05,
                                   display: String(format: "%.2f", model.saturation), set: model.setSaturation)
                            .disabled(model.selectedPreset.id == "original")
                    }
                    .padding(.top, 6)
                }
                .font(.caption)
                .disabled(model.isExporting)
                .padding(.horizontal, 4)
                if model.isExporting { ProgressView("正在生成全尺寸 HEIF").font(.caption).padding(.bottom, 4) }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
    }

    private var deleteSelectionConfirmation: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("删除所选素材", systemImage: "trash")
                .font(.title3.bold())
                .foregroundStyle(.primary)
            Text("将删除选中的 \(selectedAssetIDs.count) 个 App 本地素材。系统相册中的照片会保留。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button("取消") {
                    showDeleteSelectionConfirmation = false
                }
                .buttonStyle(.bordered)
                Spacer()
                Button("删除", role: .destructive) {
                    showDeleteSelectionConfirmation = false
                    deleteSelectedAssets()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(Color(red: 0.10, green: 0.11, blue: 0.12))
    }

    private func fineSlider(_ title: String, value: Double, range: ClosedRange<Double>, step: Double,
                            display: String, set: @escaping @MainActor @Sendable (Double) -> Void) -> some View {
        HStack {
            Text(title).frame(width: 40, alignment: .leading)
            Slider(value: Binding(get: { value }, set: set), in: range, step: step)
            Text(display).font(.caption.monospacedDigit()).frame(width: 60, alignment: .trailing)
        }
    }

    private var presetInfo: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                Text(model.selectedPreset.name).font(.title2.bold())
                Text(model.selectedPreset.sourceName).font(.subheadline).foregroundStyle(.secondary)
                Text("Sony Log 输入使用 S-Log3 / S-Gamut3.Cine。富士预设在 F-Log2 / F-Gamut 上应用；FL2/FL3 来自六组 A7C2 同场景对比图拟合；Cine+709 直接读取 SLog3；Kodak/Fujifilm 印片经 Rec.709 / Cineon 准备。")
                    .font(.footnote).foregroundStyle(.secondary)
                Text("本版保留 C.CHROME、C.NEG.、FL2、FL3、Sony Cine+709、Resolve Kodak 2383 与 Resolve Fujifilm 3513DI；均为个人测试，不是完整 RAW DCP 显影或相机逐像素复刻。")
                    .font(.footnote).foregroundStyle(.secondary)
                Text("普通 JPG/HIF 会从已有显影图近似迁移风格；RAW 不进入 App 内调色，请在你的 RAW 软件中处理。")
                    .font(.footnote).foregroundStyle(.secondary)
                if let link = model.selectedPreset.sourceURL, let url = URL(string: link) {
                    Link("查看预设来源", destination: url)
                }
                Text("强度和饱和度会记住每个预设的偏好；照片输入、曝光、色温和色调保存在这张照片中。")
                    .font(.footnote).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(24)
            .navigationTitle("预设信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("完成") { showPresetInfo = false } } }
        }
        .presentationDetents([.medium])
    }

    private var presetStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(PhotoPreset.builtIn) { preset in
                        Button { model.selectPreset(preset) } label: {
                            VStack(spacing: 6) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 10).fill(.white.opacity(0.07))
                                    if let image = model.presetThumbnails[preset.id] {
                                        Image(uiImage: image).resizable().scaledToFill()
                                    } else { Image(systemName: "camera.filters").foregroundStyle(.secondary) }
                                }
                                .frame(width: 70, height: 70)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 10)
                                        .stroke(preset == model.selectedPreset ? AppPalette.accent : .clear, lineWidth: 2)
                                }
                                Text(preset.name)
                                    .font(.caption2)
                                    .foregroundStyle(preset == model.selectedPreset ? AppPalette.accent : .secondary)
                                    .lineLimit(1)
                            }
                            .frame(width: 76)
                        }
                        .buttonStyle(.plain).id(preset.id)
                    }
                }
                .padding(3)
            }
            .disabled(model.isExporting)
            .onChange(of: model.selectedPreset.id) { _, id in
                withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }

    private var areAllAssetsSelected: Bool {
        !editableAssets.isEmpty && editableAssets.allSatisfy { selectedAssetIDs.contains($0.id) }
    }

    private var editableAssets: [ImportedAsset] {
        store.items.filter { !$0.isRAW }
    }

    private func toggleSelectAllAssets() {
        if areAllAssetsSelected {
            selectedAssetIDs.removeAll()
        } else {
            selectedAssetIDs = Set(editableAssets.map(\.id))
        }
    }

    private func toggleAssetSelection(_ id: UUID) {
        if selectedAssetIDs.contains(id) {
            selectedAssetIDs.remove(id)
        } else {
            selectedAssetIDs.insert(id)
        }
    }

    private func exitAssetSelection() {
        isSelectingAssets = false
        selectedAssetIDs.removeAll()
    }

    private func deleteSelectedAssets() {
        let ids = selectedAssetIDs
        guard !ids.isEmpty else { return }
        do {
            try store.remove(ids)
            exitAssetSelection()
        } catch {
            selectedAssetIDs.formIntersection(Set(editableAssets.map(\.id)))
            model.report(error)
        }
    }
}

private struct ZoomableEditorPreview: View {
    let image: UIImage
    @Binding var isZoomed: Bool
    @State private var scale: CGFloat = 1
    @State private var scaleAtGestureStart: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var offsetAtGestureStart: CGSize = .zero

    private let maximumScale: CGFloat = 6

    var body: some View {
        GeometryReader { proxy in
            let viewport = proxy.size
            let fitted = fittedImageSize(in: viewport)
            let content = Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: viewport.width, height: viewport.height)
                .scaleEffect(scale)
                .offset(offset)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    toggleDoubleTapZoom(viewport: viewport, fitted: fitted)
                }

            Group {
                if scale > 1.01 {
                    content.highPriorityGesture(
                        DragGesture(minimumDistance: 1)
                            .onChanged { value in
                                offset = clampedOffset(
                                    CGSize(
                                        width: offsetAtGestureStart.width + value.translation.width,
                                        height: offsetAtGestureStart.height + value.translation.height
                                    ),
                                    scale: scale,
                                    viewport: viewport,
                                    fitted: fitted
                                )
                            }
                            .onEnded { _ in offsetAtGestureStart = offset }
                    )
                } else {
                    content
                }
            }
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { value in
                        scale = min(maximumScale, max(1, scaleAtGestureStart * value.magnification))
                        offset = clampedOffset(offset, scale: scale, viewport: viewport, fitted: fitted)
                        isZoomed = scale > 1.01
                    }
                    .onEnded { _ in
                        if scale <= 1.01 { resetZoom() }
                        else {
                            scaleAtGestureStart = scale
                            offsetAtGestureStart = offset
                            isZoomed = true
                        }
                    }
            )
            .overlay(alignment: .bottomTrailing) {
                if scale > 1.01 {
                    HStack(spacing: 4) {
                        Image(systemName: "plus.magnifyingglass")
                        Text(scale, format: .number.precision(.fractionLength(1)))
                        Text("×")
                    }
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.58), in: Capsule())
                    .padding(10)
                    .allowsHitTesting(false)
                }
            }
            .onChange(of: viewport) { _, newViewport in
                let newFitted = fittedImageSize(in: newViewport)
                offset = clampedOffset(offset, scale: scale, viewport: newViewport, fitted: newFitted)
                offsetAtGestureStart = offset
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("调色预览")
            .accessibilityValue(scale > 1.01
                ? "已放大 \(Double(scale).formatted(.number.precision(.fractionLength(1)))) 倍"
                : "未放大")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment:
                    setZoom(min(maximumScale, scale + 1), viewport: viewport, fitted: fitted)
                case .decrement:
                    setZoom(max(1, scale - 1), viewport: viewport, fitted: fitted)
                @unknown default:
                    break
                }
            }
            .accessibilityAction(named: "复位") {
                withAnimation(.snappy(duration: 0.22)) { resetZoom() }
            }
        }
    }

    private func toggleDoubleTapZoom(viewport: CGSize, fitted: CGSize) {
        withAnimation(.snappy(duration: 0.22)) {
            if scale > 1.01 {
                resetZoom()
            } else {
                setZoom(2.5, viewport: viewport, fitted: fitted)
            }
        }
    }

    private func setZoom(_ value: CGFloat, viewport: CGSize, fitted: CGSize) {
        scale = min(maximumScale, max(1, value))
        scaleAtGestureStart = scale
        offset = clampedOffset(offset, scale: scale, viewport: viewport, fitted: fitted)
        offsetAtGestureStart = offset
        isZoomed = scale > 1.01
        if scale <= 1.01 {
            offset = .zero
            offsetAtGestureStart = .zero
        }
    }

    private func resetZoom() {
        scale = 1
        scaleAtGestureStart = 1
        offset = .zero
        offsetAtGestureStart = .zero
        isZoomed = false
    }

    private func fittedImageSize(in viewport: CGSize) -> CGSize {
        guard image.size.width > 0, image.size.height > 0,
              viewport.width > 0, viewport.height > 0 else { return viewport }
        let imageAspect = image.size.width / image.size.height
        let viewportAspect = viewport.width / viewport.height
        if imageAspect > viewportAspect {
            return CGSize(width: viewport.width, height: viewport.width / imageAspect)
        }
        return CGSize(width: viewport.height * imageAspect, height: viewport.height)
    }

    private func clampedOffset(_ proposed: CGSize, scale: CGFloat,
                               viewport: CGSize, fitted: CGSize) -> CGSize {
        guard scale > 1.01 else { return .zero }
        let maximumX = max(0, (fitted.width * scale - viewport.width) / 2)
        let maximumY = max(0, (fitted.height * scale - viewport.height) / 2)
        return CGSize(
            width: min(maximumX, max(-maximumX, proposed.width)),
            height: min(maximumY, max(-maximumY, proposed.height))
        )
    }
}

private struct EditorAssetCell: View {
    let asset: ImportedAsset
    let store: ImportedAssetStore
    let isSelecting: Bool
    let isSelected: Bool
    @State private var image: UIImage?
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Color.white.opacity(0.08).aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let image { Image(uiImage: image).resizable().scaledToFill() }
                    else { Image(systemName: asset.isRAW ? "camera.raw" : "photo").foregroundStyle(.secondary) }
                }
                .clipped().clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(isSelected ? AppPalette.accent : .clear, lineWidth: 3)
                }
                .overlay(alignment: .topTrailing) {
                    if isSelecting {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(isSelected ? AppPalette.accent : AppPalette.accent.opacity(0.82),
                                             Color.white.opacity(0.82))
                            .padding(6)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    Text(asset.isRAW ? "RAW" : URL(fileURLWithPath: asset.filename).pathExtension.uppercased())
                        .font(.system(size: 9, weight: .semibold)).padding(5)
                        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4)).padding(5)
                }
            Text(asset.filename).font(.caption2).lineLimit(1).foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .task(id: asset.id) {
            if let data = store.preview(for: asset) { image = UIImage(data: data); return }
            guard let source = try? store.originalURL(for: asset) else { return }
            let data = await Task.detached(priority: .utility) { Self.makeThumbnail(source) }.value
            guard !Task.isCancelled else { return }
            image = data.flatMap(UIImage.init(data:))
        }
    }

    nonisolated private static func makeThumbnail(_ url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 320
              ] as CFDictionary) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

private struct EditorPickedFile: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PickedPhoto-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let destination = folder.appendingPathComponent(received.file.lastPathComponent)
            do { try FileManager.default.copyItem(at: received.file, to: destination) }
            catch { try? FileManager.default.removeItem(at: folder); throw error }
            return EditorPickedFile(url: destination)
        }
    }
}
