import SwiftUI
import UIKit

struct ContentView: View {
    @ObservedObject var model: TransferModel
    @ObservedObject private var bluetooth: CameraBluetooth
    @ObservedObject private var recentImports: RecentImportStore
    @AppStorage("automaticCameraConnection") private var automaticConnection = true
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    private enum Screen { case home, cameraLibrary }

    init(model: TransferModel) {
        self.model = model
        self.bluetooth = model.bluetooth
        self.recentImports = model.recentImports
    }
    @AppStorage(WirelessReceiveMode.preferenceKey) private var wirelessReceiveMode = WirelessReceiveMode.continuous
    @AppStorage("cameraHost") private var host = "192.168.122.1"
    @AppStorage("cameraPort") private var port = ""
    @State private var showSettings = false
    @State private var showCameraSwitcher = false
    @State private var showEditor = false
    @State private var screen: Screen = .home

    var body: some View {
        NavigationStack {
            Group {
                switch screen {
                case .home:
                    home
                case .cameraLibrary:
                    cameraLibrary
                }
            }
        }
        .tint(AppTheme.accent)
        .task {
            if automaticConnection {
                await model.attemptAutomaticConnection(host: host, port: port)
            }
        }
        .onChange(of: model.needsManualWiFi) { _, needed in
            if needed { showSettings = true }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                guard automaticConnection else { return }
                Task { await model.applicationDidBecomeActive(host: host, port: port) }
            case .background:
                model.applicationDidEnterBackground()
            default:
                break
            }
        }
        .onChange(of: screen) { _, newScreen in
            Task {
                if newScreen == .cameraLibrary {
                    await model.enterCameraLibrary()
                } else {
                    await model.leaveCameraLibrary()
                }
            }
        }
        .sheet(isPresented: $showSettings, onDismiss: { bluetooth.stopScanning() }) { settings }
        .sheet(isPresented: $showCameraSwitcher, onDismiss: { bluetooth.stopScanning() }) { cameraSwitcher }
        .fullScreenCover(isPresented: $showEditor) {
            PhotoEditorView(store: model.importedAssets, retryRAW: model.retrySavingRAW) { showEditor = false }
                .interactiveDismissDisabled(false)
        }
        .alert("操作未完成", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("知道了", role: .cancel) { model.errorMessage = nil }
        } message: { Text(model.errorMessage ?? "") }
    }

    private var home: some View {
        GeometryReader { proxy in
            let contentWidth = max(0, proxy.size.width - 32)
            ZStack {
                homeBackground

                VStack(spacing: 18) {
                    HStack(spacing: 10) {
                        cameraStatusButton
                        glassIconButton("arrow.clockwise", label: "刷新相机连接") {
                            Task { await model.refreshCameraConnection(host: host, port: port) }
                        }
                        .disabled(connectionBusy)
                        .opacity(connectionBusy ? 0.52 : 1)
                        glassIconButton("gearshape.fill", label: "设置") {
                            showSettings = true
                        }
                    }
                    .frame(width: contentWidth)

                    cameraStatusBubbles(width: contentWidth)
                    importPhotosCard(width: contentWidth)
                }
                .frame(width: contentWidth)
                .padding(.top, 8)
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
    }

    private var homeBackground: some View {
        (colorScheme == .dark ? Color.black : Color.white)
            .ignoresSafeArea()
    }

    private var cameraConnectionCaption: String {
        if model.usesWiredTransfer {
            return model.isConnected ? "有线 · 已连接" : model.status
        }
        if model.hasWiredCamera { return "检测到有线相机" }
        return model.isConnected ? "已连接" : model.status
    }

    private var cameraStatusButton: some View {
        Button {
            showCameraSwitcher = true
            if !bluetooth.isScanning { bluetooth.startScanning() }
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(model.isConnected ? model.cameraModel : "切换相机")
                            .font(.system(size: 19, weight: .bold, design: .rounded))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(1)
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 6) {
                        Circle()
                            .fill(model.isConnected ? AppTheme.connected : AppTheme.muted)
                            .frame(width: 7, height: 7)
                        Text(cameraConnectionCaption)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .layoutPriority(1)
                Spacer(minLength: 0)
            }
            .padding(.leading, 18)
            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("切换相机")
    }

    private func cameraStatusBubbles(width: CGFloat) -> some View {
        let batteryLevel = bluetooth.batteryLevel
        let batteryColor = batteryStatusColor(batteryLevel)
        return HStack(spacing: 12) {
            statusBubble(
                title: "电池",
                value: batteryLevel.map { "\($0)%" } ?? "—",
                detail: batteryLevel == nil ? "等待读取" : "相机电量",
                icon: batteryIcon(batteryLevel ?? 0),
                tint: batteryColor ?? AppTheme.muted,
                fillColor: batteryColor,
                solidFill: batteryFillGradient(batteryLevel),
                foreground: batteryForeground(batteryLevel)
            )

            statusBubble(
                title: "可拍摄",
                value: cameraCapacityValue,
                detail: cameraCapacityDetail,
                icon: "photo.stack",
                tint: AppTheme.accent,
                fillColor: AppTheme.accent,
                solidFill: AppTheme.capacityGradient,
                foreground: .white,
                shadowColor: AppTheme.capacityBlue.opacity(0.30)
            )
        }
        .frame(width: width)
    }

    private func batteryStatusColor(_ level: Int?) -> Color? {
        guard let level else { return nil }
        if level >= 40 {
            return AppTheme.batteryGreen
        }
        if level > 20 {
            return AppTheme.batteryOrange
        }
        return .red
    }

    private func batteryFillGradient(_ level: Int?) -> LinearGradient? {
        guard let level else { return nil }
        if level >= 40 {
            return AppTheme.batteryGreenGradient
        }
        if level > 20 {
            return AppTheme.batteryOrangeGradient
        }
        return AppTheme.batteryRedGradient
    }

    private func batteryForeground(_ level: Int?) -> StatusBubbleForeground {
        level == nil ? .adaptive : .white
    }

    private var cameraCapacityValue: String {
        guard model.isConnected,
              let storage = model.cameraStorageInfo,
              storage.hasUsableCapacity else { return "—" }
        if let shots = storage.freeImageCount {
            return "\(shots) 张"
        }
        if let free = storage.freeBytes {
            return ByteCountFormatter.string(
                fromByteCount: Int64(clamping: free),
                countStyle: .file
            )
        }
        return "—"
    }

    private var cameraCapacityDetail: String {
        guard model.isConnected else { return "连接后读取" }
        guard let storage = model.cameraStorageInfo,
              storage.hasUsableCapacity else { return "暂不可用" }
        return storage.freeBytes == nil ? "相机存储卡" : "相机可用空间"
    }

    private func statusBubble(title: String, value: String, detail: String,
                              icon: String, tint: Color, fillColor: Color? = nil,
                              solidFill: LinearGradient? = nil,
                              foreground: StatusBubbleForeground = .adaptive,
                              shadowColor: Color = .black.opacity(0.16)) -> some View {
        let titleColor: Color
        let valueColor: Color
        let detailColor: Color
        let iconTint: Color
        let hasSolidFill = solidFill != nil
        let contentShadow = hasSolidFill && foreground == .white
            ? Color.black.opacity(0.18)
            : Color.clear

        switch foreground {
        case .adaptive:
            titleColor = .secondary
            valueColor = .primary
            detailColor = .secondary
            iconTint = tint
        case .black:
            titleColor = .black.opacity(0.68)
            valueColor = .black
            detailColor = .black.opacity(0.66)
            iconTint = .black
        case .white:
            titleColor = .white.opacity(0.82)
            valueColor = .white
            detailColor = .white.opacity(0.72)
            iconTint = .white
        }

        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(iconTint)
                    .frame(width: 36, height: 36)
                    .background(
                        iconTint.opacity(hasSolidFill ? (foreground == .black ? 0.14 : 0.18) : 0.10),
                        in: Circle()
                    )
                    .shadow(color: contentShadow, radius: 1, y: 1)
                Spacer(minLength: 0)
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(titleColor)
                    .shadow(color: contentShadow, radius: 1, y: 1)
            }
            Text(value)
                .font(.system(size: 25, weight: .bold, design: .rounded))
                .foregroundStyle(valueColor)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.76)
                .shadow(color: contentShadow, radius: 1.2, y: 1)
            Text(detail)
                .font(.caption2)
                .foregroundStyle(detailColor)
                .lineLimit(1)
                .shadow(color: contentShadow, radius: 1, y: 1)
        }
        .padding(15)
        .frame(maxWidth: .infinity, minHeight: 118, alignment: .leading)
        .background {
            ZStack {
                if let solidFill {
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .fill(solidFill)
                } else {
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .fill(.ultraThinMaterial)
                    if let fillColor {
                        RoundedRectangle(cornerRadius: 28, style: .continuous)
                            .fill(fillColor.opacity(colorScheme == .dark ? 0.44 : 0.34))
                    }
                }
            }
        }
        .overlay {
            let strokeColor: Color = if hasSolidFill {
                foreground == .black ? Color.black.opacity(0.10) : Color.white.opacity(0.20)
            } else {
                Color.primary.opacity(0.10)
            }
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .stroke(strokeColor, lineWidth: 1)
        }
        .shadow(color: shadowColor, radius: 22, y: 13)
        .accessibilityElement(children: .combine)
    }

    private func importPhotosCard(width: CGFloat) -> some View {
        let contentWidth = max(0, width - 36)
        return VStack(alignment: .leading, spacing: 18) {
            Button {
                withAnimation(.snappy(duration: 0.3)) { screen = .cameraLibrary }
            } label: {
                VStack(alignment: .leading, spacing: 15) {
                    ZStack(alignment: .topTrailing) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("导入素材")
                                .font(.system(size: 35, weight: .bold, design: .rounded))
                                .foregroundStyle(.primary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.trailing, 58)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 23, weight: .bold))
                            .foregroundStyle(colorScheme == .dark ? Color.white.opacity(0.66) : Color.black.opacity(0.58))
                            .frame(width: 46, height: 46)
                            .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                    }
                    .frame(width: contentWidth)
                    if let latest = recentImports.items.first {
                        heroPhoto(latest, width: contentWidth)
                    } else {
                        importPlaceholder(width: contentWidth)
                    }
                }
                .frame(width: contentWidth)
            }
            .buttonStyle(.plain)

            if !recentImports.items.isEmpty {
                recentFilmstrip(width: contentWidth)
            }

            Button { showEditor = true } label: {
                HStack(spacing: 12) {
                    Image(systemName: "wand.and.stars")
                        .font(.title3.weight(.semibold))
                    Text("编辑照片")
                        .font(.system(size: 21, weight: .semibold, design: .rounded))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.headline.weight(.bold))
                }
                .foregroundStyle(colorScheme == .dark ? Color.white : Color.black)
                .padding(.horizontal, 22)
                .frame(height: 72)
                .background(colorScheme == .dark
                            ? Color(red: 0.14, green: 0.15, blue: 0.16).opacity(0.96)
                            : Color.white,
                            in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.05),
                                lineWidth: 1)
                }
            }
            .frame(width: contentWidth)
            .buttonStyle(.plain)
        }
        .padding(18)
        .frame(width: width)
        .clipShape(RoundedRectangle(cornerRadius: 34, style: .continuous))
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 34, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 34, style: .continuous)
                .stroke(.primary.opacity(0.10), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.18), radius: 30, y: 20)
    }

    private func heroPhoto(_ item: RecentImportRecord, width: CGFloat) -> some View {
        ZStack(alignment: .bottomLeading) {
            ZStack {
                AppTheme.heroGradient
                if let data = recentImports.preview(for: item), let image = UIImage(data: data) {
                    Image(uiImage: image).resizable().scaledToFill()
                }
            }
            .frame(width: width, height: 244)
            .clipped()

            LinearGradient(colors: [.clear, .black.opacity(0.72)],
                           startPoint: .center, endPoint: .bottom)
                .clipShape(RoundedRectangle(cornerRadius: 25, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                Text(item.filename)
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                Text("\(item.displayDate.formatted(date: .abbreviated, time: .shortened)) · \(model.cameraModel)")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.74))
            }
            .padding(16)

            if item.isRAW {
                Text("RAW")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.white.opacity(0.18), in: Capsule())
                    .padding(14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
        }
        .frame(width: width, height: 244)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 25, style: .continuous))
    }

    private func importPlaceholder(width: CGFloat) -> some View {
        ZStack {
            AppTheme.heroGradient
            Image(systemName: "mountain.2.fill")
                .font(.system(size: 92, weight: .ultraLight))
                .foregroundStyle(.white.opacity(0.18))
            VStack(spacing: 5) {
                Text("打开相机素材")
                    .font(.headline)
                Text("选择需要导入的照片或视频")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.66))
            }
            .foregroundStyle(.white)
        }
        .frame(width: width, height: 244)
        .clipShape(RoundedRectangle(cornerRadius: 25, style: .continuous))
    }

    private func recentFilmstrip(width: CGFloat) -> some View {
        let showsOverflow = recentImports.items.count > 5
        let visibleCount = showsOverflow ? 4 : min(5, recentImports.items.count)
        let visibleItems = Array(recentImports.items.prefix(visibleCount))
        let spacing: CGFloat = 9
        let slotCount = visibleItems.count + (showsOverflow ? 1 : 0)
        let slotWidth = slotCount > 0
            ? max(0, (width - spacing * CGFloat(max(0, slotCount - 1))) / CGFloat(slotCount))
            : 0
        return HStack(spacing: 9) {
            ForEach(visibleItems) { item in
                ZStack {
                    AppTheme.heroGradient
                    if let data = recentImports.preview(for: item), let image = UIImage(data: data) {
                        Image(uiImage: image).resizable().scaledToFill()
                    }
                }
                .frame(width: slotWidth, height: 62)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            if showsOverflow {
                Text("+\(recentImports.items.count - 5)")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(width: slotWidth, height: 62)
                    .background(
                        colorScheme == .dark ? Color.white.opacity(0.14) : AppTheme.ink,
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
            }
        }
        .frame(width: width, alignment: .leading)
    }

    private func glassIconButton(_ systemName: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 46, height: 46)
                .appGlassSurface(cornerRadius: 23, interactive: true)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func batteryIcon(_ level: Int) -> String {
        switch level {
        case 0..<15: return "battery.0percent"
        case 15..<40: return "battery.25percent"
        case 40..<65: return "battery.50percent"
        case 65..<90: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    private var photoMonthSections: [PhotoMonthSection] {
        let calendar = Calendar.current
        var grouped: [String: (date: Date?, photos: [CameraPhoto])] = [:]
        for photo in model.photos {
            guard let captured = photo.capturedAt else {
                grouped["unknown", default: (nil, [])].photos.append(photo)
                continue
            }
            let components = calendar.dateComponents([.year, .month], from: captured)
            let key = String(format: "%04d-%02d", components.year ?? 0, components.month ?? 0)
            let month = calendar.date(from: components)
            var group = grouped[key, default: (month, [])]
            group.date = month
            group.photos.append(photo)
            grouped[key] = group
        }
        return grouped.map { key, value in
            let month = Calendar.current.component(.month, from: value.date ?? .distantPast)
            return PhotoMonthSection(
                id: key,
                title: value.date == nil ? "日期未知" : "\(month)月",
                date: value.date,
                photos: value.photos.sorted {
                    ($0.capturedAt ?? .distantPast) > ($1.capturedAt ?? .distantPast)
                }
            )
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

    private var cameraLibrary: some View {
        PhotoImportBrowser(model: model)
            .id(model.importSessionID)
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { withAnimation(.snappy) { screen = .home } } label: {
                        Image(systemName: "chevron.left")
                    }
                    .accessibilityLabel("返回")
                }
            }
    }

    private var connectionBusy: Bool {
        model.isConnectingWirelessly || bluetooth.isWorking || model.isBusy || model.isDownloading || model.isLoadingMore
    }

    private var downloadPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("已保存 \(model.completedCount)/\(model.batchCount) 张").font(.headline)
                Spacer()
                Button("取消", role: .destructive) { model.cancelDownload() }
            }
            ProgressView(value: model.downloadFraction)
                .animation(.linear(duration: 0.2), value: model.downloadFraction)
            Text(model.currentFilename).font(.caption).lineLimit(1)
        }
        .padding().background(Color.accentColor.opacity(0.08))
    }

    private var settings: some View {
        NavigationStack {
            Form {
                if let network = model.pendingWiFiCredentials {
                    Section("相机 Wi-Fi 信息") {
                        Text(network.ssid).textSelection(.enabled)
                        Button("复制相机 Wi-Fi 密码") { UIPasteboard.general.string = network.password }
                    }
                }
                Section {
                    Text(bluetooth.status).foregroundStyle(.secondary)
                    if let remembered = bluetooth.rememberedCameraID {
                        Button("连接上次的相机") {
                            showSettings = false
                            Task { await model.connectWirelessly(id: remembered, host: host, port: port) }
                        }.disabled(connectionBusy)
                    }
                    Button(bluetooth.isScanning ? "停止搜索" : "搜索附近相机") {
                        if bluetooth.isScanning { bluetooth.stopScanning() } else { bluetooth.startScanning() }
                    }.disabled(connectionBusy)
                    ForEach(bluetooth.cameras) { camera in
                        Button {
                            showSettings = false
                            Task { await model.connectWirelessly(id: camera.id, host: host, port: port) }
                        } label: {
                            HStack {
                                Label(camera.name, systemImage: "camera")
                                Spacer()
                                if camera.isRemembered { Text("上次连接").font(.caption).foregroundStyle(.secondary) }
                            }
                        }.disabled(connectionBusy)
                    }
                    Toggle("打开 App 时蓝牙连接上次相机", isOn: $automaticConnection)
                } header: {
                    Text("蓝牙连接相机")
                }
                Section {
                    TextField("相机地址", text: $host)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    TextField("端口（留空使用 15740）", text: $port).keyboardType(.numberPad)
                    Button("连接并读取照片") {
                        showSettings = false
                        Task { await model.connect(host: host, port: port) }
                    }.disabled(model.isBusy || model.isDownloading || model.isLoadingMore)
                } header: {
                    Text("手动连接")
                }
                Section {
                    Picker("原图接收方式", selection: $wirelessReceiveMode) {
                        ForEach(WirelessReceiveMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .disabled(model.isDownloading)
                    if let report = model.lastWirelessReport {
                        NavigationLink {
                            WirelessReportView(report: report)
                        } label: {
                            LabeledContent("上次无线导入", value: String(format: "%.2f MB/s", report.overallSpeed))
                        }
                    }
                } header: {
                    Text("无线传输")
                } footer: {
                    switch wirelessReceiveMode {
                    case .continuous:
                        Text("合并接收原图数据，减少界面刷新和小块写入。")
                    case .classic:
                        Text("使用原有的逐段接收方式。")
                    case .compare:
                        Text("选一张大于 32 MiB 的 RAW 导入。两种方式交替读取不同分块，只保存一次。结果可在「上次无线导入」中查看。")
                    }
                }
                Section {
                    NavigationLink("查看诊断记录") {
                        diagnosticsContent
                    }
                } header: {
                    Text("诊断")
                }
            }
            .navigationTitle("连接设置").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showSettings = false } } }
        }
    }

    private var cameraSwitcher: some View {
        NavigationStack {
            List {
                Section {
                    if let remembered = bluetooth.rememberedCameraID {
                        Button {
                            showCameraSwitcher = false
                            Task { await model.connectWirelessly(id: remembered, host: host, port: port) }
                        } label: {
                            cameraRow(title: "上次连接的相机", subtitle: "Sony A7C II", connected: model.isConnected)
                        }
                        .disabled(connectionBusy)
                    }

                    ForEach(bluetooth.cameras) { camera in
                        Button {
                            showCameraSwitcher = false
                            Task { await model.connectWirelessly(id: camera.id, host: host, port: port) }
                        } label: {
                            cameraRow(title: camera.name,
                                      subtitle: camera.isRemembered ? "最近使用" : "附近相机",
                                      connected: bluetooth.connectedCameraID == camera.id)
                        }
                        .disabled(connectionBusy)
                    }

                    if bluetooth.cameras.isEmpty {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text(bluetooth.isScanning ? "正在寻找附近相机…" : "暂未发现相机")
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 8)
                    }
                } header: {
                    Text("选择相机")
                } footer: {
                    Text(bluetooth.status)
                }

                Section {
                    Button(bluetooth.isScanning ? "停止搜索" : "重新搜索") {
                        if bluetooth.isScanning { bluetooth.stopScanning() } else { bluetooth.startScanning() }
                    }
                    .disabled(connectionBusy)
                    Button("打开完整连接设置") {
                        showCameraSwitcher = false
                        showSettings = true
                    }
                }
            }
            .tint(.primary)
            .navigationTitle("切换相机")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showCameraSwitcher = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear {
            if !bluetooth.isScanning { bluetooth.startScanning() }
        }
    }

    private func cameraRow(title: String, subtitle: String, connected: Bool) -> some View {
        HStack(spacing: 13) {
            Image(systemName: "camera.aperture")
                .font(.title3)
                .foregroundStyle(connected ? AppTheme.connected : Color.primary)
                .frame(width: 38, height: 38)
                .background(AppTheme.softFill, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(.primary).lineLimit(1)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if connected {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(AppTheme.connected)
            }
        }
    }

    private var diagnosticsContent: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            ScrollView {
                Text(model.diagnosticText).font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).padding()
            }
            .navigationTitle("诊断记录").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("复制") { UIPasteboard.general.string = model.diagnosticText }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: model.diagnosticText) { Image(systemName: "square.and.arrow.up") }
                }
            }
        }
    }

}

private enum StatusBubbleForeground: Equatable {
    case adaptive
    case black
    case white
}

private enum AppTheme {
    static let ink = Color(red: 0.10, green: 0.11, blue: 0.12)
    static let accent = AppPalette.accent
    static let connected = Color(red: 0.20, green: 0.68, blue: 0.40)
    static let batteryGreen = Color(red: 101 / 255, green: 196 / 255, blue: 102 / 255)
    static let batteryOrange = Color(red: 245 / 255, green: 206 / 255, blue: 69 / 255)
    static let batteryGreenGradient = LinearGradient(
        colors: [
            Color(red: 101 / 255, green: 196 / 255, blue: 102 / 255),
            Color(red: 69 / 255, green: 181 / 255, blue: 91 / 255)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
    static let batteryOrangeGradient = LinearGradient(
        colors: [
            Color(red: 245 / 255, green: 206 / 255, blue: 69 / 255),
            Color(red: 235 / 255, green: 184 / 255, blue: 42 / 255)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
    static let batteryRedGradient = LinearGradient(
        colors: [.red, .red],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
    static let capacityBlue = Color(red: 0.08, green: 0.42, blue: 0.86)
    static let capacityGradient = LinearGradient(
        colors: [
            Color(red: 0.12, green: 0.53, blue: 0.96),
            Color(red: 0.04, green: 0.30, blue: 0.74)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
    static let muted = Color(red: 0.48, green: 0.49, blue: 0.50)
    static let softFill = Color.white.opacity(0.56)
    static let background = LinearGradient(
        colors: [Color(red: 0.97, green: 0.96, blue: 0.93),
                 Color(red: 0.92, green: 0.94, blue: 0.91)],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )
    static let heroGradient = LinearGradient(
        colors: [Color(red: 0.28, green: 0.31, blue: 0.30),
                 Color(red: 0.10, green: 0.11, blue: 0.11)],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )
    static let editorGradient = LinearGradient(
        colors: [Color(red: 0.16, green: 0.17, blue: 0.18),
                 Color(red: 0.08, green: 0.09, blue: 0.10)],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )
}

private struct PhotoMonthSection: Identifiable {
    let id: String
    let title: String
    let date: Date?
    let photos: [CameraPhoto]
}

private extension View {
    @ViewBuilder
    func appGlassSurface(cornerRadius: CGFloat, interactive: Bool = false) -> some View {
        if #available(iOS 26, *) {
            if interactive {
                self.glassEffect(.regular.interactive(), in: .rect(cornerRadius: cornerRadius))
            } else {
                self.glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
            }
        } else {
            self.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
    }

    func appCardSurface(cornerRadius: CGFloat) -> some View {
        self
            .background(.white.opacity(0.76), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(.white.opacity(0.72), lineWidth: 1)
            }
            .shadow(color: AppTheme.ink.opacity(0.08), radius: 28, y: 14)
    }
}

private struct PhotoTile: View {
    let photo: CameraPhoto
    let data: Data?
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                ZStack(alignment: .topTrailing) {
                    Rectangle().fill(Color.secondary.opacity(0.12)).aspectRatio(1, contentMode: .fit)
                        .overlay {
                            if let data, let image = UIImage(data: data) {
                                GeometryReader { proxy in
                                    Image(uiImage: image).resizable().scaledToFill()
                                        .frame(width: proxy.size.width, height: proxy.size.height).clipped()
                                }
                            } else {
                                Image(systemName: "photo").foregroundStyle(.secondary)
                            }
                        }.clipShape(RoundedRectangle(cornerRadius: 10))
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3).symbolRenderingMode(.palette)
                        .foregroundStyle(selected ? AppPalette.accent : Color.white, Color.white)
                        .padding(6)
                }
                Text(photo.filename).font(.caption).lineLimit(1)
                if let bytes = photo.byteCount {
                    Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }.buttonStyle(.plain)
        .accessibilityLabel("\(photo.filename)，\(selected ? "已选择" : "未选择")")
    }
}
